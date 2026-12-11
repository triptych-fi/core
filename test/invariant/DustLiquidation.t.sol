// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {Market, Rounding} from "../../src/libraries/Market.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {MockAggregator, MockERC20} from "../mocks/Mocks.sol";
import {LocalHandler} from "./LocalHandler.sol";
import {V3Handler} from "./V3Handler.sol";
import {V4Handler, V4HooksHandler} from "./V4Handler.sol";
import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

/// @notice Many small liquidations of one position in one lock (Bunni's shape: a rounding repeated until it adds up),
///         the seized units redeemed every time or once at the end
contract DustLooper is IUnlockCallback {
    struct Plan {
        address borrower;
        uint256 id;
        address asset;
        uint256 repay;
        uint256 rounds;
        bool redeemEach;
    }

    uint256 public repaid;
    uint256 public fees;
    uint256 public mostRepaid;
    uint256 public seized;
    uint256 public liquidations;
    uint256 public redeems;

    receive() external payable {}

    function run(TriptychPositionManager positionManager, Plan memory plan) external {
        positionManager.unlock(abi.encode(plan));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        Plan memory p = abi.decode(data, (Plan));
        TriptychPositionManager positionManager = TriptychPositionManager(msg.sender);
        TriptychMarketManager marketManager = TriptychMarketManager(address(positionManager.marketManager()));
        for (uint256 i; i < p.rounds; ++i) {
            if (positionManager.balanceOf(p.borrower, p.id) == 0) break;
            if (marketManager.debtOf(p.borrower, p.id, Currency.wrap(p.asset)) == 0) break;
            (uint256 s, uint256 r, uint256 f) =
                positionManager.liquidate(p.borrower, p.id, Currency.wrap(p.asset), p.repay, address(this));
            repaid += r;
            fees += f;
            if (r > mostRepaid) mostRepaid = r;
            seized += s;
            ++liquidations;
            if (p.redeemEach && s > 0) {
                positionManager.redeem(address(this), p.id, s, address(this), "");
                ++redeems;
            }
        }
        uint256 left = positionManager.balanceOf(address(this), p.id);
        if (left > 0) {
            positionManager.redeem(address(this), p.id, left, address(this), "");
            ++redeems;
        }
        MockERC20(p.asset).approve(address(marketManager), repaid + fees);
        positionManager.settle(Currency.wrap(p.asset), repaid + fees);
        return "";
    }
}

