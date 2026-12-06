// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {FablesAdapter} from "../../adapters/FablesAdapter.sol";
import {ITriptychRewardsAdapter} from "../../interfaces/ITriptychRewardsAdapter.sol";
import {IFablesEmissionStream} from "../../interfaces/external/IFables.sol";
import {TriptychUniswapV4Router} from "./TriptychUniswapV4Router.sol";

/**
 *  @title  TriptychFablesRouter
 *  @notice TriptychUniswapV4Router for the Fables adapter. Adds CLAIM_REWARDS, for the adapter's FABLES, and
 *          SETTLE_REWARDS, which claims what Fables' emission stream settled to a position into it, so one call
 *          settles and pays (a claim, or a close)
 */
contract TriptychFablesRouter is TriptychUniswapV4Router {
    /// @notice DEX-local action (128): `(uint256 id, uint256 cumulative, bytes32[] proof)` claims the FABLES Fables'
    ///         emission stream settled to `id`'s account into it, skipping a leaf already claimed
    uint8 public constant ACTION_SETTLE_REWARDS = 128;

    /// @notice Fables' emission stream: FABLES settled hourly, one leaf per position's Fables account
    IFablesEmissionStream public immutable emissionStream;

    constructor(address adapter_, address weth_, address poolManager_, address pyth_, address emissionStream_)
        TriptychUniswapV4Router(adapter_, weth_, poolManager_, pyth_)
    {
        emissionStream = IFablesEmissionStream(emissionStream_);
    }

    /// @dev Rewards are paid to the user, never through the router
    function _runDex(Context memory ctx, uint8 action, bytes calldata p) internal override {
        if (action == uint8(Action.ClaimRewards)) {
            ITriptychRewardsAdapter(adapter)
                .claimRewards(ctx.user, _positionIdOf(ctx, abi.decode(p, (uint256))), ctx.user);
        } else if (action == ACTION_SETTLE_REWARDS) {
            (uint256 id, uint256 cumulative, bytes32[] memory proof) = abi.decode(p, (uint256, uint256, bytes32[]));
            _settle(_positionIdOf(ctx, id), cumulative, proof);
        } else {
            super._runDex(ctx, action, p);
        }
    }

    /// @dev The stream pays the leaf's own account whoever calls, so this pays no one but the position. A leaf
    ///      already claimed (by anyone) is skipped, so a plan doesn't fail on it; a proof of an older root reverts
    function _settle(uint256 positionId, uint256 cumulative, bytes32[] memory proof) private {
        uint256 leaf = uint160(FablesAdapter(payable(adapter)).accountOf(positionId));
        if (emissionStream.claimedOf(emissionStream.keyOf(0, leaf)) >= cumulative) return;
        emissionStream.claim(0, leaf, cumulative, proof);
    }
}
