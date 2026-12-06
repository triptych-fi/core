// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychMarketManager} from "../src/interfaces/ITriptychMarketManager.sol";
import {ITriptychOracle} from "../src/interfaces/ITriptychOracle.sol";
import {ITriptychRiskConfig} from "../src/interfaces/ITriptychRiskConfig.sol";
import {Currency} from "../src/types/Currency.sol";
import {TokenRisk} from "../src/types/TokenRisk.sol";
import {Timelocked} from "./Timelocked.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Script, console2} from "forge-std/Script.sol";

/**
 *  @notice Lists Robinhood's tokenized stocks on Triptych (Robinhood Chain 4663), in every deployment (Uniswap v3,
 *          v4, and Aero when present) of `deployments/robinhood.json` (whatever DeployTriptych last wrote there), as
 *          the factory's admin:
 *          - a pausable Chainlink feed per stock (standard proxy, not SVR), with a 25h heartbeat: the feeds refresh
 *            at least every 24h on weekdays, so a weekend or holiday reads as stale and the stock goes close-only;
 *          - a lending market per stock in each market manager (anyone can create one once the feed exists; it
 *            starts at the 20% reserve factor every market starts at);
 *          - σ = 1.10 per stock (1.04 for SPY and GLD), accepted as collateral: that opens its pools against
 *            every other collateral token on every DEX (there is no list of pairs; on v4 a stock / ETH pool is the
 *            native ETH one, booked as WETH).
 *          Skips whatever is already done, so it can be re-run.
 *
 *          Dry run:  forge script script/ListStocks.s.sol --rpc-url $ROBINHOOD_RPC_URL --account triptych-deployer
 *          Send:     the same with --broadcast --slow
 */