/// @notice A liquidation repays whole units of principal and the liquidator bears the rounding: the borrower never
///         loses more than the penalty on the debt a liquidation clears, however small or many the liquidations
abstract contract DustLiquidationTest is Test {
    /// @dev TriptychRiskConfig's cap on any penalty
    uint256 internal constant MAX_PENALTY = 1.25e18;
    /// @dev What one valuation of a position may be off by: amountsAt's rounding of a unit of liquidity and a wei
    uint256 internal constant MEASURE = 1e14;

    LocalHandler internal h;
    address internal borrower;
    uint256 internal id;

    struct Outcome {
        uint256 liquidations;
        uint256 redeems;
        uint256 seized;
        uint256 repaid;
        uint256 mostRepaid;
        uint256 debtAfter;
        uint256 clearedUsd;
        int256 profit;
        int256 equityLoss;
    }

    function _newHandler() internal virtual returns (LocalHandler);

    /// @dev The debt liquidated: USDC (a wei worth 1e-6 USD), or WETH (a wei worth ~1e-15 USD, so each liquidation
    ///      can be sized to seize a unit or two)
    function _wethDebt() internal pure virtual returns (bool) {
        return false;
    }

    function _asset() internal view returns (MockERC20) {
        return _wethDebt() ? h.weth() : h.usdc();
    }

    function setUp() public virtual {
        vm.warp(1_000_000);
        h = _newHandler();
        h.supply(0, 0, 400_000e6 + 2);
        h.supply(0, 1, 200e18 + 2);
        h.open(0, 1, 5e13, true);
        (borrower, id) = (h.actors(0), h.ids(0));
        h.borrow(0, 0, _wethDebt() ? 1 : 0, 7001);
        assertGt(_debt(), 0, "owes the debt");
        // A month of interest: the index is past 1, so a unit of principal owes more than a wei
        h.warp(30 days);
        h.marketManager().accrueInterest(Currency.wrap(address(_asset())));
        // ETH moves against the position until it is liquidatable: down for a USDC debt, up for a WETH debt
        uint256 price = 2000e8;
        for (uint256 i; i < 400 && h.positionManager().health(borrower, id).minSurplusUsdWad >= 0; ++i) {
            price = _wethDebt() ? price * 101 / 100 : price * 99 / 100;
            h.setEthPrice(price);
        }
        assertLt(h.positionManager().health(borrower, id).minSurplusUsdWad, 0, "not liquidatable");
    }

    function _debt() internal view returns (uint256) {
        return h.marketManager().debtOf(borrower, id, Currency.wrap(address(_asset())));
    }

    function _index() internal view returns (uint256) {
        return h.marketManager().borrowIndex(Currency.wrap(address(_asset())));
    }

    function _price(MockAggregator feed) internal view returns (uint256) {
        (, int256 answer,,,) = feed.latestRoundData();
        return uint256(answer);
    }

    /// @dev USD (18 decimals) of an amount of WETH (or native ETH) and of USDC, at the oracle's prices
    function _usd(uint256 eth, uint256 usdcAmount) internal view returns (uint256) {
        return eth * _price(h.ethFeed()) / 1e8 + usdcAmount * _price(h.usdcFeed()) * 1e12 / 1e8;
    }

    function _debtUsd(uint256 amount) internal view returns (uint256) {
        return _wethDebt() ? _usd(amount, 0) : _usd(0, amount);
    }

    function _oneWeiUsd() internal view returns (uint256) {
        return _debtUsd(1) + 1;
    }

    function _holdings(address who) internal view returns (uint256) {
        return _usd(h.weth().balanceOf(who) + who.balance, h.usdc().balanceOf(who));
    }

    function _equity() internal view returns (int256) {
        return int256(h.positionManager().health(borrower, id).collateralUsdWad) - int256(_debtUsd(_debt()));
    }

    /// @dev The least a liquidation can repay: one unit of principal's worth, rounded up
    function _leastClearing() internal view returns (uint256) {
        return (_index() + 1e27 - 1) / 1e27;
    }

    /// @dev The smallest repayment that seizes at least a unit: tiny seizures, so the adapter's rounding runs each time
    function _oneUnitRepay() internal view returns (uint256) {
        uint256 collateral = h.positionManager().health(borrower, id).collateralUsdWad;
        uint256 units = h.positionManager().balanceOf(borrower, id);
        uint256 repay = collateral / (units * _oneWeiUsd()) + 1;
        return repay > _leastClearing() ? repay : _leastClearing();
    }

    address internal lastLooper;

    function _run(uint256 repay, uint256 rounds, bool redeemEach) internal returns (Outcome memory o) {
        DustLooper looper = new DustLooper();
        lastLooper = address(looper);
        _asset().mint(address(looper), _wethDebt() ? 1000e18 : 1_000_000e6);
        uint256 before = _holdings(address(looper));
        int256 equityBefore = _equity();
        uint256 debtBefore = _debt();
        looper.run(
            h.positionManager(),
            DustLooper.Plan({
                borrower: borrower,
                id: id,
                asset: address(_asset()),
                repay: repay,
                rounds: rounds,
                redeemEach: redeemEach
            })
        );
        o.liquidations = looper.liquidations();
        o.redeems = looper.redeems();
        o.seized = looper.seized();
        o.repaid = looper.repaid();
        o.mostRepaid = looper.mostRepaid();
        o.debtAfter = _debt();
        o.clearedUsd = _debtUsd(debtBefore - o.debtAfter);
        o.profit = int256(_holdings(address(looper))) - int256(before);
        o.equityLoss = equityBefore - _equity();
        assertEq(h.positionManager().balanceOf(address(looper), id), 0, "units left with the liquidator");
    }

    function _log(string memory name, Outcome memory o) internal pure {
        console2.log(name);
        console2.log("  liquidations / redeems / seized units", o.liquidations, o.redeems, o.seized);
        console2.log("  repaid (wei) / debt after (wei)", o.repaid, o.debtAfter);
        console2.log("  liquidator profit (USD wad)");
        console2.logInt(o.profit);
        console2.log("  borrower equity loss / debt cleared (USD wad)");
        console2.logInt(o.equityLoss);
        console2.log("  ", o.clearedUsd);
    }

    /// @dev What a liquidation promises the borrower and the liquidator, whatever its size
    function _checkLiquidation(Outcome memory o, uint256 repay, uint256 debtBefore) internal pure {
        assertLt(o.debtAfter, debtBefore, "a liquidation left the debt as it was");
        assertLe(o.mostRepaid, repay, "a liquidator paid more than it offered");
        // Seized at most the penalty on the debt cleared: the seize is priced on whole principal, rounded down
        assertLe(
            o.equityLoss,
            int256(o.clearedUsd * (MAX_PENALTY - 1e18) / 1e18 + MEASURE),
            "the borrower lost more than the penalty on what was cleared"
        );
    }

    /// @notice `rounds` liquidations of `repay` each in one lock, against one liquidation of what they repaid in all:
    ///         splitting may give the liquidator no more, and cost the borrower no more
    function _attack(uint256 repay, uint256 rounds, bool redeemEach) internal {
        uint256 debtBefore = _debt();
        uint256 state = vm.snapshotState();
        Outcome memory loop = _run(repay, rounds, redeemEach);
        h.checkAll();
        vm.revertToState(state);
        Outcome memory single = _run(loop.repaid, 1, true);
        h.checkAll();

        _log("split", loop);
        _log("one liquidation of the same total", single);

        int256 slack = int256(loop.liquidations * _oneWeiUsd() + MEASURE);
        assertGt(loop.liquidations, 1, "the loop did not run");
        _checkLiquidation(loop, repay, debtBefore);
        _checkLiquidation(single, loop.repaid, debtBefore);
        assertLe(loop.profit, single.profit + slack, "splitting paid the liquidator more");
        assertLe(loop.equityLoss, single.equityLoss + slack, "splitting cost the borrower more");
    }

    /// @notice A liquidation worth less than one unit of principal repays nothing: it reverts, no seize happens
    function test_aWeiLiquidationReverts() public {
        DustLooper looper = new DustLooper();
        _asset().mint(address(looper), 1e18);
        uint256 debtBefore = _debt();
        TriptychPositionManager positionManager = h.positionManager();
        DustLooper.Plan memory plan = DustLooper.Plan({
            borrower: borrower, id: id, asset: address(_asset()), repay: 1, rounds: 1, redeemEach: true
        });
        vm.expectRevert(ITriptychPositionManager.ZeroAmount.selector);
        looper.run(positionManager, plan);
        assertEq(_debt(), debtBefore, "the debt moved");
    }

    /// @notice A thousand liquidations of one unit of principal each, redeemed each time
    function test_thousandLeastLiquidationsRedeemedEachTime() public {
        _attack(_leastClearing(), 1000, true);
    }

    /// @notice The same, the seized units redeemed once at the end
    function test_thousandLeastLiquidationsRedeemedOnce() public {
        _attack(_leastClearing(), 1000, false);
    }

    /// @notice A thousand liquidations that each seize about a unit, every one redeemed at once: the adapter's
    ///         rounding on a unit, a thousand times
    function test_thousandOneUnitLiquidationsRedeemedEachTime() public {
        _attack(_oneUnitRepay(), 1000, true);
    }

    /// @notice Any size: under a unit of principal reverts; anything else clears debt, charges at most what was offered
    ///         and takes at most the penalty on what it cleared
    function testFuzz_aLiquidationNeverChargesTheBorrowerForDebtLeft(uint256 repay) public {
        uint256 debtBefore = _debt();
        repay = bound(repay, 1, debtBefore - 1);
        if (repay * 1e27 / _index() == 0) {
            DustLooper looper = new DustLooper();
            TriptychPositionManager positionManager = h.positionManager();
            DustLooper.Plan memory plan = DustLooper.Plan({
                borrower: borrower, id: id, asset: address(_asset()), repay: repay, rounds: 1, redeemEach: true
            });
            vm.expectRevert(ITriptychPositionManager.ZeroAmount.selector);
            looper.run(positionManager, plan);
            return;
        }
        Outcome memory o = _run(repay, 1, true);
        _checkLiquidation(o, repay, debtBefore);
        h.checkAll();
    }

    /// @notice An offer of the whole debt is not cut: a full liquidation charges exactly the debt, and the protocol's
    ///         fee whenever the position isn't underwater (the cut once made it `debt - 1`, which skipped the fee)
    function test_aWholeDebtOfferRepaysItAllWithTheFee() public {
        HealthResult memory health = h.positionManager().health(borrower, id);
        uint256 debt = _debt();
        Outcome memory o = _run(debt, 1, true);
        assertEq(o.debtAfter, 0, "debt left");
        assertEq(o.repaid, debt, "charged other than the debt");
        // Under 1.02x the collateral can't cover the debt and the penalty: bad debt, no fee
        if (health.collateralUsdWad * 1e18 >= 1.02e18 * health.debtUsdWad) {
            assertGt(DustLooper(payable(lastLooper)).fees(), 0, "the protocol's fee was skipped");
        }
        h.checkAll();
    }

    function _ratio() internal view returns (uint256) {
        HealthResult memory health = h.positionManager().health(borrower, id);
        return health.collateralUsdWad * 1e18 / health.debtUsdWad;
    }

    /// @notice Between 1.02x and the penalty, a liquidation of the whole debt is left as offered: it clears the debt,
    ///         charges exactly it and the protocol's fee, and takes every unit but at most one (the penalty borne,
    ///         collateral over debt, rounds down: that unit stays with the borrower, owing nothing)
    function test_aWholeDebtLiquidationInThePenaltyBandClearsItAll() public {
        (, int256 answer,,,) = h.ethFeed().latestRoundData();
        uint256 price = uint256(answer);
        for (uint256 i; i < 3000 && _ratio() > 1.04e18; ++i) {
            price = _wethDebt() ? price * 1002 / 1000 : price * 998 / 1000;
            h.setEthPrice(price);
        }
        uint256 ratio = _ratio();
        if (ratio > 1.04e18 || ratio < 1.021e18) return; // the price bounds can't reach the band from this position
        uint256 units = h.positionManager().balanceOf(borrower, id);
        uint256 debt = _debt();
        Outcome memory o = _run(debt, 1, true);
        assertGe(o.seized + 1, units, "more than a unit left behind");
        assertEq(o.debtAfter, 0, "debt left");
        assertEq(o.repaid, debt, "charged other than the debt");
        assertGt(DustLooper(payable(lastLooper)).fees(), 0, "the protocol's fee was skipped");
        h.checkAll();
    }

    /// @notice The index a liquidation sizes its offer with is the one the market then accrues to
    function test_borrowIndexIsWhatAccrualLeaves() public {
        vm.warp(block.timestamp + 3 days);
        uint256 seen = _index();
        h.marketManager().accrueInterest(Currency.wrap(address(_asset())));
        assertEq(h.marketManager().getMarket(Currency.wrap(address(_asset()))).borrowIndex, seen, "index drifted");
        assertEq(_index(), seen, "the view moved once accrued");
    }

    /// @notice Whole principal survives the round trip: what `p` owes, rounded down, is worth `p` rounded up
    function testFuzz_wholePrincipalRoundTrip(uint256 principal, uint256 index) public pure {
        principal = bound(principal, 0, type(uint128).max);
        index = bound(index, 1e27, 1e33);
        uint256 owed = Market.toDebt(principal, index, Rounding.Down);
        assertEq(Market.toPrincipal(owed, index, Rounding.Up), principal, "round trip");
    }

    /// @notice Two thousand wei repayments outside any liquidation: each pays its wei, the debt never grows
    function test_twoThousandWeiRepayments() public {
        TriptychMarketManager mm = h.marketManager();
        address payer = makeAddr("payer");
        _asset().mint(payer, 1e6);
        uint256 debtBefore = _debt();
        vm.startPrank(payer);
        _asset().approve(address(mm), type(uint256).max);
        for (uint256 i; i < 2000; ++i) {
            mm.repay(borrower, id, Currency.wrap(address(_asset())), 1);
        }
        vm.stopPrank();
        assertEq(_asset().balanceOf(payer), 1e6 - 2000, "paid a wei each time");
        assertLe(_debt(), debtBefore, "the debt grew");
        h.checkAll();
    }
}

