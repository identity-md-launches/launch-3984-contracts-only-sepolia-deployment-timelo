// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Test-only Merkle tree builder compatible with OpenZeppelin `MerkleProof.verify`:
/// parents are keccak256 of the sorted pair, and an unpaired node is promoted unchanged.
library MerkleTreeLib {
    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        require(leaves.length != 0, "empty tree");
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            layer = _nextLayer(layer);
        }
        return layer[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory out) {
        require(index < leaves.length, "leaf out of range");
        bytes32[] memory layer = leaves;
        bytes32[] memory buffer = new bytes32[](256);
        uint256 length;
        while (layer.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < layer.length) buffer[length++] = layer[sibling];
            layer = _nextLayer(layer);
            index >>= 1;
        }
        out = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            out[i] = buffer[i];
        }
    }

    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _nextLayer(bytes32[] memory layer) private pure returns (bytes32[] memory next) {
        next = new bytes32[]((layer.length + 1) / 2);
        for (uint256 i; i < next.length; ++i) {
            uint256 left = 2 * i;
            next[i] = left + 1 < layer.length ? hashPair(layer[left], layer[left + 1]) : layer[left];
        }
    }
}
