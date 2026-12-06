// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Currency} from "../types/Currency.sol";

/**
 *  @title  ITriptychOracle
 *  @notice USD price per token from Chainlink. A token's feed is added once; the admin can replace it with one
 *          that gives nearly the same price (`setFeed`).
 */
interface ITriptychOracle {
    error NotAdmin();
    error FeedAlreadySet(Currency token);
    error FeedNotSet(Currency token);
    error InvalidPrice(Currency token);
    error StalePrice(Currency token);
    error InvalidFeed(Currency token);
    error PricePaused(Currency token);
    error MarketClosed(Currency token);
    error PriceGap(Currency token);

    event FeedAdded(Currency indexed token, address indexed aggregator, uint32 heartbeat);
    event RatioFeedAdded(Currency indexed token, address indexed ratioAggregator, uint32 ratioHeartbeat);
    event PausableFeedAdded(Currency indexed token);
    event FeedReplaced(Currency indexed token, address indexed aggregator, uint32 heartbeat, bool marketHours);
    event RatioFeedReplaced(Currency indexed token, address indexed ratioAggregator, uint32 ratioHeartbeat);

    /// @notice TriptychFactory (admin lookup)
    function factory() external view returns (address);

    /// @notice Feed config of a token
    function feedOf(Currency token) external view returns (address aggregator, uint32 heartbeat, uint8 tokenDecimals);

    /// @notice USD per 1 whole token, 1e18 precision, for display. Reverts on a stale, invalid, missing or paused
    ///         price.
    function priceUsd(Currency token) external view returns (uint256 priceWad);

    /// @notice Whether the token's price also stops while the token says its price is paused (stock tokens)
    function isPausable(Currency token) external view returns (bool);

    /// @notice Whether the token's price reads only while the US stock market is open (`MarketCalendar`)
    function followsMarketHours(Currency token) external view returns (bool);

    /// @notice The token's price as every valuation reads it: USD (18 decimals) per 1e36 of its smallest unit, so
    ///         `amount * price / 1e36` is an amount's USD value whatever the token's decimals. Reverts as `priceUsd`
    function priceOf(Currency token) external view returns (uint256 price);

    /// @notice `priceOf` of a pair's two tokens, in one call (what every health check reads)
    function pricesOf(Currency token0, Currency token1) external view returns (uint256 price0, uint256 price1);

    /// @notice Admin only. Adds the USD feed of a new token (once: `setFeed` replaces it)
    function addFeed(Currency token, address aggregator, uint32 heartbeat) external;

    /**
     *  @notice Admin only, write-once. For a token priced through another asset, e.g. WBTC = WBTC/BTC × BTC/USD:
     *          `aggregator` is the underlying's USD feed (BTC/USD) and `ratioAggregator` the token's price in the
     *          underlying (WBTC/BTC). Each feed is checked against its own heartbeat on every read.
     */
    function addFeedWithRatio(
        Currency token,
        address aggregator,
        uint32 heartbeat,
        address ratioAggregator,
        uint32 ratioHeartbeat
    ) external;

    /**
     *  @notice Admin only, write-once. `addFeed` for a token that can pause its own price (Robinhood's stock tokens,
     *          around corporate actions): while the token's `oraclePaused()` is true the price reads as unavailable,
     *          exactly like a stale round (`PricePaused`); if that call fails, the read fails with the token's error.
     *          With `marketHours` the price also reads only while the US stock market is open (`MarketClosed`
     *          otherwise), and a price from before a closure is stale; the heartbeat is then two days at most
     */
    function addPausableFeed(Currency token, address aggregator, uint32 heartbeat, bool marketHours) external;

    /**
     *  @notice Admin only. Replaces the USD feed of a token that has one (a retired feed, a move to another
     *          provider, a stock's 24/7 feed). While the old feed is within its heartbeat, the token's price on the
     *          new one must be within 1% of its price now: a wrong feed or wrong decimals is refused (`PriceGap`),
     *          and the replacement moves the price no more than two ordinary rounds do. Once the old feed gives
     *          no price (past its heartbeat, an answer the oracle refuses, a read that reverts) there is nothing
     *          to compare with, and the new feed only has to give a price. A stock's
     *          feed is replaced while its market is open. `marketHours` (pausable tokens only) turns the market
     *          calendar on or off for the token
     */
    function setFeed(Currency token, address aggregator, uint32 heartbeat, bool marketHours) external;

    /// @notice Admin only. Replaces the ratio feed of a token priced through another asset, by `setFeed`'s rules
    function setRatioFeed(Currency token, address ratioAggregator, uint32 ratioHeartbeat) external;

    /// @notice The ratio feed of a token priced through another asset (zero if it has none)
    function ratioFeedOf(Currency token) external view returns (address ratioAggregator, uint32 ratioHeartbeat);
}
