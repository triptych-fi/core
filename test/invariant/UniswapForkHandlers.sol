// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {UniswapV3Adapter} from "../../src/adapters/UniswapV3Adapter.sol";
import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {TriptychUniswapV3Router} from "../../src/periphery/routers/TriptychUniswapV3Router.sol";
import {TriptychUniswapV4Router} from "../../src/periphery/routers/TriptychUniswapV4Router.sol";
import {Currency} from "../../src/types/Currency.sol";
import {V4PoolKey, V4Swapper, toPoolKey} from "../fork/UniswapV4Fork.t.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {ForkHandler} from "./ForkHandler.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";

address constant MAINNET_WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
address constant MAINNET_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
address constant MAINNET_ETH_USD = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
address constant MAINNET_USDC_USD = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;

/// @dev Exact-input swaps and direct range mints against a v3 pool, paying from its own balance
contract V3PoolSwapper {
    function swap(address pool, bool zeroForOne, uint256 amountIn) external {
        IUniswapV3Pool(pool)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                abi.encode(pool)
            );
    }

    function mint(address pool, address recipient, int24 tickLower, int24 tickUpper, uint128 liquidity) external {
        IUniswapV3Pool(pool).mint(recipient, tickLower, tickUpper, liquidity, "");
    }

    function uniswapV3SwapCallback(int256 delta0, int256 delta1, bytes calldata) external {
        if (delta0 > 0) IERC20(IUniswapV3Pool(msg.sender).token0()).transfer(msg.sender, uint256(delta0));
        if (delta1 > 0) IERC20(IUniswapV3Pool(msg.sender).token1()).transfer(msg.sender, uint256(delta1));
    }

    function uniswapV3MintCallback(uint256 owed0, uint256 owed1, bytes calldata) external {
        if (owed0 > 0) IERC20(IUniswapV3Pool(msg.sender).token0()).transfer(msg.sender, owed0);
        if (owed1 > 0) IERC20(IUniswapV3Pool(msg.sender).token1()).transfer(msg.sender, owed1);
    }
}

/// @notice Uniswap v3 on an Ethereum mainnet fork: the real USDC/WETH 0.05% pool
contract V3ForkHandler is ForkHandler {
    address internal constant V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;

    V3PoolSwapper public swapper;

    constructor() ForkHandler(MAINNET_WETH, MAINNET_ETH_USD, MAINNET_USDC, MAINNET_USDC_USD) {
        oracle.addFeed(Currency.wrap(MAINNET_WETH), MAINNET_ETH_USD, 1 days);
        oracle.addFeed(Currency.wrap(MAINNET_USDC), MAINNET_USDC_USD, 1 days);
        Set memory d =
            deploySet(factory, "V3", address(new UniswapV3Adapter(factory.positionManagerAddress("V3"), V3_FACTORY)));
        risk.setTokenRisk(Currency.wrap(MAINNET_WETH), 1.15e18, uint64(PENALTY_WAD), true);
        risk.setTokenRisk(Currency.wrap(MAINNET_USDC), 1.02e18, uint64(PENALTY_WAD), true);
        risk.setFeeCut(d.adapter, 0.02e18);
        _wire(d.adapter, d.marketManager, d.positionManager);
        _wireRouter(address(new TriptychUniswapV3Router(d.adapter, MAINNET_WETH, V3_FACTORY, address(0))));
        swapper = new V3PoolSwapper();
    }

    function _poolCount() internal pure override returns (uint256) {
        return 1;
    }

    function _pool(uint256) internal pure override returns (Pool memory) {
        return Pool(MAINNET_USDC, MAINNET_WETH, 10, 40e6, 0.01e18);
    }

    function _tick(uint256) internal view override returns (int24 tick) {
        (, tick,,,,,) = IUniswapV3Pool(POOL).slot0();
    }

    function _mintData(uint256, int24 lower, int24 upper, bool) internal pure override returns (bytes memory) {
        return abi.encode(
            UniswapV3Adapter.MintData({
                token0: MAINNET_USDC, token1: MAINNET_WETH, fee: 500, tickLower: lower, tickUpper: upper, liquidity: 0
            })
        );
    }

    function _swap(uint256, bool zeroForOne, uint256 amountIn) internal override {
        deal(zeroForOne ? MAINNET_USDC : MAINNET_WETH, address(swapper), amountIn);
        try swapper.swap(POOL, zeroForOne, amountIn) {} catch {}
    }

    function _swapper() internal view override returns (address) {
        return address(swapper);
    }

    function _route(uint256, address tokenIn, address tokenOut) internal pure override returns (bytes memory) {
        return abi.encodePacked(tokenIn, uint24(500), tokenOut);
    }

    /// @dev The pool holds a v3 position's fees and liquidity: the adapter holds nothing
    function _held(address) internal pure override returns (uint256) {
        return 0;
    }

    function _canDonateLiquidity() internal pure override returns (bool) {
        return true;
    }

    /// @dev Stranger mints liquidity straight into the adapter's shared range in the v3 pool
    function _donateLiquidity(uint256 id, uint256 amountSeed) internal override returns (bool) {
        (address pool, int24 lower, int24 upper) = UniswapV3Adapter(address(adapter)).positions(id);
        uint128 liq = uint128(1e9 + amountSeed % 1e12);
        deal(MAINNET_USDC, address(swapper), 500_000e6);
        deal(MAINNET_WETH, address(swapper), 200e18);
        try swapper.mint(pool, address(adapter), lower, upper, liq) {
            return true;
        } catch {
            return false;
        }
    }
}

