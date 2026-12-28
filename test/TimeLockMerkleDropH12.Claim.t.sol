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
        _configureFixture(drop);
    }

    function _claim(uint256 index, uint256 leafIndex, address claimant) internal {
        bytes32[] memory proof = _proof(leafIndex);
        vm.prank(claimant);
        drop.claim(index, fixtureLeaves[leafIndex], proof);
    }

    /// @dev The claim fixture entry `i` was issued for: index `i`, from its own account.
    function _claimOwn(uint256 i) internal {
        _claim(i, i, _fixtureAccount(i));
    }

    function _expectInvalidProof(address caller, uint256 index, bytes32 leaf, bytes32[] memory proof) internal {
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        drop.claim(index, leaf, proof);
    }

    /// @dev A tree of entries `(indices[i], accounts[i])`, deployed and configured.
    function _deployEntries(uint256[] memory indices, address[] memory accounts)
        internal
        returns (TimeLockMerkleDropH12 other, bytes32[] memory leaves)
    {
        leaves = new bytes32[](indices.length);
        for (uint256 i; i < indices.length; ++i) {
            leaves[i] = _standardLeaf(indices[i], accounts[i]);
        }
        other = _deployConfigured(leaves, 0, indices[0], accounts[0]);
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
        assertEq(uint256(drop.leafEncoding()), uint256(TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount));
    }

    function test_Fixture_EveryLeafVerifies() public view {
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            assertTrue(drop.verifyLeaf(fixtureLeaves[i], _proof(i)));
            assertEq(drop.leafFor(i, _fixtureAccount(i)), fixtureLeaves[i]);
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
        _claimOwn(3);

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
        address account = _fixtureAccount(0);

        // Every attempt below comes from the account index 0 was issued to, so the proof is what fails.

        // Another entry's leaf with this entry's proof.
        _expectInvalidProof(account, 0, fixtureLeaves[1], proof);

        // Leaf that is not in the tree.
        _expectInvalidProof(account, 0, keccak256("stranger"), proof);

        // Tampered sibling.
        proof[0] = bytes32(uint256(proof[0]) ^ 1);
        _expectInvalidProof(account, 0, fixtureLeaves[0], proof);

        // Truncated proof.
        bytes32[] memory full = _proof(0);
        bytes32[] memory short = new bytes32[](full.length - 1);
        for (uint256 i; i < short.length; ++i) {
            short[i] = full[i];
        }
        _expectInvalidProof(account, 0, fixtureLeaves[0], short);

        // Empty proof for a real leaf.
        _expectInvalidProof(account, 0, fixtureLeaves[0], new bytes32[](0));

        // The account's own correctly derived leaf for an index that was never issued to it.
        _expectInvalidProof(account, 99, _standardLeaf(99, account), full);

        assertFalse(drop.isClaimed(0));
        assertFalse(drop.isClaimed(99));
        _assertRecord(0, address(0), bytes32(0), 0);

        // A failed attempt does not burn the index.
        _claimOwn(0);
        assertTrue(drop.isClaimed(0));
    }

    // ------------------------------------------------------------------ a leaf is bound to (index, caller)

    /// @dev Reviewer finding b0ad768a (a): a copy of a pending claim, sent first by someone else.
    function test_Claim_Reverts_WhenAnotherCallerCopiesAPendingClaim() public {
        vm.warp(UNLOCK_AT);
        address mallory = makeAddr("mallory");
        bytes memory aliceCalldata = abi.encodeCall(drop.claim, (0, fixtureLeaves[0], _proof(0)));

        vm.prank(mallory);
        (bool stolen, bytes memory reason) = address(drop).call(aliceCalldata);
        assertFalse(stolen, "front-runner recorded for someone else's leaf");
        assertEq(bytes4(reason), TimeLockMerkleDropH12.InvalidProof.selector);
        assertFalse(drop.isClaimed(0));

        // The copy cost the real participant nothing: the very same calldata still works for them.
        vm.prank(_fixtureAccount(0));
        (bool ok,) = address(drop).call(aliceCalldata);
        assertTrue(ok, "the participant's own claim failed");
        _assertRecord(0, _fixtureAccount(0), fixtureLeaves[0], UNLOCK_AT);
    }

    /// @dev Reviewer finding b0ad768a (b): a published leaf and proof replayed at other indices.
    function test_Claim_Reverts_WhenALeafIsReplayedAtAnotherIndex() public {
        vm.warp(UNLOCK_AT);
        _claimOwn(3);
        bytes32[] memory proof = _proof(3);
        address stranger = makeAddr("stranger");

        // By a stranger, at free indices inside and outside the issued range.
        _expectInvalidProof(stranger, 1, fixtureLeaves[3], proof);
        _expectInvalidProof(stranger, 1000, fixtureLeaves[3], proof);
        // By the leaf's own account at an index it was not issued for.
        _expectInvalidProof(_fixtureAccount(3), 4, fixtureLeaves[3], proof);
        // By another participant at their own index, with someone else's leaf.
        _expectInvalidProof(_fixtureAccount(4), 4, fixtureLeaves[3], proof);

        assertFalse(drop.isClaimed(1));
        assertFalse(drop.isClaimed(4));
        assertFalse(drop.isClaimed(1000));

        // Nobody was locked out.
        _claimOwn(1);
        _claimOwn(4);
    }

    /// @dev Reviewer finding b0ad768a (c): every inner node of the tree, presented as a leaf with
    /// the rest of a published proof, from the participant, a stranger and at several indices.
    function test_Claim_Reverts_WhenAnInnerNodeIsPresentedAsALeaf() public {
        vm.warp(UNLOCK_AT);
        address stranger = makeAddr("stranger");
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            bytes32[] memory proof = _proof(i);
            bytes32 node = fixtureLeaves[i];
            for (uint256 depth; depth < proof.length; ++depth) {
                node = MerkleTreeLib.hashPair(node, proof[depth]);
                bytes32[] memory tail = new bytes32[](proof.length - depth - 1);
                for (uint256 k; k < tail.length; ++k) {
                    tail[k] = proof[depth + 1 + k];
                }
                assertTrue(drop.verifyLeaf(node, tail), "an inner node is a member of the tree");
                _expectInvalidProof(stranger, i, node, tail);
                _expectInvalidProof(_fixtureAccount(i), i, node, tail);
                _expectInvalidProof(stranger, 500 + depth, node, tail);
            }
            assertFalse(drop.isClaimed(i));
        }
    }

    /// @dev Reviewer finding 52ad919b: the public root with an empty proof is a member by
    /// definition, and still not claimable by anyone at any index.
    function test_Claim_Reverts_WhenTheRootIsPresentedWithAnEmptyProof() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory empty = new bytes32[](0);
        assertTrue(drop.verifyLeaf(fixtureRoot, empty));
        for (uint256 index; index < 24; ++index) {
            _expectInvalidProof(address(0xBAD), index, fixtureRoot, empty);
            _expectInvalidProof(_fixtureAccount(index % FIXTURE_LEAVES), index, fixtureRoot, empty);
            assertFalse(drop.isClaimed(index));
        }
    }

    /// @dev A one-entry tree is its own root. Its participant claims with an empty proof; nobody
    /// else can, although the leaf is the public root.
    function test_Claim_SingleLeafTree_OnlyItsParticipantClaimsWithAnEmptyProof() public {
        address only = makeAddr("only participant");
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = _standardLeaf(0, only);
        TimeLockMerkleDropH12 single = _deployConfigured(leaves, 0, 0, only);
        assertEq(single.MERKLE_ROOT(), leaves[0]);
        bytes32[] memory empty = new bytes32[](0);

        vm.warp(UNLOCK_AT);
        vm.prank(address(0xBAD));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        single.claim(0, leaves[0], empty);
        vm.prank(only);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        single.claim(1, leaves[0], empty);

        vm.prank(only);
        single.claim(0, leaves[0], empty);
        (address claimant,,) = single.claimRecord(0);
        assertEq(claimant, only);
    }

    function testFuzz_Claim_OnlyTheIssuedAccountAtTheIssuedIndex(uint256 leafSeed, uint256 index, address caller)
        public
    {
        uint256 leafIndex = leafSeed % FIXTURE_LEAVES;
        vm.assume(index != leafIndex || caller != _fixtureAccount(leafIndex));
        vm.warp(UNLOCK_AT);
        _expectInvalidProof(caller, index, fixtureLeaves[leafIndex], _proof(leafIndex));
        assertFalse(drop.isClaimed(index));
    }

    function test_Claim_CheckOrder() public {
        bytes32[] memory bad = new bytes32[](1);

        // Time before proof.
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), bad);

        // Claimed before proof.
        vm.warp(UNLOCK_AT);
        _claimOwn(0);
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(0, bytes32(0), bad);

        // Expiry before claimed and before proof.
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(0, bytes32(0), bad);
    }

    function test_Claim_RecordsSurviveExpiry() public {
        vm.warp(UNLOCK_AT + 1234);
        _claimOwn(5);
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
            _claimOwn(i);
        }
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            assertTrue(drop.isClaimed(i));
            _assertRecord(i, _fixtureAccount(i), fixtureLeaves[i], UNLOCK_AT + i * 3600);
        }
        assertFalse(drop.isClaimed(FIXTURE_LEAVES));
    }

    // ------------------------------------------------------------------ storage layout

    function test_Bitmap_IsPacked256IndicesPerWord() public {
        vm.warp(UNLOCK_AT);
        uint256[] memory indices = new uint256[](6);
        address[] memory accounts = new address[](6);
        indices[0] = 0;
        indices[1] = 1;
        indices[2] = 255;
        indices[3] = 256;
        indices[4] = 511;
        indices[5] = type(uint256).max;
        for (uint256 i; i < indices.length; ++i) {
            accounts[i] = _fixtureAccount(i);
        }
        bytes32[] memory leaves;
        (drop, leaves) = _deployEntries(indices, accounts);
        for (uint256 i; i < indices.length; ++i) {
            vm.prank(accounts[i]);
            drop.claim(indices[i], leaves[i], MerkleTreeLib.proof(leaves, i));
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
        _claimOwn(4);

        bytes32 base = keccak256(abi.encode(uint256(4), RECORDS_SLOT));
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

        // A tree in which `(index, claimant)` is one of five entries, at a fuzzed position.
        uint256 position = leafSeed % 5;
        uint256[] memory indices = new uint256[](5);
        address[] memory accounts = new address[](5);
        for (uint256 i; i < 5; ++i) {
            indices[i] = uint256(keccak256(abi.encode("filler index", leafSeed, i)));
            accounts[i] = _fixtureAccount(i);
        }
        indices[position] = index;
        accounts[position] = claimant;
        bytes32[] memory leaves;
        (drop, leaves) = _deployEntries(indices, accounts);
        bytes32 leaf = leaves[position];
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);

        vm.warp(timestamp);
        assertTrue(drop.isWindowOpen());
        assertFalse(drop.isClaimed(index));

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.DropClaimed(12, index, claimant, leaf, uint64(timestamp));
        vm.prank(claimant);
        drop.claim(index, leaf, proof);

        assertTrue(drop.isClaimed(index));
        _assertRecord(index, claimant, leaf, timestamp);

        vm.prank(claimant);
        vm.expectRevert(TimeLockMerkleDropH12.AlreadyClaimed.selector);
        drop.claim(index, leaf, proof);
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
        uint256[] memory indices = new uint256[](2);
        address[] memory accounts = new address[](2);
        indices[0] = claimed;
        indices[1] = other;
        accounts[0] = _fixtureAccount(0);
        accounts[1] = _fixtureAccount(1);
        bytes32[] memory leaves;
        (drop, leaves) = _deployEntries(indices, accounts);

        vm.warp(UNLOCK_AT);
        vm.prank(accounts[0]);
        drop.claim(claimed, leaves[0], MerkleTreeLib.proof(leaves, 0));
        assertTrue(drop.isClaimed(claimed));
        assertFalse(drop.isClaimed(other));
        _assertRecord(other, address(0), bytes32(0), 0);

        vm.prank(accounts[1]);
        drop.claim(other, leaves[1], MerkleTreeLib.proof(leaves, 1));
        _assertRecord(claimed, accounts[0], leaves[0], UNLOCK_AT);
        _assertRecord(other, accounts[1], leaves[1], UNLOCK_AT);
    }

    function testFuzz_Claim_TamperedProofReverts(uint256 leafSeed, uint256 position, uint256 flip) public {
        uint256 leafIndex = leafSeed % FIXTURE_LEAVES;
        bytes32[] memory proof = _proof(leafIndex);
        position = bound(position, 0, proof.length - 1);
        flip = bound(flip, 1, type(uint256).max);
        proof[position] = bytes32(uint256(proof[position]) ^ flip);

        vm.warp(UNLOCK_AT);
        _expectInvalidProof(_fixtureAccount(leafIndex), leafIndex, fixtureLeaves[leafIndex], proof);
    }

    function testFuzz_Claim_RandomTree(uint8 size, uint256 pick, uint256 salt) public {
        uint256 count = bound(size, 1, 33);
        uint256[] memory indices = new uint256[](count);
        address[] memory accounts = new address[](count);
        for (uint256 i; i < count; ++i) {
            indices[i] = i;
            accounts[i] = address(uint160(uint256(keccak256(abi.encode(salt, i)))));
        }
        (TimeLockMerkleDropH12 other, bytes32[] memory leaves) = _deployEntries(indices, accounts);
        pick = pick % count;
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, pick);

        vm.warp(UNLOCK_AT);
        vm.prank(address(uint160(accounts[pick]) ^ 1));
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        other.claim(pick, leaves[pick], proof);

        vm.prank(accounts[pick]);
        other.claim(pick, leaves[pick], proof);
        assertTrue(other.isClaimed(pick));
    }
}
