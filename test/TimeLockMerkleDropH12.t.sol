// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @notice The contract exactly as deployed: baked-in parameters, views and time gating.
contract TimeLockMerkleDropH12Test is DropFixture {
    TimeLockMerkleDropH12 internal drop;

    function setUp() public {
        drop = new TimeLockMerkleDropH12();
    }

    // ------------------------------------------------------------------ parameters

    function test_BakedInParameters() public view {
        assertEq(drop.DROP_HOUR(), 12);
        assertEq(drop.UNLOCK_AT(), 1_798_693_200);
        assertEq(drop.EXPIRES_AT(), 1_798_779_600);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86_400);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 24 hours);
        assertEq(drop.MERKLE_ROOT(), 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394);
        assertEq(drop.OWNER(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertEq(drop.owner(), drop.OWNER());
    }

    function test_SymbolAndTotalSupply() public view {
        assertEq(drop.symbol(), "TLMD12");
        assertEq(drop.totalSupply(), 0);
    }

    function test_OwnerIsNeitherDeployerNorOrigin() public view {
        assertTrue(drop.owner() != address(this));
        assertTrue(drop.owner() != tx.origin);
        assertTrue(drop.owner() != address(0));
    }

    function testFuzz_ConstructorNeverRevertsOnTimestamp(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH12 fresh = new TimeLockMerkleDropH12();
        assertGt(address(fresh).code.length, 0);
        assertEq(fresh.UNLOCK_AT(), UNLOCK_AT);
        assertEq(fresh.EXPIRES_AT(), EXPIRES_AT);
        assertEq(fresh.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    function test_ConstructorAtBoundaryTimestamps() public {
        uint256[7] memory stamps =
            [uint256(0), 1, UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT, type(uint256).max];
        for (uint256 i; i < stamps.length; ++i) {
            vm.warp(stamps[i]);
            assertGt(address(new TimeLockMerkleDropH12()).code.length, 0);
        }
    }

    function test_ConstructorTakesNoArgumentsAndNoValue() public {
        bytes memory initCode = type(TimeLockMerkleDropH12).creationCode;
        address plain;
        address funded;
        assembly ("memory-safe") {
            plain := create(0, add(initCode, 32), mload(initCode))
        }
        assertGt(plain.code.length, 0, "zero-argument deployment failed");
        vm.deal(address(this), 1 ether);
        assembly ("memory-safe") {
            funded := create(1, add(initCode, 32), mload(initCode))
        }
        assertEq(funded, address(0), "constructor must not be payable");
    }

    function test_RuntimeFitsEip170() public view {
        assertLe(address(drop).code.length, 24_576);
    }

    // ------------------------------------------------------------------ window

    function test_IsWindowOpen_Boundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen());
    }

    function testFuzz_IsWindowOpen(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(drop.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    // ------------------------------------------------------------------ time gates on the real root

    /// @dev The time checks come first, so they are observable without a valid proof.
    function test_Claim_RevertsNotYetUnlocked_OneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(0, bytes32(uint256(1)), new bytes32[](0));
        assertFalse(drop.isClaimed(0));
    }

    function test_Claim_RevertsDropExpired_AtExpiry() public {
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(0, bytes32(uint256(1)), new bytes32[](0));
        assertFalse(drop.isClaimed(0));
    }

    function testFuzz_Claim_RevertsBeforeUnlock(
        uint256 timestamp,
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof
    ) public {
        timestamp = bound(timestamp, 0, UNLOCK_AT - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(index, leaf, proof);
    }

    function testFuzz_Claim_RevertsFromExpiryOn(
        uint256 timestamp,
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof
    ) public {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(index, leaf, proof);
    }

    function testFuzz_Claim_RevertsInvalidProof_InsideWindow(
        uint256 timestamp,
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof
    ) public {
        vm.assume(!MerkleProof.verifyCalldata(proof, PRODUCTION_ROOT, leaf));
        _forceEncoding(drop, TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount);
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    /// @dev Even the caller's own correctly derived leaf fails without membership in the real tree.
    function testFuzz_Claim_RevertsInvalidProof_ForOwnLeafNotInTheTree(
        uint8 encodingSeed,
        uint256 index,
        address caller,
        bytes32[] calldata proof
    ) public {
        TimeLockMerkleDropH12.LeafEncoding encoding = TimeLockMerkleDropH12.LeafEncoding(bound(encodingSeed, 1, 6));
        bytes32 leaf = _referenceLeaf(encoding, index, caller);
        vm.assume(!MerkleProof.verifyCalldata(proof, PRODUCTION_ROOT, leaf));
        _forceEncoding(drop, encoding);
        assertEq(drop.leafFor(index, caller), leaf);

        vm.warp(UNLOCK_AT);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    // ------------------------------------------------------------------ verifyLeaf

    function testFuzz_VerifyLeaf_MatchesOpenZeppelin(bytes32 leaf, bytes32[] calldata proof) public view {
        assertEq(drop.verifyLeaf(leaf, proof), MerkleProof.verify(proof, PRODUCTION_ROOT, leaf));
    }

    function test_VerifyLeaf_RejectsArbitraryLeaf() public view {
        assertFalse(drop.verifyLeaf(bytes32(0), new bytes32[](0)));
        assertFalse(drop.verifyLeaf(keccak256("not a leaf"), new bytes32[](3)));
    }

    /// @dev Reviewer finding 52ad919b on the unmodified contract and the production root.
    /// `verifyLeaf` is the brief's membership check, under which the root is its own leaf with an
    /// empty proof. `claim` refuses it: while the encoding is unset, and under every encoding,
    /// for any caller, at any index, at both ends of the window.
    function test_Claim_RootWithEmptyProofNeverClaims_OnProductionRoot() public {
        bytes32[] memory empty = new bytes32[](0);
        assertTrue(drop.verifyLeaf(PRODUCTION_ROOT, empty));
        uint256[2] memory stamps = [UNLOCK_AT, EXPIRES_AT - 1];

        for (uint256 t; t < stamps.length; ++t) {
            vm.warp(stamps[t]);
            vm.prank(address(0xBAD));
            vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingNotSet.selector);
            drop.claim(0, PRODUCTION_ROOT, empty);
        }

        for (uint256 encoding = 1; encoding <= 6; ++encoding) {
            TimeLockMerkleDropH12 fresh = new TimeLockMerkleDropH12();
            _forceEncoding(fresh, TimeLockMerkleDropH12.LeafEncoding(encoding));
            for (uint256 t; t < stamps.length; ++t) {
                vm.warp(stamps[t]);
                for (uint256 index; index < 24; ++index) {
                    vm.prank(address(0xBAD));
                    vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                    fresh.claim(index, PRODUCTION_ROOT, empty);
                    vm.prank(OWNER);
                    vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                    fresh.claim(index, PRODUCTION_ROOT, empty);
                    assertFalse(fresh.isClaimed(index));
                }
            }
        }
    }

    function testFuzz_Claim_RootWithEmptyProofNeverClaims(uint8 encodingSeed, uint256 index, address caller) public {
        _forceEncoding(drop, TimeLockMerkleDropH12.LeafEncoding(bound(encodingSeed, 1, 6)));
        vm.warp(UNLOCK_AT);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, PRODUCTION_ROOT, new bytes32[](0));
        assertFalse(drop.isClaimed(index));
    }

    // ------------------------------------------------------------------ no extra surface

    /// @dev No pause, no ownership transfer, no mint, no upgrade, no root setter, no ERC-20 surface,
    /// no way to clear or re-point the leaf encoding, and no fallback that would swallow such
    /// calls: each selector reverts even for the owner.
    function test_NoPauseUpgradeMintOrAdminSurface() public {
        string[20] memory signatures = [
            "setLeafEncoding(uint8)",
            "resetLeafEncoding()",
            "setOwner(address)",
            "setWindow(uint256,uint256)",
            "pause()",
            "unpause()",
            "paused()",
            "transferOwnership(address)",
            "renounceOwnership()",
            "acceptOwnership()",
            "mint(address,uint256)",
            "burn(uint256)",
            "upgradeTo(address)",
            "upgradeToAndCall(address,bytes)",
            "initialize()",
            "setMerkleRoot(bytes32)",
            "balanceOf(address)",
            "transfer(address,uint256)",
            "sweep(address)",
            "withdraw()"
        ];
        vm.warp(EXPIRES_AT + 1);
        for (uint256 i; i < signatures.length; ++i) {
            bytes memory data = abi.encodePacked(bytes4(keccak256(bytes(signatures[i]))), new bytes(96));
            vm.prank(OWNER);
            (bool ok,) = address(drop).call(data);
            assertFalse(ok, signatures[i]);
        }
    }

    function test_UnclaimedRecordIsEmpty() public view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(42);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        assertFalse(drop.isClaimed(42));
    }
}
