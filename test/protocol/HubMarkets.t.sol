// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychCore} from "../../src/interfaces/ITriptychCore.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {Market} from "../../src/libraries/Market.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAdapter, MockAggregator, MockERC20} from "../mocks/Mocks.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {Test} from "forge-std/Test.sol";
import {TriptychMarketManager} from "src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "src/core/TriptychPositionManager.sol";
import {ITriptychMarketManager} from "src/interfaces/ITriptychMarketManager.sol";

contract HubMarketsTest is Test {
    address constant DAO = address(0xDA0);
    address constant GUARDIAN = address(0x6A6D);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    TriptychFactory factory;
    TriptychOracle oracle;
    TriptychRiskConfig riskConfig;
    TriptychMarketManager marketManager;
    TriptychPositionManager positionManager;
    MockERC20 usdc;
    uint256 usdcId;

    function setUp() public {
        vm.warp(1_000_000);
        factory = new TriptychFactory(
            address(this), GUARDIAN, DAO, new MarketManagerDeployer(), new PositionManagerDeployer()
        );
        oracle = TriptychOracle(factory.oracle());
        Set memory set = deploySet(factory, "Test", address(new MockAdapter(factory.positionManagerAddress("Test"))));
        riskConfig = TriptychRiskConfig(factory.riskConfig());
        marketManager = TriptychMarketManager(set.marketManager);
        positionManager = TriptychPositionManager(set.positionManager);
        usdc = new MockERC20("USDC", 6);
        oracle.addFeed(Currency.wrap(address(usdc)), address(new MockAggregator(8, 1e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(usdc)));
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0.1e18);
        usdcId = Currency.wrap(address(usdc)).toId();

        usdc.mint(ALICE, 1_000_000e6);
        usdc.mint(BOB, 1_000_000e6);
        vm.prank(ALICE);
        usdc.approve(address(marketManager), type(uint256).max);
        vm.prank(BOB);
        usdc.approve(address(marketManager), type(uint256).max);
    }

    function _supply(address who, uint256 assets) internal returns (uint256 shares) {
        vm.prank(who);
        shares = marketManager.supply(Currency.wrap(address(usdc)), assets, who);
    }

    /*  ================================================
                          createMarket
        ================================================  */

    function test_factory_needsBothDeployers() public {
        MarketManagerDeployer marketManagerDeployer = new MarketManagerDeployer();
        PositionManagerDeployer positionManagerDeployer = new PositionManagerDeployer();
        vm.expectRevert(ITriptychFactory.ZeroAddress.selector);
        new TriptychFactory(address(this), GUARDIAN, DAO, marketManagerDeployer, PositionManagerDeployer(address(0)));
        vm.expectRevert(ITriptychFactory.ZeroAddress.selector);
        new TriptychFactory(address(this), GUARDIAN, DAO, MarketManagerDeployer(address(0)), positionManagerDeployer);
    }

    /// @dev Anyone creates the market of a token the oracle prices; it starts at a 20% reserve factor
    function test_createMarket_anyoneAndStored() public {
        Currency weth = Currency.wrap(address(new MockERC20("WETH", 18)));
        oracle.addFeed(weth, address(new MockAggregator(8, 2000e8)), 1 days);

        vm.expectEmit(address(marketManager));
        emit ITriptychMarketManager.MarketCreated(weth, 1, 0.2e18);
        vm.prank(ALICE);
        marketManager.createMarket(weth);

        Market.State memory m = marketManager.getMarket(weth);
        assertTrue(m.exists);
        assertEq(m.index, 1);
        assertEq(m.rateAtTarget, Market.INITIAL_RATE_AT_TARGET, "every market starts at an 8% rate at target");
        assertEq(m.reserveFactorWad, 0.2e18);
        assertEq(m.lastAccrual, block.timestamp);
        assertEq(marketManager.marketsLength(), 2);
        assertEq(Currency.unwrap(marketManager.marketAt(1)), Currency.unwrap(weth));
    }

    /// @dev The oracle's feeds are the admin's, so they are the list of what can be lent
    function test_createMarket_needsOracleFeed() public {
        MockERC20 weth = new MockERC20("WETH", 18);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.NoOracleFeed.selector, address(weth)));
        marketManager.createMarket(Currency.wrap(address(weth)));
    }

    function test_createMarket_noDuplicates() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketAlreadyExists.selector, address(usdc)));
        marketManager.createMarket(Currency.wrap(address(usdc)));
    }

    /// @dev A position's debt lane keeps its market's index in 8 bits, so the 257th market is refused
    function test_createMarket_atMost256() public {
        address feed = address(new MockAggregator(8, 1e8));
        for (uint256 i = marketManager.marketsLength(); i < 256; ++i) {
            address token = address(new MockERC20("T", 18));
            oracle.addFeed(Currency.wrap(token), feed, 1 days);
            marketManager.createMarket(Currency.wrap(token));
        }
        assertEq(marketManager.getMarket(marketManager.marketAt(255)).index, 255);

        address extra = address(new MockERC20("T", 18));
        oracle.addFeed(Currency.wrap(extra), feed, 1 days);
        vm.expectRevert(ITriptychMarketManager.TooManyMarkets.selector);
        marketManager.createMarket(Currency.wrap(extra));
    }

    function test_setReserveFactor_adminOnlyAndAtMost20Percent() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychCore.NotAdmin.selector);
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0.05e18);

        vm.expectRevert(ITriptychMarketManager.InvalidReserveFactor.selector);
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0.5e18 + 1);

        // Both ways within the ceiling
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0.5e18);
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).reserveFactorWad, 0.5e18);
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0);
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).reserveFactorWad, 0);

        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, address(0x1234)));
        marketManager.setReserveFactor(Currency.wrap(address(0x1234)), 0);
    }

    /*  ================================================
                       supply / withdraw
        ================================================  */

    function test_supply_mintsShares() public {
        uint256 shares = _supply(ALICE, 1_000e6);
        assertEq(marketManager.balanceOf(ALICE, usdcId), shares);
        assertEq(marketManager.totalSupply(usdcId), shares);
        assertEq(usdc.balanceOf(address(marketManager)), 1_000e6);
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).totalSupplyAssets, 1_000e6);
        assertApproxEqAbs(marketManager.convertToAssets(Currency.wrap(address(usdc)), shares), 1_000e6, 1);
    }

    function test_supplyThenWithdraw_roundTrip() public {
        uint256 shares = _supply(ALICE, 1_000e6);
        uint256 before = usdc.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 assets = marketManager.redeem(Currency.wrap(address(usdc)), shares, ALICE, ALICE);

        assertApproxEqAbs(assets, 1_000e6, 1);
        assertEq(usdc.balanceOf(ALICE), before + assets);
        assertEq(marketManager.balanceOf(ALICE, usdcId), 0);
    }

    function test_supply_zeroReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(ITriptychMarketManager.ZeroAmount.selector);
        marketManager.supply(Currency.wrap(address(usdc)), 0, ALICE);
    }

    function test_supply_unknownMarketReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, address(0x1234)));
        marketManager.supply(Currency.wrap(address(0x1234)), 1, ALICE);
    }

    function test_withdraw_byOtherNeedsAllowance() public {
        uint256 shares = _supply(ALICE, 1_000e6);

        vm.prank(BOB);
        vm.expectRevert(); // allowance underflow
        marketManager.redeem(Currency.wrap(address(usdc)), shares, BOB, ALICE);

        vm.prank(ALICE);
        marketManager.approve(BOB, usdcId, shares);
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(address(usdc)), shares, BOB, ALICE);
        assertEq(marketManager.balanceOf(ALICE, usdcId), 0);
        assertEq(marketManager.allowance(ALICE, BOB, usdcId), 0);
    }

    function test_withdraw_byOperator() public {
        uint256 shares = _supply(ALICE, 1_000e6);
        vm.prank(ALICE);
        marketManager.setOperator(BOB, true);
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(address(usdc)), shares, BOB, ALICE);
        assertEq(marketManager.balanceOf(ALICE, usdcId), 0);
    }

    function test_lenderShares_transferFreely() public {
        uint256 shares = _supply(ALICE, 1_000e6);
        vm.prank(ALICE);
        marketManager.transfer(BOB, usdcId, shares);
        assertEq(marketManager.balanceOf(BOB, usdcId), shares);
    }

    function test_supply_pausable_withdrawIsNot() public {
        uint256 shares = _supply(ALICE, 1_000e6);
        vm.mockCall(address(riskConfig), abi.encodeWithSelector(riskConfig.isPaused.selector), abi.encode(true));

        vm.prank(BOB);
        vm.expectRevert(); // Paused
        marketManager.supply(Currency.wrap(address(usdc)), 1_000e6, BOB);

        vm.prank(ALICE);
        marketManager.redeem(Currency.wrap(address(usdc)), shares, ALICE, ALICE);
    }

    function test_donationDoesNotChangeShareValue() public {
        uint256 shares = _supply(ALICE, 1_000e6);
        usdc.mint(address(marketManager), 1_000_000e6); // someone sends tokens directly
        assertApproxEqAbs(marketManager.convertToAssets(Currency.wrap(address(usdc)), shares), 1_000e6, 1);
    }

    function testFuzz_twoLenders_noValueFromNothing(uint256 a, uint256 b) public {
        a = bound(a, 1, 1_000_000e6);
        b = bound(b, 1, 1_000_000e6);
        uint256 sharesA = _supply(ALICE, a);
        uint256 sharesB = _supply(BOB, b);

        vm.prank(ALICE);
        uint256 outA = marketManager.redeem(Currency.wrap(address(usdc)), sharesA, ALICE, ALICE);
        vm.prank(BOB);
        uint256 outB = marketManager.redeem(Currency.wrap(address(usdc)), sharesB, BOB, BOB);

        assertLe(outA, a);
        assertLe(outB, b);
        assertLe(outA + outB, a + b);
    }

    /*  ================================================
                             views
        ================================================  */

    function test_marketState_noBorrows() public {
        _supply(ALICE, 1_000e6);
        (
            uint256 supplyAssets,
            uint256 borrowAssets,
            uint256 util,
            uint256 borrowRate,
            uint256 supplyRate,
            uint256 rateAtTarget,
        ) = marketManager.marketState(Currency.wrap(address(usdc)));
        assertEq(supplyAssets, 1_000e6);
        assertEq(borrowAssets, 0);
        assertEq(util, 0);
        assertEq(rateAtTarget, Market.INITIAL_RATE_AT_TARGET);
        assertEq(borrowRate, rateAtTarget / 4, "0% utilization: a quarter of the rate at target");
        assertEq(supplyRate, 0);
    }

    function test_maxRedeem() public {
        _supply(ALICE, 1_000e6);
        uint256 shares = marketManager.balanceOf(ALICE, Currency.wrap(address(usdc)).toId());
        assertEq(marketManager.maxRedeem(Currency.wrap(address(usdc)), ALICE), shares, "all of them: the cash is there");
        assertEq(marketManager.maxRedeem(Currency.wrap(address(usdc)), BOB), 0);
    }

    /*  ================================================
                       unsupported tokens
        ================================================  */

    function test_feeOnTransfer_supplyReverts() public {
        usdc.setTransferFee(10); // 0.1%
        usdc.mint(ALICE, 1_000e6);
        vm.startPrank(ALICE);
        usdc.approve(address(marketManager), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.UnsupportedToken.selector, address(usdc)));
        marketManager.supply(Currency.wrap(address(usdc)), 1_000e6, ALICE);
        vm.stopPrank();
    }
}