contract ListStocks is Script {
    TimelockController internal timelock;

    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    address constant SPY = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
    address constant GLD = 0xC9a981FEE1F9DEc688bb123ccDeCc63D0deBFC4e;
    address constant PLTR = 0x894E1EC2D74FFE5AEF8Dc8A9e84686acCB964F2A;
    address constant GOOGL = 0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3;
    address constant META = 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35;

    uint32 constant HEARTBEAT = 25 hours;
    uint64 constant SIGMA = 1.1e18;
    /// @dev The S&P 500 and gold funds: their open rarely gaps past a few percent
    uint64 constant SIGMA_FUND = 1.04e18;
    uint64 constant PENALTY = 1.08e18; // as DeployTriptych's

    struct Stock {
        string symbol;
        address token;
        address feed;
    }

    struct Deployment {
        string name;
        ITriptychMarketManager marketManager;
        ITriptychRiskConfig riskConfig;
        address positionManager;
        address adapter;
    }

    function run() external {
        require(block.chainid == 4663, "Robinhood Chain only");

        Stock[10] memory stocks = [
            Stock("NVDA", 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC, 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15),
            Stock("META", 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35, 0x7C38C00C30BEe9378381E7B6135d7283356D71b1),
            Stock("SPY", 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C, 0x319724394D3A0e3669269846abE664Cd621f9f6A),
            Stock("GLD", 0xC9a981FEE1F9DEc688bb123ccDeCc63D0deBFC4e, 0x470A51258068043bd43dC0a56245625C9fE86eB0),
            Stock("TSLA", 0x322F0929c4625eD5bAd873c95208D54E1c003b2d, 0x4A1166a659A55625345e9515b32adECea5547C38),
            Stock("SPCX", 0x4a0E65A3EcceC6dBe60AE065F2e7bb85Fae35eEa, 0xB265810950ba6c5C0Ff821c9963014a56fD8Bffb),
            Stock("GME", 0x1b0E319c6A659F002271B69dB8A7df2F911c153E, 0x27C71df6A64fB476468EdF256CF72c038baB5B67),
            Stock("AAPL", 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9, 0x6B22A786bAa607d76728168703a39Ea9C99f2cD0),
            Stock("PLTR", 0x894E1EC2D74FFE5AEF8Dc8A9e84686acCB964F2A, 0x820ABedFF239034956B7A9d2F0a331f9F075eB4c),
            Stock("GOOGL", 0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3, 0xF6f373a037c30F0e5010d854385cA89185AE638b)
        ];
        // The addresses DeployTriptych wrote, so this lists on the deployment just made
        string memory json = vm.readFile("deployments/robinhood.json");
        ITriptychOracle oracle = ITriptychOracle(vm.parseJsonAddress(json, ".shared.oracle"));
        // The factory admin is the timelock: every admin call goes through it (at once while its delay is 0)
        timelock = TimelockController(payable(vm.parseJsonAddress(json, ".shared.timelock")));
        Deployment[] memory deployments = new Deployment[](2);
        deployments[0] = _deployment(json, "uniswap-v3");
        deployments[1] = _deployment(json, "uniswap-v4");

        vm.startBroadcast();
        for (uint256 i; i < stocks.length; ++i) {
            Stock memory s = stocks[i];
            (address aggregator,,) = oracle.feedOf(Currency.wrap(s.token));
            if (aggregator == address(0)) {
                _admin(
                    address(oracle),
                    abi.encodeCall(
                        ITriptychOracle.addPausableFeed, (Currency.wrap(s.token), s.feed, HEARTBEAT, s.token != GLD)
                    )
                );
            } else {
                require(aggregator == s.feed && oracle.isPausable(Currency.wrap(s.token)), "a different feed is set");
            }
            try oracle.priceUsd(Currency.wrap(s.token)) returns (uint256 price) {
                console2.log(s.symbol, "price (USD, WAD):", price);
            } catch {
                console2.log(s.symbol, "no price now (market closed: the feed is past its heartbeat)");
            }

            // Its risk, once for every DEX
            _setTokenRisk(deployments[0].riskConfig, s.token);

            for (uint256 j; j < deployments.length; ++j) {
                Deployment memory d = deployments[j];
                if (!d.marketManager.getMarket(Currency.wrap(s.token)).exists) {
                    d.marketManager.createMarket(Currency.wrap(s.token));
                }
                console2.log("  listed in", d.name);
            }
        }
        vm.stopBroadcast();
    }

    /// @dev Sets its σ (SIGMA_FUND for SPY and GLD, SIGMA for the rest) and PENALTY, or lowers a set token's toward them:
    ///      the risk config only moves down
    function _setTokenRisk(ITriptychRiskConfig riskConfig, address token) private {
        TokenRisk memory current = riskConfig.tokenRisk(Currency.wrap(token));
        uint64 sigma = token == SPY || token == GLD ? SIGMA_FUND : SIGMA;
        (uint64 sigmaWad, uint64 penaltyWad, bool collateralEnabled) = current.sigmaWad == 0
            ? (sigma, PENALTY, true)
            : (
                current.sigmaWad < sigma ? current.sigmaWad : sigma,
                current.penaltyWad < PENALTY ? current.penaltyWad : PENALTY,
                current.collateralEnabled
            );
        if (sigmaWad == current.sigmaWad && penaltyWad == current.penaltyWad) return;
        _admin(
            address(riskConfig),
            abi.encodeCall(
                ITriptychRiskConfig.setTokenRisk, (Currency.wrap(token), sigmaWad, penaltyWad, collateralEnabled)
            )
        );
    }

    function _admin(address target, bytes memory data) private {
        Timelocked.execute(timelock, target, data);
    }

    function _deployment(string memory json, string memory key) private pure returns (Deployment memory d) {
        string memory path = string.concat(".deployments.", key);
        d.name = key;
        d.marketManager = ITriptychMarketManager(vm.parseJsonAddress(json, string.concat(path, ".marketManager")));
        d.riskConfig = ITriptychRiskConfig(vm.parseJsonAddress(json, string.concat(path, ".riskConfig")));
        d.positionManager = vm.parseJsonAddress(json, string.concat(path, ".positionManager"));
        d.adapter = vm.parseJsonAddress(json, string.concat(path, ".adapter"));
    }
}
