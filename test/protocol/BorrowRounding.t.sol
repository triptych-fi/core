// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {Market} from "../../src/libraries/Market.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {HubFixture} from "../utils/HubFixture.sol";

/**
 *  @dev Audit H-01's attack on borrow shares, in one lock: 400 dust debts on ids not opened, each repaid for its
 *       rounded-up wei to empty the market's debt while shares were left; then rounds of a 3-wei borrow (which
 *       minted 3 × every share while the market's debt was 0) each followed by repaying 3 dust debts to empty it
 *       again. Kept against the borrow index, which has no shares to inflate
 */
contract Inflater is IUnlockCallback {
    using Market for Market.State;

    TriptychPositionManager c;
    TriptychMarketManager b;
    address asset;
    uint256 id1;
    uint256 id2;
    uint256 public dustDebts;
    uint256 public rounds;

    constructor(TriptychPositionManager c_, TriptychMarketManager b_, address asset_) {
        (c, b, asset) = (c_, b_, asset_);
        MockERC20(asset_).approve(address(b_), type(uint256).max);
    }

    function setIds(uint256 a, uint256 z) external {
        (id1, id2) = (a, z);
    }

    function seed() external {
        c.borrow(address(this), id1, Currency.wrap(asset), 1e6, address(this));
    }

    function attack() external {
        c.unlock("");
    }

    function _borrow(uint256 id, uint256 amount) internal {
        c.borrow(address(this), id, Currency.wrap(asset), amount, address(this));
    }

    function _repay(uint256 id, uint256 amount) internal {
        b.repay(address(this), id, Currency.wrap(asset), amount);
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        uint256 lanes;
        uint256 f = 1_000_000;
        // Dust lanes: borrow 2, repay 2, a principal of 1 left
        for (uint256 i; i < 400; ++i) {
            _borrow(f + i, 2);
            if (b.debtOf(address(this), f + i, Currency.wrap(asset)) > 2) _repay(f + i, 2);
            if (b.principalOf(address(this), f + i, Currency.wrap(asset)) == 1) ++lanes;
        }
        dustDebts = lanes;
        _repay(id1, type(uint256).max);

        uint256 next = f;
        while (true) {
            uint256 target = b.principalOf(address(this), id1, Currency.wrap(asset)) < (1 << 117) ? id1 : id2;
            try c.borrow(address(this), target, Currency.wrap(asset), 3, address(this)) {}
            catch {
                break;
            }
            ++rounds;
            // Close dust lanes at 1 wei each until A is back to 0
            while (b.getMarket(Currency.wrap(asset)).totalBorrowAssets() > 0 && next < f + 400) {
                if (b.principalOf(address(this), next, Currency.wrap(asset)) > 0) {
                    _repay(next, type(uint256).max);
                }
                ++next;
            }
            if (next >= f + 400) break;
        }
        for (; next < f + 400; ++next) {
            if (b.principalOf(address(this), next, Currency.wrap(asset)) > 0) _repay(next, type(uint256).max);
        }
        return "";
    }
}

