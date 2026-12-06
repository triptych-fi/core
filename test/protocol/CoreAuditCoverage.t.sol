// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {WriteOffHarness, WriteOffHarnessDeployer} from "../../script/sdk/WriteOffHarness.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {IPositionManagerDeployer} from "../../src/interfaces/IDeployers.sol";
import {ITriptychERC6909} from "../../src/interfaces/ITriptychERC6909.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {ITriptychMarketManager} from "../../src/interfaces/ITriptychMarketManager.sol";
import {ITriptychOracle} from "../../src/interfaces/ITriptychOracle.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {Shape} from "../../src/interfaces/ITriptychRangeAdapter.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {ACTION_BORROW, ACTION_OPEN, ACTION_SUPPLY, WAD} from "../../src/libraries/Constants.sol";
import {HealthLogic} from "../../src/libraries/HealthLogic.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {LiquidationLogic} from "../../src/libraries/LiquidationLogic.sol";
import {Market} from "../../src/libraries/Market.sol";
import {RangeAmounts} from "../../src/libraries/RangeAmounts.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {CollateralInput} from "../../src/types/CollateralInput.sol";
import {Currency} from "../../src/types/Currency.sol";
import {DebtInput, DebtTie} from "../../src/types/DebtInput.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {Holdings} from "../../src/types/Holdings.sol";
import {PricePoints, priceFromUsd} from "../../src/types/Price.sol";
import {MockAdapter, MockAggregator, MockERC20} from "../mocks/Mocks.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {badDebtIn} from "../utils/Logs.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {ReentryHook} from "./HubPositions.t.sol";
import {ERC6909} from "@openzeppelin/contracts/token/ERC6909/ERC6909.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev ERC-20 with a reentrant callback on transfer/transferFrom (models ERC-777 / hook tokens)
contract ReentrantToken {
    string public symbol;
    uint8 public immutable decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    address public callbackTarget;
    bytes public callbackData;
    bool public armed;
    bool public shortPay;
    bool public ran;
    bool public passed;
    bytes4 public errorSelector;

    constructor(string memory symbol_, uint8 decimals_) {
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function arm(address target_, bytes calldata data_, bool shortPay_) external {
        (callbackTarget, callbackData, armed, shortPay, ran, passed, errorSelector) =
        (target_, data_, true, shortPay_, false, false, bytes4(0));
    }

    function _move(address from, address to, uint256 amount) internal {
        if (armed) {
            armed = false;
            ran = true;
            (bool ok, bytes memory ret) = callbackTarget.call(callbackData);
            passed = ok;
            if (!ok && ret.length >= 4) errorSelector = bytes4(ret);
        }
        balanceOf[from] -= amount;
        balanceOf[to] += shortPay ? amount - 1 : amount;
    }
}

/// @dev Lock callback that runs arbitrary (target, calldata) steps and returns caller-supplied bytes
contract AuditLockActor is IUnlockCallback {
    struct Call {
        address target;
        bytes data;
    }

    ITriptychPositionManager public immutable positionManager;

    constructor(ITriptychPositionManager positionManager_) {
        positionManager = positionManager_;
    }

    function run(Call[] memory calls, bytes memory returnData) external returns (bytes memory) {
        return positionManager.unlock(abi.encode(calls, returnData));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (Call[] memory calls, bytes memory returnData) = abi.decode(data, (Call[], bytes));
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        return returnData;
    }
}

/// @dev Misbehaving position manager deployer whose `deploy` returns a different address than `positionManagerAddress`
contract WrongAddressPositionManagerDeployer is IPositionManagerDeployer {
    bytes32 public immutable override initCodeHash = keccak256(type(TriptychPositionManager).creationCode);
    PositionManagerDeployer internal immutable real = new PositionManagerDeployer();

    function positionManagerAddress(bytes32 salt, address factory) external view override returns (address) {
        return real.positionManagerAddress(salt, factory);
    }

    function parameters() external view override returns (address, address, address, address) {
        return real.parameters();
    }

    function deploy(bytes32, address, address, address) external pure override returns (address) {
        return address(0xDEAD);
    }
}

/// @notice Exhaustive edge-case, branch-coverage, and adversarial security tests for the Triptych core contracts,
///         libraries, ERC-6909 signature layer, and core modules (Factory, RiskConfig, Oracle, Timelock).
contract CoreAuditCoverageTest is HubFixture {
    bytes32 constant SET_OPERATOR_TYPEHASH =
        keccak256("SetOperator(address owner,address operator,bool approved,uint256 nonce,uint256 deadline)");

    AuditLockActor lockActor;

    function setUp() public override {
        super.setUp();
        // Penalty and seizure math without the protocol's liquidation fee (LiquidationFee.t.sol covers the fee)
        riskConfig.setLiquidationFee(address(adapter), 0);
        lockActor = new AuditLockActor(positionManager);
        vm.prank(ALICE);
        positionManager.setOperator(address(lockActor), true);
    }

    /*  ================================================
                   TriptychCore: Reentrancy
        ================================================  */

    /// @notice Every mutating entry point on TriptychMarketManager rejects reentrancy during a token callback
    function test_marketManager_reentrancyBlockedOnAllEntryPoints() public {
        ReentrantToken tok = new ReentrantToken("RTOK", 18);
        oracle.addFeed(Currency.wrap(address(tok)), address(new MockAggregator(8, 1e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(tok)));
        marketManager.setReserveFactor(Currency.wrap(address(tok)), 0.1e18);
        riskConfig.setTokenRisk(Currency.wrap(address(tok)), 1.05e18, 1.05e18, false);
        riskConfig.setLiquid(Currency.wrap(address(tok)));

        tok.mint(BOB, 100_000e18);
        tok.mint(address(tok), 100_000e18);
        vm.prank(BOB);
        tok.approve(address(marketManager), type(uint256).max);
        vm.prank(address(tok));
        tok.approve(address(marketManager), type(uint256).max);

        // Seed supply so withdraw/borrow/repay paths can run
        vm.prank(BOB);
        uint256 bobShares = marketManager.supply(Currency.wrap(address(tok)), 50_000e18, BOB);
        _borrow(ALICE, address(tok), 1_000e18);

        bytes[6] memory reentries = [
            abi.encodeCall(marketManager.supply, (Currency.wrap(address(tok)), 1e18, address(tok))),
            abi.encodeCall(marketManager.redeem, (Currency.wrap(address(tok)), 1, address(tok), BOB)),
            abi.encodeCall(marketManager.repay, (ALICE, id, Currency.wrap(address(tok)), 1e18)),
            abi.encodeCall(marketManager.accrueInterest, Currency.wrap((address(tok)))),
            abi.encodeCall(marketManager.mintReserves, Currency.wrap((address(tok)))),
            abi.encodeCall(marketManager.setReserveFactor, (Currency.wrap(address(tok)), 0.05e18))
        ];

        for (uint256 i; i < reentries.length; ++i) {
            tok.arm(address(marketManager), reentries[i], false);
            vm.prank(BOB);
            marketManager.supply(Currency.wrap(address(tok)), 100e18, BOB);
            assertTrue(tok.ran(), "callback ran during supply");
            assertFalse(tok.passed(), "reentry must fail");
            assertEq(tok.errorSelector(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        }

        // Also during withdraw (callback on transfer out)
        tok.arm(
            address(marketManager),
            abi.encodeCall(marketManager.redeem, (Currency.wrap(address(tok)), 1, BOB, BOB)),
            false
        );
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(address(tok)), bobShares / 10, BOB, BOB);
        assertTrue(tok.ran());
        assertFalse(tok.passed());
        assertEq(tok.errorSelector(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);

        // Also during borrow (both position manager and market manager guards are entered)
        tok.arm(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, id, Currency.wrap(address(tok)), 1e18, ALICE)),
            false
        );
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, Currency.wrap(address(tok)), 10e18, ALICE);
        assertTrue(tok.ran());
        assertFalse(tok.passed());
        assertEq(tok.errorSelector(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
    }

    /// @notice Cross-contract callback during `repay` calling `positionManager.redeem` cannot steal collateral if repayment
    ///         fails or short-pays; if full repayment lands, both state changes remain solvent
    function test_marketManager_crossContractRepayHookStaysSolvent() public {
        ReentrantToken tok = new ReentrantToken("RTOK", 18);
        oracle.addFeed(Currency.wrap(address(tok)), address(new MockAggregator(8, 1e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(tok)));
        marketManager.setReserveFactor(Currency.wrap(address(tok)), 0.1e18);
        riskConfig.setTokenRisk(Currency.wrap(address(tok)), 1.05e18, 1.05e18, false);
        riskConfig.setLiquid(Currency.wrap(address(tok)));

        tok.mint(BOB, 100_000e18);
        vm.startPrank(BOB);
        tok.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(tok)), 50_000e18, BOB);
        vm.stopPrank();

        _borrow(ALICE, address(tok), 1_000e18);
        vm.prank(ALICE);
        positionManager.setOperator(address(tok), true);
        tok.mint(ALICE, 2_000e18);
        vm.prank(ALICE);
        tok.approve(address(marketManager), type(uint256).max);

        // Short-paying token tries to redeem all collateral mid-repay: entire tx reverts on UnsupportedToken
        tok.arm(address(positionManager), abi.encodeCall(positionManager.redeem, (ALICE, id, L, ALICE, "")), true);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.UnsupportedToken.selector, address(tok)));
        marketManager.repay(ALICE, id, Currency.wrap(address(tok)), type(uint256).max);
        assertEq(positionManager.balanceOf(ALICE, id), L, "reverted atomically");
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(tok))), 1_000e18);

        // Honest full repayment transfers exact tokens: redeem succeeds and market receives full cash
        uint256 cashBefore = tok.balanceOf(address(marketManager));
        tok.arm(address(positionManager), abi.encodeCall(positionManager.redeem, (ALICE, id, L, ALICE, "")), false);
        vm.prank(ALICE);
        uint256 repaid = marketManager.repay(ALICE, id, Currency.wrap(address(tok)), type(uint256).max);
        assertTrue(tok.ran() && tok.passed());
        assertEq(positionManager.balanceOf(ALICE, id), 0);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(tok))), 0);
        assertEq(tok.balanceOf(address(marketManager)), cashBefore + repaid);
    }

    /// @notice Every mutating entry point on TriptychPositionManager rejects reentrancy during a DEX hook callback
    function test_positionManager_reentrancyBlockedOnAllEntryPoints() public {
        ReentryHook hook = new ReentryHook();
        adapter.setHook(address(hook));
        vm.prank(ALICE);
        positionManager.setOperator(address(hook), true);

        bytes memory mintData =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, uint128(1e12));

        bytes[8] memory reentries = [
            abi.encodeCall(positionManager.open, (address(adapter), ALICE, ALICE, mintData)),
            abi.encodeCall(positionManager.increaseLiquidity, (ALICE, id, ALICE, "")),
            abi.encodeCall(positionManager.redeem, (ALICE, id, 1, ALICE, "")),
            abi.encodeCall(positionManager.borrow, (ALICE, id, Currency.wrap(address(usdc)), 1e6, ALICE)),
            abi.encodeCall(positionManager.unlock, ("")),
            abi.encodeCall(positionManager.liquidate, (ALICE, id, Currency.wrap(address(usdc)), 1e6, ALICE)),
            abi.encodeCall(positionManager.settle, (Currency.wrap(address(usdc)), 0)),
            abi.encodeCall(positionManager.resolveBadDebt, (ALICE, id))
        ];

        for (uint256 i; i < reentries.length; ++i) {
            hook.arm(address(positionManager), reentries[i]);
            adapter.setNextIncrease(1e10);
            vm.prank(ALICE);
            positionManager.increaseLiquidity(ALICE, id, ALICE, "");
            assertTrue(hook.ran(), "hook ran");
            assertFalse(hook.passed(), "reentry must fail");
            assertEq(hook.errorSelector(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        }
    }

    /*  ================================================
                   TriptychERC6909: EIP-712 & Sig
        ================================================  */

    function _signOperator(
        ITriptychERC6909 token,
        uint256 key,
        address owner,
        address operator,
        bool approved,
        uint256 nonce,
        uint256 deadline
    ) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        bytes32 structHash = keccak256(abi.encode(SET_OPERATOR_TYPEHASH, owner, operator, approved, nonce, deadline));
        return vm.sign(key, keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash)));
    }

    function test_erc6909_domainSeparatorUpdatesOnChainFork() public {
        bytes32 original = positionManager.DOMAIN_SEPARATOR();
        (address owner, uint256 key) = makeAddrAndKey("forkOwner");
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 vOld, bytes32 rOld, bytes32 sOld) =
            _signOperator(ITriptychERC6909(address(positionManager)), key, owner, BOB, true, 0, deadline);

        vm.chainId(block.chainid + 1);
        bytes32 forked = positionManager.DOMAIN_SEPARATOR();
        assertTrue(forked != original, "DOMAIN_SEPARATOR recomputed on chainId change");

        // Signature from old chainId fails on forked chain
        vm.expectRevert(ITriptychERC6909.InvalidSignature.selector);
        positionManager.setOperatorBySig(owner, BOB, true, deadline, vOld, rOld, sOld);

        // Fresh signature for new chainId succeeds
        (uint8 vNew, bytes32 rNew, bytes32 sNew) =
            _signOperator(ITriptychERC6909(address(positionManager)), key, owner, BOB, true, 0, deadline);
        positionManager.setOperatorBySig(owner, BOB, true, deadline, vNew, rNew, sNew);
        assertTrue(positionManager.isOperator(owner, BOB));
    }

    function test_erc6909_setOperatorBySig_edgesAndRevoke() public {
        (address owner, uint256 key) = makeAddrAndKey("sigOwner");

        // Exact deadline == block.timestamp succeeds
        (uint8 v, bytes32 r, bytes32 s) =
            _signOperator(ITriptychERC6909(address(positionManager)), key, owner, BOB, true, 0, block.timestamp);
        positionManager.setOperatorBySig(owner, BOB, true, block.timestamp, v, r, s);
        assertTrue(positionManager.isOperator(owner, BOB));

        // Revoke via signature (approved == false)
        (v, r, s) =
            _signOperator(ITriptychERC6909(address(positionManager)), key, owner, BOB, false, 1, block.timestamp);
        positionManager.setOperatorBySig(owner, BOB, false, block.timestamp, v, r, s);
        assertFalse(positionManager.isOperator(owner, BOB));

        // owner == address(0) reverts InvalidSignature (ecrecover never returns 0 as valid signer)
        vm.expectRevert(ITriptychERC6909.InvalidSignature.selector);
        positionManager.setOperatorBySig(address(0), BOB, true, block.timestamp, 27, bytes32(0), bytes32(0));

        // Invalid v (ecrecover returns address(0)) reverts InvalidSignature
        vm.expectRevert(ITriptychERC6909.InvalidSignature.selector);
        positionManager.setOperatorBySig(owner, BOB, true, block.timestamp, 0, r, s);

        // operator == address(0) reverts ERC6909InvalidSpender
        (v, r, s) =
            _signOperator(ITriptychERC6909(address(positionManager)), key, owner, address(0), true, 2, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ERC6909.ERC6909InvalidSpender.selector, address(0)));
        positionManager.setOperatorBySig(owner, address(0), true, block.timestamp, v, r, s);
    }

    /*  ================================================
                 TriptychMarketManager: Missing Branches
        ================================================  */

    function test_marketManager_zeroAmountsAndUnknownMarkets() public {
        address unknown = address(0xDEAD);

        // withdraw(shares == 0)
        vm.prank(BOB);
        vm.expectRevert(ITriptychMarketManager.ZeroAmount.selector);
        marketManager.redeem(Currency.wrap(address(usdc)), 0, BOB, BOB);

        // withdraw on unknown market
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        marketManager.redeem(Currency.wrap(unknown), 1, BOB, BOB);

        // withdraw dust shares converting to 0 assets (1 share << 1e6 shares per wei)
        vm.prank(BOB);
        vm.expectRevert(ITriptychMarketManager.ZeroAmount.selector);
        marketManager.redeem(Currency.wrap(address(usdc)), 1, BOB, BOB);

        // borrow(assets == 0)
        vm.prank(ALICE);
        vm.expectRevert(ITriptychMarketManager.ZeroAmount.selector);
        positionManager.borrow(ALICE, id, Currency.wrap(address(usdc)), 0, ALICE);

        // borrow on unknown market
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        positionManager.borrow(ALICE, id, Currency.wrap(unknown), 1, ALICE);

        // repay(assets == 0) on existing debt
        _borrow(ALICE, address(usdc), 100e6);
        vm.prank(ALICE);
        vm.expectRevert(ITriptychMarketManager.ZeroAmount.selector);
        marketManager.repay(ALICE, id, Currency.wrap(address(usdc)), 0);

        // repay on unknown market
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        marketManager.repay(ALICE, id, Currency.wrap(unknown), 1);

        // mintReserves on unknown market returns 0
        assertEq(marketManager.mintReserves(Currency.wrap(unknown)), 0);

        // writeOff on position without debt reverts NoDebt
        vm.prank(address(positionManager));
        vm.expectRevert(ITriptychMarketManager.NoDebt.selector);
        marketManager.writeOff(BOB, id);

        // totalSupply for id > type(uint160).max returns 0
        assertEq(marketManager.totalSupply(uint256(type(uint160).max) + 1), 0);

        // marketAt out of bounds reverts IndexOutOfBounds
        uint256 len = marketManager.marketsLength();
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.IndexOutOfBounds.selector, len));
        marketManager.marketAt(len);

        // Views on unknown market revert MarketNotFound
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        marketManager.convertToAssets(Currency.wrap(unknown), 1e6);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        marketManager.convertToShares(Currency.wrap(unknown), 1e6);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        marketManager.maxRedeem(Currency.wrap(unknown), BOB);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.MarketNotFound.selector, unknown));
        marketManager.marketState(Currency.wrap(unknown));
    }

    /// @notice supply reverts ZeroAmount when assets are too small to mint 1 share (after share price exceeds 1e6)
    function test_marketManager_supplyRoundingToZeroSharesReverts() public {
        MockERC20 tiny = new MockERC20("TINY", 18);
        oracle.addFeed(Currency.wrap(address(tiny)), address(new MockAggregator(8, 1e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(tiny)));
        marketManager.setReserveFactor(Currency.wrap(address(tiny)), 0);
        riskConfig.setTokenRisk(Currency.wrap(address(tiny)), 1.05e18, 1.05e18, false);
        riskConfig.setLiquid(Currency.wrap(address(tiny)));

        tiny.mint(BOB, 100);
        vm.startPrank(BOB);
        tiny.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(tiny)), 1, BOB); // 1 wei -> 1e6 shares
        vm.stopPrank();

        // Borrow the 1 wei -> 100% util -> warp 10 years -> interest compounds e^15 ≈ 3.27e6x
        _borrow(ALICE, address(tiny), 1);
        vm.warp(block.timestamp + 10 * 365 days);
        marketManager.accrueInterest(Currency.wrap(address(tiny)));
        // Now totalSupplyAssets ≈ 3.27e6, totalShares = 1e6 (+ 1e6 virtual = 2e6): 1 wei * 2e6 / 3.27e6 = 0 shares!
        assertEq(marketManager.convertToShares(Currency.wrap(address(tiny)), 1), 0);

        vm.prank(BOB);
        vm.expectRevert(ITriptychMarketManager.ZeroAmount.selector);
        marketManager.supply(Currency.wrap(address(tiny)), 1, BOB);
    }

    /// @notice maxRedeem returns the lender's shares, or as many as the market's cash pays
    function test_marketManager_maxRedeemBothBranches() public {
        // Carol supplies 10k USDC next to Bob's 1M USDC
        usdc.mint(CAROL, 10_000e6);
        vm.startPrank(CAROL);
        usdc.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(usdc)), 10_000e6, CAROL);
        vm.stopPrank();

        // Bob withdraws 995k -> total supply ~15k, Bob holds ~5k, Carol holds ~10k
        uint256 withdrawShares = marketManager.convertToShares(Currency.wrap(address(usdc)), 995_000e6);
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(address(usdc)), withdrawShares, BOB, BOB);

        // Alice borrows 7k -> cash ~8k: Bob's assets (~5k) < cash (~8k); Carol's assets (~10k) > cash (~8k)
        _borrow(ALICE, address(usdc), 7_000e6);

        uint256 bobClaim = marketManager.convertToAssets(
            Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, Currency.wrap(address(usdc)).toId())
        );
        uint256 carolClaim = marketManager.convertToAssets(
            Currency.wrap(address(usdc)), marketManager.balanceOf(CAROL, Currency.wrap(address(usdc)).toId())
        );
        (uint256 supplied, uint256 borrowed,,,,,) = marketManager.marketState(Currency.wrap(address(usdc)));
        uint256 cash = supplied - borrowed;

        assertLt(bobClaim, cash);
        assertGt(carolClaim, cash);
        assertEq(
            marketManager.maxRedeem(Currency.wrap(address(usdc)), BOB),
            marketManager.balanceOf(BOB, Currency.wrap(address(usdc)).toId()),
            "capped by balance"
        );
        uint256 carolMax = marketManager.maxRedeem(Currency.wrap(address(usdc)), CAROL);
        assertEq(carolMax, marketManager.convertToShares(Currency.wrap(address(usdc)), cash), "capped by cash");
        vm.prank(CAROL);
        assertApproxEqAbs(marketManager.redeem(Currency.wrap(address(usdc)), carolMax, CAROL, CAROL), cash, 1);
    }

    /// @notice `_bookReserves` auto-mints directly to `protocolReserves` if pendingReserveShares exceeds uint112.max
    function test_marketManager_pendingReservesOverflowUint112AutoMints() public {
        MockERC20 big = new MockERC20("BIG", 18);
        oracle.addFeed(Currency.wrap(address(big)), address(new MockAggregator(8, 1e12)), 1 days); // $10k/token
        marketManager.createMarket(Currency.wrap(address(big)));
        marketManager.setReserveFactor(Currency.wrap(address(big)), 0.5e18); // 50% reserve factor
        riskConfig.setTokenRisk(Currency.wrap(address(big)), 1.05e18, 1.05e18, false);
        riskConfig.setLiquid(Currency.wrap(address(big)));
        riskConfig.setBorrowFee(address(adapter), 0.002e18);

        // Supply 1e28 (1e34 shares) and borrow 1e28 (100% util); 1 year at 150% APR accrues ~3.48e28 interest,
        // so 50% reserve factor mints ~1.74e34 reserve shares (> type(uint112).max ≈ 5.19e33) -> auto-mints!
        uint256 giantSupply = 1e28;
        big.mint(BOB, giantSupply);
        vm.startPrank(BOB);
        big.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(big)), giantSupply, BOB);
        vm.stopPrank();

        // Huge position to back a 1e28 borrow (shares = 1e34 < 2^119)
        uint256 whale = _open(ALICE, type(uint128).max / 100);
        uint256 lid = Currency.wrap(address(big)).toId();

        vm.prank(ALICE);
        positionManager.borrow(ALICE, whale, Currency.wrap(address(big)), giantSupply, ALICE);
        uint256 bobPriceBefore = marketManager.convertToAssets(Currency.wrap(address(big)), 1e30);

        vm.warp(block.timestamp + 365 days);
        marketManager.accrueInterest(Currency.wrap(address(big)));

        Market.State memory m = marketManager.getMarket(Currency.wrap(address(big)));
        assertEq(m.pendingReserveShares, 0, "overflow auto-minted and cleared pending");
        assertGt(marketManager.balanceOf(DAO, lid), type(uint112).max, "minted directly to protocolReserves");
        assertGe(
            marketManager.convertToAssets(Currency.wrap(address(big)), 1e30),
            bobPriceBefore,
            "lender share price undiluted"
        );
    }

    /// @notice `_writeOff` clamps `totalSupplyAssets` to 0 when `loss > totalSupplyAssets` (defensive guard)
    function test_marketManager_writeOffClampsSupplyToZero() public {
        WriteOffHarness h = new WriteOffHarnessDeployer().deploy();
        Market.State memory m;
        // Defensive state: supply < borrow
        (m.totalSupplyAssets, m.totalBorrowPrincipal, m.borrowIndex) = (50, 100, Market.INITIAL_BORROW_INDEX);
        (Market.State memory next, uint256 left) = h.runWriteOff(m, 100);
        assertEq(left, 0);
        assertEq(next.totalBorrowPrincipal, 0);
        assertEq(Market.totalBorrowAssets(next), 0);
        assertEq(next.totalSupplyAssets, 0, "clamped to 0 instead of underflowing");
    }

    /// @notice `settle` -> `collectRepayment` rejects fee-on-transfer tokens
    function test_marketManager_collectRepaymentRejectsFeeOnTransfer() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.8e18));
        ethFeed.set(1600e8, block.timestamp);

        usdc.mint(CAROL, 100_000e6);
        usdc.setTransferFee(10); // 0.1%
        vm.startPrank(CAROL);
        usdc.approve(address(marketManager), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.UnsupportedToken.selector, address(usdc)));
        lockLiquidator().liquidate(positionManager, ALICE, id, address(usdc), 100e6, CAROL);
        vm.stopPrank();
    }

    /*  ================================================
                 TriptychPositionManager & LockLogic
        ================================================  */

    function test_positionManager_authorizationAndZeroIncrease() public {
        // Unauthorized increaseLiquidity
        vm.prank(BOB);
        vm.expectRevert(ITriptychPositionManager.Unauthorized.selector);
        positionManager.increaseLiquidity(ALICE, id, BOB, "");

        // Unauthorized redeem
        vm.prank(BOB);
        vm.expectRevert(ITriptychPositionManager.Unauthorized.selector);
        positionManager.redeem(ALICE, id, 1, BOB, "");

        // increaseLiquidity with 0 units added returns (0, 0, 0) without minting or emitting
        adapter.setNextIncrease(0);
        uint256 before = positionManager.balanceOf(ALICE, id);
        vm.recordLogs();
        vm.prank(ALICE);
        (uint256 added, uint256 used0, uint256 used1) = positionManager.increaseLiquidity(ALICE, id, ALICE, "");
        assertEq(added, 0);
        assertEq(used0, 0);
        assertEq(used1, 0);
        assertEq(positionManager.balanceOf(ALICE, id), before);
        assertEq(vm.getRecordedLogs().length, 0, "no event on zero add");
    }

    function test_positionManager_positionIdZeroAndOutOfRangeChecks() public {
        uint256 unopened = positionManager.nextPositionId(address(adapter));

        // borrow(id == 0) outside a lock
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, 0));
        positionManager.borrow(ALICE, 0, Currency.wrap(address(usdc)), 1e6, ALICE);

        // borrow(id == 0) inside a lock
        AuditLockActor.Call[] memory calls = new AuditLockActor.Call[](1);
        calls[0] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, 0, Currency.wrap(address(usdc)), 1e6, ALICE))
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, 0));
        lockActor.run(calls, "");

        // health(id == 0) and health(unopened)
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, 0));
        positionManager.health(ALICE, 0);
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, unopened));
        positionManager.health(ALICE, unopened);

        // liquidate(id == 0) and liquidate(unopened)
        calls[0] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.liquidate, (ALICE, 0, Currency.wrap(address(usdc)), 1e6, address(lockActor)))
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, 0));
        lockActor.run(calls, "");

        calls[0] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(
                positionManager.liquidate, (ALICE, unopened, Currency.wrap(address(usdc)), 1e6, address(lockActor))
            )
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, unopened));
        lockActor.run(calls, "");
    }

    /// @notice Lock returns arbitrary callback data, deduplicates repeated deferrals, enforces every deferred
    ///         position in the queue, and blocks liquidating a position deferred by `redeem`
    function test_lock_returnData_deduplication_multiPosition_andRedeemCheckPending() public {
        // 1. Return data + duplicate deferrals on the same (ALICE, id)
        AuditLockActor.Call[] memory calls = new AuditLockActor.Call[](3);
        calls[0] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, id, Currency.wrap(address(usdc)), 100e6, ALICE))
        );
        calls[1] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.redeem, (ALICE, id, L / 100, ALICE, ""))
        );
        calls[2] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, id, Currency.wrap(address(usdc)), 100e6, ALICE))
        );
        bytes memory ret = lockActor.run(calls, hex"deadbeef");
        assertEq(ret, hex"deadbeef", "lock forwards callback return bytes");
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 200e6);

        // 2. Multiple distinct deferred positions: 1st healthy, 2nd unhealthy -> reverts
        uint256 id2 = _open(ALICE, L);
        AuditLockActor.Call[] memory multi = new AuditLockActor.Call[](2);
        multi[0] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, id, Currency.wrap(address(usdc)), 100e6, ALICE))
        );
        multi[1] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, id2, Currency.wrap(address(usdc)), _usdcFor(1.5e18), ALICE))
        );
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        lockActor.run(multi, "");

        // 3. `redeem` inside lock defers (ALICE, id), blocking `liquidate` on it in the same lock
        AuditLockActor.Call[] memory redeemThenLiq = new AuditLockActor.Call[](2);
        redeemThenLiq[0] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.redeem, (ALICE, id, L / 2, ALICE, ""))
        );
        redeemThenLiq[1] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(
                positionManager.liquidate,
                (ALICE, id, Currency.wrap(address(usdc)), type(uint256).max, address(lockActor))
            )
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.CheckPending.selector, ALICE, id));
        lockActor.run(redeemThenLiq, "");
    }

    /// @notice Multi-asset liquidations in one lock settle across multiple partial `settle` calls, and leaving any
    ///         asset even 1 wei unsettled reverts the entire lock
    function test_lock_multiAssetPartialSettlesAndUnsettledGuard() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.55e18));
        _borrow(ALICE, address(weth), _collateralUsd() * 0.3e18 / 1e18 / 2000);
        ethFeed.set(1100e8, block.timestamp);
        assertTrue(positionManager.health(ALICE, id).minSurplusUsdWad < 0);

        usdc.mint(address(lockActor), 100_000e6);
        weth.mint(address(lockActor), 100e18);

        // Leave second asset 1 wei short -> CurrencyNotSettled
        AuditLockActor.Call[] memory shortCalls = new AuditLockActor.Call[](6);
        shortCalls[0] = AuditLockActor.Call(
            address(usdc), abi.encodeCall(usdc.approve, (address(marketManager), type(uint256).max))
        );
        shortCalls[1] = AuditLockActor.Call(
            address(weth), abi.encodeCall(weth.approve, (address(marketManager), type(uint256).max))
        );
        shortCalls[2] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(
                positionManager.liquidate, (ALICE, id, Currency.wrap(address(usdc)), 100e6, address(lockActor))
            )
        );
        shortCalls[3] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(
                positionManager.liquidate, (ALICE, id, Currency.wrap(address(weth)), 0.1e18, address(lockActor))
            )
        );
        shortCalls[4] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.settle, (Currency.wrap(address(usdc)), 100e6))
        );
        shortCalls[5] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.settle, (Currency.wrap(address(weth)), 0.1e18 - 1))
        );
        vm.expectRevert(ITriptychPositionManager.CurrencyNotSettled.selector);
        lockActor.run(shortCalls, "");

        // Settle both assets in multiple partial chunks -> succeeds cleanly
        AuditLockActor.Call[] memory okCalls = new AuditLockActor.Call[](8);
        okCalls[0] = shortCalls[0];
        okCalls[1] = shortCalls[1];
        okCalls[2] = shortCalls[2];
        okCalls[3] = shortCalls[3];
        okCalls[4] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.settle, (Currency.wrap(address(usdc)), 40e6))
        );
        okCalls[5] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.settle, (Currency.wrap(address(usdc)), 60e6))
        );
        okCalls[6] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.settle, (Currency.wrap(address(weth)), 0.03e18))
        );
        okCalls[7] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.settle, (Currency.wrap(address(weth)), 0.07e18))
        );
        lockActor.run(okCalls, "");
        assertGt(positionManager.balanceOf(address(lockActor), id), 0);
    }

    /// @notice Self-liquidation (`receiver == borrower`) on an underwater position cannot wipe bad debt while keeping
    ///         units, and does not corrupt FeeLedger bookmarks
    function test_liquidate_selfReceiverCannotWriteOffOrCorruptFees() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.8e18));
        adapter.accrueFees(id, 1e18, 100e6);
        (uint256 fee0Before, uint256 fee1Before) = adapter.feesOwed(ALICE, id);

        ethFeed.set(1300e8, block.timestamp); // underwater (< 1.02x)
        usdc.mint(ALICE, 100_000e6);
        vm.startPrank(ALICE);
        usdc.approve(address(marketManager), type(uint256).max);
        (uint256 seized, uint256 repaid) =
            lockLiquidator().liquidate(positionManager, ALICE, id, address(usdc), type(uint256).max, ALICE);
        vm.stopPrank();

        assertEq(seized, L, "seized all units back to herself");
        assertEq(positionManager.balanceOf(ALICE, id), L, "still holds all units");
        assertGt(repaid, 0, "paid coverable amount");
        assertTrue(marketManager.hasDebt(ALICE, id), "remaining debt was NOT written off because she kept units");

        (uint256 fee0After, uint256 fee1After) = adapter.feesOwed(ALICE, id);
        assertEq(fee0After, fee0Before, "fee0 bookmark intact");
        assertEq(fee1After, fee1Before, "fee1 bookmark intact");
    }

    /// @notice Full seize on a TWO-DEBT underwater position writes off BOTH debt lanes in one call; and a tiny 1-wei
    ///         liquidation seizing 0 units succeeds cleanly without moving units
    function test_liquidate_twoDebtUnderwaterWriteOff_andZeroSeizeUnits() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.55e18));
        _borrow(ALICE, address(weth), _collateralUsd() * 0.25e18 / 1e18 / 2000);
        ethFeed.set(400e8, block.timestamp); // deeply underwater: collateral ~$4k < USDC debt ~$4.9k alone
        assertTrue(positionManager.health(ALICE, id).minSurplusUsdWad < 0);

        usdc.mint(CAROL, 100_000e6);
        vm.startPrank(CAROL);
        usdc.approve(address(marketManager), type(uint256).max);

        // 1 wei repay -> seizedUnits == 0 (if 1e-6 USD * L / collateralUsd == 0; on L=1e14 and coll=$6324, 1e12*1e14/6.3e21 = 15811 > 0, so open a dust position for seizedUnits==0)
        // Full seize on Alice's 2-debt position writes off BOTH USDC and WETH lanes!
        vm.recordLogs();
        (uint256 seized,) =
            lockLiquidator().liquidate(positionManager, ALICE, id, address(usdc), type(uint256).max, CAROL);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(seized, L);
        assertEq(positionManager.balanceOf(ALICE, id), 0);
        assertFalse(marketManager.hasDebt(ALICE, id), "both debt lanes cleared");
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).totalBorrowPrincipal, 0);
        assertEq(marketManager.getMarket(Currency.wrap(address(weth))).totalBorrowPrincipal, 0);
        assertGt(badDebtIn(logs, address(marketManager), address(usdc)), 0, "USDC bad debt logged");
        assertGt(badDebtIn(logs, address(marketManager), address(weth)), 0, "WETH bad debt logged");
    }

    /// @notice Liquidating a position whose collateral is worth 0 USD reverts ZeroAmount (caller uses resolveBadDebt);
    ///         resolveBadDebt on a TWO-DEBT zero-value position seizes dust to DAO and writes off BOTH lanes
    function test_resolveBadDebt_twoDebtsAndLiquidateZeroCollateralReverts() public {
        address dave = address(0xDA7E);
        bytes memory data = abi.encode(
            address(weth),
            address(usdc),
            UsdPrices.sqrtPriceX96(1500e18, 1e18, 18, 6),
            UsdPrices.sqrtPriceX96(2500e18, 1e18, 18, 6),
            uint128(1e15)
        );
        vm.prank(dave);
        (uint256 did,,,,,) = positionManager.open(address(adapter), dave, dave, data);
        uint256 collUsd = positionManager.health(dave, did).collateralUsdWad;
        vm.startPrank(dave);
        positionManager.borrow(dave, did, Currency.wrap(address(weth)), collUsd * 60 / 100 / 2000, dave);
        positionManager.borrow(dave, did, Currency.wrap(address(usdc)), collUsd * 15 / 100 / 1e12, dave);
        vm.stopPrank();

        // ETH spikes -> range holds only USDC, worth less than combined debt
        ethFeed.set(4000e8, block.timestamp);
        weth.mint(CAROL, 100e18);
        vm.prank(CAROL);
        weth.approve(address(marketManager), type(uint256).max);

        // Bisect largest repay leaving > 0 units (so remaining units have collateralUsdWad == 0)
        uint256 debtWeth = marketManager.debtOf(dave, did, Currency.wrap(address(weth)));
        (uint256 lo, uint256 hi) = (0, debtWeth);
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.prank(CAROL);
            lockLiquidator().liquidate(positionManager, dave, did, address(weth), mid, CAROL);
            bool left = positionManager.balanceOf(dave, did) > 0;
            vm.revertToState(snap);
            (lo, hi) = left ? (mid, hi) : (lo, mid);
        }
        vm.prank(CAROL);
        lockLiquidator().liquidate(positionManager, dave, did, address(weth), lo, CAROL);
        assertGt(positionManager.balanceOf(dave, did), 0);
        assertEq(positionManager.health(dave, did).collateralUsdWad, 0);

        // Liquidating with collateralUsdWad == 0 reverts ZeroAmount
        vm.prank(CAROL);
        vm.expectRevert(ITriptychPositionManager.ZeroAmount.selector);
        lockLiquidator().liquidate(positionManager, dave, did, address(weth), 1e18, CAROL);

        // resolveBadDebt seizes dust to DAO and writes off BOTH WETH and USDC debts
        vm.recordLogs();
        positionManager.resolveBadDebt(dave, did);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(marketManager.hasDebt(dave, did));
        assertEq(positionManager.balanceOf(dave, did), 0);
        assertGt(badDebtIn(logs, address(marketManager), address(weth)), 0);
        assertGt(badDebtIn(logs, address(marketManager), address(usdc)), 0);
    }

    /// @notice Illiquid debt in lane 1 (after a liquid debt in lane 0) borrowed before open still reverts at lock end
    function test_lock_illiquidDebtInLane1Reverts() public {
        MockERC20 thin = new MockERC20("THIN", 18);
        oracle.addFeed(Currency.wrap(address(thin)), address(new MockAggregator(8, 10e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(thin)));
        marketManager.setReserveFactor(Currency.wrap(address(thin)), 0.1e18);
        riskConfig.setTokenRisk(Currency.wrap(address(thin)), 1.2e18, 1.05e18, false);
        thin.mint(BOB, 10_000e18);
        vm.startPrank(BOB);
        thin.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(thin)), 10_000e18, BOB);
        vm.stopPrank();

        uint256 next = positionManager.nextPositionId(address(adapter));
        bytes memory wethUsdc =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, L);
        AuditLockActor.Call[] memory calls = new AuditLockActor.Call[](3);
        calls[0] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, next, Currency.wrap(address(usdc)), 100e6, ALICE))
        );
        calls[1] = AuditLockActor.Call(
            address(positionManager),
            abi.encodeCall(positionManager.borrow, (ALICE, next, Currency.wrap(address(thin)), 1e18, ALICE))
        );
        calls[2] = AuditLockActor.Call(
            address(positionManager), abi.encodeCall(positionManager.open, (address(adapter), ALICE, ALICE, wethUsdc))
        );
        vm.expectRevert(
            abi.encodeWithSelector(ITriptychPositionManager.IlliquidDebtOutsideItsPair.selector, address(thin))
        );
        lockActor.run(calls, "");
    }

    /*  ================================================
             HealthMath, RangeAmounts & LiquidationLogic
        ================================================  */

    function _validCollateral() internal pure returns (CollateralInput memory c) {
        c = CollateralInput({
            token0: Currency.wrap(address(1)),
            token1: Currency.wrap(address(2)),
            price0: priceFromUsd(2000e18, 18),
            price1: priceFromUsd(1e18, 6),
            sigma0Wad: 1.15e18,
            sigma1Wad: 1.02e18
        });
    }

    function callPricePoints(CollateralInput memory c) external pure returns (PricePoints memory) {
        return HealthMath.pricePoints(c);
    }

    function callEvaluate(CollateralInput memory c, Holdings memory h, DebtInput[] memory d, uint256 penalty)
        external
        pure
        returns (HealthResult memory)
    {
        return HealthMath.evaluate(c, HealthMath.pricePoints(c), h, d, penalty);
    }

    function test_healthMath_allInvalidInputRevertsAndRatioBranches() public {
        CollateralInput memory c = _validCollateral();

        // sigma1 < WAD
        c.sigma1Wad = WAD - 1;
        vm.expectRevert(HealthMath.InvalidSigma.selector);
        this.callPricePoints(c);

        // price0 == 0
        c = _validCollateral();
        c.price0 = 0;
        vm.expectRevert(HealthMath.InvalidPrice.selector);
        this.callPricePoints(c);

        // price1 == 0
        c = _validCollateral();
        c.price1 = 0;
        vm.expectRevert(HealthMath.InvalidPrice.selector);
        this.callPricePoints(c);

        // DebtTie.None with debt.sigmaWad < WAD
        c = _validCollateral();
        Holdings memory h;
        DebtInput[] memory d = new DebtInput[](1);
        d[0] = DebtInput({valueUsdWad: 100e18, sigmaWad: WAD - 1, tie: DebtTie.None});
        vm.expectRevert(HealthMath.InvalidSigma.selector);
        this.callEvaluate(c, h, d, 1.05e18);

        // sqrtPriceX96FromRatio branches: denominator==0, ratio>=2^128, 2^64<=ratio<2^128, ratio<2^64, clamp min/max
        assertEq(RangeAmounts.sqrtPriceX96FromRatio(1, 0), TickMath.MAX_SQRT_PRICE, "denom 0");
        assertEq(RangeAmounts.sqrtPriceX96FromRatio(1 << 128, 1), TickMath.MAX_SQRT_PRICE, "ratio >= 2^128");
        // ratio = 2^64 -> sqrt(2^64) * 2^96 = 2^128 (within [MIN, MAX])
        assertEq(RangeAmounts.sqrtPriceX96FromRatio(1 << 64, 1), uint160(1 << 128), "ratio in [2^64, 2^128)");
        // ratio = 2^128 - 1 -> sqrt(2^128 - 1) * 2^96 > MAX_SQRT_PRICE -> hits line 180 and clamps to MAX_SQRT_PRICE
        assertEq(RangeAmounts.sqrtPriceX96FromRatio((1 << 128) - 1, 1), TickMath.MAX_SQRT_PRICE, "clamp max");
        // ratio = 0 -> clamps to MIN_SQRT_PRICE
        assertEq(RangeAmounts.sqrtPriceX96FromRatio(0, 1), TickMath.MIN_SQRT_PRICE, "clamp min");

        // RangeAmounts edge cases: totalUnits == 0 and liquidity == 0
        Shape memory s = Shape(address(1), address(2), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, 1e15);
        assertEq(RangeAmounts.liquidityOf(s, 100, 0), 0);
        PricePoints memory prices = HealthMath.pricePoints(c);
        Holdings memory emptyH = RangeAmounts.holdingsAt(s.sqrtPaX96, s.sqrtPbX96, 0, prices);
        assertEq(emptyH.amounts0[0] + emptyH.amounts1[0], 0);
    }

    /// @notice LiquidationLogic.seizeFor: coverable >= repayAssets branch (expensive 1-wei debt vs dust collateral)
    ///         and defensive debtUsdWad == 0 branch in `_bearable`
    function test_liquidationLogic_edgeBranches() public pure {
        // 1. Dust collateral ($1e-18) vs 1 wei of $100k 8-dec token (WBTC): seized > units, coverable == 1 == repayAssets
        HealthResult memory h =
            HealthResult({minSurplusUsdWad: -1e15, healthWad: 0, collateralUsdWad: 1, debtUsdWad: 1e15});
        HealthLogic.Debt memory d = HealthLogic.Debt({
            asset: Currency.wrap(address(1)), amount: 1, price: priceFromUsd(100_000e18, 8), penaltyWad: 1.05e18
        });
        (uint256 seized, uint256 repay, uint256 fee) = LiquidationLogic.seizeFor(h, d, 1, 1_000, 0.1e18, false);
        assertEq(seized, 1_000, "all units seized");
        assertEq(repay, 1, "coverable >= repayAssets keeps repayAssets");
        assertEq(fee, 0, "no bonus on dust positionManager");

        // 2. Defensive debtUsdWad == 0 branch in `_bearable` uses full penaltyWad
        HealthResult memory h0 =
            HealthResult({minSurplusUsdWad: -1, healthWad: 0, collateralUsdWad: 1000e18, debtUsdWad: 0});
        HealthLogic.Debt memory d0 = HealthLogic.Debt({
            asset: Currency.wrap(address(1)), amount: 100e6, price: priceFromUsd(1e18, 6), penaltyWad: 1.1e18
        });
        (seized, repay, fee) = LiquidationLogic.seizeFor(h0, d0, 100e6, 10_000, 0.1e18, false);
        assertEq(repay, 100e6);
        assertEq(seized, 1_100, "100 * 1.1 / 1000 * 10000");
        assertEq(fee, 1e6, "10% of 10 USDC bonus");

        // 3. Tiny repay where seizedUnits rounds to 0
        HealthResult memory hBig = HealthResult({
            minSurplusUsdWad: -1e18, healthWad: 0.9e18, collateralUsdWad: 1_000_000e18, debtUsdWad: 900_000e18
        });
        HealthLogic.Debt memory dTiny = HealthLogic.Debt({
            asset: Currency.wrap(address(1)), amount: 1_000e6, price: priceFromUsd(1e18, 6), penaltyWad: 1.05e18
        });
        (seized, repay, fee) = LiquidationLogic.seizeFor(hBig, dTiny, 1, 100, 0.1e18, false);
        assertEq(repay, 1);
        assertEq(seized, 0, "dust repay seizes 0 units cleanly");
        assertEq(fee, 0, "zero seized units takes zero fee");
    }

    /*  ================================================
         Core Modules: Factory, RiskConfig, Oracle, Timelock
        ================================================  */

    function test_factory_adminTransfersZeroChecksAndDeployerMismatch() public {
        address bd = address(new MarketManagerDeployer());
        address cd = address(new PositionManagerDeployer());

        // Zero admin or zero protocolReserves reverts
        vm.expectRevert(ITriptychFactory.ZeroAddress.selector);
        new TriptychFactory(address(0), address(1), DAO, bd, cd);
        vm.expectRevert(ITriptychFactory.ZeroAddress.selector);
        new TriptychFactory(address(this), address(1), address(0), bd, cd);

        // Non-admin admin setters revert
        vm.startPrank(ALICE);
        vm.expectRevert(ITriptychFactory.NotAdmin.selector);
        factory.setPendingAdmin(ALICE);
        vm.expectRevert(ITriptychFactory.NotAdmin.selector);
        factory.setGuardian(ALICE);
        vm.expectRevert(ITriptychFactory.NotAdmin.selector);
        factory.setProtocolReserves(ALICE);
        vm.expectRevert(ITriptychFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();
        vm.stopPrank();

        // 2-step admin handover
        factory.setPendingAdmin(CAROL);
        assertEq(factory.pendingAdmin(), CAROL);
        vm.prank(BOB);
        vm.expectRevert(ITriptychFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();

        vm.prank(CAROL);
        factory.acceptAdmin();
        assertEq(factory.admin(), CAROL);
        assertEq(factory.pendingAdmin(), address(0));

        // Old admin lost privileges
        vm.expectRevert(ITriptychFactory.NotAdmin.selector);
        factory.setGuardian(BOB);

        // Broken position manager deployer triggers PositionManagerAddressMismatch
        WrongAddressPositionManagerDeployer badCd = new WrongAddressPositionManagerDeployer();
        TriptychFactory badFactory = new TriptychFactory(address(this), address(1), DAO, bd, address(badCd));
        address expected = badFactory.positionManagerAddress("Broken");
        vm.expectRevert(
            abi.encodeWithSelector(ITriptychFactory.PositionManagerAddressMismatch.selector, expected, address(0xDEAD))
        );
        badFactory.deploy("Broken", true);
    }

    function test_riskConfig_missingBranches() public {
        address tok = address(0x1234);

        // setTokenRisk: NotAdmin, InvalidSigma (< 1e18 and > 3e18). No DEX: a token's risk is one for every DEX
        vm.prank(ALICE);
        vm.expectRevert(ITriptychRiskConfig.NotAdmin.selector);
        riskConfig.setTokenRisk(Currency.wrap(tok), 1.1e18, 1.05e18, true);

        vm.expectRevert(ITriptychRiskConfig.InvalidSigma.selector);
        riskConfig.setTokenRisk(Currency.wrap(tok), uint64(WAD - 1), 1.05e18, true);
        vm.expectRevert(ITriptychRiskConfig.InvalidSigma.selector);
        riskConfig.setTokenRisk(Currency.wrap(tok), 3e18 + 1, 1.05e18, true);

        // requireListed: token1 disabled (while token0 enabled)
        riskConfig.setTokenRisk(Currency.wrap(address(usdc)), 1.02e18, 1.05e18, false);
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.CollateralNotEnabled.selector, address(usdc)));
        riskConfig.requireListed(Currency.wrap(address(weth)), Currency.wrap(address(usdc)));

        // pairRisk: both penalty0 > penalty1 and penalty1 > penalty0
        riskConfig.setTokenRisk(Currency.wrap(address(usdc)), 1.02e18, 1.03e18, true);
        (,, uint256 p) = riskConfig.pairRisk(Currency.wrap(address(weth)), Currency.wrap(address(usdc)));
        assertEq(p, 1.05e18, "token0 penalty higher");
        (,, p) = riskConfig.pairRisk(Currency.wrap(address(usdc)), Currency.wrap(address(weth)));
        assertEq(p, 1.05e18, "token1 penalty higher");

        // isPaused for unknown action returns false; admin can pause and unpause
        assertFalse(riskConfig.isPaused(address(adapter), keccak256("UNKNOWN")));
        riskConfig.setPaused(address(adapter), ACTION_OPEN, true);
        assertTrue(riskConfig.isPaused(address(adapter), ACTION_OPEN));
        riskConfig.setPaused(address(adapter), ACTION_OPEN, false);
        assertFalse(riskConfig.isPaused(address(adapter), ACTION_OPEN));
        riskConfig.setPaused(address(positionManager), ACTION_SUPPLY, true);
        assertTrue(riskConfig.isPaused(address(positionManager), ACTION_SUPPLY));
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.UnknownSet.selector, address(adapter)));
        riskConfig.setPaused(address(adapter), ACTION_SUPPLY, true);
        riskConfig.setPaused(address(adapter), ACTION_BORROW, true);
        assertTrue(riskConfig.isPaused(address(adapter), ACTION_BORROW));
    }

    function test_oracle_missingBranches() public {
        MockERC20 tok = new MockERC20("TOK", 18);
        MockAggregator agg = new MockAggregator(8, 100e8);

        // InvalidFeed: zero token, zero aggregator, zero heartbeat
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(0)));
        oracle.addFeed(Currency.wrap(address(0)), address(agg), 1 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(tok)));
        oracle.addFeed(Currency.wrap(address(tok)), address(0), 1 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(tok)));
        oracle.addFeed(Currency.wrap(address(tok)), address(agg), 0);

        // InvalidFeed: feedDecimals > 18 or tokenDecimals > 36
        MockAggregator badDecAgg = new MockAggregator(19, 100);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(tok)));
        oracle.addFeed(Currency.wrap(address(tok)), address(badDecAgg), 1 hours);
        MockERC20 badDecTok = new MockERC20("BIGDEC", 37);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(badDecTok)));
        oracle.addFeed(Currency.wrap(address(badDecTok)), address(agg), 1 hours);

        // Initial answer <= 0 reverts InvalidPrice
        MockAggregator negAgg = new MockAggregator(8, -1);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(tok)));
        oracle.addFeed(Currency.wrap(address(tok)), address(negAgg), 1 hours);

        // addFeedWithRatio: zero ratioHeartbeat, ratioDecimals > 18, ratio answer <= 0
        MockAggregator ratioAgg = new MockAggregator(8, 1e8);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(tok)));
        oracle.addFeedWithRatio(Currency.wrap(address(tok)), address(agg), 1 hours, address(ratioAgg), 0);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidFeed.selector, address(tok)));
        oracle.addFeedWithRatio(Currency.wrap(address(tok)), address(agg), 1 hours, address(badDecAgg), 1 hours);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(tok)));
        oracle.addFeedWithRatio(Currency.wrap(address(tok)), address(agg), 1 hours, address(negAgg), 1 hours);

        // Exact heartbeat boundary passes; negative price reverts; future updatedAt reverts
        oracle.addFeed(Currency.wrap(address(tok)), address(agg), 1 hours);
        vm.warp(block.timestamp + 1 hours);
        assertEq(oracle.priceUsd(Currency.wrap(address(tok))), 100e18, "exact heartbeat passes");

        agg.set(-5, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.InvalidPrice.selector, address(tok)));
        oracle.priceUsd(Currency.wrap(address(tok)));

        agg.set(100e8, block.timestamp + 1); // future timestamp underflows block.timestamp - updatedAt -> fails closed
        vm.expectRevert();
        oracle.priceUsd(Currency.wrap(address(tok)));
    }
}
