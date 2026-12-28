// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @notice The owner's one-time `setLeafEncoding`, in both states (unset and set), and claims
/// under every encoding. Production bytecode, fixture roots.
contract TimeLockMerkleDropH12EncodingTest is DropFixture {
    uint256 internal constant ENTRIES = 5;

    TimeLockMerkleDropH12 internal drop;

    event LeafEncodingSet(
        TimeLockMerkleDropH12.LeafEncoding indexed encoding, uint256 witnessIndex, address witnessAccount
    );

    function setUp() public {
        _buildFixtureTree();
        (drop,) = _deployWithRoot(fixtureRoot);
    }

    function _standard() internal pure returns (TimeLockMerkleDropH12.LeafEncoding) {
        return TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount;
    }

    function _unset() internal pure returns (TimeLockMerkleDropH12.LeafEncoding) {
        return TimeLockMerkleDropH12.LeafEncoding.Unset;
    }

    /// @dev Entry `i` of an encoding's tree is issued to `(index 10 + i, _fixtureAccount(i))`.
    function _entryIndex(uint256 i) internal pure returns (uint256) {
        return 10 + i;
    }

    function _leavesFor(TimeLockMerkleDropH12.LeafEncoding encoding) internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](ENTRIES);
        for (uint256 i; i < ENTRIES; ++i) {
            leaves[i] = _referenceLeaf(encoding, _entryIndex(i), _fixtureAccount(i));
        }
    }

    // ------------------------------------------------------------------ unset

    function test_Unset_IsTheStateAfterDeployment() public {
        TimeLockMerkleDropH12 production = new TimeLockMerkleDropH12();
        assertEq(uint256(production.leafEncoding()), uint256(_unset()));
        assertEq(vm.load(address(production), bytes32(ENCODING_SLOT)), bytes32(0));
        vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingNotSet.selector);
        production.leafFor(0, address(this));
    }

    /// @dev Until the owner configures the encoding, the claim feature is off: a genuine claim
    /// reverts with a clear error, changes nothing and works unchanged once the encoding is set.
    function test_Unset_GenuineClaimWaits_ThenSucceedsOnceSet() public {
        bytes32[] memory proof = _proof(2);
        address claimant = _fixtureAccount(2);

        vm.warp(UNLOCK_AT);
        vm.prank(claimant);
        vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingNotSet.selector);
        drop.claim(2, fixtureLeaves[2], proof);
        assertFalse(drop.isClaimed(2));

        // Setting it inside the window is allowed.
        vm.warp(UNLOCK_AT + 1 hours);
        _configureFixture(drop);
        vm.prank(claimant);
        drop.claim(2, fixtureLeaves[2], proof);
        (address recorded, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(2);
        assertEq(recorded, claimant);
        assertEq(leaf, fixtureLeaves[2]);
        assertEq(claimedAt, UNLOCK_AT + 1 hours);
    }

    function test_Unset_TimeErrorsComeFirst() public {
        bytes32[] memory proof = _proof(0);
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        drop.claim(0, fixtureLeaves[0], proof);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(0, fixtureLeaves[0], proof);
    }

    function testFuzz_Unset_NothingClaims(
        uint256 timestamp,
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof,
        address caller
    ) public {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingNotSet.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    // ------------------------------------------------------------------ setLeafEncoding gating

    function test_Set_OwnerOnly() public {
        bytes32[] memory proof = _proof(0);
        address[3] memory callers = [address(this), _fixtureAccount(0), address(drop)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
            drop.setLeafEncoding(_standard(), 0, _fixtureAccount(0), proof);
        }
        assertEq(uint256(drop.leafEncoding()), uint256(_unset()));
    }

    function testFuzz_Set_RevertsForAnyoneButTheOwner(address caller, uint8 encodingSeed, uint256 timestamp) public {
        vm.assume(caller != OWNER);
        vm.warp(timestamp);
        bytes32[] memory proof = _proof(0);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.setLeafEncoding(
            TimeLockMerkleDropH12.LeafEncoding(bound(encodingSeed, 0, 6)), 0, _fixtureAccount(0), proof
        );
        assertEq(uint256(drop.leafEncoding()), uint256(_unset()));
    }

    function test_Set_RevertsForUnset() public {
        bytes32[] memory proof = _proof(0);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidLeafEncoding.selector);
        drop.setLeafEncoding(_unset(), 0, _fixtureAccount(0), proof);
    }

    function test_Set_RevertsForAnEncodingOutsideTheEnum() public {
        bytes memory data = abi.encodeWithSelector(
            TimeLockMerkleDropH12.setLeafEncoding.selector, uint256(7), uint256(0), _fixtureAccount(0), _proof(0)
        );
        vm.prank(OWNER);
        (bool ok,) = address(drop).call(data);
        assertFalse(ok);
        assertEq(uint256(drop.leafEncoding()), uint256(_unset()));
    }

    /// @dev The witness is what keeps a wrong, irreversible choice out: every encoding except the
    /// tree's own is refused, a refusal changes nothing, and the owner can simply try again.
    function test_Set_RevertsWhenTheEncodingDoesNotMatchTheTree_ThenRetrySucceeds() public {
        bytes32[] memory proof = _proof(0);
        for (uint256 encoding = 2; encoding <= 6; ++encoding) {
            vm.prank(OWNER);
            vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
            drop.setLeafEncoding(TimeLockMerkleDropH12.LeafEncoding(encoding), 0, _fixtureAccount(0), proof);
        }
        assertEq(uint256(drop.leafEncoding()), uint256(_unset()));

        vm.expectEmit(true, true, true, true, address(drop));
        emit LeafEncodingSet(_standard(), 0, _fixtureAccount(0));
        _configureFixture(drop);
        assertEq(uint256(drop.leafEncoding()), uint256(_standard()));
    }

    function test_Set_RevertsForABadWitness() public {
        bytes32[] memory proof = _proof(0);

        // Right encoding, wrong account, wrong index, another entry's proof, no proof.
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
        drop.setLeafEncoding(_standard(), 0, _fixtureAccount(1), proof);
        vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
        drop.setLeafEncoding(_standard(), 1, _fixtureAccount(0), proof);
        vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
        drop.setLeafEncoding(_standard(), 0, _fixtureAccount(0), _proof(1));
        vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
        drop.setLeafEncoding(_standard(), 0, _fixtureAccount(0), new bytes32[](0));
        vm.stopPrank();
        assertEq(uint256(drop.leafEncoding()), uint256(_unset()));
    }

    function testFuzz_Set_RevertsForAWitnessNotInTheTree(uint8 encodingSeed, uint256 index, address account) public {
        TimeLockMerkleDropH12.LeafEncoding encoding = TimeLockMerkleDropH12.LeafEncoding(bound(encodingSeed, 1, 6));
        vm.assume(encoding != _standard() || index >= FIXTURE_LEAVES || account != _fixtureAccount(index));
        bytes32[] memory proof = _proof(index % FIXTURE_LEAVES);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
        drop.setLeafEncoding(encoding, index, account, proof);
    }

    function test_Set_OnlyOnce() public {
        _configureFixture(drop);

        // Not again with the same value, not with another, not back to Unset, not by anyone.
        bytes32[] memory proof = _proof(3);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingAlreadySet.selector);
        drop.setLeafEncoding(_standard(), 3, _fixtureAccount(3), proof);
        vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingAlreadySet.selector);
        drop.setLeafEncoding(TimeLockMerkleDropH12.LeafEncoding.PackedIndexAccount, 3, _fixtureAccount(3), proof);
        vm.expectRevert(TimeLockMerkleDropH12.LeafEncodingAlreadySet.selector);
        drop.setLeafEncoding(_unset(), 3, _fixtureAccount(3), proof);
        vm.stopPrank();
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.setLeafEncoding(_standard(), 3, _fixtureAccount(3), proof);

        assertEq(uint256(drop.leafEncoding()), uint256(_standard()));
    }

    function testFuzz_Set_WorksAtAnyTime_AndNeverMovesTheWindow(uint256 timestamp) public {
        vm.warp(timestamp);
        _configureFixture(drop);
        assertEq(uint256(drop.leafEncoding()), uint256(_standard()));
        assertEq(drop.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);

        // Configuring records no claim and does not open the vault early or late.
        assertFalse(drop.isClaimed(0));
        bytes32[] memory proof = _proof(0);
        vm.prank(_fixtureAccount(0));
        if (timestamp < UNLOCK_AT) vm.expectRevert(TimeLockMerkleDropH12.NotYetUnlocked.selector);
        else if (timestamp >= EXPIRES_AT) vm.expectRevert(TimeLockMerkleDropH12.DropExpired.selector);
        drop.claim(0, fixtureLeaves[0], proof);
    }

    function test_Set_IsNotPayable() public {
        vm.deal(OWNER, 1 ether);
        bytes memory data = abi.encodeCall(drop.setLeafEncoding, (_standard(), 0, _fixtureAccount(0), _proof(0)));
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{value: 1}(data);
        assertFalse(ok);
    }

    // ------------------------------------------------------------------ every encoding

    function testFuzz_PreviewLeaf_MatchesTheReference(uint8 encodingSeed, uint256 index, address account) public view {
        TimeLockMerkleDropH12.LeafEncoding encoding = TimeLockMerkleDropH12.LeafEncoding(bound(encodingSeed, 1, 6));
        assertEq(drop.previewLeaf(encoding, index, account), _referenceLeaf(encoding, index, account));
    }

    function test_PreviewLeaf_KnownVectors() public view {
        uint256 index = 7;
        address account = 0x1111111111111111111111111111111111111111;
        bytes memory padded = hex"0000000000000000000000000000000000000000000000000000000000000007"
            hex"0000000000000000000000001111111111111111111111111111111111111111";
        bytes memory packed = hex"0000000000000000000000000000000000000000000000000000000000000007"
            hex"1111111111111111111111111111111111111111";
        assertEq(
            drop.previewLeaf(TimeLockMerkleDropH12.LeafEncoding.AbiIndexAccount, index, account), keccak256(padded)
        );
        assertEq(drop.previewLeaf(_standard(), index, account), keccak256(abi.encodePacked(keccak256(padded))));
        assertEq(
            drop.previewLeaf(TimeLockMerkleDropH12.LeafEncoding.PackedIndexAccount, index, account), keccak256(packed)
        );
    }

    function test_PreviewLeaf_RevertsForUnset() public {
        vm.expectRevert(TimeLockMerkleDropH12.InvalidLeafEncoding.selector);
        drop.previewLeaf(_unset(), 0, address(this));
    }

    function test_PreviewLeaf_EncodingsAreDistinct() public view {
        for (uint256 a = 1; a <= 6; ++a) {
            for (uint256 b = a + 1; b <= 6; ++b) {
                assertTrue(
                    drop.previewLeaf(TimeLockMerkleDropH12.LeafEncoding(a), 3, address(0xA11CE))
                        != drop.previewLeaf(TimeLockMerkleDropH12.LeafEncoding(b), 3, address(0xA11CE))
                );
            }
        }
    }

    /// @dev For each encoding: a tree built with it can only be configured as that encoding, every
    /// participant claims at both ends of the window, and a copied claim, a replay at another
    /// index, an inner node and the root are refused.
    function test_EveryEncoding_ConfiguresClaimsAndBinds() public {
        address mallory = makeAddr("mallory");
        for (uint256 e = 1; e <= 6; ++e) {
            TimeLockMerkleDropH12.LeafEncoding encoding = TimeLockMerkleDropH12.LeafEncoding(e);
            bytes32[] memory leaves = _leavesFor(encoding);
            bytes32 root = MerkleTreeLib.root(leaves);
            (TimeLockMerkleDropH12 other,) = _deployWithRoot(root);

            for (uint256 wrong = 1; wrong <= 6; ++wrong) {
                if (wrong == e) continue;
                vm.prank(OWNER);
                vm.expectRevert(TimeLockMerkleDropH12.WitnessNotInTree.selector);
                other.setLeafEncoding(
                    TimeLockMerkleDropH12.LeafEncoding(wrong),
                    _entryIndex(1),
                    _fixtureAccount(1),
                    MerkleTreeLib.proof(leaves, 1)
                );
            }
            _setEncoding(other, encoding, _entryIndex(1), _fixtureAccount(1), MerkleTreeLib.proof(leaves, 1));
            assertEq(uint256(other.leafEncoding()), e);

            vm.warp(UNLOCK_AT);
            for (uint256 i; i < ENTRIES; ++i) {
                if (i == ENTRIES - 1) vm.warp(EXPIRES_AT - 1);
                uint256 index = _entryIndex(i);
                bytes32[] memory proof = MerkleTreeLib.proof(leaves, i);
                assertEq(other.leafFor(index, _fixtureAccount(i)), leaves[i]);

                // A copy of the claim from another caller.
                vm.prank(mallory);
                vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                other.claim(index, leaves[i], proof);
                // The same leaf at another index, from a stranger and from its own account.
                vm.prank(mallory);
                vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                other.claim(index + 100, leaves[i], proof);
                vm.prank(_fixtureAccount(i));
                vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                other.claim(index + 100, leaves[i], proof);
                // The first inner node on the path, with the rest of the proof.
                bytes32[] memory tail = new bytes32[](proof.length - 1);
                for (uint256 k; k < tail.length; ++k) {
                    tail[k] = proof[k + 1];
                }
                bytes32 node = MerkleTreeLib.hashPair(leaves[i], proof[0]);
                vm.prank(mallory);
                vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                other.claim(index, node, tail);
                // The root itself.
                vm.prank(mallory);
                vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
                other.claim(index, root, new bytes32[](0));

                vm.prank(_fixtureAccount(i));
                other.claim(index, leaves[i], proof);
                (address claimant, bytes32 leaf,) = other.claimRecord(index);
                assertEq(claimant, _fixtureAccount(i));
                assertEq(leaf, leaves[i]);
            }
        }
    }

    function testFuzz_EveryEncoding_OnlyTheIssuedAccountAtTheIssuedIndex(
        uint8 encodingSeed,
        uint256 entry,
        uint256 index,
        address caller
    ) public {
        TimeLockMerkleDropH12.LeafEncoding encoding = TimeLockMerkleDropH12.LeafEncoding(bound(encodingSeed, 1, 6));
        entry = entry % ENTRIES;
        vm.assume(index != _entryIndex(entry) || caller != _fixtureAccount(entry));
        bytes32[] memory leaves = _leavesFor(encoding);
        (TimeLockMerkleDropH12 other,) = _deployWithRoot(MerkleTreeLib.root(leaves));
        _setEncoding(other, encoding, _entryIndex(0), _fixtureAccount(0), MerkleTreeLib.proof(leaves, 0));

        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, entry);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH12.InvalidProof.selector);
        other.claim(index, leaves[entry], proof);
        assertFalse(other.isClaimed(index));
    }
}
