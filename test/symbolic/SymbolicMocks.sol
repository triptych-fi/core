// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {Currency} from "../../src/types/Currency.sol";
import {Holdings} from "../../src/types/Holdings.sol";
import {PRICE_SCALE, PricePoints} from "../../src/types/Price.sol";

/// @notice Minimal SMT-friendly ERC-20 for Halmos symbolic execution
contract SymERC20 {
    uint8 public immutable decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;
    uint256 public flatFee; // optional 1-wei fee to test _pullExact rejection

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function setFlatFee(uint256 fee) external {
        flatFee = fee;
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

    function _move(address from, address to, uint256 amount) internal {
        uint256 fee = flatFee < amount ? flatFee : amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount - fee;
        totalSupply -= fee;
    }
}

/// @notice Minimal SMT-friendly oracle (direct PRICE_SCALE-scaled prices, no Chainlink loops)
contract SymOracle {
    mapping(Currency => uint256) public prices;
    mapping(Currency => address) public aggregators;

    function setPrice(Currency token, uint256 priceScaled) external {
        prices[token] = priceScaled;
        if (aggregators[token] == address(0)) aggregators[token] = address(0xFEED);
    }

    function priceOf(Currency token) external view returns (uint256) {
        uint256 p = prices[token];
        require(p > 0, "no price");
        return p;
    }

    function pricesOf(Currency token0, Currency token1) external view returns (uint256, uint256) {
        uint256 p0 = prices[token0];
        uint256 p1 = prices[token1];
        require(p0 > 0 && p1 > 0, "no price");
        return (p0, p1);
    }

    function feedOf(Currency token) external view returns (address, uint32, uint8) {
        return (aggregators[token], 1 days, 18);
    }

    function isPausable(Currency) external pure returns (bool) {
        return false;
    }
}

/// @notice Minimal linear SMT-friendly adapter (no TickMath/sqrt; exact per-unit holdings across all 5 price points)
contract SymAdapter is ITriptychAdapter {
    address public immutable override positionManager;

    struct Pos {
        address token0;
        address token1;
        uint256 amt0PerUnit; // token0 held per 1 unit across all 5 price points
        uint256 amt1PerUnit; // token1 held per 1 unit across all 5 price points
    }

    mapping(uint256 => Pos) public pos;
    mapping(uint256 => uint256) public trackedUnits;

    constructor(address positionManager_) {
        positionManager = positionManager_;
    }

    function setHoldingsPerUnit(uint256 lpId, uint256 amt0PerUnit, uint256 amt1PerUnit) external {
        pos[lpId].amt0PerUnit = amt0PerUnit;
        pos[lpId].amt1PerUnit = amt1PerUnit;
    }

    function tokens(uint256 lpId) external view override returns (address, address) {
        Pos storage p = pos[lpId];
        return (p.token0, p.token1);
    }

    function amountsAt(uint256 lpId, uint256 accountUnits, uint256 totalUnits, PricePoints calldata)
        external
        view
        override
        returns (Holdings memory h)
    {
        if (accountUnits == 0 || totalUnits == 0) return h;
        Pos storage p = pos[lpId];
        uint256 a0 = p.amt0PerUnit * accountUnits;
        uint256 a1 = p.amt1PerUnit * accountUnits;
        h.amounts0 = [a0, a0, a0, a0, a0];
        h.amounts1 = [a1, a1, a1, a1, a1];
    }

    function deposit(uint256 lpId, address, address, bytes calldata data)
        external
        override
        returns (uint256 units, address token0, address token1, uint256 used0, uint256 used1)
    {
        require(msg.sender == positionManager, "not positionManager");
        uint256 a0;
        uint256 a1;
        (token0, token1, units, a0, a1) = abi.decode(data, (address, address, uint256, uint256, uint256));
        pos[lpId] = Pos(token0, token1, a0, a1);
        trackedUnits[lpId] += units;
        (used0, used1) = (a0 * units, a1 * units);
    }

    function increaseLiquidity(uint256 lpId, address, uint256, address, bytes calldata data)
        external
        override
        returns (uint256 unitsAdded, uint256 used0, uint256 used1)
    {
        require(msg.sender == positionManager, "not positionManager");
        unitsAdded = abi.decode(data, (uint256));
        trackedUnits[lpId] += unitsAdded;
        (used0, used1) = (0, 0);
    }

    function decreaseLiquidity(uint256 lpId, uint256 units, address, uint256, address, bytes calldata)
        external
        override
        returns (uint256, uint256)
    {
        require(msg.sender == positionManager, "not positionManager");
        trackedUnits[lpId] -= units;
        return (0, 0);
    }

    function seize(uint256, address, address, uint256, uint256) external view override {
        require(msg.sender == positionManager, "not positionManager");
    }

    function collectFees(address, uint256, address) external pure override returns (uint256, uint256) {
        return (0, 0);
    }
}

/// @notice Minimal factory deploying TriptychMarketManager + TriptychPositionManager wired to SymOracle + real TriptychRiskConfig
contract SymDeployment {
    address public immutable admin;
    address public immutable guardian;
    address public immutable protocolReserves;
    address public immutable oracle;
    address public immutable riskConfig;
    TriptychMarketManager public immutable marketManager;
    TriptychPositionManager public immutable positionManager;
    SymAdapter public immutable adapter;

    constructor() {
        admin = msg.sender;
        guardian = address(0x6A6D);
        protocolReserves = address(0xDA0);
        SymOracle o = new SymOracle();
        oracle = address(o);
        TriptychRiskConfig rc = new TriptychRiskConfig(address(this));
        riskConfig = address(rc);

        MarketManagerDeployer bd = new MarketManagerDeployer();
        PositionManagerDeployer cd = new PositionManagerDeployer();
        bytes32 name = bytes32("SymDEX");
        address predictedPositionManager = cd.positionManagerAddress(name, address(this));
        SymAdapter ad = new SymAdapter(predictedPositionManager);
        adapter = ad;

        address b = bd.deploy(oracle, riskConfig, predictedPositionManager);
        address c = cd.deploy(name, oracle, riskConfig, b);
        require(c == predictedPositionManager, "address mismatch");
        TriptychPositionManager(c).addAdapter(address(ad));

        rc.addDex(address(ad));
        marketManager = TriptychMarketManager(b);
        positionManager = TriptychPositionManager(c);
    }

    /// @dev What the risk config asks the factory before pausing a set's supply
    function isPositionManager(address positionManager_) external view returns (bool) {
        return positionManager_ == address(positionManager);
    }
}

/// @notice Flexible IUnlockCallback driver for symbolic unlock() tests
contract SymLocker is IUnlockCallback {
    TriptychPositionManager public immutable positionManager;
    TriptychMarketManager public immutable marketManager;

    enum Mode {
        BorrowThenOpen,
        BorrowThenLiquidate,
        LiquidateAndSettle,
        LiquidateDeferred,
        NestedUnlock,
        ResolveBadDebtInUnlock
    }

    uint256 public lastSeized;
    uint256 public lastRepaid;
    uint256 public lastFee;

    constructor(TriptychPositionManager positionManager_, TriptychMarketManager marketManager_) {
        positionManager = positionManager_;
        marketManager = marketManager_;
    }

    function run(bytes calldata data) external returns (bytes memory) {
        return positionManager.unlock(data);
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        require(msg.sender == address(positionManager), "not positionManager");
        Mode mode = abi.decode(data, (Mode));

        if (mode == Mode.BorrowThenOpen) {
            (, address account, Currency asset, uint256 borrowAmt, bytes memory openData) =
                abi.decode(data, (Mode, address, Currency, uint256, bytes));
            address adapter = positionManager.adapterAt(0);
            uint256 nextId = positionManager.nextPositionId(adapter);
            positionManager.borrow(account, nextId, asset, borrowAmt, account);
            positionManager.open(adapter, account, account, openData);
            return "";
        }

        if (mode == Mode.BorrowThenLiquidate) {
            (, address borrower, address attacker, uint256 id, Currency asset, uint256 borrowAmt, uint256 maxRepay) =
                abi.decode(data, (Mode, address, address, uint256, Currency, uint256, uint256));
            positionManager.borrow(attacker, id, asset, borrowAmt, address(this));
            (uint256 seized, uint256 repaid, uint256 fee) =
                positionManager.liquidate(borrower, id, asset, maxRepay, attacker);
            (lastSeized, lastRepaid, lastFee) = (seized, repaid, fee);
            positionManager.settle(asset, repaid + fee);
            return "";
        }

        if (mode == Mode.LiquidateAndSettle) {
            (
                ,
                address borrower,
                uint256 id,
                Currency asset,
                uint256 maxRepay,
                address receiver,
                uint256 settleAmt,
                bool useExact
            ) = abi.decode(data, (Mode, address, uint256, Currency, uint256, address, uint256, bool));
            (uint256 seized, uint256 repaid, uint256 fee) =
                positionManager.liquidate(borrower, id, asset, maxRepay, receiver);
            (lastSeized, lastRepaid, lastFee) = (seized, repaid, fee);
            uint256 pay = useExact ? repaid + fee : settleAmt;
            if (pay > 0) positionManager.settle(asset, pay);
            return "";
        }

        if (mode == Mode.LiquidateDeferred) {
            (, address borrower, uint256 id, Currency asset, uint256 borrowAmt, uint256 maxRepay) =
                abi.decode(data, (Mode, address, uint256, Currency, uint256, uint256));
            positionManager.borrow(borrower, id, asset, borrowAmt, address(this));
            positionManager.liquidate(borrower, id, asset, maxRepay, address(this));
            return "";
        }

        if (mode == Mode.NestedUnlock) {
            positionManager.unlock("");
            return "";
        }

        if (mode == Mode.ResolveBadDebtInUnlock) {
            (, address borrower, uint256 id) = abi.decode(data, (Mode, address, uint256));
            positionManager.resolveBadDebt(borrower, id);
            return "";
        }

        return "";
    }
}
