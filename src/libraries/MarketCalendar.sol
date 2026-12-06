// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {DateTimeLib} from "solady/utils/DateTimeLib.sol";

/**
 *  @title  MarketCalendar
 *  @notice When US stock prices are published: Sunday 20:00 to Friday 20:00 New York time, less NYSE's holidays and
 *          the evenings of its early closes. No storage or admin
 *
 *  @dev    NYSE's holidays (its Rule 7.2):
 *            New Year's Day                1 January
 *            Martin Luther King Jr. Day    third Monday of January
 *            Washington's Birthday         third Monday of February
 *            Good Friday                   the Friday before Easter Sunday
 *            Memorial Day                  last Monday of May
 *            Juneteenth                    19 June
 *            Independence Day              4 July
 *            Labor Day                     first Monday of September
 *            Thanksgiving Day              fourth Thursday of November
 *            Christmas Day                 25 December
 *          A fixed date on a Saturday closes the Friday before, on a Sunday the Monday after. New Year's Day on a
 *          Saturday closes nothing: that Friday is the year's last trading day.
 *          Early closes: the day after Thanksgiving, and the eves of Christmas and Independence Day when they fall
 *          Monday to Thursday. NYSE closes at 13:00 and its late trading at 17:00, where the prices end
 */
library MarketCalendar {
    uint256 private constant SESSION_START = 20 hours;
    uint256 private constant SESSION_SHIFT = 1 days - SESSION_START; // 4 hours: shifts 20:00 NY to next day's 00:00
    uint256 private constant EARLY_CLOSE = 17 hours;

    /// @notice Whether US stock prices are live
    function isOpen(uint256 timestamp) internal pure returns (bool) {
        uint256 session = timestamp - _newYorkOffset(timestamp) + SESSION_SHIFT;
        uint256 weekday = DateTimeLib.weekday(session);
        if (weekday > DateTimeLib.FRI) return false;

        uint256 epochDay = session / 1 days;
        (uint256 year, uint256 month, uint256 day) = DateTimeLib.epochDayToDate(epochDay);
        if (_isHoliday(year, month, day, weekday, epochDay)) return false;

        bool evening = session % 1 days >= EARLY_CLOSE + SESSION_SHIFT;
        return !(evening && _isEarlyClose(month, day, weekday));
    }

    /// @dev `weekday` is Monday to Friday. A month's nth Monday or Thursday falls on days 7n - 6 to 7n
    function _isHoliday(uint256 year, uint256 month, uint256 day, uint256 weekday, uint256 epochDay)
        private
        pure
        returns (bool)
    {
        bool monday = weekday == DateTimeLib.MON;
        bool friday = weekday == DateTimeLib.FRI;
        bool thirdMonday = monday && day >= 15 && day <= 21;

        // New Year's Day, Martin Luther King Jr. Day
        if (month == 1) return day == 1 || (day == 2 && monday) || thirdMonday;
        // Washington's Birthday
        if (month == 2) return thirdMonday;
        // Good Friday
        if (month == 3 || month == 4) return friday && epochDay + 2 == _easter(year);
        // Memorial Day
        if (month == 5) return monday && day >= 25;
        // Juneteenth
        if (month == 6) return _observed(19, day, monday, friday);
        // Independence Day
        if (month == 7) return _observed(4, day, monday, friday);
        // Labor Day
        if (month == 9) return monday && day <= 7;
        // Thanksgiving Day
        if (month == 11) return weekday == DateTimeLib.THU && day >= 22 && day <= 28;
        // Christmas Day
        if (month == 12) return _observed(25, day, monday, friday);

        return false;
    }

    function _isEarlyClose(uint256 month, uint256 day, uint256 weekday) private pure returns (bool) {
        if (month == 11) return weekday == DateTimeLib.FRI && day >= 23 && day <= 29;
        if (month == 12) return day == 24 && weekday <= DateTimeLib.THU;
        if (month == 7) return day == 3 && weekday <= DateTimeLib.THU;
        return false;
    }

    /// @dev A holiday fixed on `date`: that day, the Friday before a Saturday or the Monday after a Sunday
    function _observed(uint256 date, uint256 day, bool monday, bool friday) private pure returns (bool) {
        return day == date || (friday && day + 1 == date) || (monday && day == date + 1);
    }

    /// @dev Easter Sunday of `year`, in days since 1970-01-01: the first Sunday after the first full moon on or after
    ///      21 March (the anonymous Gregorian algorithm)
    function _easter(uint256 year) private pure returns (uint256) {
        uint256 a = year % 19;
        uint256 b = year / 100;
        uint256 c = year % 100;
        uint256 h = (19 * a + b - b / 4 - (b - (b + 8) / 25 + 1) / 3 + 15) % 30;
        // forge-lint: disable-next-line(divide-before-multiply)
        uint256 l = (32 + 2 * (b % 4) + 2 * (c / 4) - h - c % 4) % 7;
        // forge-lint: disable-next-line(divide-before-multiply)
        uint256 n = 114 + h + l - 7 * ((a + 11 * h + 22 * l) / 451);
        return DateTimeLib.dateToEpochDay(year, n / 31, n % 31 + 1);
    }

    /// @dev Seconds New York is behind UTC: 4 hours (EDT) from 02:00 EST (07:00 UTC) on March's 2nd Sunday
    ///      to 02:00 EDT (06:00 UTC) on November's 1st Sunday, else 5 hours (EST)
    function _newYorkOffset(uint256 timestamp) private pure returns (uint256) {
        (uint256 year,,) = DateTimeLib.timestampToDate(timestamp);
        uint256 dstStart = DateTimeLib.nthWeekdayInMonthOfYearTimestamp(year, 3, 2, DateTimeLib.SUN) + 7 hours;
        uint256 dstEnd = DateTimeLib.nthWeekdayInMonthOfYearTimestamp(year, 11, 1, DateTimeLib.SUN) + 6 hours;
        return timestamp >= dstStart && timestamp < dstEnd ? 4 hours : 5 hours;
    }
}