contract BorrowRoundingTest is HubFixture {
    using Market for Market.State;

    function _cash(MockERC20 token) internal view returns (uint256) {
        Market.State memory m = marketManager.getMarket(Currency.wrap(address(token)));
        return m.totalSupplyAssets - m.totalBorrowAssets();
    }

    /// @notice The attack makes its dust debts and gets nowhere: the market is owed its principal times the index,
    ///         so its debt is zero only once every principal is cleared, and no borrow is priced off a debt of zero.
    ///         Against borrow shares, before the H-01 fix, it ran 49 rounds, left 3.2e35 shares on a debt of 0, and
    ///         every later borrow reverted until someone repaid the attacker's 1 wei
    function test_dustDebtsCantEmptyTheMarketsDebt() public {
        Inflater x = new Inflater(positionManager, marketManager, address(weth));
        weth.mint(address(x), 1e18);
        uint256 a = _open(address(x), L / 1000);
        uint256 z = _open(address(x), L / 1000);
        x.setIds(a, z);
        x.seed();
        vm.warp(block.timestamp + 1 days);
        x.attack();

        assertEq(x.dustDebts(), 400, "400 debts of one unit of principal");
        assertEq(x.rounds(), 1, "no round after the first");
        Market.State memory m = marketManager.getMarket(Currency.wrap(address(weth)));
        assertEq(m.totalBorrowPrincipal, 3, "what the round borrowed, the dust repaid");
        assertEq(m.totalBorrowAssets(), 3, "owed its principal times the index");
        assertEq(weth.balanceOf(address(marketManager)), _cash(weth), "the books hold every wei");

        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, Currency.wrap(address(weth)), 1e15, ALICE);
        assertApproxEqAbs(
            marketManager.debtOf(ALICE, id, Currency.wrap(address(weth))), 1e15, 1, "priced by the index alone"
        );
    }

    /// @notice A debt is its principal times the index, rounded up; a payment clears the principal it covers, rounded
    ///         down. Whatever the rounding, the market's books move by exactly the tokens paid: lenders get the rest
    function test_repay_booksWhatThePrincipalWasWorth_lendersGetTheRest() public {
        _borrow(ALICE, address(weth), 1e18);
        vm.warp(block.timestamp + 1 days);
        uint256 dust = _open(ALICE, L / 1000);
        weth.mint(ALICE, 1e18);
        vm.startPrank(ALICE);
        weth.approve(address(marketManager), type(uint256).max);
        positionManager.borrow(ALICE, dust, Currency.wrap(address(weth)), 2, ALICE);
        assertEq(marketManager.principalOf(ALICE, dust, Currency.wrap(address(weth))), 2);
        assertEq(marketManager.debtOf(ALICE, dust, Currency.wrap(address(weth))), 3, "2 at an index over 1, rounded up");
        assertEq(weth.balanceOf(address(marketManager)), _cash(weth), "a borrow's rounding is the lenders'");

        uint256 cash = _cash(weth);
        marketManager.repay(ALICE, dust, Currency.wrap(address(weth)), 2);
        assertEq(marketManager.principalOf(ALICE, dust, Currency.wrap(address(weth))), 1, "2 wei cover 1 of principal");
        assertEq(marketManager.debtOf(ALICE, dust, Currency.wrap(address(weth))), 2);
        assertEq(_cash(weth), cash + 2, "the books take the 2 wei paid");

        uint256 paid = marketManager.repay(ALICE, dust, Currency.wrap(address(weth)), type(uint256).max);
        vm.stopPrank();
        assertEq(paid, 2);
        assertEq(marketManager.principalOf(ALICE, dust, Currency.wrap(address(weth))), 0);
        assertEq(_cash(weth), cash + 4);
        assertEq(weth.balanceOf(address(marketManager)), _cash(weth), "the books hold every wei");
    }

    /// @notice One borrower's repayments never move another's debt: each debt is its own principal times the index.
    ///         A wei under one unit of principal's worth clears nothing and goes to lenders (against borrow shares,
    ///         before 2026-11-21, each such wei moved debt onto every other borrower)
    function test_repay_roundingStaysWithTheRepayer() public {
        _borrow(ALICE, address(usdc), 100e6);
        uint256 dust = _open(BOB, L / 1000);
        vm.prank(BOB);
        positionManager.borrow(BOB, dust, Currency.wrap(address(usdc)), 200, BOB);
        vm.warp(block.timestamp + 1 days);
        marketManager.accrueInterest(Currency.wrap(address(usdc)));

        usdc.mint(BOB, 1e9);
        vm.startPrank(BOB);
        usdc.approve(address(marketManager), type(uint256).max);
        uint256 aliceDebt = marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc)));
        uint256 bobPrincipal = marketManager.principalOf(BOB, dust, Currency.wrap(address(usdc)));
        uint256 supplied = marketManager.getMarket(Currency.wrap(address(usdc))).totalSupplyAssets;
        for (uint256 i; i < 100; ++i) {
            marketManager.repay(BOB, dust, Currency.wrap(address(usdc)), 1);
        }
        assertEq(
            marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))),
            aliceDebt,
            "repay(1) moves nothing onto Alice"
        );
        assertEq(
            marketManager.principalOf(BOB, dust, Currency.wrap(address(usdc))), bobPrincipal, "a wei clears nothing"
        );
        assertEq(
            marketManager.getMarket(Currency.wrap(address(usdc))).totalSupplyAssets,
            supplied + 100,
            "the wei are the lenders'"
        );

        uint256 cash = _cash(usdc);
        uint256 bobDebt = marketManager.debtOf(BOB, dust, Currency.wrap(address(usdc)));
        marketManager.repay(BOB, dust, Currency.wrap(address(usdc)), 77);
        vm.stopPrank();

        assertEq(marketManager.principalOf(BOB, dust, Currency.wrap(address(usdc))), bobPrincipal - 76);
        assertEq(_cash(usdc), cash + 77, "the books take the 77 paid");
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), aliceDebt, "Alice's debt doesn't move");
        assertLe(
            bobDebt - marketManager.debtOf(BOB, dust, Currency.wrap(address(usdc))), 77, "the repayer pays the rounding"
        );
        assertEq(usdc.balanceOf(address(marketManager)), _cash(usdc), "the books hold every wei");
    }

    /// @notice The last borrower's repayment leaves no debt, and every lender, the reserve included, withdraws
    ///         everything
    function test_repay_theLastPrincipalLeavesNoDebt() public {
        _borrow(ALICE, address(usdc), 1000e6);
        vm.warp(block.timestamp + 1 hours);
        usdc.mint(ALICE, 1e9);
        vm.startPrank(ALICE);
        usdc.approve(address(marketManager), type(uint256).max);
        marketManager.repay(ALICE, id, Currency.wrap(address(usdc)), type(uint256).max);
        vm.stopPrank();

        Market.State memory m = marketManager.getMarket(Currency.wrap(address(usdc)));
        assertEq(m.totalBorrowPrincipal, 0);
        assertEq(m.totalBorrowAssets(), 0, "no debt without principal");

        uint256 lid = Currency.wrap(address(usdc)).toId();
        address dao = ITriptychFactory(marketManager.factory()).protocolReserves();
        uint256 lent = marketManager.balanceOf(BOB, lid);
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(address(usdc)), lent, BOB, BOB);
        marketManager.mintReserves(Currency.wrap(address(usdc)));
        uint256 reserve = marketManager.balanceOf(dao, lid);
        assertGt(reserve, 0, "the reserve earned a cut");
        vm.prank(dao);
        marketManager.redeem(Currency.wrap(address(usdc)), reserve, dao, dao);
        assertEq(
            usdc.balanceOf(address(marketManager)),
            marketManager.getMarket(Currency.wrap(address(usdc))).totalSupplyAssets
        );
    }
}