contract V3DustLiquidationTest is DustLiquidationTest {
    function _newHandler() internal override returns (LocalHandler) {
        return new V3Handler(true);
    }
}

contract V3UsdcToken0DustLiquidationTest is DustLiquidationTest {
    function _newHandler() internal override returns (LocalHandler) {
        return new V3Handler(false);
    }
}

contract V4NativeDustLiquidationTest is DustLiquidationTest {
    function _newHandler() internal override returns (LocalHandler) {
        return new V4Handler(true);
    }
}

contract V4Erc20DustLiquidationTest is DustLiquidationTest {
    function _newHandler() internal override returns (LocalHandler) {
        return new V4Handler(false);
    }
}

/// @notice The pool with the hooks the adapter now allows
contract V4HooksDustLiquidationTest is DustLiquidationTest {
    function _newHandler() internal override returns (LocalHandler) {
        return new V4HooksHandler(false);
    }
}

abstract contract WethDebt is DustLiquidationTest {
    function _wethDebt() internal pure override returns (bool) {
        return true;
    }
}

contract V3WethDustLiquidationTest is WethDebt {
    function _newHandler() internal override returns (LocalHandler) {
        return new V3Handler(false);
    }
}

contract V4WethDustLiquidationTest is WethDebt {
    function _newHandler() internal override returns (LocalHandler) {
        return new V4Handler(false);
    }
}

contract V4HooksWethDustLiquidationTest is WethDebt {
    function _newHandler() internal override returns (LocalHandler) {
        return new V4HooksHandler(false);
    }
}
