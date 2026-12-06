// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {MockERC20, MockSwapRouter} from "../mocks/Mocks.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @dev Liquidates a list of debts in one lock, each in full, paying with tokens minted on the spot
contract ManyLiquidator is IUnlockCallback {
    struct Step {
        address borrower;
        uint256 id;
        address asset;
    }

    uint256[] public seized;
    uint256[] public repaid;
    uint256[] public fees;

    function run(ITriptychPositionManager positionManager, Step[] calldata steps) external {
        delete seized;
        delete repaid;
        delete fees;
        positionManager.unlock(abi.encode(steps));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        Step[] memory steps = abi.decode(data, (Step[]));
        ITriptychPositionManager positionManager = ITriptychPositionManager(msg.sender);
        address marketManager = address(positionManager.marketManager());
        for (uint256 i; i < steps.length; ++i) {
            Currency asset = Currency.wrap(steps[i].asset);
            (uint256 s, uint256 r, uint256 f) =
                positionManager.liquidate(steps[i].borrower, steps[i].id, asset, type(uint256).max, address(this));
            seized.push(s);
            repaid.push(r);
            fees.push(f);
            MockERC20(steps[i].asset).mint(address(this), r + f);
            MockERC20(steps[i].asset).approve(marketManager, r + f);
            positionManager.settle(asset, r + f);
        }
        return "";
    }
}

