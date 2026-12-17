// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {UniswapV4Adapter} from "../src/adapters/UniswapV4Adapter.sol";
import {TriptychMarketManager} from "../src/core/TriptychMarketManager.sol";
import {ITriptychFactory} from "../src/interfaces/ITriptychFactory.sol";
import {TriptychFactory} from "../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../src/modules/deployers/PositionManagerDeployer.sol";
import {TriptychAutomator} from "../src/periphery/TriptychAutomator.sol";
import {TriptychBaseRouter} from "../src/periphery/TriptychBaseRouter.sol";
import {TriptychLens} from "../src/periphery/TriptychLens.sol";
import {Currency} from "../src/types/Currency.sol";
import {Timelocked} from "./Timelocked.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {INonfungiblePositionManager} from "@uniswap/v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";

/**
 *  @notice Deploys Triptych: the "Core" set, one lending pool (WETH and the dollar token) for Uniswap v3, Uniswap v4
 *          and, where Fables is live, Fables (its v4 pools, staked for FABLES), each with its own adapter and
 *          periphery. A DEX's positions are of any two collateral tokens (every v3 fee
 *          tier; the v4 pools the hook policy accepts, Fables' among them; the pools of Fables' listed hooks). In
 *          Core, an exploit or broken adapter on one DEX reaches every Core lender; an isolated set's reaches only
 *          its own lenders. The chain is picked from
 *          block.chainid: Ethereum mainnet (USDC) or Robinhood Chain (USDG). A fork keeps its chain's id.
 *
 *          Local fork:  anvil --fork-url <rpc>
 *                       forge script script/DeployTriptych.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
 *                         --private-key <anvil key>
 *          Live:        same with --rpc-url <rpc> --account <keystore> (never --verify: contracts stay unverified)
 *
 *          The protocol's fees (protocolReserves) go to the timelock.
 *
 *          Optional env: TRIPTYCH_ADMIN, TRIPTYCH_GUARDIAN (default: the deployer). The deployer stays
 *          admin while configuring, then offers the factory to OpenZeppelin's TimelockController (delay 0 before
 *          launch; only the timelock itself changes it), whose only proposer and executor is TRIPTYCH_ADMIN. After the
 *          deploy TRIPTYCH_ADMIN accepts it through the timelock (`acceptAdmin`), which proves it runs the timelock;
 *          until then the deployer stays the factory admin. Every admin call after that is `schedule` then
 *          `execute`, at once while the delay is 0.
 *
 *          A broadcast writes every address to deployments/<chain>.json for the SDK and the frontend.
 *
 *          Only addresses and feed heartbeats differ per chain (the protocol rule: same contracts, same
 *          parameters everywhere). Risk parameters are launch placeholders; review them before a live run.
 */
