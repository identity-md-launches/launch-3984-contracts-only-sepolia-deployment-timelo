// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {BriefBase, IBriefDrop} from "./BriefBase.sol";

/// @dev Forwards calls, so the drop sees this contract as sender and the real account as origin.
contract Relay {
    function forward(address target, bytes calldata data) external returns (bool ok, bytes memory out) {
        (ok, out) = target.call(data);
    }

    /// @dev Several calls in one transaction.
    function twice(address target, bytes calldata data) external returns (bool first, bool second, bytes memory out) {
        (first,) = target.call(data);
        (second, out) = target.call(data);
    }
}

/// @dev Claims from its constructor, while it has no code.
contract ClaimsWhileBeingBuilt {
    constructor(IBriefDrop drop, uint256 index, bytes32 leaf, bytes32[] memory proof) {
        drop.claim(index, leaf, proof);
    }
}

/// @notice Claims, seen from outside: exact boundaries, exact storage and logs, hostile inputs.
contract ClaimIndependentTest is BriefBase {
    IBriefDrop internal drop;
    uint256[] internal indices;
    address[] internal accounts;
    bytes32[] internal leaves;

    /// @dev Row 0 and 1 are neighbours in a bitmap word, 1/2 and 3/4 sit on either side of a word
    /// boundary, 5 is the largest index there is; 6 is another index of row 0's account.
    function setUp() public {
        indices = [uint256(0), 255, 256, 511, 512, type(uint256).max, 7];
        for (uint256 i; i < indices.length; ++i) {
            accounts.push(makeAddr(string.concat("participant ", vm.toString(i))));
        }
        accounts[6] = accounts[0];
        for (uint256 i; i < indices.length; ++i) {
            leaves.push(_leaf(STANDARD_INDEX_ACCOUNT, indices[i], accounts[i]));
        }
        drop = _overTree(_tree(leaves).nodes[0]);
        _configure(drop, STANDARD_INDEX_ACCOUNT, indices[3], accounts[3], _proof(3));
        vm.warp(UNLOCK);
    }

    function _proof(uint256 row) internal view returns (bytes32[] memory) {
        return _proofOf(_tree(leaves), row);
    }

    function _data(uint256 row) internal view returns (bytes memory) {
        return _claimData(indices[row], leaves[row], _proof(row));
    }

    function _claimRow(uint256 row) internal {
        (bool ok,) = _try(accounts[row], address(drop), 0, _data(row));
        assertTrue(ok, "genuine claim refused");
    }

    // ------------------------------------------------------------------ the brief's boundaries

    function test_RevertsOneSecondBeforeUnlock_AndTheSameCallSucceedsAtUnlock() public {
        vm.warp(UNLOCK - 1);
        assertFalse(drop.isWindowOpen());
        _assertReverts(accounts[0], drop, _data(0), NOT_YET_UNLOCKED, "UNLOCK_AT - 1");
        _assertNoRecord(drop, 0);

        vm.warp(UNLOCK);
        assertTrue(drop.isWindowOpen());
        _claimRow(0);
        _assertRecord(drop, 0, accounts[0], leaves[0], UNLOCK);
    }

    function test_SucceedsInTheLastSecond_AndRevertsAtExpiry() public {
        vm.warp(EXPIRY - 1);
        assertTrue(drop.isWindowOpen());
        _claimRow(1);
        _assertRecord(drop, indices[1], accounts[1], leaves[1], EXPIRY - 1);

        vm.warp(EXPIRY);
        assertFalse(drop.isWindowOpen());
        _assertReverts(accounts[2], drop, _data(2), DROP_EXPIRED, "EXPIRES_AT");
        _assertNoRecord(drop, indices[2]);
        // A finished drop says so, even about an index that was claimed.
        _assertReverts(accounts[1], drop, _data(1), DROP_EXPIRED, "claimed and expired");
    }

    /// @dev `claimedAt` is a uint64: a time that only looks open after truncation is still expired.
    function test_TimestampsThatWrapIntoTheWindowAreExpired() public {
        uint256[3] memory stamps = [UNLOCK + (1 << 64), UNLOCK + (1 << 255), type(uint256).max];
        for (uint256 i; i < stamps.length; ++i) {
            vm.warp(stamps[i]);
            assertFalse(drop.isWindowOpen());
            _assertReverts(accounts[0], drop, _data(0), DROP_EXPIRED, "wrapped timestamp");
        }
    }

    function test_DuplicateRevertsForEveryone_AndTheRecordStands() public {
        _claimRow(4);
        vm.warp(UNLOCK + 1 hours);
        _assertReverts(accounts[4], drop, _data(4), ALREADY_CLAIMED, "same call again");
        _assertReverts(accounts[0], drop, _data(4), ALREADY_CLAIMED, "someone else");
        bytes memory junk = _claimData(indices[4], bytes32(0), new bytes32[](0));
        _assertReverts(accounts[4], drop, junk, ALREADY_CLAIMED, "AlreadyClaimed comes before InvalidProof");
        _assertRecord(drop, indices[4], accounts[4], leaves[4], UNLOCK);
    }

    function test_DuplicateInsideOneTransactionReverts() public {
        Relay relay = new Relay();
        bytes32[] memory rows = new bytes32[](2);
        rows[0] = _leaf(STANDARD_INDEX_ACCOUNT, 9, address(relay));
        rows[1] = _leaf(STANDARD_INDEX_ACCOUNT, 10, accounts[0]);
        IBriefDrop other = _overTree(_tree(rows).nodes[0]);
        bytes32[] memory proof = _proofOf(_tree(rows), 0);
        _configure(other, STANDARD_INDEX_ACCOUNT, 9, address(relay), proof);

        (bool first, bool second, bytes memory out) = relay.twice(address(other), _claimData(9, rows[0], proof));
        assertTrue(first);
        assertFalse(second);
        assertEq(bytes4(out), ALREADY_CLAIMED);
        _assertRecord(other, 9, address(relay), rows[0], UNLOCK);
    }

    /// @dev The encoding is settled once, whatever the hour and whoever asks again.
    function test_TheEncodingCannotBeSetAgain() public {
        bytes memory again =
            abi.encodeCall(IBriefDrop.setLeafEncoding, (STANDARD_INDEX_ACCOUNT, indices[1], accounts[1], _proof(1)));
        uint256[4] memory stamps = [UNLOCK - 1, UNLOCK, EXPIRY - 1, EXPIRY];
        for (uint256 i; i < stamps.length; ++i) {
            vm.warp(stamps[i]);
            _assertReverts(OWNER, drop, again, ENCODING_ALREADY_SET, "same encoding, another genuine witness");
            _assertReverts(accounts[1], drop, again, NOT_OWNER, "a participant");
        }
        assertEq(drop.leafEncoding(), STANDARD_INDEX_ACCOUNT);
    }

    // ------------------------------------------------------------------ exact effects

    /// @dev The event as the brief declares it, checked on the raw log.
    function test_EmitsExactlyTheEventInTheBrief() public {
        vm.warp(UNLOCK + 12_345);
        bytes memory data = _data(5);
        vm.recordLogs();
        vm.prank(accounts[5]);
        (bool ok,) = address(drop).call(data);
        assertTrue(ok);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4, "three indexed fields");
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(12)));
        assertEq(logs[0].topics[2], bytes32(type(uint256).max));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(accounts[5]))));
        assertEq(logs[0].data, abi.encode(leaves[5], uint64(UNLOCK + 12_345)));
    }

    /// @dev A claim writes one bitmap word and the record, nothing else, and flips exactly one bit.
    /// Layout-free: it looks at which slots were written, not at where they should be.
    function test_WritesOneBitAndOneRecord() public {
        _claimRow(0);
        bytes32 wordSlot = _writeTouching(6); // index 7 shares its word with index 0
        assertEq(uint256(vm.load(address(drop), wordSlot)), (uint256(1) << 7) | 1, "bit 7 joins bit 0");
        for (uint256 i; i < 256; ++i) {
            assertEq(drop.isClaimed(i), i == 0 || i == 7);
        }
    }

    /// @dev Claims `row` and returns the written slot that was not empty before.
    function _writeTouching(uint256 row) internal returns (bytes32 shared) {
        bytes memory data = _data(row);
        uint256 before = vm.snapshotState();
        vm.record();
        vm.prank(accounts[row]);
        (bool ok,) = address(drop).call(data);
        assertTrue(ok);
        (, bytes32[] memory writes) = vm.accesses(address(drop));
        vm.revertToState(before);
        uint256 used;
        uint256 distinct;
        for (uint256 i; i < writes.length; ++i) {
            bool repeated; // the packed slot is written once per field
            for (uint256 j; j < i; ++j) {
                if (writes[j] == writes[i]) repeated = true;
            }
            if (repeated) continue;
            ++distinct;
            if (vm.load(address(drop), writes[i]) != 0) {
                shared = writes[i];
                ++used;
            }
        }
        assertEq(distinct, 3, "one bitmap word, one packed slot, one leaf slot");
        assertEq(used, 1, "only the bitmap word is shared");
        vm.prank(accounts[row]);
        (ok,) = address(drop).call(data);
        assertTrue(ok);
    }

    function test_EveryRowClaims_AcrossWordBoundaries_WithoutTouchingTheOthers() public {
        for (uint256 i; i < indices.length; ++i) {
            for (uint256 j = i; j < indices.length; ++j) {
                _assertNoRecord(drop, indices[j]);
            }
            vm.warp(UNLOCK + i);
            _claimRow(i);
            for (uint256 j; j <= i; ++j) {
                _assertRecord(drop, indices[j], accounts[j], leaves[j], UNLOCK + j);
            }
        }
        _assertNoRecord(drop, type(uint256).max - 1);
        _assertNoRecord(drop, 254);
        _assertNoRecord(drop, 257);
    }

    function test_RefusedClaimsWriteNothing() public {
        bytes32[] memory proof = _proof(0);
        vm.record();
        _assertReverts(accounts[1], drop, _claimData(0, leaves[0], proof), INVALID_PROOF, "not the caller's leaf");
        _assertReverts(accounts[0], drop, _claimData(1, leaves[0], proof), INVALID_PROOF, "not the leaf's index");
        _assertReverts(accounts[0], drop, _claimData(0, leaves[0], new bytes32[](0)), INVALID_PROOF, "no proof");
        vm.warp(UNLOCK - 1);
        _assertReverts(accounts[0], drop, _data(0), NOT_YET_UNLOCKED, "early");
        vm.warp(EXPIRY);
        _assertReverts(accounts[0], drop, _data(0), DROP_EXPIRED, "late");
        (, bytes32[] memory writes) = vm.accesses(address(drop));
        assertEq(writes.length, 0);
    }

    // ------------------------------------------------------------------ who may claim

    /// @dev Being the transaction's origin is not being the caller: a site that gets a participant to
    /// call its contract cannot claim for them.
    function test_ARelayCannotClaimForTheOrigin() public {
        Relay relay = new Relay();
        bytes memory data = _data(0);
        vm.prank(accounts[0], accounts[0]);
        (bool ok, bytes memory out) = relay.forward(address(drop), data);
        assertFalse(ok);
        assertEq(bytes4(out), INVALID_PROOF);
        _assertNoRecord(drop, 0);
        _claimRow(0);
    }

    function test_AContractMayClaimWhatItWasIssued_EvenFromItsConstructor() public {
        address future = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        bytes32[] memory rows = new bytes32[](3);
        rows[0] = _leaf(STANDARD_INDEX_ACCOUNT, 3, accounts[0]);
        rows[1] = _leaf(STANDARD_INDEX_ACCOUNT, 4, future);
        rows[2] = _leaf(STANDARD_INDEX_ACCOUNT, 5, accounts[1]);
        IBriefDrop other = _overTree(_tree(rows).nodes[0]); // one creation
        bytes32[] memory proof = _proofOf(_tree(rows), 1);
        _configure(other, STANDARD_INDEX_ACCOUNT, 4, future, proof);
        assertEq(address(new ClaimsWhileBeingBuilt(other, 4, rows[1], proof)), future);
        _assertRecord(other, 4, future, rows[1], UNLOCK);
    }

    function test_OneAccountMayClaimEachOfItsIndices() public {
        _claimRow(0);
        _claimRow(6);
        _assertRecord(drop, 0, accounts[0], leaves[0], UNLOCK);
        _assertRecord(drop, 7, accounts[0], leaves[6], UNLOCK);
    }

    /// @dev The owner has no way to claim on anybody's behalf.
    function test_TheOwnerCannotClaimAnIssuedIndex() public {
        for (uint256 i; i < indices.length; ++i) {
            _assertReverts(OWNER, drop, _data(i), INVALID_PROOF, "owner claims");
            bytes32 own = _leaf(STANDARD_INDEX_ACCOUNT, indices[i], OWNER);
            _assertReverts(OWNER, drop, _claimData(indices[i], own, _proof(i)), INVALID_PROOF, "owner's own leaf");
        }
    }

    // ------------------------------------------------------------------ hostile proofs

    function test_ProofsThatAreTooLongTooShortOrReorderedFail() public {
        bytes32[] memory proof = _proof(0);
        assertGt(proof.length, 1);

        bytes32[] memory longer = new bytes32[](proof.length + 1);
        bytes32[] memory shorter = new bytes32[](proof.length - 1);
        for (uint256 i; i < proof.length; ++i) {
            longer[i] = proof[i];
            if (i < shorter.length) shorter[i] = proof[i];
        }
        _assertReverts(accounts[0], drop, _claimData(0, leaves[0], longer), INVALID_PROOF, "extra zero node");
        _assertReverts(accounts[0], drop, _claimData(0, leaves[0], shorter), INVALID_PROOF, "missing node");
        (proof[0], proof[1]) = (proof[1], proof[0]);
        _assertReverts(accounts[0], drop, _claimData(0, leaves[0], proof), INVALID_PROOF, "reordered");
        _assertReverts(accounts[0], drop, _claimData(0, leaves[0], new bytes32[](500)), INVALID_PROOF, "500 zeros");
        _assertReverts(accounts[0], drop, _claimData(0, bytes32(0), new bytes32[](0)), INVALID_PROOF, "empty");
        _assertNoRecord(drop, 0);
    }

    function test_MalformedCalldataReverts() public {
        bytes memory data = _data(0);
        bytes memory cut = new bytes(data.length - 1);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = data[i];
        }
        (bool ok,) = _try(accounts[0], address(drop), 0, cut);
        assertFalse(ok, "proof one byte short");
        bytes memory head = abi.encodeWithSelector(IBriefDrop.claim.selector, uint256(0), leaves[0]);
        (ok,) = _try(accounts[0], address(drop), 0, bytes.concat(head, bytes32(type(uint256).max)));
        assertFalse(ok, "proof offset out of range");
        (ok,) =
            _try(accounts[0], address(drop), 0, bytes.concat(head, bytes32(uint256(96)), bytes32(uint256(1) << 251)));
        assertFalse(ok, "absurd proof length");
        _assertNoRecord(drop, 0);
    }

    function test_AClaimCarryingEthIsRefused() public {
        vm.deal(accounts[0], 1);
        (bool ok,) = _try(accounts[0], address(drop), 1, _data(0));
        assertFalse(ok, "claims are free and not payable");
        assertEq(address(drop).balance, 0);
        _assertNoRecord(drop, 0);
    }

    // ------------------------------------------------------------------ an outside oracle

    /// @dev The two-row example published in the @openzeppelin/merkle-tree README: rows
    /// (0x11..11, 5e18) and (0x22..22, 2.5e18) as ["address", "uint256"]. The root is the library's
    /// output, not ours, so it checks the encoding and the hashing against the real tool.
    function test_ClaimsAgainstATreePublishedByOpenZeppelin() public {
        bytes32 published = 0xd4dee0beab2d53f2cc83e567171bd2820e49898130a22622b10ead383e90bd77;
        address one = 0x1111111111111111111111111111111111111111;
        address two = 0x2222222222222222222222222222222222222222;
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = _leaf(STANDARD_ACCOUNT_INDEX, 2.5 ether, two);
        assertEq(proof[0], 0xb92c48e9d7abe27fd8dfd6b5dfdbfb1c9a463f80c712b66f3a5180a090cccafc, "published proof");

        IBriefDrop other = _overTree(published);
        for (uint8 wrong = 1; wrong <= 6; ++wrong) {
            if (wrong == STANDARD_ACCOUNT_INDEX) continue;
            bytes memory attempt = abi.encodeCall(IBriefDrop.setLeafEncoding, (wrong, 5 ether, one, proof));
            _assertReverts(OWNER, other, attempt, WITNESS_NOT_IN_TREE, "an encoding the row does not match");
        }
        _configure(other, STANDARD_ACCOUNT_INDEX, 5 ether, one, proof);

        bytes32 leaf = _leaf(STANDARD_ACCOUNT_INDEX, 5 ether, one);
        assertTrue(other.verifyLeaf(leaf, proof));
        _assertReverts(two, other, _claimData(5 ether, leaf, proof), INVALID_PROOF, "the other participant");
        (bool ok,) = _try(one, address(other), 0, _claimData(5 ether, leaf, proof));
        assertTrue(ok);
        _assertRecord(other, 5 ether, one, leaf, UNLOCK);
    }

    // ------------------------------------------------------------------ fuzz

    /// @dev Any time at all, half of them within two windows of the edges.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_TheOutcomeDependsOnlyOnTheWindow(uint256 timestamp, uint256 row, bool near) public {
        row = bound(row, 0, indices.length - 1);
        if (near) timestamp = bound(timestamp, UNLOCK - 1 days, EXPIRY + 1 days);
        vm.warp(timestamp);
        if (timestamp < UNLOCK) {
            _assertReverts(accounts[row], drop, _data(row), NOT_YET_UNLOCKED, "before the window");
            _assertNoRecord(drop, indices[row]);
        } else if (timestamp >= EXPIRY) {
            _assertReverts(accounts[row], drop, _data(row), DROP_EXPIRED, "after the window");
            _assertNoRecord(drop, indices[row]);
        } else {
            _claimRow(row);
            _assertRecord(drop, indices[row], accounts[row], leaves[row], timestamp);
            _assertReverts(accounts[row], drop, _data(row), ALREADY_CLAIMED, "again");
        }
    }

    /// @dev One flipped bit in any argument, or in the sender, turns a genuine claim into InvalidProof,
    /// and the genuine one still works afterwards.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_OneFlippedBitIsRefused(uint256 row, uint8 field, uint8 bit, uint256 node) public {
        row = bound(row, 0, indices.length - 1);
        uint256 index = indices[row];
        address sender = accounts[row];
        bytes32 leaf = leaves[row];
        bytes32[] memory proof = _proof(row);
        bytes32 flip = bytes32(uint256(1) << bit);

        field = field % 4;
        if (field == 0) index ^= uint256(flip);
        else if (field == 1) leaf ^= flip;
        else if (field == 2) proof[bound(node, 0, proof.length - 1)] ^= flip;
        else sender = address(uint160(sender) ^ (uint160(1) << (bit % 160)));

        _assertReverts(sender, drop, _claimData(index, leaf, proof), INVALID_PROOF, "tampered claim");
        _assertNoRecord(drop, indices[row]);
        _claimRow(row);
    }

    /// @dev Any index, any account, every encoding, in a tree of any small size.
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_AnyIndexUnderAnyEncoding(uint256 index, uint256 secret, uint8 encoding, uint8 size, uint8 at)
        public
    {
        encoding = uint8(bound(encoding, 1, 6));
        address account = vm.addr(bound(secret, 1, type(uint128).max));
        bytes32 leaf = _leaf(encoding, index, account);
        (IBriefDrop other, bytes32[] memory proof) =
            _amongFillers(leaf, _leaf(encoding, 1, account), bound(size, 2, 33), at);

        bytes memory data = _claimData(index, leaf, proof);
        _assertReverts(account, other, data, ENCODING_NOT_SET, "unset");
        _configure(other, encoding, 1, account, witnessProof);
        _assertReverts(address(this), other, data, INVALID_PROOF, "stranger");
        (bool ok,) = _try(account, address(other), 0, data);
        assertTrue(ok, "genuine claim refused");
        _assertRecord(other, index, account, leaf, UNLOCK);
        _assertNoRecord(other, index ^ 1);
        _assertNoRecord(other, index ^ 256);
    }

    bytes32[] internal witnessProof;

    /// @dev A drop over `rows` leaves: `leaf` at `at % rows`, `witness` right after it, filler elsewhere.
    function _amongFillers(bytes32 leaf, bytes32 witness, uint256 rows, uint256 at)
        internal
        returns (IBriefDrop other, bytes32[] memory proof)
    {
        bytes32[] memory all = new bytes32[](rows);
        for (uint256 i; i < rows; ++i) {
            all[i] = keccak256(abi.encode("filler", i));
        }
        all[at % rows] = leaf;
        all[(at + 1) % rows] = witness;
        Tree memory tree = _tree(all);
        proof = _proofOf(tree, at % rows);
        witnessProof = _proofOf(tree, (at + 1) % rows);
        other = _overTree(tree.nodes[0]);
    }
}
