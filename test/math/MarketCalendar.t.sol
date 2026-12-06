// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {MarketCalendar} from "../../src/libraries/MarketCalendar.sol";
import {Test} from "forge-std/Test.sol";
import {DateTimeLib} from "solady/utils/DateTimeLib.sol";

contract MarketCalendarTest is Test {
    uint256 constant EST = 5;
    uint256 constant EDT = 4;

    /// @dev A New York wall-clock time as a unix timestamp; `offset` is EST or EDT
    function ny(uint256 year, uint256 month, uint256 day, uint256 hour, uint256 minute, uint256 offset)
        internal
        pure
        returns (uint256)
    {
        return DateTimeLib.dateTimeToTimestamp(year, month, day, hour, minute, 0) + offset * 1 hours;
    }

    function open(uint256 timestamp) internal pure returns (bool) {
        return MarketCalendar.isOpen(timestamp);
    }

    function test_calendar_weekOpensSunday20AndClosesFriday20() public pure {
        // Winter
        assertTrue(open(ny(2026, 12, 4, 19, 59, EST)), "Friday 19:59");
        assertFalse(open(ny(2026, 12, 4, 20, 0, EST)), "Friday 20:00");
        assertFalse(open(ny(2026, 12, 5, 12, 0, EST)), "Saturday");
        assertFalse(open(ny(2026, 12, 6, 19, 59, EST)), "Sunday 19:59");
        assertTrue(open(ny(2026, 12, 6, 20, 0, EST)), "Sunday 20:00");
        assertTrue(open(ny(2026, 12, 9, 3, 0, EST)), "Wednesday 03:00");
        // Summer
        assertTrue(open(ny(2026, 7, 17, 19, 59, EDT)), "summer Friday 19:59");
        assertFalse(open(ny(2026, 7, 17, 20, 0, EDT)), "summer Friday 20:00");
        assertFalse(open(ny(2026, 7, 19, 19, 59, EDT)), "summer Sunday 19:59");
        assertTrue(open(ny(2026, 7, 19, 20, 0, EDT)), "summer Sunday 20:00");
    }

    function test_calendar_clockChangesKeepTheWeekendEdges() public pure {
        // Clocks go forward on Sunday 2026-03-08
        assertTrue(open(ny(2026, 3, 6, 19, 59, EST)), "Friday before, 19:59");
        assertFalse(open(ny(2026, 3, 6, 20, 0, EST)), "Friday before, 20:00");
        assertFalse(open(ny(2026, 3, 8, 19, 59, EDT)), "that Sunday 19:59");
        assertTrue(open(ny(2026, 3, 8, 20, 0, EDT)), "that Sunday 20:00");
        // And back on Sunday 2026-11-01
        assertTrue(open(ny(2026, 10, 30, 19, 59, EDT)), "Friday before, 19:59");
        assertFalse(open(ny(2026, 10, 30, 20, 0, EDT)), "Friday before, 20:00");
        assertFalse(open(ny(2026, 11, 1, 19, 59, EST)), "that Sunday 19:59");
        assertTrue(open(ny(2026, 11, 1, 20, 0, EST)), "that Sunday 20:00");
    }

    /// @dev NYSE's published holidays, 2026 to 2028 (nyse.com/trade/hours-calendars), and 2025's
    function test_calendar_nyseHolidays() public pure {
        uint256[4][39] memory holidays = [
            [uint256(2025), 1, 1, EST],
            [uint256(2025), 1, 20, EST],
            [uint256(2025), 2, 17, EST],
            [uint256(2025), 4, 18, EDT],
            [uint256(2025), 5, 26, EDT],
            [uint256(2025), 6, 19, EDT],
            [uint256(2025), 7, 4, EDT],
            [uint256(2025), 9, 1, EDT],
            [uint256(2025), 11, 27, EST],
            [uint256(2025), 12, 25, EST],
            [uint256(2026), 1, 1, EST],
            [uint256(2026), 1, 19, EST],
            [uint256(2026), 2, 16, EST],
            [uint256(2026), 4, 3, EDT],
            [uint256(2026), 5, 25, EDT],
            [uint256(2026), 6, 19, EDT],
            [uint256(2026), 7, 3, EDT],
            [uint256(2026), 9, 7, EDT],
            [uint256(2026), 11, 26, EST],
            [uint256(2026), 12, 25, EST],
            [uint256(2027), 1, 1, EST],
            [uint256(2027), 1, 18, EST],
            [uint256(2027), 2, 15, EST],
            [uint256(2027), 3, 26, EDT],
            [uint256(2027), 5, 31, EDT],
            [uint256(2027), 6, 18, EDT],
            [uint256(2027), 7, 5, EDT],
            [uint256(2027), 9, 6, EDT],
            [uint256(2027), 11, 25, EST],
            [uint256(2027), 12, 24, EST],
            [uint256(2028), 1, 17, EST],
            [uint256(2028), 2, 21, EST],
            [uint256(2028), 4, 14, EDT],
            [uint256(2028), 5, 29, EDT],
            [uint256(2028), 6, 19, EDT],
            [uint256(2028), 7, 4, EDT],
            [uint256(2028), 9, 4, EDT],
            [uint256(2028), 11, 23, EST],
            [uint256(2028), 12, 25, EST]
        ];
        for (uint256 i; i < holidays.length; ++i) {
            (uint256 y, uint256 m, uint256 d, uint256 offset) =
                (holidays[i][0], holidays[i][1], holidays[i][2], holidays[i][3]);
            string memory label = string.concat(vm.toString(y), "-", vm.toString(m), "-", vm.toString(d));
            // From 20:00 the evening before to 20:00
            assertFalse(open(ny(y, m, d, 0, 0, offset) - 4 hours), string.concat(label, " eve 20:00"));
            assertFalse(open(ny(y, m, d, 0, 0, offset)), string.concat(label, " 00:00"));
            assertFalse(open(ny(y, m, d, 12, 0, offset)), string.concat(label, " 12:00"));
            assertFalse(open(ny(y, m, d, 19, 59, offset)), string.concat(label, " 19:59"));
        }
    }

    /// @dev No other weekday is closed: 10 holidays a year, 9 in 2028 (New Year's Day falls on a Saturday)
    function test_calendar_noOtherWeekdayIsClosed() public pure {
        uint256[2][4] memory expected =
            [[uint256(2025), 10], [uint256(2026), 10], [uint256(2027), 10], [uint256(2028), 9]];
        for (uint256 i; i < expected.length; ++i) {
            uint256 year = expected[i][0];
            uint256 from = DateTimeLib.dateToEpochDay(year, 1, 1);
            uint256 to = DateTimeLib.dateToEpochDay(year + 1, 1, 1);
            uint256 closed;
            for (uint256 epochDay = from; epochDay < to; ++epochDay) {
                // 15:00 UTC is mid-morning in New York all year
                uint256 timestamp = epochDay * 1 days + 15 hours;
                if (DateTimeLib.weekday(timestamp) <= DateTimeLib.FRI && !open(timestamp)) ++closed;
            }
            assertEq(closed, expected[i][1], vm.toString(year));
        }
    }

    function test_calendar_newYearsDayOnASaturdayClosesNothing() public pure {
        assertTrue(open(ny(2027, 12, 31, 12, 0, EST)), "Friday 2027-12-31");
        assertTrue(open(ny(2028, 1, 3, 12, 0, EST)), "Monday 2028-01-03");
    }

    function test_calendar_goodFridays() public pure {
        uint256[3][11] memory fridays = [
            [uint256(2025), 4, 18],
            [uint256(2026), 4, 3],
            [uint256(2027), 3, 26],
            [uint256(2028), 4, 14],
            [uint256(2029), 3, 30],
            [uint256(2030), 4, 19],
            [uint256(2031), 4, 11],
            [uint256(2032), 3, 26],
            [uint256(2033), 4, 15],
            [uint256(2034), 4, 7],
            [uint256(2035), 3, 23]
        ];
        for (uint256 i; i < fridays.length; ++i) {
            uint256 noon = DateTimeLib.dateTimeToTimestamp(fridays[i][0], fridays[i][1], fridays[i][2], 15, 0, 0);
            assertFalse(open(noon), vm.toString(fridays[i][0]));
            assertTrue(open(noon - 1 days), "the Thursday before");
            assertTrue(open(noon - 7 days), "the Friday before");
        }
    }

    /// @dev NYSE's published 13:00 closes, 2026 to 2028: its late trading ends at 17:00. On 2026-11-27 Robinhood's
    ///      Chainlink stock feeds answered until 14:25 New York time (SPCX), and not again that day
    function test_calendar_earlyCloses() public pure {
        uint256[4][5] memory days_ = [
            [uint256(2026), 11, 27, EST],
            [uint256(2026), 12, 24, EST],
            [uint256(2027), 11, 26, EST],
            [uint256(2028), 7, 3, EDT],
            [uint256(2028), 11, 24, EST]
        ];
        for (uint256 i; i < days_.length; ++i) {
            (uint256 y, uint256 m, uint256 d, uint256 offset) = (days_[i][0], days_[i][1], days_[i][2], days_[i][3]);
            assertTrue(open(ny(y, m, d, 16, 59, offset)), "16:59");
            assertFalse(open(ny(y, m, d, 17, 0, offset)), "17:00");
            assertFalse(open(ny(y, m, d, 19, 59, offset)), "19:59");
        }
        assertTrue(open(ny(2026, 11, 27, 14, 25, EST)), "Friday 2026-11-27 14:25");
        // No early close before a holiday observed on another day
        assertTrue(open(ny(2026, 7, 2, 15, 0, EDT)), "Thursday 2026-07-02");
        assertTrue(open(ny(2027, 7, 2, 15, 0, EDT)), "Friday 2027-07-02");
        assertTrue(open(ny(2027, 12, 23, 15, 0, EST)), "Thursday 2027-12-23");
        assertTrue(open(ny(2028, 12, 22, 15, 0, EST)), "Friday 2028-12-22");
    }

    /// @dev The oracle's rule for a price from before a closure (`TriptychOracle._price`) relies on this. An early close
    ///      always runs into a holiday or a weekend
    function test_calendar_everyClosureLastsADayOrLonger() public pure {
        uint256 to = DateTimeLib.dateToEpochDay(2030, 1, 1) * 1 days;
        uint256 closedAt;
        uint256 shortest = type(uint256).max;
        bool wasOpen = true;
        // Every edge is on the hour
        for (uint256 t = DateTimeLib.dateToEpochDay(2026, 1, 1) * 1 days; t < to; t += 1 hours) {
            bool isOpen = open(t);
            if (wasOpen && !isOpen) closedAt = t;
            if (!wasOpen && isOpen && t - closedAt < shortest) shortest = t - closedAt;
            wasOpen = isOpen;
        }
        assertEq(shortest, 1 days);
    }

    /// @dev Robinhood's Chainlink stock feeds on Thanksgiving 2026: NVDA's last answer came Wednesday 19:19 New York
    ///      time and nothing followed through Thursday afternoon
    function test_calendar_matchesTheFeedsOnThanksgiving2026() public pure {
        assertTrue(open(ny(2026, 11, 25, 19, 19, EST)), "Wednesday 19:19");
        assertFalse(open(ny(2026, 11, 25, 20, 0, EST)), "Wednesday 20:00");
        assertFalse(open(ny(2026, 11, 26, 17, 14, EST)), "Thursday 17:14");
        assertTrue(open(ny(2026, 11, 26, 20, 0, EST)), "Thursday 20:00");
    }

    /// @dev From Saturday 01:00 UTC to the end of Sunday UTC, New York is between Friday 20:00 and Sunday 20:00
    function testFuzz_calendar_closedThroughTheWeekend(uint256 timestamp) public pure {
        timestamp = bound(timestamp, 1_735_689_600, 4_102_444_800); // 2025 to 2100
        uint256 weekday = DateTimeLib.weekday(timestamp);
        vm.assume(weekday == DateTimeLib.SUN || (weekday == DateTimeLib.SAT && timestamp % 1 days >= 1 hours));
        assertFalse(open(timestamp));
    }
}