contract DeployTriptych is Script {
    /*  ================================================
                             Chains
        ================================================  */

    /**
     *  @notice Everything that differs between chains: external addresses and the published heartbeats of
     *          their Chainlink feeds. `pyth` is Pyth Core, where the routers post updates for tokens listed
     *          through a PythFeed (none at deploy)
     *  @custom:member stable The chain's dollar token, lent and paired with ETH (USDC, USDG)
     *  @custom:member wbtc Optional; zero skips the WBTC feed
     */
    struct ChainConfig {
        string name;
        address weth;
        address stable;
        address ethUsd;
        uint32 ethHeartbeat;
        address stableUsd;
        uint32 stableHeartbeat;
        address wbtc;
        address btcUsd;
        address wbtcBtc;
        address pyth;
        address v3PositionManager;
        address v4PositionManager;
        address v4StateView;
        /// @dev Uniswap's quoters (QuoterV2, V4Quoter): not used by any contract, written for the app's best-pool quotes
        address v3Quoter;
        address v4Quoter;
        address permit2;
        /// @dev Fables: the FABLES token (no code there skips the "Fables" deployment) and the stream that settles it
        address fables;
        address fablesEmissionStream;
    }

    uint256 internal constant MAINNET = 1;
    uint256 internal constant ROBINHOOD = 4663;

    function chainConfig(uint256 chainId) public pure returns (ChainConfig memory c) {
        if (chainId == MAINNET) {
            c.name = "mainnet";
            c.weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
            c.stable = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48; // USDC
            c.ethUsd = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
            c.ethHeartbeat = 1 hours;
            c.stableUsd = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;
            c.stableHeartbeat = 1 days;
            c.wbtc = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
            c.btcUsd = 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;
            c.wbtcBtc = 0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23;
            c.pyth = 0x4305FB66699C3B2702D4d05CF36551390A4c69C6;
            c.v3PositionManager = 0xC36442b4a4522E871399CD717aBDD847Ab11FE88;
            c.v4PositionManager = 0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e;
            c.v4StateView = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
            c.v3Quoter = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
            c.v4Quoter = 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203;
            c.permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
        } else if (chainId == ROBINHOOD) {
            // Arbitrum Orbit L2.
            // Every address was checked onchain (symbol/decimals, factory and WETH9 links, feed descriptions).
            c.name = "robinhood";
            c.weth = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
            c.stable = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // USDG, 6 decimals
            c.ethUsd = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
            c.ethHeartbeat = 1 days;
            c.stableUsd = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
            c.stableHeartbeat = 1 days;
            c.pyth = 0x8250f4aF4B972684F7b336503E2D6dFeDeB1487a;
            c.v3PositionManager = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
            c.v4PositionManager = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
            c.v4StateView = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
            c.v3Quoter = 0x33e885eD0Ec9bF04EcfB19341582aADCb4c8A9E7;
            c.v4Quoter = 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94;
            c.permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
            // fables.fi/docs/contracts
            c.fables = 0xb63d07CEf74bE747231d601bb2FAa6B252c68106;
            c.fablesEmissionStream = 0x4aA54fA62bC8f6052fB4D3494A3fA79741Bda14c;
        } else {
            revert("DeployTriptych: no config for this chain");
        }
    }

    /**
     *  @notice The Fables hooks the Fables adapter starts with, one per market or shared (Robinhood Chain; from
     *          fables.fi/docs/contracts, each checked on chain to hold that market's pool, 2026-11-25). Their ledgers:
     *          the older one first, then the newer. A later hook is added by the admin (`FablesAdapter.addHook`)
     */
    function fablesHooks() public pure returns (address[] memory hooks) {
        hooks = new address[](12);
        hooks[0] = 0x06a889870C8f83640D6816319f72e2aA579b6080; // ETH / USDG
        hooks[1] = 0x66622f77B797D506e5376F7798b67ab288966080; // NVDA / USDG
        hooks[2] = 0x8AF95932eC4484fb10C641a4cBcf19a798cB2080; // META / USDG
        hooks[3] = 0xA0E8fBFf13E24Af2b5e61A72800E08a161bDe080; // SPY / USDG
        hooks[4] = 0xB608a78761f179f7C56f15E7D13921B92F00a080; // GLD / USDG
        hooks[5] = 0x67D86050d22D574Df046F3D90F722045F714e080; // TSLA / USDG
        hooks[6] = 0x79576FBAD6e83915630BBB5D5658483F05532080; // NVDA / SPY
        hooks[7] = 0xA4570C37590E45f0b06898123D4de16307A32080; // SPY / GLD
        hooks[8] = 0x5Eb87F69bE00Df39981622Fd60A8De4b7837e080; // SPCX / USDG, PLTR / USDG (newer ledger, shared)
        hooks[9] = 0x08E52564Bad99E05a694b4809F397edcA417A080; // GME / USDG (newer ledger, shared)
        hooks[10] = 0xcA89f079AF00f752bfD3C345358Dc38d4d73e080; // ETH / SPY (newer ledger, shared)
        hooks[11] = 0x70a9A88402989226847Ec122043CE5e7FF462080; // AAPL / USDG
    }

    /*  ================================================
                           Parameters
        ================================================  */

    // Chainlink posts at its heartbeat, so a price exactly one heartbeat old is still current; this margin keeps a
    // slightly late update from blocking borrows and liquidations
    uint32 constant STALENESS_MARGIN = 1 hours;

    // Every borrow pays 0.10% once (decided 2026-11-20 at 0.05%, raised 2026-11-23); the risk config allows up to 0.20%
    uint64 constant BORROW_FEE = 0.001e18;

    // The share of the LP fees and rewards holders collect that goes to the protocol: 0 for now (2026-11-26, was 2%
    // since 2026-11-20); the admin can set it up to 5% per DEX
    uint64 constant FEE_CUT = 0;

    // σ per token
    uint64 constant SIGMA_WETH = 1.04e18;
    uint64 constant SIGMA_STABLE = 1.02e18;
    // Liquidation penalty, every token at first: it only goes down once a token's depth is proven
    uint64 constant PENALTY = 1.08e18;

    uint16 constant MAX_KEEPER_FEE_BPS = 50;

    // The Core set: one lending pool for the DEXes added to it
    bytes32 constant CORE = "Core";

    /*  ================================================
                             Output
        ================================================  */

    /// @notice One DEX's deployment: the set it borrows from (market manager, position manager; Uniswap v3, v4 and
    ///         Fables share the Core set), its adapter and that adapter's index in the set, its pair
    ///         and its periphery
    struct ExchangeDeployment {
        string name;
        ITriptychFactory.Deployment set;
        uint256 adapterIndex;
        /// @dev The factory's one risk config (each setting in it is per DEX); kept per exchange in the JSON for readers
        address riskConfig;
        address adapter;
        bytes32 pairKey;
        /// @dev The DEX's own router (TriptychUniswapV3Router, …): it swaps on that DEX only, the automator through it
        TriptychBaseRouter router;
        TriptychAutomator automator;
        TriptychLens lens;
        uint256 startBlock;
    }

    struct Deployed {
        ChainConfig config;
        TriptychFactory factory;
        TriptychOracle oracle;
        TimelockController timelock;
        ExchangeDeployment v3;
        ExchangeDeployment v4;
        /// @dev Empty where Fables isn't live
        ExchangeDeployment fables;
    }

    /// @dev Each step writes its part here: one memory struct through the whole deploy ran out of stack under via-IR
    Deployed internal _d;

    function run() external virtual returns (Deployed memory d) {
        ChainConfig memory config = chainConfig(block.chainid);

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        _deploy(config, deployer, vm.envOr("TRIPTYCH_ADMIN", deployer), vm.envOr("TRIPTYCH_GUARDIAN", deployer));
        vm.stopBroadcast();

        d = _d;
        _log(d);
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            _write(d);
        }
    }

    function _deploy(ChainConfig memory c, address deployer, address admin, address guardian) internal {
        _d.config = c;

        // Registry and oracle, shared by every deployment (protocolReserves: the timelock, set below)
        TriptychFactory factory = new TriptychFactory(
            deployer, guardian, deployer, new MarketManagerDeployer(), new PositionManagerDeployer()
        );
        _d.factory = factory;
        TriptychOracle oracle = TriptychOracle(factory.oracle());
        _d.oracle = oracle;
        oracle.addFeed(Currency.wrap(c.weth), c.ethUsd, c.ethHeartbeat + STALENESS_MARGIN);
        oracle.addFeed(Currency.wrap(c.stable), c.stableUsd, c.stableHeartbeat + STALENESS_MARGIN);
        if (c.wbtc != address(0)) {
            // WBTC = WBTC/BTC × BTC/USD
            oracle.addFeedWithRatio(
                Currency.wrap(c.wbtc), c.btcUsd, 1 hours + STALENESS_MARGIN, c.wbtcBtc, 1 days + STALENESS_MARGIN
            );
        }
        // Token risk, once for every DEX. Majors that trade on every DEX we deploy on: owed by positions in any pair
        //
        TriptychRiskConfig risk = TriptychRiskConfig(factory.riskConfig());
        risk.setTokenRisk(Currency.wrap(c.weth), SIGMA_WETH, PENALTY, true);
        risk.setTokenRisk(Currency.wrap(c.stable), SIGMA_STABLE, PENALTY, true);
        risk.setLiquid(Currency.wrap(c.weth));
        risk.setLiquid(Currency.wrap(c.stable));
        // One lending pool for Uniswap v3, v4 and Fables: more DEXes join it only through the timelock, never leave it
        ITriptychFactory.Deployment memory core = _deploySet(factory, CORE, false, c);
        _d.v3 = _deployUniswapV3(factory, core, c);
        _d.v4 = _deployUniswapV4(factory, core, c);
        // Where Fables is live (a fork from before its launch has no FABLES token)
        if (c.fables.code.length > 0) {
            _d.fables = _deployFables(factory, core, c);
        }

        // Offer the factory to the timelock last. TRIPTYCH_ADMIN, its only proposer and executor, accepts it through the
        // timelock after the deploy: a wrong address never accepts, and the deployer stays admin to offer it again.
        // Roles change only through the timelock
        address[] memory proposers = new address[](1);
        proposers[0] = admin;
        TimelockController timelock = new TimelockController(0, proposers, proposers, address(0));
        _d.timelock = timelock;
        factory.setProtocolReserves(address(timelock));
        factory.setPendingAdmin(address(timelock));
        if (admin == deployer) {
            Timelocked.execute(timelock, address(factory), abi.encodeCall(TriptychFactory.acceptAdmin, ()));
        }
    }

    /// @notice "Uniswap v3" in the Core set: v3 ETH / dollar positions (the pair key covers every fee tier)
    function _deployUniswapV3(TriptychFactory factory, ITriptychFactory.Deployment memory core, ChainConfig memory c)
        internal
        returns (ExchangeDeployment memory e)
    {
        e.name = "Uniswap v3";
        e.set = core;
        // No position NFT: the adapter mints in the pools, found by CREATE2 from the factory (the NFPM's)
        address v3Factory = INonfungiblePositionManager(c.v3PositionManager).factory();
        e.adapter = address(new UniswapV3Adapter(core.positionManager, v3Factory));
        e.adapterIndex = _addAdapter(factory, core, e.adapter);
        e.riskConfig = factory.riskConfig();
        // Tokens in address order
        (address token0, address token1) = c.weth < c.stable ? (c.weth, c.stable) : (c.stable, c.weth);
        e.pairKey = keccak256(abi.encode(e.adapter, token0, token1));
        // Swaps in v3 pools only
        e.router = _router("TriptychUniswapV3Router.sol:TriptychUniswapV3Router", e.adapter, c.weth, v3Factory, c.pyth);
        _deployPeriphery(e);
    }

    /**
     *  @notice "Uniswap v4" in the Core set: v4 native ETH / dollar positions. Native ETH (currency0 = address(0))
     *          shows as WETH and stays token0; hooks per the adapter's policy
     */
    function _deployUniswapV4(TriptychFactory factory, ITriptychFactory.Deployment memory core, ChainConfig memory c)
        internal
        returns (ExchangeDeployment memory e)
    {
        e.name = "Uniswap v4";
        e.set = core;
        address poolManager = address(IPositionManager(c.v4PositionManager).poolManager());
        e.adapter = address(new UniswapV4Adapter(core.positionManager, poolManager, c.weth));
        e.adapterIndex = _addAdapter(factory, core, e.adapter);
        e.riskConfig = factory.riskConfig();
        e.pairKey = keccak256(abi.encode(e.adapter, c.weth, c.stable));
        e.router =
            _router("TriptychUniswapV4Router.sol:TriptychUniswapV4Router", e.adapter, c.weth, poolManager, c.pyth);
        _deployPeriphery(e);
    }

    /**
     *  @notice "Fables" in the Core set: positions in Fables' v4 pools, held through Fables' LP ledger and always
     *          staked there for FABLES. The same pools earn swap fees as plain positions through "Uniswap v4"
     */
    function _deployFables(TriptychFactory factory, ITriptychFactory.Deployment memory core, ChainConfig memory c)
        internal
        returns (ExchangeDeployment memory e)
    {
        e.name = "Fables";
        e.set = core;
        address poolManager = address(IPositionManager(c.v4PositionManager).poolManager());
        // From their artifacts: both are built at 800 runs to fit the size limit
        e.adapter = vm.deployCode(
            "FablesAdapter.sol:FablesAdapter",
            abi.encode(core.positionManager, poolManager, c.weth, c.fables, fablesHooks())
        );
        e.adapterIndex = _addAdapter(factory, core, e.adapter);
        e.riskConfig = factory.riskConfig();
        e.pairKey = keccak256(abi.encode(e.adapter, c.weth, c.stable));
        e.router = TriptychBaseRouter(
            payable(vm.deployCode(
                    "TriptychFablesRouter.sol:TriptychFablesRouter",
                    abi.encode(e.adapter, c.weth, poolManager, c.pyth, c.fablesEmissionStream)
                ))
        );
        _deployPeriphery(e);
    }

    /// @notice A set (market manager and position manager, wired to each other for good) with its lending markets (WETH, the
    ///         dollar token) and no adapter yet. `isolated`: one adapter for good
    function _deploySet(TriptychFactory factory, bytes32 name, bool isolated, ChainConfig memory c)
        internal
        returns (ITriptychFactory.Deployment memory set)
    {
        set = factory.deploy(name, isolated);

        TriptychMarketManager marketManager = TriptychMarketManager(set.marketManager);
        marketManager.createMarket(Currency.wrap(c.stable));
        marketManager.createMarket(Currency.wrap(c.weth));
    }

    /// @notice Adds a DEX's adapter, built for `set`'s position manager, to the set, with its fees
    function _addAdapter(TriptychFactory factory, ITriptychFactory.Deployment memory set, address adapter)
        internal
        returns (uint256 adapterIndex)
    {
        adapterIndex = factory.addAdapter(set.name, adapter);

        // Settings per DEX: the adapter is its key in the one risk config
        TriptychRiskConfig risk = TriptychRiskConfig(factory.riskConfig());
        risk.setBorrowFee(adapter, BORROW_FEE);
        risk.setFeeCut(adapter, FEE_CUT);
    }

    /// @notice Automator and lens of one deployment, the automator swapping through its DEX's router
    function _deployPeriphery(ExchangeDeployment memory e) internal {
        e.automator = new TriptychAutomator(e.set.positionManager, address(e.router), MAX_KEEPER_FEE_BPS);
        e.lens = new TriptychLens(e.adapter);
        e.startBlock = block.number;
    }

    /*  ================================================
                             Report
        ================================================  */

    function _log(Deployed memory d) internal pure {
        console2.log("Chain              ", d.config.name);
        console2.log("TriptychFactory    ", address(d.factory));
        console2.log("TriptychOracle     ", address(d.oracle));
        _logExchange(d.v3);
        _logExchange(d.v4);
        if (d.fables.adapter != address(0)) _logExchange(d.fables);
    }

    function _logExchange(ExchangeDeployment memory e) internal pure {
        console2.log(e.name);
        console2.log("  marketManager    ", e.set.marketManager);
        console2.log("  positionManager  ", e.set.positionManager);
        console2.log("  riskConfig       ", e.riskConfig);
        console2.log("  adapter          ", e.adapter);
        console2.log("  adapter index    ", e.adapterIndex);
        console2.log("  router           ", address(e.router));
        console2.log("  automator        ", address(e.automator));
        console2.log("  lens             ", address(e.lens));
    }

    /**
     *  @dev deployments/<chain>.json, what the SDK and the frontend read: the shared contracts, the external ones, and
     *       each DEX's deployment under its key ("uniswap-v3", "uniswap-v4", "fables")
     */
    function _write(Deployed memory d) internal {
        string memory shared = "shared";
        vm.serializeAddress(shared, "factory", address(d.factory));
        vm.serializeAddress(shared, "timelock", address(d.timelock));
        string memory sharedJson = vm.serializeAddress(shared, "oracle", address(d.oracle));

        string memory external_ = "external";
        vm.serializeAddress(external_, "weth", d.config.weth);
        vm.serializeAddress(external_, "stable", d.config.stable);
        vm.serializeAddress(external_, "uniswapV3PositionManager", d.config.v3PositionManager);
        vm.serializeAddress(external_, "uniswapV4PositionManager", d.config.v4PositionManager);
        vm.serializeAddress(external_, "uniswapV4StateView", d.config.v4StateView);
        vm.serializeAddress(external_, "uniswapV3Quoter", d.config.v3Quoter);
        vm.serializeAddress(external_, "uniswapV4Quoter", d.config.v4Quoter);
        if (d.fables.adapter != address(0)) {
            vm.serializeAddress(external_, "fablesEmissionStream", d.config.fablesEmissionStream);
        }
        string memory externalJson = vm.serializeAddress(external_, "permit2", d.config.permit2);

        string memory deployments = "deployments";
        vm.serializeString(deployments, "uniswap-v3", _exchangeJson("uniswap-v3", d.v3));
        if (d.fables.adapter != address(0)) {
            vm.serializeString(deployments, "fables", _exchangeJson("fables", d.fables));
        }
        string memory deploymentsJson = vm.serializeString(deployments, "uniswap-v4", _exchangeJson("uniswap-v4", d.v4));

        string memory root = "root";
        vm.serializeString(root, "chain", d.config.name);
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeString(root, "shared", sharedJson);
        vm.serializeString(root, "external", externalJson);
        string memory json = vm.serializeString(root, "deployments", deploymentsJson);
        vm.writeJson(json, string.concat("deployments/", d.config.name, ".json"));
    }

    function _exchangeJson(string memory key, ExchangeDeployment memory e) internal returns (string memory) {
        string memory o = key;
        vm.serializeString(o, "name", e.name);
        // The set's name in the factory: "Core" for each DEX that shares it
        vm.serializeString(o, "set", _toString(e.set.name));
        vm.serializeUint(o, "startBlock", e.startBlock);
        vm.serializeAddress(o, "marketManager", e.set.marketManager);
        vm.serializeAddress(o, "positionManager", e.set.positionManager);
        vm.serializeAddress(o, "riskConfig", e.riskConfig);
        vm.serializeAddress(o, "adapter", e.adapter);
        // A set shared with other DEXes (Core) is not isolated; the index is the top byte of the adapter's position ids
        vm.serializeBool(o, "isolated", e.set.isolated);
        vm.serializeUint(o, "adapterIndex", e.adapterIndex);
        vm.serializeAddress(o, "router", address(e.router));
        vm.serializeBool(o, "checkPosition", true);
        vm.serializeBool(o, "repayAtLeast", true);
        vm.serializeAddress(o, "automator", address(e.automator));
        vm.serializeAddress(o, "lens", address(e.lens));
        return vm.serializeBytes32(o, "pairKey", e.pairKey);
    }

    /// @dev All routers use the 800-run profile. Importing one here would also lower core optimizer runs.
    function _router(string memory artifact, address adapter, address weth, address dex, address pyth)
        internal
        returns (TriptychBaseRouter)
    {
        return TriptychBaseRouter(payable(vm.deployCode(artifact, abi.encode(adapter, weth, dex, pyth))));
    }

    /// @dev A set's name as text: its bytes up to the first zero
    function _toString(bytes32 name) internal pure returns (string memory) {
        uint256 length;
        while (length < 32 && name[length] != 0) ++length;
        bytes memory text = new bytes(length);
        for (uint256 i; i < length; ++i) {
            text[i] = name[i];
        }
        return string(text);
    }
}
