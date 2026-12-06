// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @dev Runs (target, calldata) pairs inside one lock, reverting with the first failure's data
contract LockScript is IUnlockCallback {
    struct Call {
        address target;
        bytes data;
    }

    ITriptychPositionManager immutable positionManager;

    constructor(ITriptychPositionManager positionManager_) {
        positionManager = positionManager_;
    }

    function run(Call[] memory calls) external {
        positionManager.unlock(abi.encode(calls));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        Call[] memory calls = abi.decode(data, (Call[]));
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        return "";
    }
}

/// @dev Another contract opening a position inside the same lock (a callback the locker's code reached)
contract Outsider {
    function open(ITriptychPositionManager positionManager, bytes calldata data, address to) external {
        positionManager.open(positionManager.adapterAt(0), to, address(this), data);
    }
}

/**
 *  @notice Borrowing before the position exists (decided 2026-10-15, replacing reserve and fund): inside a lock an
 *          account borrows against `nextPositionId()`, then `open` creates that id, so a leveraged open mints once.
 *          Nothing is reserved: the end-of-lock health check fails unless the id was opened and the borrower holds
 *          its units.
 */
contract BorrowBeforeOpenTest is HubFixture {
    LockScript script;

    function setUp() public override {
        super.setUp();
        script = new LockScript(positionManager);
        vm.prank(ALICE);
        positionManager.setOperator(address(script), true);
    }

    /*  ================================================
                            Helpers
        ================================================  */

    function _mintData(uint128 liquidity) internal view returns (bytes memory) {
        return abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, liquidity);
    }

    function _call(bytes memory data) internal view returns (LockScript.Call memory) {
        return LockScript.Call(address(positionManager), data);
    }

    function _borrowCall(uint256 positionId, uint256 amount) internal view returns (LockScript.Call memory) {
        return
            _call(
                abi.encodeCall(positionManager.borrow, (ALICE, positionId, Currency.wrap(address(usdc)), amount, ALICE))
            );
    }

    function _openCall(uint128 liquidity, address to) internal view returns (LockScript.Call memory) {
        return
            _call(abi.encodeCall(positionManager.open, (address(adapter), to, address(script), _mintData(liquidity))));
    }

    function _run(LockScript.Call[] memory calls) internal {
        script.run(calls);
    }

    /*  ================================================
                             Tests
        ================================================  */

    /// @dev A leveraged open in one mint: borrow against the next id, then open it with margin and loan
    function test_borrowBeforeOpen_opensWithOneMint() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        uint256 amount = _usdcFor(0.5e18);
        LockScript.Call[] memory calls = new LockScript.Call[](2);
        calls[0] = _borrowCall(next, amount);
        calls[1] = _openCall(L, ALICE);
        _run(calls);

        assertEq(positionManager.nextPositionId(address(adapter)), next + 1, "one new position");
        assertEq(positionManager.balanceOf(ALICE, next), L);
        assertEq(marketManager.debtOf(ALICE, next, Currency.wrap(address(usdc))), amount);
        assertFalse(positionManager.health(ALICE, next).minSurplusUsdWad < 0);
        _assertSupplyMatchesAdapter(next);
    }

    /// @dev The end-of-lock check still runs: an open too small for the debt reverts like a borrow without collateral
    function test_borrowBeforeOpen_stillCheckedWhenTheLockEnds() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        LockScript.Call[] memory calls = new LockScript.Call[](2);
        calls[0] = _borrowCall(next, _usdcFor(0.9e18)); // 0.9x of an L position
        calls[1] = _openCall(L / 2, ALICE); // only half of it
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        _run(calls);
    }

    /// @dev Debt never outlives the lock without its position: a borrow against an id nobody opens reverts the lock
    function test_borrowWithoutOpenRevertsTheLock() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        LockScript.Call[] memory calls = new LockScript.Call[](1);
        calls[0] = _borrowCall(next, _usdcFor(0.1e18));
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, next));
        _run(calls);
    }

    /// @dev The units, not the id, back the debt: opened to someone else, the borrower holds none and the lock reverts
    function test_openedForAnotherAccountRevertsTheLock() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        LockScript.Call[] memory calls = new LockScript.Call[](2);
        calls[0] = _borrowCall(next, _usdcFor(0.1e18));
        calls[1] = _openCall(L, BOB);
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        _run(calls);
    }

    /// @dev Nothing to front-run: if something else opens the id first (only possible inside the locker's own lock),
    ///      the locker's open gets the next one, its debt has no units behind it, and only its own lock reverts
    function test_anotherOpenFirstOnlyFailsTheLockersOwnLock() public {
        Outsider outsider = new Outsider();
        uint256 next = positionManager.nextPositionId(address(adapter));
        LockScript.Call[] memory calls = new LockScript.Call[](3);
        calls[0] = _borrowCall(next, _usdcFor(0.1e18));
        calls[1] =
            LockScript.Call(address(outsider), abi.encodeCall(Outsider.open, (positionManager, _mintData(L), BOB)));
        calls[2] = _openCall(L, ALICE); // gets next + 1
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        _run(calls);
        assertEq(positionManager.nextPositionId(address(adapter)), next, "nothing happened");
    }

    /// @dev Outside a lock the position must exist: there is no check to come
    function test_noBorrowAgainstAnUnopenedIdOutsideALock() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, next));
        positionManager.borrow(ALICE, next, Currency.wrap(address(usdc)), 1e6, ALICE);
    }

    /// @dev Ids stay sequential and are never reused: a borrow takes none, only an open does
    function test_idsStaySequential() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        LockScript.Call[] memory calls = new LockScript.Call[](3);
        calls[0] = _borrowCall(next, _usdcFor(0.1e18));
        calls[1] = _openCall(L, ALICE);
        calls[2] = _openCall(L, ALICE); // a second, plain open
        _run(calls);
        assertEq(positionManager.nextPositionId(address(adapter)), next + 2);
    }

    /// @dev An id with a debt waiting for its end-of-lock check can't be liquidated in the meantime
    function test_unopenedIdCantBeLiquidated() public {
        uint256 next = positionManager.nextPositionId(address(adapter));
        LockScript.Call[] memory calls = new LockScript.Call[](2);
        calls[0] = _borrowCall(next, _usdcFor(0.1e18));
        calls[1] = _call(
            abi.encodeCall(
                positionManager.liquidate, (ALICE, next, Currency.wrap(address(usdc)), type(uint256).max, BOB)
            )
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.CheckPending.selector, ALICE, next));
        _run(calls);
    }
}
