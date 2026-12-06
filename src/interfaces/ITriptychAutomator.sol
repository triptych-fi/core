// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  ITriptychAutomator
 *  @notice Keeper-executed orders on Triptych positions, run as the owner's ERC-6909 operator on TriptychPositionManager.
 *          Swaps go only through the immutable `router`, with the automator as the recipient, into one of the
 *          position's tokens or debt assets; the keeper picks each swap's route and amount.
 *
 *          RangeTrigger closes the position when a token's oracle USD price leaves [lower, upper]: redeems everything,
 *          swaps into the debt assets, repays every debt, pays the keeper and sends the rest to the owner. The
 *          proceeds must be worth at least the equity at oracle prices minus `maxSlippageBps`.
 *
 *          AutoCompound collects the owner's LP fees, pays the keeper a share (default 1%, max 5%), and adds the rest
 *          back as liquidity, at most every `interval` seconds, only while the pool price is within `maxSlippageBps`
 *          of the oracle's.
 */
interface ITriptychAutomator {
    enum OrderType {
        RangeTrigger,
        AutoCompound
    }

    /**
     *  @custom:member owner Position owner (the account in TriptychPositionManager)
     *  @custom:member id Position id
     *  @custom:member kind Order type
     *  @custom:member active False once executed (triggers) or cancelled
     *  @custom:member priceToken RangeTrigger: the token whose USD oracle price triggers (e.g. WETH)
     *  @custom:member lowerPriceWad RangeTrigger: close when the price is at or below this (0 = off)
     *  @custom:member upperPriceWad RangeTrigger: close when the price is at or above this (0 = off)
     *  @custom:member interval AutoCompound: minimum seconds between runs
     *  @custom:member lastExecuted Timestamp of the last run
     *  @custom:member keeperFeeBps RangeTrigger: share of the proceeds; AutoCompound: share of the fees (max 5%, 0 = 1%)
     *  @custom:member maxSlippageBps RangeTrigger: most the proceeds may fall short of the equity at oracle prices;
     *                 AutoCompound: most the pool price may differ from the oracle's when compounding (above 0)
     */
    struct Order {
        address owner;
        uint256 id;
        OrderType kind;
        bool active;
        address priceToken;
        uint256 lowerPriceWad;
        uint256 upperPriceWad;
        uint32 interval;
        uint64 lastExecuted;
        uint16 keeperFeeBps;
        uint16 maxSlippageBps;
    }

    /**
     *  @notice One exact-input swap through `router` (the deployment's DEX), to this automator
     *  @custom:member tokenIn What it sells
     *  @custom:member tokenOut What it buys: one of the position's two tokens or a debt asset
     *  @custom:member amountIn type(uint256).max uses the automator's whole balance of tokenIn
     *  @custom:member route The router's route from tokenIn to tokenOut (on its DEX)
     */
    struct SwapParam {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        bytes route;
    }

    error InvalidSwap();
    /// @notice A router for another deployment's position manager
    error WrongRouter();
    /// @notice A lock callback from anything but the position manager, or while this automator isn't closing an order
    error NotPositionManager();
    /// @notice An order placed or cancelled by anyone but its owner
    error NotOwner();
    error InvalidOrder();
    error FeeTooHigh();
    error NotExecutable(uint256 orderId);
    error DebtNotRepaid();
    error Slippage(uint256 receivedUsdWad, uint256 minUsdWad);
    error Reentrant();
    error PoolPriceOff(uint256 id);
    /// @notice A compound whose fees added no liquidity (an out-of-range position's fees in the token it doesn't take)
    error NothingCompounded(uint256 id);

    event OrderPlaced(uint256 indexed orderId, address indexed owner, uint256 indexed id, OrderType kind);
    event OrderCancelled(uint256 indexed orderId);

    /// @notice A trigger closed the position: `receivedUsdWad` went to the owner and the keeper together
    event PositionClosed(
        uint256 indexed orderId, address indexed keeper, uint256 receivedUsdWad, uint256 keeperFeeUsdWad
    );

    event Compounded(
        uint256 indexed orderId, address indexed keeper, uint256 unitsAdded, uint256 keeperFee0, uint256 keeperFee1
    );

    function positionManager() external view returns (address);
    function marketManager() external view returns (address);
    function oracle() external view returns (address);

    /// @notice The only contract swaps go through: the deployment's router (`swap`), on its DEX only
    function router() external view returns (address);

    /// @notice Max keeper fee of a trigger, in bps of the proceeds
    function maxKeeperFeeBps() external view returns (uint16);

    function getOrder(uint256 orderId) external view returns (Order memory);
    function ordersLength() external view returns (uint256);

    /// @notice Whether a keeper can execute the order now
    function canExecute(uint256 orderId) external view returns (bool);

    /// @notice Places an order for the caller's position (active and lastExecuted are set here); `order.owner` must be
    ///         the caller
    function placeOrder(Order calldata order) external returns (uint256 orderId);

    /// @notice Cancels an order. By its owner only
    function cancelOrder(uint256 orderId) external;

    /// @notice Keeper entry point. `swaps` turn the redeemed tokens into the debt assets (triggers only)
    function execute(uint256 orderId, SwapParam[] calldata swaps) external;
}
