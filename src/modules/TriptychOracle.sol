// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychFactory} from "../interfaces/ITriptychFactory.sol";
import {ITriptychOracle} from "../interfaces/ITriptychOracle.sol";
import {MarketCalendar} from "../libraries/MarketCalendar.sol";
import {Currency} from "../types/Currency.sol";
import {priceFromUsd} from "../types/Price.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @dev Minimal interface for stock tokens that can pause their own oracle price (e.g. corporate actions)
interface IPausablePrice {
    function oraclePaused() external view returns (bool);
}

/**
 *  @title  TriptychOracle
 *  @author Triptych
 *  @notice USD price per token (1e18 WAD) from Chainlink-compatible feeds. Every read requires answer > 0, updatedAt
 *          within the heartbeat and not ahead of the block, and answeredInRound >= roundId.
 *          - Plain feeds: read directly, scaled to 18 decimals.
 *          - Ratio feeds: multiply an underlying USD feed by a token/underlying feed (e.g. WBTC = BTC/USD * WBTC/BTC).
 *          - Pausable feeds: revert while the token reports `oraclePaused() == true` (or fails to answer).
 *          - Market-hours feeds: revert while the US stock market is closed, and reject prices from before a closure.
 *          - Replacement: admin can replace a feed; if the old feed is live, the new price must be within 1% of it.
 */
