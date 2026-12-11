// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPositionAccounts, PositionAccount} from "./PositionAccount.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LibClone} from "solady/utils/LibClone.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/**
 *  @title  PositionAccounts
 *  @author Triptych
 *  @notice Mixin that deploys and manages deterministic EIP-1167 `PositionAccount` clones keyed by `bytes32(lpId)`.
 *          - Deployment: Creates a single `PositionAccount` implementation in its constructor so every clone inherits
 *            the immutable `_adapter` reference pointing back to this adapter.
 *          - Usage: Provides lazy clone deployment (`_ensureAccount`), deterministic address lookup (`accountOf`),
 *            and adapter-only call/approval helpers (`_accountCall`, `_accountApprove`).
 */
abstract contract PositionAccounts is IPositionAccounts {
    /// @notice Emitted when a position's deterministic clone is deployed
    event EnsureAccount(uint256 indexed lpId, address indexed account);

    /// @notice Shared `PositionAccount` copy cloned for each position
    address public immutable accountImplementation;

    constructor() {
        accountImplementation = address(new PositionAccount());
    }

    /// @notice The position's account, or `address(0)` before it exists
    function accountOf(uint256 lpId) public view returns (address) {
        address account = _predictAccount(lpId);
        return account.code.length == 0 ? address(0) : account;
    }

    /// @notice Whether a position account accepts an ERC-721 transfer from `token` and `from`
    function acceptsERC721(address token, address from) external view override returns (bool) {
        return _acceptsERC721(token, from);
    }

    function _acceptsERC721(address, address) internal view virtual returns (bool) {
        return false;
    }

    function _predictAccount(uint256 lpId) internal view returns (address) {
        return LibClone.predictDeterministicAddress(accountImplementation, bytes32(lpId), address(this));
    }

    function _ensureAccount(uint256 lpId) internal returns (address account) {
        account = _predictAccount(lpId);
        if (account.code.length == 0) {
            LibClone.cloneDeterministic(accountImplementation, bytes32(lpId));
            emit EnsureAccount(lpId, account);
        }
    }

    function _accountCall(uint256 lpId, address target, bytes memory data) internal returns (bytes memory) {
        return _accountCall(lpId, target, 0, data);
    }

    function _accountCall(uint256 lpId, address target, uint256 value, bytes memory data)
        internal
        returns (bytes memory)
    {
        // forge-lint: disable-next-line(reentrancy-balance)
        return PositionAccount(payable(_predictAccount(lpId))).execute(target, value, data);
    }

    function _accountApprove(uint256 lpId, address token, address spender, uint256 amount) internal {
        _checkReturn(token, _accountCall(lpId, token, abi.encodeCall(IERC20.approve, (spender, amount))));
    }

    function _accountTransfer(uint256 lpId, address token, address to, uint256 amount) internal {
        _checkReturn(token, _accountCall(lpId, token, abi.encodeCall(IERC20.transfer, (to, amount))));
    }

    /// @dev A token call succeeded: it returned true, or nothing from a contract (USDT-style)
    function _checkReturn(address token, bytes memory result) private view {
        bool ok = result.length == 0 ? token.code.length > 0 : abi.decode(result, (bool));
        if (!ok) revert SafeTransferLib.TransferFailed();
    }
}
