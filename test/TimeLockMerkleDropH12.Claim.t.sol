// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @notice Claim behaviour with real multi-level proofs: production bytecode, fixture root.
contract TimeLockMerkleDropH12ClaimTest is DropFixture {
    TimeLockMerkleDropH12 internal drop;
    uint256 internal replaced;

    /// @dev ReentrancyGuard's `_status` occupies slot 0.
    uint256 internal constant BITMAP_SLOT = 1;
    uint256 internal constant RECORDS_SLOT = 2;

    function setUp() public {
        _buildFixtureTree();
        (drop, replaced) = _deployWithRoot(fixtureRoot);
    }

    function _claim(uint256 index, uint256 leafIndex, address claimant) internal {
        bytes32[] memory proof = _proof(leafIndex);
        vm.prank(claimant);
        drop.claim(index, fixtureLeaves[leafIndex], proof);
    }

    function _assertRecord(uint256 index, address claimant, bytes32 leaf, uint256 claimedAt) internal view {
        (address gotClaimant, bytes32 gotLeaf, uint64 gotClaimedAt) = drop.claimRecord(index);
        assertEq(gotClaimant, claimant, "claimant");
        assertEq(gotLeaf, leaf, "leaf");
        assertEq(gotClaimedAt, claimedAt, "claimedAt");
    }

    // ------------------------------------------------------------------ fixture soundness

    function test_Fixture_IsProductionBytecodeWithOnlyTheRootSwapped() public {
        TimeLockMerkleDropH12 production = new TimeLockMerkleDropH12();
        bytes memory patched = address(drop).code;
        assertEq(patched.length, address(production).code.length);
        assertTrue(keccak256(patched) != keccak256(address(production).code));

        uint256 restored = _replacePush32(patched, fixtureRoot, PRODUCTION_ROOT);
        assertEq(restored, replaced);
        assertEq(keccak256(patched), keccak256(address(production).code), "differs beyond the root literal");

        assertEq(drop.MERKLE_ROOT(), fixtureRoot);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.DROP_HOUR(), 12);
    }

    function test_Fixture_EveryLeafVerifies() public view {
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            assertTrue(drop.verifyLeaf(fixtureLeaves[i], _proof(i)));
        }
        assertFalse(drop.verifyLeaf(fixtureLeaves[0], _proof(1)));
        assertFalse(drop.verifyLeaf(keccak256("stranger"), _proof(0)));
    }

    // ------------------------------------------------------------------ the five required edges

    function test_Claim_Reverts_AtUnlockMinusOne() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory proof = _proof(0);
        vm.prank(_fixtureAccount(0));
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(0, fixtureLeaves[0], proof);
        assertFalse(drop.isClaimed(0));
        _assertRecord(0, address(0), bytes32(0), 0);
    }

    function test_Claim_Succeeds_AtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(0);
        address claimant = _fixtureAccount(0);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.DropClaimed(12, 0, claimant, fixtureLeaves[0], uint64(UNLOCK_AT));
        vm.prank(claimant);
        drop.claim(0, fixtureLeaves[0], proof);

        assertTrue(drop.isClaimed(0));
        _assertRecord(0, claimant, fixtureLeaves[0], UNLOCK_AT);
    }

    function test_Claim_Succeeds_AtExpiryMinusOne() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory proof = _proof(6);
        address claimant = _fixtureAccount(6);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.DropClaimed(12, 6, claimant, fixtureLeaves[6], uint64(EXPIRES_AT - 1));
        vm.prank(claimant);
        drop.claim(6, fixtureLeaves[6], proof);

        assertTrue(drop.isClaimed(6));
        _assertRecord(6, claimant, fixtureLeaves[6], EXPIRES_AT - 1);
    }

    function test_Claim_Reverts_Duplicate() public {
        vm.warp(UNLOCK_AT);
        _claim(3, 3, _fixtureAccount(3));

        // Same caller, same leaf.
        bytes32[] memory proof = _proof(3);
        vm.prank(_fixtureAccount(3));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(3, fixtureLeaves[3], proof);

        // Another caller with another valid leaf, later in the window.
        vm.warp(EXPIRES_AT - 1);
        proof = _proof(4);
        vm.prank(_fixtureAccount(4));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(3, fixtureLeaves[4], proof);

        // The first record is intact.
        _assertRecord(3, _fixtureAccount(3), fixtureLeaves[3], UNLOCK_AT);
    }

    function test_Claim_Reverts_AtExpiry() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory proof = _proof(0);
        vm.prank(_fixtureAccount(0));
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(0, fixtureLeaves[0], proof);
        assertFalse(drop.isClaimed(0));
    }

    // ------------------------------------------------------------------ further failure paths

    function test_Claim_Reverts_InvalidProof() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(0);

        // Wrong leaf for the proof.
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, fixtureLeaves[1], proof);

        // Leaf that is not in the tree.
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, keccak256("stranger"), proof);

        // Tampered sibling.
        proof[0] = bytes32(uint256(proof[0]) ^ 1);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, fixtureLeaves[0], proof);

        // Truncated proof.
        bytes32[] memory full = _proof(0);
        bytes32[] memory short = new bytes32[](full.length - 1);
        for (uint256 i; i < short.length; ++i) {
            short[i] = full[i];
        }
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, fixtureLeaves[0], short);

        // Empty proof for a real leaf.
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(0, fixtureLeaves[0], new bytes32[](0));

        assertFalse(drop.isClaimed(0));
        _assertRecord(0, address(0), bytes32(0), 0);

        // A failed attempt does not burn the index.
        _claim(0, 0, _fixtureAccount(0));
        assertTrue(drop.isClaimed(0));
    }

    function test_Claim_CheckOrder() public {
        bytes32[] memory bad = new bytes32[](1);

        // Time before proof.
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), bad);

        // Claimed before proof.
        vm.warp(UNLOCK_AT);
        _claim(0, 0, _fixtureAccount(0));
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(0, bytes32(0), bad);

        // Expiry before claimed and before proof.
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(0, bytes32(0), bad);
    }

    function test_Claim_RecordsSurviveExpiry() public {
        vm.warp(UNLOCK_AT + 1234);
        _claim(5, 5, _fixtureAccount(5));
        vm.warp(EXPIRES_AT + 365 days);
        assertTrue(drop.isClaimed(5));
        _assertRecord(5, _fixtureAccount(5), fixtureLeaves[5], UNLOCK_AT + 1234);
    }

    function test_Claim_IsNotPayable_AndMovesNoValue() public {
        vm.warp(UNLOCK_AT);
        vm.deal(address(drop), 3 ether);
        address claimant = _fixtureAccount(2);
        vm.deal(claimant, 1 ether);
        bytes memory data = abi.encodeCall(drop.claim, (2, fixtureLeaves[2], _proof(2)));

        vm.prank(claimant);
        (bool ok,) = address(drop).call{value: 1}(data);
        assertFalse(ok, "claim accepted ETH");

        vm.prank(claimant);
        (ok,) = address(drop).call(data);
        assertTrue(ok);
        assertEq(address(drop).balance, 3 ether, "claim moved ETH out");
        assertEq(claimant.balance, 1 ether, "claim charged a fee");
        assertEq(drop.totalSupply(), 0);
    }

    function test_Claim_AllFixtureLeaves() public {
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            vm.warp(UNLOCK_AT + i * 3600);
            _claim(i, i, _fixtureAccount(i));
        }
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            assertTrue(drop.isClaimed(i));
            _assertRecord(i, _fixtureAccount(i), fixtureLeaves[i], UNLOCK_AT + i * 3600);
        }
        assertFalse(drop.isClaimed(FIXTURE_LEAVES));
    }

    /// @dev Documented design property (README, known limitations): the brief checks the proof of
    /// `leaf` only, so the contract binds a leaf neither to `index` nor to the caller.
    function test_Documented_LeafIsNotBoundToIndexOrCaller() public {
        vm.warp(UNLOCK_AT);
        address stranger = makeAddr("stranger");
        _claim(1000, 3, stranger);
        _claim(1001, 3, stranger);
        _assertRecord(1000, stranger, fixtureLeaves[3], UNLOCK_AT);
        _assertRecord(1001, stranger, fixtureLeaves[3], UNLOCK_AT);
        assertFalse(drop.isClaimed(3));
    }

    // ------------------------------------------------------------------ storage layout

    function test_Bitmap_IsPacked256IndicesPerWord() public {
        vm.warp(UNLOCK_AT);
        uint256[6] memory indices = [uint256(0), 1, 255, 256, 511, type(uint256).max];
        for (uint256 i; i < indices.length; ++i) {
            _claim(indices[i], i, _fixtureAccount(i));
        }

        bytes32 word0 = vm.load(address(drop), keccak256(abi.encode(uint256(0), BITMAP_SLOT)));
        bytes32 word1 = vm.load(address(drop), keccak256(abi.encode(uint256(1), BITMAP_SLOT)));
        bytes32 wordLast = vm.load(address(drop), keccak256(abi.encode(type(uint256).max >> 8, BITMAP_SLOT)));
        assertEq(uint256(word0), (1 << 0) | (1 << 1) | (1 << 255));
        assertEq(uint256(word1), (1 << 0) | (1 << 255));
        assertEq(uint256(wordLast), 1 << 255);

        for (uint256 i; i < indices.length; ++i) {
            assertTrue(drop.isClaimed(indices[i]));
        }
        assertFalse(drop.isClaimed(2));
        assertFalse(drop.isClaimed(254));
        assertFalse(drop.isClaimed(257));
        assertFalse(drop.isClaimed(510));
        assertFalse(drop.isClaimed(512));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
    }

    function test_Record_PacksClaimantAndTimestampInOneSlot() public {
        vm.warp(UNLOCK_AT + 77);
        address claimant = _fixtureAccount(4);
        _claim(9, 4, claimant);

        bytes32 base = keccak256(abi.encode(uint256(9), RECORDS_SLOT));
        bytes32 packed = vm.load(address(drop), base);
        bytes32 leaf = vm.load(address(drop), bytes32(uint256(base) + 1));
        assertEq(uint256(packed), uint256(uint160(claimant)) | ((UNLOCK_AT + 77) << 160));
        assertEq(leaf, fixtureLeaves[4]);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_Claim_AnywhereInsideWindow(uint256 timestamp, uint256 index, uint256 leafSeed, address claimant)
        public
    {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        uint256 leafIndex = leafSeed % FIXTURE_LEAVES;
        vm.warp(timestamp);
        assertTrue(drop.isWindowOpen());
        assertFalse(drop.isClaimed(index));

        bytes32[] memory proof = _proof(leafIndex);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.DropClaimed(12, index, claimant, fixtureLeaves[leafIndex], uint64(timestamp));
        vm.prank(claimant);
        drop.claim(index, fixtureLeaves[leafIndex], proof);

        assertTrue(drop.isClaimed(index));
        _assertRecord(index, claimant, fixtureLeaves[leafIndex], timestamp);

        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(index, fixtureLeaves[leafIndex], proof);
    }

    function testFuzz_Claim_OutsideWindowAlwaysReverts(uint256 timestamp, uint256 index, uint256 leafSeed) public {
        vm.assume(timestamp < UNLOCK_AT || timestamp >= EXPIRES_AT);
        uint256 leafIndex = leafSeed % FIXTURE_LEAVES;
        vm.warp(timestamp);
        assertFalse(drop.isWindowOpen());

        bytes32[] memory proof = _proof(leafIndex);
        vm.expectRevert(
            timestamp < UNLOCK_AT
                ? TimeLockMerkleDropH12.NotYetUnlocked.selector
                : TimeLockMerkleDropH12.DropExpired.selector
        );
        drop.claim(index, fixtureLeaves[leafIndex], proof);
        assertFalse(drop.isClaimed(index));
    }

    function testFuzz_Claim_TouchesOnlyItsOwnIndex(uint256 claimed, uint256 other) public {
        vm.assume(claimed != other);
        vm.warp(UNLOCK_AT);
        _claim(claimed, 0, _fixtureAccount(0));
        assertTrue(drop.isClaimed(claimed));
        assertFalse(drop.isClaimed(other));
        _assertRecord(other, address(0), bytes32(0), 0);

        _claim(other, 1, _fixtureAccount(1));
        _assertRecord(claimed, _fixtureAccount(0), fixtureLeaves[0], UNLOCK_AT);
        _assertRecord(other, _fixtureAccount(1), fixtureLeaves[1], UNLOCK_AT);
    }

    function testFuzz_Claim_TamperedProofReverts(uint256 leafSeed, uint256 position, uint256 flip) public {
        uint256 leafIndex = leafSeed % FIXTURE_LEAVES;
        bytes32[] memory proof = _proof(leafIndex);
        position = bound(position, 0, proof.length - 1);
        flip = bound(flip, 1, type(uint256).max);
        proof[position] = bytes32(uint256(proof[position]) ^ flip);

        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(leafIndex, fixtureLeaves[leafIndex], proof);
    }

    function testFuzz_Claim_RandomTree(uint8 size, uint256 pick, uint256 salt) public {
        uint256 count = bound(size, 1, 33);
        bytes32[] memory leaves = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(salt, i))));
        }
        (TimeLockMerkleDropH12 other,) = _deployWithRoot(MerkleTreeLib.root(leaves));
        pick = pick % count;

        vm.warp(UNLOCK_AT);
        other.claim(pick, leaves[pick], MerkleTreeLib.proof(leaves, pick));
        assertTrue(other.isClaimed(pick));
    }
}