contract TriptychOracle is ITriptychOracle {
    using SafeCastLib for int256;

    /// @dev Max price difference allowed when replacing a live feed (1%, matching two 0.5% deviation thresholds)
    uint256 internal constant MAX_FEED_GAP_WAD = 0.01e18;

    /// @dev Max heartbeat for market-hours feeds: past 2 days, a pre-weekend price could survive the weekend
    uint32 internal constant MAX_MARKET_HOURS_HEARTBEAT = 2 days;

    struct Feed {
        address aggregator;
        uint32 heartbeat;
        uint8 tokenDecimals;
        uint8 feedDecimals;
        bool hasRatio;
        bool pausable;
        bool marketHours;
    }

    struct RatioFeed {
        address aggregator;
        uint32 heartbeat;
        uint8 decimals;
    }

    mapping(Currency token => Feed) internal _feeds;
    mapping(Currency token => RatioFeed) internal _ratioFeeds;

    /// @inheritdoc ITriptychOracle
    address public immutable override factory;

    constructor(address factory_) {
        factory = factory_;
    }

    modifier onlyAdmin() {
        if (msg.sender != ITriptychFactory(factory).admin()) revert NotAdmin();
        _;
    }

    /*  ================================================
                           Price Reads
        ================================================  */

    /// @inheritdoc ITriptychOracle
    function priceUsd(Currency token) external view override returns (uint256 priceWad) {
        (priceWad,) = _price(token);
    }

    /// @inheritdoc ITriptychOracle
    function priceOf(Currency token) public view override returns (uint256) {
        (uint256 priceWad, uint8 tokenDecimals) = _price(token);
        return priceFromUsd(priceWad, tokenDecimals);
    }

    /// @inheritdoc ITriptychOracle
    function pricesOf(Currency token0, Currency token1)
        external
        view
        override
        returns (uint256 price0, uint256 price1)
    {
        return (priceOf(token0), priceOf(token1));
    }

    /*  ================================================
                            Feed Views
        ================================================  */

    /// @inheritdoc ITriptychOracle
    function feedOf(Currency token)
        external
        view
        override
        returns (address aggregator, uint32 heartbeat, uint8 tokenDecimals)
    {
        Feed memory feed = _feeds[token];
        return (feed.aggregator, feed.heartbeat, feed.tokenDecimals);
    }

    /// @inheritdoc ITriptychOracle
    function ratioFeedOf(Currency token)
        external
        view
        override
        returns (address ratioAggregator, uint32 ratioHeartbeat)
    {
        RatioFeed memory ratio = _ratioFeeds[token];
        return (ratio.aggregator, ratio.heartbeat);
    }

    /// @inheritdoc ITriptychOracle
    function isPausable(Currency token) external view override returns (bool) {
        return _feeds[token].pausable;
    }

    /// @inheritdoc ITriptychOracle
    function followsMarketHours(Currency token) external view override returns (bool) {
        return _feeds[token].marketHours;
    }

    /*  ================================================
                         Admin: Add Feeds
        ================================================  */

    /// @inheritdoc ITriptychOracle
    function addFeed(Currency token, address aggregator, uint32 heartbeat) external override onlyAdmin {
        _addFeed(token, aggregator, heartbeat);
    }

    /// @inheritdoc ITriptychOracle
    function addFeedWithRatio(
        Currency token,
        address aggregator,
        uint32 heartbeat,
        address ratioAggregator,
        uint32 ratioHeartbeat
    ) external override onlyAdmin {
        _addFeed(token, aggregator, heartbeat).hasRatio = true;

        uint8 ratioDecimals = _validateAggregator(token, ratioAggregator, ratioHeartbeat);
        _requirePositiveAnswer(token, ratioAggregator);

        _ratioFeeds[token] =
            RatioFeed({aggregator: ratioAggregator, heartbeat: ratioHeartbeat, decimals: ratioDecimals});
        emit RatioFeedAdded(token, ratioAggregator, ratioHeartbeat);
    }

    /// @inheritdoc ITriptychOracle
    function addPausableFeed(Currency token, address aggregator, uint32 heartbeat, bool marketHours)
        external
        override
        onlyAdmin
    {
        if (marketHours && heartbeat > MAX_MARKET_HOURS_HEARTBEAT) revert InvalidFeed(token);

        Feed storage feed = _addFeed(token, aggregator, heartbeat);
        feed.pausable = true;
        feed.marketHours = marketHours;

        // Reverts if the token doesn't implement `oraclePaused()`
        IPausablePrice(Currency.unwrap(token)).oraclePaused();
        emit PausableFeedAdded(token);
    }

    /*  ================================================
                       Admin: Replace Feeds
        ================================================  */

    /// @inheritdoc ITriptychOracle
    function setFeed(Currency token, address aggregator, uint32 heartbeat, bool marketHours)
        external
        override
        onlyAdmin
    {
        Feed memory feed = _getReplaceableFeed(token);
        if (marketHours && (!feed.pausable || heartbeat > MAX_MARKET_HOURS_HEARTBEAT)) {
            revert InvalidFeed(token);
        }
        uint8 feedDecimals = _validateAggregator(token, aggregator, heartbeat);
        if (marketHours && !MarketCalendar.isOpen(block.timestamp)) revert MarketClosed(token);

        uint256 oldPriceWad = _oldPriceIfLive(token, feed.aggregator, feed.heartbeat, feed.marketHours);

        feed.aggregator = aggregator;
        feed.heartbeat = heartbeat;
        feed.feedDecimals = feedDecimals;
        feed.marketHours = marketHours;
        _feeds[token] = feed;

        _requireValidReplacement(token, oldPriceWad, aggregator, heartbeat, marketHours);
        emit FeedReplaced(token, aggregator, heartbeat, marketHours);
    }

    /// @inheritdoc ITriptychOracle
    function setRatioFeed(Currency token, address ratioAggregator, uint32 ratioHeartbeat) external override onlyAdmin {
        Feed memory feed = _getReplaceableFeed(token);
        if (!feed.hasRatio) revert InvalidFeed(token);
        uint8 ratioDecimals = _validateAggregator(token, ratioAggregator, ratioHeartbeat);

        RatioFeed memory oldRatio = _ratioFeeds[token];
        uint256 oldPriceWad = _oldPriceIfLive(token, oldRatio.aggregator, oldRatio.heartbeat, false);

        _ratioFeeds[token] =
            RatioFeed({aggregator: ratioAggregator, heartbeat: ratioHeartbeat, decimals: ratioDecimals});

        _requireValidReplacement(token, oldPriceWad, ratioAggregator, ratioHeartbeat, false);
        emit RatioFeedReplaced(token, ratioAggregator, ratioHeartbeat);
    }

    /*  ================================================
                         Internal Helpers
        ================================================  */

    function _price(Currency token) internal view returns (uint256 priceWad, uint8 tokenDecimals) {
        Feed memory feed = _feeds[token];
        if (feed.aggregator == address(0)) revert FeedNotSet(token);
        if (feed.pausable && IPausablePrice(Currency.unwrap(token)).oraclePaused()) revert PricePaused(token);
        if (feed.marketHours && !MarketCalendar.isOpen(block.timestamp)) revert MarketClosed(token);

        (uint256 rawPrice, uint256 updatedAt) = _read(token, feed.aggregator, feed.heartbeat);
        if (feed.marketHours && _isFromBeforeClosure(updatedAt)) revert StalePrice(token);

        priceWad = rawPrice * 10 ** (18 - feed.feedDecimals);
        tokenDecimals = feed.tokenDecimals;

        if (feed.hasRatio) {
            RatioFeed memory ratio = _ratioFeeds[token];
            (uint256 ratioAnswer,) = _read(token, ratio.aggregator, ratio.heartbeat);
            priceWad = FixedPointMathLib.fullMulDiv(priceWad, ratioAnswer, 10 ** ratio.decimals);
            if (priceWad == 0) revert InvalidPrice(token);
        }
    }

    function _read(Currency token, address aggregator, uint32 heartbeat)
        internal
        view
        returns (uint256 price, uint256 updatedAt)
    {
        (uint80 roundId, int256 answer,, uint256 updatedAt_, uint80 answeredInRound) =
            AggregatorV3Interface(aggregator).latestRoundData();

        if (answer <= 0) revert InvalidPrice(token);
        if (_isStale(roundId, updatedAt_, answeredInRound, heartbeat)) revert StalePrice(token);
        return (answer.toUint256(), updatedAt_);
    }

    function _isStale(uint80 roundId, uint256 updatedAt, uint80 answeredInRound, uint32 heartbeat)
        internal
        view
        returns (bool)
    {
        return updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > heartbeat
            || answeredInRound < roundId;
    }

    /// @dev Every closure lasts >= 1 day and market-hours heartbeats are <= 2 days, so any price from before a closure
    ///      that is still within its heartbeat must be >= 1 day old while the market was closed 1 day ago
    function _isFromBeforeClosure(uint256 updatedAt) internal view returns (bool) {
        return block.timestamp - updatedAt >= 1 days && !MarketCalendar.isOpen(block.timestamp - 1 days);
    }

    function _addFeed(Currency token, address aggregator, uint32 heartbeat) internal returns (Feed storage feed) {
        feed = _feeds[token];
        if (feed.aggregator != address(0)) revert FeedAlreadySet(token);
        if (token.isAddressZero()) revert InvalidFeed(token);

        uint8 feedDecimals = _validateAggregator(token, aggregator, heartbeat);
        uint8 tokenDecimals = IERC20Metadata(Currency.unwrap(token)).decimals();
        if (tokenDecimals > 36) revert InvalidFeed(token);

        _requirePositiveAnswer(token, aggregator);

        feed.aggregator = aggregator;
        feed.heartbeat = heartbeat;
        feed.tokenDecimals = tokenDecimals;
        feed.feedDecimals = feedDecimals;

        emit FeedAdded(token, aggregator, heartbeat);
    }

    function _validateAggregator(Currency token, address aggregator, uint32 heartbeat)
        internal
        view
        returns (uint8 decimals)
    {
        if (aggregator == address(0) || heartbeat == 0) revert InvalidFeed(token);
        decimals = AggregatorV3Interface(aggregator).decimals();
        if (decimals > 18) revert InvalidFeed(token);
    }

    function _requirePositiveAnswer(Currency token, address aggregator) internal view {
        (, int256 answer,,,) = AggregatorV3Interface(aggregator).latestRoundData();
        if (answer <= 0) revert InvalidPrice(token);
    }

    /// @dev Stock feeds can only be replaced while the market is open (otherwise every stock feed is past its heartbeat)
    function _getReplaceableFeed(Currency token) internal view returns (Feed memory feed) {
        feed = _feeds[token];
        if (feed.aggregator == address(0)) revert FeedNotSet(token);
        if (feed.marketHours && !MarketCalendar.isOpen(block.timestamp)) revert MarketClosed(token);
    }

    /// @dev Returns the token's current USD price, or 0 if the feed being replaced is dead/stale (so no comparison applies)
    function _oldPriceIfLive(Currency token, address aggregator, uint32 heartbeat, bool marketHours)
        internal
        view
        returns (uint256 priceWad)
    {
        try AggregatorV3Interface(aggregator).latestRoundData() returns (
            uint80 roundId, int256 answer, uint256, uint256 updatedAt, uint80 answeredInRound
        ) {
            if (answer <= 0 || _isStale(roundId, updatedAt, answeredInRound, heartbeat)) return 0;
            if (marketHours && _isFromBeforeClosure(updatedAt)) return 0;
        } catch {
            return 0;
        }
        (priceWad,) = _price(token);
    }

    /// @dev Ensures the new feed is live, and within MAX_FEED_GAP_WAD of `oldPriceWad` (when `oldPriceWad != 0`)
    function _requireValidReplacement(
        Currency token,
        uint256 oldPriceWad,
        address aggregator,
        uint32 heartbeat,
        bool marketHours
    ) internal view {
        if (oldPriceWad == 0) {
            (, uint256 updatedAt) = _read(token, aggregator, heartbeat);
            if (marketHours && _isFromBeforeClosure(updatedAt)) revert StalePrice(token);
            return;
        }
        (uint256 newPriceWad,) = _price(token);
        uint256 gap = newPriceWad > oldPriceWad ? newPriceWad - oldPriceWad : oldPriceWad - newPriceWad;
        if (gap > FixedPointMathLib.fullMulDiv(oldPriceWad, MAX_FEED_GAP_WAD, 1e18)) {
            revert PriceGap(token);
        }
    }
}
