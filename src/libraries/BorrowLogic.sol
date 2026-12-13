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
        uint256 cash = market.totalSupplyAssets - totalBorrowAssets(market);
        if (assets > cash) revert ITriptychMarketManager.InsufficientCash(asset);

        if (fee > 0) feeShares = Market.toShares(fee, market.totalSupplyAssets, totalSupplyShares);

        principal = Market.toPrincipal(assets + fee, market.borrowIndex, Rounding.Up);
        market.totalBorrowPrincipal += principal.toUint128();
        // Supply equals the remaining cash plus the updated debt.
        market.totalSupplyAssets = (cash - assets + totalBorrowAssets(market)).toUint128();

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

    /// @notice Full repayment always pays the rounded-up debt. Partial repayment clears principal rounded
    ///         down for a voluntary payment (possibly zero), or up for a liquidation. A liquidator pays
    ///         the rounded-up debt of the principal cleared, so the borrower never bears the rounding.
    function repayAmounts(uint256 owedPrincipal, uint256 index, uint256 assets, Rounding rounding)
        internal
        pure
        returns (uint256 repaid, uint256 principal)
    {
        if (owedPrincipal == 0) revert ITriptychMarketManager.NoDebt();

        uint256 debt = Market.toDebt(owedPrincipal, index, Rounding.Up);
        if (assets >= debt) return (debt, owedPrincipal);
        if (assets == 0) revert ITriptychMarketManager.ZeroAmount();

        principal = Market.toPrincipal(assets, index, rounding);
        repaid = rounding == Rounding.Up ? Market.toDebt(principal, index, Rounding.Up) : assets;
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
