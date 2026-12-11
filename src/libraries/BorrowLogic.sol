// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Currency} from "../types/Currency.sol";
import {MAX_MARKETS, WAD} from "./Constants.sol";
import {DebtLanes} from "./DebtLanes.sol";
import {Market, Rounding} from "./Market.sol";

import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @notice A market manager's storage: its markets and every position's debts
struct MarketManagerState {
    mapping(Currency asset => Market.State) markets;
    /// @dev By `Market.index`. A fixed array has no length to read, so a debt's lane finds its asset in one read
    Currency[MAX_MARKETS] marketList;
    uint256 marketCount;
    /// @dev A position's debts, two lanes in one word (DebtLanes)
    mapping(address account => mapping(uint256 id => uint256)) debts;
}

library BorrowLogic {
    using SafeCastLib for uint256;

    /// @notice The fee on borrowing `assets`, added to the debt and booked to the protocol reserves; rounded up
    function borrowFee(uint256 assets, uint256 feeWad) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(assets, feeWad, WAD);
    }

    /// @dev `market` is `asset`'s, as `_accrue` returns it. The principal is rounded up: the debt is `assets + fee`
    ///      or a wei or so over, which lenders get
    function addDebt(
        MarketManagerState storage s,
        Market.State storage market,
        Currency asset,
        address account,
        uint256 id,
        uint256 assets,
        uint256 fee,
        uint256 totalSupplyShares
    ) internal returns (uint256 principal, uint256 feeShares) {
        uint256 owed = totalBorrowAssets(market);
        if (assets > market.totalSupplyAssets - owed) revert ITriptychMarketManager.InsufficientCash(asset);

        if (fee > 0) feeShares = Market.toShares(fee, market.totalSupplyAssets, totalSupplyShares);

        principal = Market.toPrincipal(assets + fee, market.borrowIndex, Rounding.Up);
        market.totalBorrowPrincipal += principal.toUint128();
        market.totalSupplyAssets = (totalBorrowAssets(market) + market.totalSupplyAssets - owed - assets).toUint128();

        s.debts[account][id] = DebtLanes.add(s.debts[account][id], market.index, principal);
    }

    function principalOf(MarketManagerState storage s, Market.State storage market, address account, uint256 id)
        internal
        view
        returns (uint256)
    {
        return DebtLanes.principalOf(s.debts[account][id], market.index);
    }

    function totalBorrowAssets(Market.State storage market) internal view returns (uint256) {
        return Market.toDebt(market.totalBorrowPrincipal, market.borrowIndex, Rounding.Down);
    }

    /// @notice What a liquidation repaying `assets` charges and clears: the whole debt, or the principal `assets` is
    ///         worth rounded up, charged what it owes rounded up. The liquidator bears the rounding, never the borrower:
    ///         a liquidation always clears debt, and at least the debt its seize was priced on. The position manager
    ///         sizes `assets` as whole principal, so the charge is at most a wei over it
    function liquidationRepayAmounts(
        MarketManagerState storage s,
        Market.State storage market,
        address account,
        uint256 id,
        uint256 assets
    ) internal view returns (uint256 repaid, uint256 principal) {
        uint256 owedPrincipal = principalOf(s, market, account, id);
        if (owedPrincipal == 0) revert ITriptychMarketManager.NoDebt();

        uint256 debt = Market.toDebt(owedPrincipal, market.borrowIndex, Rounding.Up);
        if (assets >= debt) return (debt, owedPrincipal);
        if (assets == 0) revert ITriptychMarketManager.ZeroAmount();

        principal = Market.toPrincipal(assets, market.borrowIndex, Rounding.Up);
        return (Market.toDebt(principal, market.borrowIndex, Rounding.Up), principal);
    }

    /// @notice What paying `assets` toward a debt takes and clears: the whole debt, rounded up, or `assets` and the
    ///         principal it covers, rounded down. A payment under one unit of principal's worth clears nothing and
    ///         doesn't revert
    function repayAmounts(
        MarketManagerState storage s,
        Market.State storage market,
        address account,
        uint256 id,
        uint256 assets
    ) internal view returns (uint256 repaid, uint256 principal) {
        uint256 owedPrincipal = principalOf(s, market, account, id);
        if (owedPrincipal == 0) revert ITriptychMarketManager.NoDebt();

        uint256 debt = Market.toDebt(owedPrincipal, market.borrowIndex, Rounding.Up);
        if (assets >= debt) return (debt, owedPrincipal);
        if (assets == 0) revert ITriptychMarketManager.ZeroAmount();

        return (assets, Market.toPrincipal(assets, market.borrowIndex, Rounding.Down));
    }

    /// @dev Clears `principal` for `paid` assets. The market is owed less by the principal's worth, at most `paid`:
    ///      lenders get the rest
    function repay(
        MarketManagerState storage s,
        Market.State storage market,
        address account,
        uint256 id,
        uint256 paid,
        uint256 principal
    ) internal {
        uint256 booked = reduceDebt(s, market, account, id, principal);
        market.totalSupplyAssets = (paid + market.totalSupplyAssets - booked).toUint128();
    }

    /// @return assets What the market is owed less
    function reduceDebt(
        MarketManagerState storage s,
        Market.State storage market,
        address account,
        uint256 id,
        uint256 principal
    ) internal returns (uint256 assets) {
        uint256 owed = totalBorrowAssets(market);
        market.totalBorrowPrincipal -= principal.toUint128();
        assets = owed - totalBorrowAssets(market);
        s.debts[account][id] = DebtLanes.sub(s.debts[account][id], market.index, principal);
    }
}
