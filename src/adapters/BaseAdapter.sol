// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../interfaces/ITriptychAdapterViews.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/**
 *  @title  BaseAdapter
 *  @author Triptych
 *  @notice Minimal base contract shared by all Triptych DEX adapters.
 *          - Access control: Binds the adapter to a single immutable `positionManager` and gates core mutators with
 *            `onlyPositionManager`.
 *          - Defaults & helpers: Provides default reverting stubs for exact-deposit quoting (`quoteDeposit`,
 *            `quoteIncrease`), plus helpers for decoding optional exact-liquidity calldata and refunding unused token
 *            pairs.
 */
abstract contract BaseAdapter is ITriptychAdapter, ITriptychAdapterViews {
    /// @inheritdoc ITriptychAdapter
    address public immutable override positionManager;

    constructor(address positionManager_) {
        positionManager = positionManager_;
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteDeposit(bytes calldata) external view virtual override returns (address, address, uint256, uint256) {
        revert NoExactDeposit();
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteIncrease(uint256, uint256, uint256)
        external
        view
        virtual
        override
        returns (uint256, uint256, bytes memory)
    {
        revert NoExactDeposit();
    }

    modifier onlyPositionManager() {
        _requirePositionManager();
        _;
    }

    function _requirePositionManager() private view {
        if (msg.sender != positionManager) revert NotPositionManager();
    }

    /// @dev The exact liquidity an increase's `data` asks for, 0 (what the tokens sent make) when empty
    function _exactLiquidity(bytes calldata data) internal pure returns (uint128) {
        return data.length == 0 ? 0 : abi.decode(data, (uint128));
    }

    /// @dev Sends `to` both tokens of a pair, skipping a zero amount
    function _sendPair(address token0, address token1, uint256 left0, uint256 left1, address to) internal {
        if (left0 > 0) SafeTransferLib.safeTransfer(token0, to, left0);
        if (left1 > 0) SafeTransferLib.safeTransfer(token1, to, left1);
    }
}
