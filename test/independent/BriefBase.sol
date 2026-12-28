// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH12} from "src/TimeLockMerkleDropH12.sol";

/// @dev The ABI as the brief words it, written out independently of the implementation, plus the
/// implementation's one-time `setLeafEncoding` (an enum is a uint8 in the ABI).
interface IBriefDrop {
    function DROP_HOUR() external view returns (uint8);
    function UNLOCK_AT() external view returns (uint256);
    function EXPIRES_AT() external view returns (uint256);
    function MERKLE_ROOT() external view returns (bytes32);
    function owner() external view returns (address);
    function symbol() external view returns (string memory);
    function totalSupply() external view returns (uint256);
    function isWindowOpen() external view returns (bool);
    function isClaimed(uint256 index) external view returns (bool);
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt);
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external view returns (bool);
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external;
    function sweepAfterExpiry(address payable to) external;
    function leafEncoding() external view returns (uint8);
    function setLeafEncoding(uint8 encoding, uint256 index, address account, bytes32[] calldata proof) external;
}

/// @notice Shared base of the independent suite. It imports nothing from the implementer's own test
/// helpers: values, selectors, leaf hashes and the tree builder are all restated here, so a mistake
/// in theirs is not inherited.
abstract contract BriefBase is Test {
    uint256 internal constant UNLOCK = 1_798_693_200;
    uint256 internal constant EXPIRY = 1_798_779_600;
    bytes32 internal constant ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    bytes4 internal constant NOT_YET_UNLOCKED = bytes4(keccak256("NotYetUnlocked()"));
    bytes4 internal constant DROP_EXPIRED = bytes4(keccak256("DropExpired()"));
    bytes4 internal constant ALREADY_CLAIMED = bytes4(keccak256("AlreadyClaimed()"));
    bytes4 internal constant INVALID_PROOF = bytes4(keccak256("InvalidProof()"));
    bytes4 internal constant ENCODING_NOT_SET = bytes4(keccak256("LeafEncodingNotSet()"));
    bytes4 internal constant ENCODING_ALREADY_SET = bytes4(keccak256("LeafEncodingAlreadySet()"));
    bytes4 internal constant WITNESS_NOT_IN_TREE = bytes4(keccak256("WitnessNotInTree()"));
    bytes4 internal constant NOT_OWNER = bytes4(keccak256("NotOwner()"));
    bytes4 internal constant NOT_EXPIRED = bytes4(keccak256("NotExpired()"));
    bytes4 internal constant ZERO_ADDRESS = bytes4(keccak256("ZeroAddress()"));
    bytes4 internal constant SWEEP_FAILED = bytes4(keccak256("SweepFailed()"));
    bytes4 internal constant REENTRANT = bytes4(keccak256("ReentrancyGuardReentrantCall()"));

    /// @dev Encodings by their ABI value.
    uint8 internal constant STANDARD_INDEX_ACCOUNT = 1;
    uint8 internal constant STANDARD_ACCOUNT_INDEX = 2;

    struct Tree {
        // Node 0 is the root and node i's children are 2i+1 and 2i+2: the layout of
        // @openzeppelin/merkle-tree, which is the tool the README names.
        bytes32[] nodes;
        uint256 rows;
    }

    // ------------------------------------------------------------------ tree

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _tree(bytes32[] memory leaves) internal pure returns (Tree memory tree) {
        uint256 n = leaves.length;
        tree.rows = n;
        tree.nodes = new bytes32[](2 * n - 1);
        for (uint256 i; i < n; ++i) {
            tree.nodes[2 * n - 2 - i] = leaves[i];
        }
        for (uint256 i = n - 1; i > 0; --i) {
            tree.nodes[i - 1] = _pair(tree.nodes[2 * i - 1], tree.nodes[2 * i]);
        }
    }

    function _proofOf(Tree memory tree, uint256 row) internal pure returns (bytes32[] memory proof) {
        uint256 start = 2 * tree.rows - 2 - row;
        uint256 length;
        for (uint256 i = start; i > 0; i = (i - 1) / 2) {
            ++length;
        }
        proof = new bytes32[](length);
        uint256 k;
        for (uint256 i = start; i > 0; i = (i - 1) / 2) {
            proof[k++] = tree.nodes[i % 2 == 0 ? i - 1 : i + 1];
        }
    }

    /// @dev The six encodings the contract documents, by ABI value.
    function _leaf(uint8 encoding, uint256 index, address account) internal pure returns (bytes32) {
        bytes32 left = bytes32(index);
        bytes32 right = bytes32(uint256(uint160(account)));
        if (encoding == 1) return keccak256(abi.encodePacked(keccak256(abi.encodePacked(left, right))));
        if (encoding == 2) return keccak256(abi.encodePacked(keccak256(abi.encodePacked(right, left))));
        if (encoding == 3) return keccak256(abi.encodePacked(index, account));
        if (encoding == 4) return keccak256(abi.encodePacked(account, index));
        if (encoding == 5) return keccak256(abi.encodePacked(left, right));
        if (encoding == 6) return keccak256(abi.encodePacked(right, left));
        revert("no such encoding");
    }

    // ------------------------------------------------------------------ deployment

    /// @dev Exactly what the launch deploys.
    function _production() internal returns (IBriefDrop) {
        return IBriefDrop(address(new TimeLockMerkleDropH12()));
    }

    /// @dev The launch's own runtime with the 32 root bytes replaced, and nothing else. The leaves
    /// under the production root were not supplied, so a genuine claim needs a tree built here.
    function _overTree(bytes32 newRoot) internal returns (IBriefDrop drop) {
        drop = _production();
        bytes memory code = address(drop).code;
        uint256 hits;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word != ROOT) continue;
            assembly ("memory-safe") {
                mstore(add(add(code, 32), i), newRoot)
            }
            ++hits;
        }
        assertGt(hits, 0, "root literal not found in the runtime");
        vm.etch(address(drop), code);
        assertEq(drop.MERKLE_ROOT(), newRoot, "root not replaced");
    }

    function _configure(IBriefDrop drop, uint8 encoding, uint256 index, address account, bytes32[] memory proof)
        internal
    {
        vm.prank(OWNER);
        drop.setLeafEncoding(encoding, index, account, proof);
        assertEq(drop.leafEncoding(), encoding);
    }

    // ------------------------------------------------------------------ calls

    /// @dev Calls as `from` and returns success with the revert selector (zero on success).
    function _try(address from, address target, uint256 value, bytes memory data)
        internal
        returns (bool ok, bytes4 selector)
    {
        bytes memory out;
        vm.prank(from);
        (ok, out) = target.call{value: value}(data);
        if (!ok && out.length >= 4) selector = bytes4(out);
    }

    function _claimData(uint256 index, bytes32 leaf, bytes32[] memory proof) internal pure returns (bytes memory) {
        return abi.encodeCall(IBriefDrop.claim, (index, leaf, proof));
    }

    function _assertReverts(address from, IBriefDrop drop, bytes memory data, bytes4 expected, string memory why)
        internal
    {
        (bool ok, bytes4 selector) = _try(from, address(drop), 0, data);
        assertFalse(ok, why);
        assertEq(selector, expected, why);
    }

    function _assertNoRecord(IBriefDrop drop, uint256 index) internal view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertFalse(drop.isClaimed(index), "claimed");
        assertEq(claimant, address(0), "claimant");
        assertEq(leaf, bytes32(0), "leaf");
        assertEq(claimedAt, 0, "claimedAt");
    }

    function _assertRecord(IBriefDrop drop, uint256 index, address who, bytes32 what, uint256 when) internal view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertTrue(drop.isClaimed(index), "not claimed");
        assertEq(claimant, who, "claimant");
        assertEq(leaf, what, "leaf");
        assertEq(claimedAt, when, "claimedAt");
    }
}
