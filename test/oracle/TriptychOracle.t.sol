// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychOracle} from "../../src/interfaces/ITriptychOracle.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAggregator, MockERC20, MockStock} from "../mocks/Mocks.sol";
import {Test} from "forge-std/Test.sol";

contract TriptychOracleTest is Test {
    TriptychFactory factory;
    TriptychOracle oracle;
    MockERC20 weth;
    MockAggregator ethFeed;

    function setUp() public {
        vm.warp(1_000_000);
        factory = new TriptychFactory(
            address(this),
            address(0xBEEF),
            address(0xDA0),
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        oracle = new TriptychOracle(address(factory));
        weth = new MockERC20("WETH", 18);
        ethFeed = new MockAggregator(8, 2000e8);
    }

    function test_priceScaledToWad() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 2000e18);
        (address aggregator, uint32 heartbeat, uint8 tokenDecimals) = oracle.feedOf(Currency.wrap(address(weth)));
        assertEq(aggregator, address(ethFeed));
        assertEq(heartbeat, 1 hours);
        assertEq(tokenDecimals, 18);
    }

    function test_addFeed_onlyAdmin() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychOracle.NotAdmin.selector);
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
    }

    function test_addFeed_writeOnce() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.FeedAlreadySet.selector, address(weth)));
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
    }

    function test_revertsWithoutFeed() public {
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.FeedNotSet.selector, address(weth)));
        oracle.priceUsd(Currency.wrap(address(weth)));
    }

    function test_revertsWhenStale() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(weth)));
        oracle.priceUsd(Currency.wrap(address(weth)));
    }

    function test_revertsOnStaleRound() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        ethFeed.setRounds(5, 4);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(weth)));
        oracle.priceUsd(Currency.wrap(address(weth)));
    }

    function test_revertsOnNonPositivePrice() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        ethFeed.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(weth)));
        oracle.priceUsd(Currency.wrap(address(weth)));
    }

    /*  ================================================
                       Ratio feeds (WBTC)
        ================================================  */

    function _wbtc() internal returns (MockERC20 wbtc, MockAggregator btcFeed, MockAggregator ratioFeed) {
        wbtc = new MockERC20("WBTC", 8);
        btcFeed = new MockAggregator(8, 80_000e8);
        ratioFeed = new MockAggregator(8, 0.995e8); // WBTC at a 0.5% discount to BTC
        oracle.addFeedWithRatio(Currency.wrap(address(wbtc)), address(btcFeed), 1 hours, address(ratioFeed), 1 days);
    }

    function test_ratioFeed_multipliesBothFeeds() public {
        (MockERC20 wbtc,,) = _wbtc();
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 79_600e18);
        // 8 decimals: 1e36 of its smallest unit is 1e28 WBTC
        assertEq(oracle.priceOf(Currency.wrap(address(wbtc))), 79_600e18 * 1e28);
        (,, uint8 decimals) = oracle.feedOf(Currency.wrap(address(wbtc)));
        assertEq(decimals, 8);
    }

    /// @dev A price under a wei per whole token would make a debt worth nothing
    function test_ratioFeed_aPriceRoundingToZeroReverts() public {
        MockERC20 dust = new MockERC20("DUST", 18);
        oracle.addFeedWithRatio(
            Currency.wrap(address(dust)),
            address(new MockAggregator(18, 1)),
            1 hours,
            address(new MockAggregator(18, 0.5e18)),
            1 days
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(dust)));
        oracle.priceUsd(Currency.wrap(address(dust)));
    }

    function test_ratioFeed_eachFeedHasItsOwnHeartbeat() public {
        (MockERC20 wbtc, MockAggregator btcFeed, MockAggregator ratioFeed) = _wbtc();

        // 2 hours on: BTC/USD (1h heartbeat) is stale, the ratio (24h) is not
        vm.warp(block.timestamp + 2 hours);
        ratioFeed.set(0.995e8, block.timestamp - 2 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(wbtc)));
        oracle.priceUsd(Currency.wrap(address(wbtc)));

        btcFeed.set(80_000e8, block.timestamp);
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 79_600e18);

        // A day later with a fresh BTC price: the ratio is stale
        vm.warp(block.timestamp + 1 days + 1);
        btcFeed.set(80_000e8, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(wbtc)));
        oracle.priceUsd(Currency.wrap(address(wbtc)));
    }

    function test_ratioFeed_invalidAnswerReverts() public {
        (MockERC20 wbtc,, MockAggregator ratioFeed) = _wbtc();
        ratioFeed.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(wbtc)));
        oracle.priceUsd(Currency.wrap(address(wbtc)));
    }

    function test_ratioFeed_writeOnceAndAdminOnly() public {
        (MockERC20 wbtc, MockAggregator btcFeed, MockAggregator ratioFeed) = _wbtc();
        (address ratio, uint32 heartbeat) = oracle.ratioFeedOf(Currency.wrap(address(wbtc)));
        assertEq(ratio, address(ratioFeed));
        assertEq(heartbeat, 1 days);
        (ratio,) = oracle.ratioFeedOf(Currency.wrap(address(weth)));
        assertEq(ratio, address(0), "plain feeds have no ratio");

        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.FeedAlreadySet.selector, address(wbtc)));
        oracle.addFeedWithRatio(Currency.wrap(address(wbtc)), address(btcFeed), 1 hours, address(ratioFeed), 1 days);

        MockERC20 other = new MockERC20("OTHER", 18);
        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychOracle.NotAdmin.selector);
        oracle.addFeedWithRatio(Currency.wrap(address(other)), address(btcFeed), 1 hours, address(ratioFeed), 1 days);

        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(other)));
        oracle.addFeedWithRatio(Currency.wrap(address(other)), address(btcFeed), 1 hours, address(0), 1 days);
    }

    /*  ================================================
                             stocks
        ================================================  */

    /// @dev A stock token can pause its own price (corporate actions): while it says paused, there is no price
    function test_pausableFeed_noPriceWhilePaused() public {
        MockStock nvda = new MockStock("NVDA");
        MockAggregator nvdaFeed = new MockAggregator(8, 180e8);
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 1 days, false);
        assertTrue(oracle.isPausable(Currency.wrap(address(nvda))));
        assertFalse(oracle.isPausable(Currency.wrap(address(weth))));
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 180e18);

        nvda.setOraclePaused(true);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.PricePaused.selector, address(nvda)));
        oracle.priceUsd(Currency.wrap(address(nvda)));
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.PricePaused.selector, address(nvda)));
        oracle.priceOf(Currency.wrap(address(nvda)));

        nvda.setOraclePaused(false);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 180e18);
    }

    /// @dev Fail closed: a pausable token that stops answering has no price
    function test_pausableFeed_noAnswerMeansNoPrice() public {
        MockStock nvda = new MockStock("NVDA");
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(new MockAggregator(8, 180e8)), 1 days, false);
        vm.mockCallRevert(address(nvda), abi.encodeWithSignature("oraclePaused()"), "");
        vm.expectRevert();
        oracle.priceUsd(Currency.wrap(address(nvda)));
    }

    /// @dev Only a token that can answer is added as pausable (it would read as paused forever); admin only,
    ///      write-once like every feed
    function test_pausableFeed_onlyForATokenThatAnswers() public {
        vm.expectRevert();
        oracle.addPausableFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours, false);

        MockStock nvda = new MockStock("NVDA");
        MockAggregator nvdaFeed = new MockAggregator(8, 180e8);
        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychOracle.NotAdmin.selector);
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 1 days, false);

        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 1 days, false);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.FeedAlreadySet.selector, address(nvda)));
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 1 days, false);
    }

    /*  ================================================
                          market hours
        ================================================  */

    uint256 constant FRIDAY_NOON = 1_796_403_600; // Friday 2026-12-04 12:00 New York
    uint256 constant WEDNESDAY_19 = 1_795_651_200; // Wednesday 2026-11-25 19:00 New York, Thanksgiving's eve

    function _marketHoursStock(uint256 time) internal returns (MockStock nvda, MockAggregator nvdaFeed) {
        vm.warp(time);
        nvda = new MockStock("NVDA");
        nvdaFeed = new MockAggregator(8, 180e8);
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 25 hours, true);
        assertTrue(oracle.followsMarketHours(Currency.wrap(address(nvda))));
        assertFalse(oracle.followsMarketHours(Currency.wrap(address(weth))));
    }

    /// @dev Friday 20:00 New York: the feed's last answer is still inside its heartbeat, and the price is gone
    function test_marketHours_noPriceOverTheWeekend() public {
        (MockStock nvda,) = _marketHoursStock(FRIDAY_NOON);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 180e18);

        vm.warp(FRIDAY_NOON + 8 hours - 1);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 180e18);

        vm.warp(FRIDAY_NOON + 8 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.MarketClosed.selector, address(nvda)));
        oracle.priceUsd(Currency.wrap(address(nvda)));
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.MarketClosed.selector, address(nvda)));
        oracle.priceOf(Currency.wrap(address(nvda)));
    }

    /// @dev Sunday 20:00: the market is open again and Friday's answer, two days old, is past the heartbeat
    function test_marketHours_reopenWaitsForANewRound() public {
        (MockStock nvda, MockAggregator nvdaFeed) = _marketHoursStock(FRIDAY_NOON);

        vm.warp(FRIDAY_NOON + 56 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(nvda)));
        oracle.priceUsd(Currency.wrap(address(nvda)));

        nvdaFeed.set(170e8, block.timestamp);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 170e18);
    }

    /// @dev A holiday closes for 24 hours, less than the heartbeat: the answer from before it is refused anyway
    function test_marketHours_holidayReopenWaitsForANewRound() public {
        (MockStock nvda, MockAggregator nvdaFeed) = _marketHoursStock(WEDNESDAY_19);

        // Thursday 20:00:30, the feed's answer 24.5 hours old
        vm.warp(WEDNESDAY_19 + 25 hours + 30);
        nvdaFeed.set(180e8, WEDNESDAY_19 + 30 minutes);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(nvda)));
        oracle.priceUsd(Currency.wrap(address(nvda)));

        nvdaFeed.set(170e8, block.timestamp);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 170e18);
    }

    /// @dev A quiet feed inside one open stretch: its answer counts up to the heartbeat
    function test_marketHours_quietFeedCountsWhileOpen() public {
        (MockStock nvda, MockAggregator nvdaFeed) = _marketHoursStock(FRIDAY_NOON - 3 days);

        vm.warp(FRIDAY_NOON - 3 days + 24 hours + 30 minutes);
        nvdaFeed.set(180e8, FRIDAY_NOON - 3 days);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 180e18);
    }

    /*  ================================================
                           replacing a feed
        ================================================  */

    function _gap() internal view returns (bytes memory) {
        return abi.encodeWithSelector(ITriptychOracle.PriceGap.selector, address(weth));
    }

    function test_setFeed_replacesWithinOnePercent() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        MockAggregator next = new MockAggregator(18, 2020e18);

        vm.expectEmit();
        emit ITriptychOracle.FeedReplaced(Currency.wrap(address(weth)), address(next), 2 hours, false);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 2 hours, false);

        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 2020e18);
        (address aggregator, uint32 heartbeat, uint8 tokenDecimals) = oracle.feedOf(Currency.wrap(address(weth)));
        assertEq(aggregator, address(next));
        assertEq(heartbeat, 2 hours);
        assertEq(tokenDecimals, 18);

        // And back down, exactly 1% under
        oracle.setFeed(Currency.wrap(address(weth)), address(new MockAggregator(8, 1999.8e8)), 1 hours, false);
        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 1999.8e18);
    }

    function test_setFeed_refusesAPriceOverOnePercentAway() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);

        MockAggregator above = new MockAggregator(8, 2020e8 + 1);
        MockAggregator below = new MockAggregator(8, 1980e8 - 1);
        vm.expectRevert(_gap());
        oracle.setFeed(Currency.wrap(address(weth)), address(above), 1 hours, false);
        vm.expectRevert(_gap());
        oracle.setFeed(Currency.wrap(address(weth)), address(below), 1 hours, false);

        // The right price in the wrong decimals, and another asset's feed
        MockAggregator wrongDecimals = new MockAggregator(6, 2000e8);
        MockAggregator btc = new MockAggregator(8, 80_000e8);
        vm.expectRevert(_gap());
        oracle.setFeed(Currency.wrap(address(weth)), address(wrongDecimals), 1 hours, false);
        vm.expectRevert(_gap());
        oracle.setFeed(Currency.wrap(address(weth)), address(btc), 1 hours, false);

        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 2000e18);
        (address aggregator,,) = oracle.feedOf(Currency.wrap(address(weth)));
        assertEq(aggregator, address(ethFeed));
    }

    function test_setFeed_needsAFeedToReplace() public {
        MockAggregator next = new MockAggregator(8, 2000e8);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.FeedNotSet.selector, address(weth)));
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
    }

    /// @dev A feed past its heartbeat has no price to compare with: the new one only has to give a price
    function test_setFeed_aStaleFeedIsReplacedWithoutAComparison() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        uint256 later = 1_000_000 + 1 hours + 1;
        vm.warp(later);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(weth)));
        oracle.priceUsd(Currency.wrap(address(weth)));

        // Still needs a live new feed
        MockAggregator next = new MockAggregator(8, 3000e8);
        next.set(3000e8, later - 2 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(weth)));
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);

        next.set(3000e8, later);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 3000e18);
    }

    /// @dev A feed that fails in any other way has no price to compare with either
    function test_setFeed_aBrokenFeedIsReplacedWithoutAComparison() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        MockAggregator next = new MockAggregator(8, 3000e8);
        uint256 snapshot = vm.snapshotState();

        // Its read reverts
        vm.mockCallRevert(address(ethFeed), abi.encodeWithSelector(MockAggregator.latestRoundData.selector), "retired");
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 3000e18);

        // It keeps posting an answer of zero, or a negative one
        vm.revertToState(snapshot);
        ethFeed.set(0, block.timestamp);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
        vm.revertToState(snapshot);
        ethFeed.set(-1, block.timestamp);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);

        // Its last round never completed
        vm.revertToState(snapshot);
        ethFeed.setRounds(2, 1);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 3000e18);

        // And the new feed still has to give a price
        vm.revertToState(snapshot);
        ethFeed.set(0, block.timestamp);
        next.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(weth)));
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
    }

    /// @dev One second earlier the old feed still counts, and so does the 1%
    function test_setFeed_aFeedAtItsHeartbeatIsStillCompared() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        vm.warp(1_000_000 + 1 hours);
        MockAggregator next = new MockAggregator(8, 3000e8);
        vm.expectRevert(_gap());
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
    }

    /// @dev Over a weekend every stock feed is past its heartbeat: that is no reason to skip the comparison, so a
    ///      stock's feed is replaced only while its market is open
    function test_setFeed_aStockIsNotReplacedWhileItsMarketIsClosed() public {
        (MockStock nvda,) = _marketHoursStock(FRIDAY_NOON);
        vm.warp(FRIDAY_NOON + 40 hours);
        MockAggregator next = new MockAggregator(8, 90e8);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.MarketClosed.selector, address(nvda)));
        oracle.setFeed(Currency.wrap(address(nvda)), address(next), 25 hours, false);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.MarketClosed.selector, address(nvda)));
        oracle.setFeed(Currency.wrap(address(nvda)), address(next), 25 hours, true);
    }

    /*  ================================================
                        replacing a ratio feed
        ================================================  */

    function test_setRatioFeed_replacesWithinOnePercent() public {
        (MockERC20 wbtc,,) = _wbtc();
        MockAggregator next = new MockAggregator(18, 0.98505e18); // 1% under 0.995

        vm.expectEmit();
        emit ITriptychOracle.RatioFeedReplaced(Currency.wrap(address(wbtc)), address(next), 2 days);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(next), 2 days);

        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 78_804e18);
        (address ratio, uint32 heartbeat) = oracle.ratioFeedOf(Currency.wrap(address(wbtc)));
        assertEq(ratio, address(next));
        assertEq(heartbeat, 2 days);
    }

    function test_setRatioFeed_refusesAPriceOverOnePercentAway() public {
        (MockERC20 wbtc,, MockAggregator wbtcBtc) = _wbtc();
        MockAggregator below = new MockAggregator(8, 0.98505e8 - 1);
        MockAggregator wrongDecimals = new MockAggregator(6, 1e8);
        bytes memory gap = abi.encodeWithSelector(ITriptychOracle.PriceGap.selector, address(wbtc));
        vm.expectRevert(gap);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(below), 1 days);
        vm.expectRevert(gap);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(wrongDecimals), 1 days);

        (address ratio,) = oracle.ratioFeedOf(Currency.wrap(address(wbtc)));
        assertEq(ratio, address(wbtcBtc));
    }

    /// @dev Each leg is judged by its own age: a stale ratio feed is replaced without a comparison while the USD
    ///      leg is live, and the USD leg can't be compared until the ratio feed gives a price again
    function test_setRatioFeed_aStaleRatioFeedIsReplacedWithoutAComparison() public {
        (MockERC20 wbtc, MockAggregator btcUsd,) = _wbtc();
        uint256 later = 1_000_000 + 1 days + 1;
        vm.warp(later);
        btcUsd.set(80_000e8, later);

        MockAggregator nextUsd = new MockAggregator(8, 80_000e8);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(wbtc)));
        oracle.setFeed(Currency.wrap(address(wbtc)), address(nextUsd), 1 hours, false);

        MockAggregator next = new MockAggregator(8, 0.9e8);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(next), 1 days);
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 72_000e18);

        oracle.setFeed(Currency.wrap(address(wbtc)), address(nextUsd), 1 hours, false);
    }

    function test_setRatioFeed_aRevertingRatioFeedIsReplaced() public {
        (MockERC20 wbtc,, MockAggregator ratioFeed) = _wbtc();
        vm.mockCallRevert(
            address(ratioFeed), abi.encodeWithSelector(MockAggregator.latestRoundData.selector), "retired"
        );
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(new MockAggregator(8, 0.9e8)), 1 days);
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 72_000e18);
    }

    /// @dev Both feeds dead: either can go first, each needing only its own new feed to give a price
    function test_setRatioFeed_bothFeedsStale() public {
        (MockERC20 wbtc,,) = _wbtc();
        vm.warp(1_000_000 + 1 days + 1);

        oracle.setFeed(Currency.wrap(address(wbtc)), address(new MockAggregator(8, 90_000e8)), 1 hours, false);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(wbtc)));
        oracle.priceUsd(Currency.wrap(address(wbtc)));

        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(new MockAggregator(8, 1e8)), 1 days);
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 90_000e18);
    }

    function test_setRatioFeed_rules() public {
        (MockERC20 wbtc,,) = _wbtc();
        MockAggregator next = new MockAggregator(8, 1e8);

        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychOracle.NotAdmin.selector);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(next), 1 days);

        bytes memory invalid = abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(wbtc));
        vm.expectRevert(invalid);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(0), 1 days);
        vm.expectRevert(invalid);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(next), 0);
        MockAggregator wide = new MockAggregator(19, 1e19);
        vm.expectRevert(invalid);
        oracle.setRatioFeed(Currency.wrap(address(wbtc)), address(wide), 1 days);

        // A token without a ratio feed has none to replace, and one without any feed neither
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(weth)));
        oracle.setRatioFeed(Currency.wrap(address(weth)), address(next), 1 days);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.FeedNotSet.selector, address(0xB7C)));
        oracle.setRatioFeed(Currency.wrap(address(0xB7C)), address(next), 1 days);
    }

    function test_setFeed_needsALiveNewFeed() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 days);
        MockAggregator next = new MockAggregator(8, 2000e8);
        vm.warp(1_000_000 + 2 hours);

        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(weth)));
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);

        MockAggregator dead = new MockAggregator(8, 0);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(weth)));
        oracle.setFeed(Currency.wrap(address(weth)), address(dead), 1 hours, false);
    }

    function test_setFeed_rules() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        MockAggregator next = new MockAggregator(8, 2000e8);

        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychOracle.NotAdmin.selector);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);

        bytes memory invalid = abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(weth));
        vm.expectRevert(invalid);
        oracle.setFeed(Currency.wrap(address(weth)), address(0), 1 hours, false);
        vm.expectRevert(invalid);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 0, false);
        // The calendar is for stock tokens
        vm.expectRevert(invalid);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, true);
        MockAggregator wide = new MockAggregator(19, 2000e19);
        vm.expectRevert(invalid);
        oracle.setFeed(Currency.wrap(address(weth)), address(wide), 1 hours, false);
    }

    /// @dev A stock moved to a 24/7 feed: its calendar off, it prices through the weekend; the token's pause stays
    function test_setFeed_turnsTheCalendarOffAndOn() public {
        (MockStock nvda, MockAggregator nvdaFeed) = _marketHoursStock(FRIDAY_NOON);
        MockAggregator allWeek = new MockAggregator(8, 180.5e8);
        oracle.setFeed(Currency.wrap(address(nvda)), address(allWeek), 1 hours, false);
        assertFalse(oracle.followsMarketHours(Currency.wrap(address(nvda))));
        assertTrue(oracle.isPausable(Currency.wrap(address(nvda))));

        vm.warp(FRIDAY_NOON + 1 days);
        allWeek.set(175e8, FRIDAY_NOON + 1 days);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 175e18);

        nvda.setOraclePaused(true);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.PricePaused.selector, address(nvda)));
        oracle.priceUsd(Currency.wrap(address(nvda)));
        nvda.setOraclePaused(false);

        // Back on a 24/5 feed: not while its market is closed, and with a heartbeat of two days at most
        nvdaFeed.set(175e8, FRIDAY_NOON + 1 days);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.MarketClosed.selector, address(nvda)));
        oracle.setFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 25 hours, true);

        vm.warp(FRIDAY_NOON + 3 days);
        allWeek.set(175e8, FRIDAY_NOON + 3 days);
        nvdaFeed.set(175e8, FRIDAY_NOON + 3 days);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(nvda)));
        oracle.setFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 2 days + 1, true);
        oracle.setFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 25 hours, true);
        assertTrue(oracle.followsMarketHours(Currency.wrap(address(nvda))));
    }

    /// @dev A ratio token's USD leg is replaced; its ratio feed stays
    function test_setFeed_keepsTheRatioFeed() public {
        MockERC20 wbtc = new MockERC20("WBTC", 8);
        MockAggregator btcUsd = new MockAggregator(8, 80_000e8);
        MockAggregator wbtcBtc = new MockAggregator(8, 0.995e8);
        oracle.addFeedWithRatio(Currency.wrap(address(wbtc)), address(btcUsd), 1 hours, address(wbtcBtc), 1 days);
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 79_600e18);

        oracle.setFeed(Currency.wrap(address(wbtc)), address(new MockAggregator(8, 80_400e8)), 1 hours, false);
        assertEq(oracle.priceUsd(Currency.wrap(address(wbtc))), 79_998e18);
        (address ratio,) = oracle.ratioFeedOf(Currency.wrap(address(wbtc)));
        assertEq(ratio, address(wbtcBtc));
    }

    function test_marketHours_heartbeatOfTwoDaysAtMost() public {
        MockStock nvda = new MockStock("NVDA");
        MockAggregator nvdaFeed = new MockAggregator(8, 180e8);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(nvda)));
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 2 days + 1, true);
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 2 days + 1, false);
    }

    /// @dev A broken feed reporting a future updatedAt reverts cleanly as stale and can still be replaced
    function test_futureUpdatedAt_revertsAsStaleAndCanBeReplaced() public {
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 hours);
        ethFeed.set(2000e8, block.timestamp + 1);

        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(weth)));
        oracle.priceUsd(Currency.wrap(address(weth)));

        MockAggregator next = new MockAggregator(8, 3000e8);
        oracle.setFeed(Currency.wrap(address(weth)), address(next), 1 hours, false);
        assertEq(oracle.priceUsd(Currency.wrap(address(weth))), 3000e18);
    }

    /// @dev Right after a holiday reopen, a pre-closure feed is treated as stale (replaceable without comparison)
    ///      and cannot be replaced with another pre-closure feed
    function test_setFeed_holidayReopenPreClosureFeed() public {
        (MockStock nvda, MockAggregator nvdaFeed) = _marketHoursStock(WEDNESDAY_19);

        // Thursday 20:00:30: market reopened, old feed's last answer is from Wednesday 19:30 (before Thanksgiving)
        vm.warp(WEDNESDAY_19 + 25 hours + 30);
        nvdaFeed.set(180e8, WEDNESDAY_19 + 30 minutes);

        MockAggregator staleNext = new MockAggregator(8, 170e8);
        staleNext.set(170e8, WEDNESDAY_19 + 30 minutes);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(nvda)));
        oracle.setFeed(Currency.wrap(address(nvda)), address(staleNext), 25 hours, true);

        MockAggregator freshNext = new MockAggregator(8, 170e8);
        oracle.setFeed(Currency.wrap(address(nvda)), address(freshNext), 25 hours, true);
        assertEq(oracle.priceUsd(Currency.wrap(address(nvda))), 170e18);
    }
}
