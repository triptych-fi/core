// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IFablesEmissionStream} from "../../src/interfaces/external/IFables.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";

/// @dev A real FABLES settlement claimed with its published proof: the leaf of a wallet staked through Fables' app, in
///      the root of 2026-11-24 09:00 UTC (`stream/latest.json`), at a block where it was the latest and unclaimed
contract FablesStreamForkTest is Test {
    uint256 constant FORK_BLOCK = 122_223_960;
    IFablesEmissionStream constant STREAM = IFablesEmissionStream(0x4aA54fA62bC8f6052fB4D3494A3fA79741Bda14c);
    IERC20 constant FABLES = IERC20(0xb63d07CEf74bE747231d601bb2FAa6B252c68106);

    bytes32 constant ROOT = 0x53bd6a3e6258c00084fc9bcf98364086584cdda2ab268218ea87b51736b6fcea;
    address constant HOLDER = 0x6F2E77652a63bad7F7Be7625e20f0eB7E54bB23B;
    uint256 constant CUMULATIVE = 357_200_511_993_572_779;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);
    }

    function _proof() internal pure returns (bytes32[] memory proof) {
        proof = new bytes32[](12);
        proof[0] = 0x024feefca52d887849855ad1a1657164164a469ead0bde061a30d2e373d8a5dc;
        proof[1] = 0xf6e5162504ddec4acd2d041d2aae16d8c6e06195bddfe23dca70c8afd4a1dd22;
        proof[2] = 0xe3fc1b3da7be9a2b6e9ec0bcbdd59a79e0f8235cb96963dd22fd00bf91f5fb5e;
        proof[3] = 0x941a323c7baf795791e4160731ab24b4774596102f2f65fbf3392f28dd6a60ec;
        proof[4] = 0xb8d062aed558fadef976605835c1178d2cfa7eb14f2b8254cc2528b618ea7d5c;
        proof[5] = 0x4a088ef812bbab7f86e0b2e8b79f5c62bd83519819fbc88ee5c6b679719dcaba;
        proof[6] = 0x97279c38f87ace648d6b2d330c1ae1a483b269b9161aa4c0c669bce2283a5a65;
        proof[7] = 0xb5c84fa8be2b6bec9a2cd1ab6d0bc5a78aa7c153af30ea0017f31bebb5546e79;
        proof[8] = 0xb930ae2e1d261b7af724933f47cdfaf846f366b6e3dae756ee48c55e34f86ba1;
        proof[9] = 0x8e743f031b248edfdccb66a6de3c4b00295d391a85a2494bcc023a6b753a743c;
        proof[10] = 0x9bb9cdffe043e44cb5a4a5c7e3f912d9f4144cea85297f03c9e6f0b516904d7d;
        proof[11] = 0xfa1dcaa70778fc332322e5ea77ec2f65cf77642b93dd4c840f49f77a139571ab;
    }

    function test_fork_fables_publishedRootIsTheLatest() public view {
        (bytes32 root,,) = STREAM.rootAt(STREAM.rootCount() - 1);
        assertEq(root, ROOT);
    }

    /// @dev What the app does for a position's account: anyone claims, the leaf's account is paid
    function test_fork_fables_anyoneClaimsALeafForItsAccount() public {
        uint256 before = FABLES.balanceOf(HOLDER);
        vm.prank(makeAddr("stranger"));
        STREAM.claim(0, uint160(HOLDER), CUMULATIVE, _proof());
        assertEq(FABLES.balanceOf(HOLDER) - before, CUMULATIVE);
        assertEq(FABLES.balanceOf(makeAddr("stranger")), 0);
    }

    function test_fork_fables_aLeafPaysOnce() public {
        STREAM.claim(0, uint160(HOLDER), CUMULATIVE, _proof());
        vm.expectRevert(bytes4(keccak256("NothingToClaim()")));
        STREAM.claim(0, uint160(HOLDER), CUMULATIVE, _proof());
    }

    function test_fork_fables_aWrongAmountIsRefused() public {
        vm.expectRevert(bytes4(keccak256("InvalidProof()")));
        STREAM.claim(0, uint160(HOLDER), CUMULATIVE + 1, _proof());
    }
}