/// @notice A position liquidated in a lock can have its other debt liquidated in the same lock, even when the first
///         liquidation left it healthy
contract LiquidateBothDebtsTest is HubFixture {
    using RouterPlan for RouterPlan.Plan;

    uint256 constant WETH_DEBT = 2.5e18;
    uint256 constant USDC_DEBT = 500e6;
    uint256 constant PENALTY = 1.05e18;

    ManyLiquidator liquidator;

    function setUp() public override {
        super.setUp();
        riskConfig.setLiquidationFee(address(adapter), 0);
        liquidator = new ManyLiquidator();

        // Alice owes mostly WETH. ETH rises from $2,000 to $5,000: the collateral (~$14,142) is under the stressed
        // debt ($12,500 of WETH and $500 of USDC), and repaying the WETH alone leaves ~$1,017 behind $500
        _borrow(ALICE, address(weth), WETH_DEBT);
        _borrow(ALICE, address(usdc), USDC_DEBT);
        ethFeed.set(5000e8, block.timestamp);
        assertLt(positionManager.health(ALICE, id).minSurplusUsdWad, 0, "liquidatable");
    }

    function _step(address borrower, uint256 positionId, address asset)
        internal
        pure
        returns (ManyLiquidator.Step memory)
    {
        return ManyLiquidator.Step({borrower: borrower, id: positionId, asset: asset});
    }

    function _wethThenUsdc() internal view returns (ManyLiquidator.Step[] memory steps) {
        steps = new ManyLiquidator.Step[](2);
        steps[0] = _step(ALICE, id, address(weth));
        steps[1] = _step(ALICE, id, address(usdc));
    }

    function _one(address borrower, uint256 positionId, address asset)
        internal
        pure
        returns (ManyLiquidator.Step[] memory steps)
    {
        steps = new ManyLiquidator.Step[](1);
        steps[0] = _step(borrower, positionId, asset);
    }

    /// @dev The health and units the first liquidation leaves, read in a snapshot
    function _afterTheFirst() internal returns (HealthResult memory health, uint256 units) {
        uint256 snapshot = vm.snapshotState();
        liquidator.run(positionManager, _one(ALICE, id, address(weth)));
        health = positionManager.health(ALICE, id);
        units = positionManager.balanceOf(ALICE, id);
        vm.revertToState(snapshot);
    }

    function test_bothDebts_theSecondFollowsOnceTheFirstRestoredHealth() public {
        (HealthResult memory left, uint256 unitsLeft) = _afterTheFirst();
        assertGe(left.minSurplusUsdWad, 0, "the first liquidation alone leaves the position healthy");

        liquidator.run(positionManager, _wethThenUsdc());

        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(weth))), 0, "WETH repaid");
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 0, "USDC repaid");
        assertEq(liquidator.repaid(1), USDC_DEBT, "the whole second debt");

        // The second seize is the repayment plus the penalty, valued as the first liquidation left the position
        uint256 seizedUsd = FixedPointMathLib.fullMulDiv(left.collateralUsdWad, liquidator.seized(1), unitsLeft);
        assertApproxEqRel(seizedUsd, 500e18 * PENALTY / 1e18, 1e12, "repayment x penalty");

        uint256 kept = positionManager.balanceOf(ALICE, id);
        assertEq(kept, L - liquidator.seized(0) - liquidator.seized(1), "Alice keeps the rest");
        assertGt(kept, 0);
        assertEq(positionManager.balanceOf(address(liquidator), id), L - kept, "the liquidator holds what was seized");
        _assertSupplyMatchesAdapter(id);
    }

    /// @dev Either debt first: the order doesn't decide whether both can be repaid
    function test_bothDebts_inEitherOrder() public {
        ManyLiquidator.Step[] memory steps = new ManyLiquidator.Step[](2);
        steps[0] = _step(ALICE, id, address(usdc));
        steps[1] = _step(ALICE, id, address(weth));
        liquidator.run(positionManager, steps);

        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(weth))), 0);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 0);
        assertGt(positionManager.balanceOf(ALICE, id), 0);
    }

    /// @dev The mark lasts one lock: a later lock, even in the same transaction, checks health again
    function test_bothDebts_aLaterLockChecksHealthAgain() public {
        liquidator.run(positionManager, _one(ALICE, id, address(weth)));
        assertGe(positionManager.health(ALICE, id).minSurplusUsdWad, 0, "healthy after the first");

        vm.expectRevert(ITriptychPositionManager.NotLiquidatable.selector);
        liquidator.run(positionManager, _one(ALICE, id, address(usdc)));

        // Nor does another liquidator's lock inherit it
        ManyLiquidator other = new ManyLiquidator();
        vm.expectRevert(ITriptychPositionManager.NotLiquidatable.selector);
        other.run(positionManager, _one(ALICE, id, address(usdc)));

        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), USDC_DEBT, "the second debt stays");
    }

    /// @dev A healthy position is never the first: nothing marks it
    function test_bothDebts_aHealthyPositionStillReverts() public {
        ethFeed.set(2000e8, block.timestamp);
        assertGe(positionManager.health(ALICE, id).minSurplusUsdWad, 0);

        vm.expectRevert(ITriptychPositionManager.NotLiquidatable.selector);
        liquidator.run(positionManager, _wethThenUsdc());
    }

    /// @dev The mark is one position's: the same borrower's other position and another borrower's stay protected
    function test_bothDebts_onlyTheLiquidatedPositionIsMarked() public {
        uint256 aliceOther = _open(ALICE, L);
        vm.prank(ALICE);
        positionManager.borrow(ALICE, aliceOther, Currency.wrap(address(usdc)), USDC_DEBT, ALICE);
        uint256 carols = _open(CAROL, L);
        vm.prank(CAROL);
        positionManager.borrow(CAROL, carols, Currency.wrap(address(usdc)), USDC_DEBT, CAROL);
        assertGe(positionManager.health(ALICE, aliceOther).minSurplusUsdWad, 0);
        assertGe(positionManager.health(CAROL, carols).minSurplusUsdWad, 0);

        ManyLiquidator.Step[] memory steps = new ManyLiquidator.Step[](2);
        steps[0] = _step(ALICE, id, address(weth));
        steps[1] = _step(ALICE, aliceOther, address(usdc));
        vm.expectRevert(ITriptychPositionManager.NotLiquidatable.selector);
        liquidator.run(positionManager, steps);

        steps[1] = _step(CAROL, carols, address(usdc));
        vm.expectRevert(ITriptychPositionManager.NotLiquidatable.selector);
        liquidator.run(positionManager, steps);

        // Carol holds no units of Alice's position: its mark is Alice's alone
        steps[1] = _step(CAROL, id, address(usdc));
        vm.expectRevert(ITriptychPositionManager.NotLiquidatable.selector);
        liquidator.run(positionManager, steps);
    }

    /// @dev The second liquidation pays the protocol's share of its bonus like any other
    function test_bothDebts_theSecondPaysTheLiquidationFee() public {
        riskConfig.setLiquidationFee(address(adapter), 0.1e18);
        liquidator.run(positionManager, _wethThenUsdc());

        assertGt(liquidator.fees(0), 0, "fee on the first");
        // 10% of the 5% bonus on 500 USDC
        assertApproxEqAbs(liquidator.fees(1), 2.5e6, 10, "fee on the second");
    }

    /// @dev Two LIQUIDATE actions in one `execute`, settled after the last
    function test_router_liquidatesBothDebtsInOneCall() public {
        MockSwapRouter triptychRouter = new MockSwapRouter(positionManager.adapterAt(0), address(weth), address(0));
        weth.mint(CAROL, WETH_DEBT);
        usdc.mint(CAROL, USDC_DEBT);
        vm.startPrank(CAROL);
        weth.approve(address(triptychRouter), WETH_DEBT);
        usdc.approve(address(triptychRouter), USDC_DEBT);

        RouterPlan.Plan memory p;
        p = p.pull(address(weth), WETH_DEBT);
        p = p.pull(address(usdc), USDC_DEBT);
        p = p.liquidate(ALICE, id, address(weth), type(uint256).max);
        p = p.liquidate(ALICE, id, address(usdc), type(uint256).max);
        triptychRouter.execute(p.actions, p.params, block.timestamp, false);
        vm.stopPrank();

        assertFalse(marketManager.hasDebt(ALICE, id), "both debts repaid");
        assertEq(positionManager.balanceOf(CAROL, id) + positionManager.balanceOf(ALICE, id), L, "seized to the caller");
        assertGt(positionManager.balanceOf(ALICE, id), 0, "Alice keeps the rest");
        assertEq(
            weth.balanceOf(address(triptychRouter)) + usdc.balanceOf(address(triptychRouter)), 0, "router holds nothing"
        );
    }
}