/// @notice Uniswap v4 on an Ethereum mainnet fork: the real native ETH/USDC 0.30% pool, the adapter taking WETH
contract V4ForkHandler is ForkHandler {
    address internal constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;

    UniswapV4Adapter public v4;
    V4Swapper public swapper;
    V4PoolKey internal key;

    constructor() ForkHandler(MAINNET_WETH, MAINNET_ETH_USD, MAINNET_USDC, MAINNET_USDC_USD) {
        oracle.addFeed(Currency.wrap(MAINNET_WETH), MAINNET_ETH_USD, 1 days);
        oracle.addFeed(Currency.wrap(MAINNET_USDC), MAINNET_USDC_USD, 1 days);
        Set memory d = deploySet(
            factory,
            "V4",
            address(new UniswapV4Adapter(factory.positionManagerAddress("V4"), POOL_MANAGER, MAINNET_WETH))
        );
        v4 = UniswapV4Adapter(payable(d.adapter));
        risk.setTokenRisk(Currency.wrap(MAINNET_WETH), 1.15e18, uint64(PENALTY_WAD), true);
        risk.setTokenRisk(Currency.wrap(MAINNET_USDC), 1.02e18, uint64(PENALTY_WAD), true);
        risk.setFeeCut(d.adapter, 0.02e18);
        _wire(d.adapter, d.marketManager, d.positionManager);
        _wireRouter(address(new TriptychUniswapV4Router(d.adapter, MAINNET_WETH, POOL_MANAGER, address(0))));
        swapper = new V4Swapper();
        key = V4PoolKey({currency0: address(0), currency1: MAINNET_USDC, fee: 3000, tickSpacing: 60, hooks: address(0)});
    }

    function _poolCount() internal pure override returns (uint256) {
        return 1;
    }

    function _pool(uint256) internal pure override returns (Pool memory) {
        return Pool(MAINNET_WETH, MAINNET_USDC, 60, 0.01e18, 30e6);
    }

    function _tick(uint256) internal view override returns (int24 tick) {
        (, tick,,) = IStateView(STATE_VIEW).getSlot0(PoolId.wrap(keccak256(abi.encode(key))));
    }

    function _mintData(uint256, int24 lower, int24 upper, bool) internal view override returns (bytes memory) {
        return abi.encode(
            UniswapV4Adapter.MintData({poolKey: toPoolKey(key), tickLower: lower, tickUpper: upper, liquidity: 0})
        );
    }

    function _swap(uint256, bool zeroForOne, uint256 amountIn) internal override {
        if (zeroForOne) vm.deal(address(swapper), amountIn);
        else deal(MAINNET_USDC, address(swapper), amountIn);
        try swapper.swap(key, zeroForOne, amountIn) {} catch {}
    }

    /// @dev The same native ETH pool: the router wraps and unwraps
    function _swapper() internal view override returns (address) {
        return address(swapper);
    }

    function _route(uint256, address, address) internal view override returns (bytes memory) {
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = toPoolKey(key);
        return abi.encode(keys);
    }

    function _held(address token) internal view override returns (uint256) {
        return v4.held(token);
    }
}
