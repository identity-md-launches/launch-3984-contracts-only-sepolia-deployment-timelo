// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH12} from "../../src/TimeLockMerkleDropH12.sol";
import {MerkleTreeLib} from "./MerkleTreeLib.sol";

/// @notice Shared fixture.
///
/// Only the production root is known to this repository, not the leaves under it, so no real
/// multi-level proof can be produced for the deployed contract. To exercise the success path with
/// real proofs anyway, `_deployWithRoot` deploys the production contract and rewrites nothing but
/// the 32-byte `MERKLE_ROOT` literal in its runtime code to the root of a tree built here. Every
/// other byte under test is the bytecode the launch deploys.
///
/// Fixture leaves are issued per `(index, account)` with `LeafEncoding.StandardIndexAccount`; the
/// owner's one-time `setLeafEncoding` call is made through the real function, with a real witness.
abstract contract DropFixture is Test {
    uint256 internal constant UNLOCK_AT = 1_798_693_200;
    uint256 internal constant EXPIRES_AT = 1_798_779_600;
    bytes32 internal constant PRODUCTION_ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev Odd on purpose, so the tree has a promoted node and proofs of different lengths.
    uint256 internal constant FIXTURE_LEAVES = 7;

    /// @dev Storage slot of `leafEncoding` (after ReentrancyGuard's status, the bitmap and the records).
    /// Only used to put the unmodified production contract, whose leaves are unknown here, into
    /// its configured state for negative tests.
    uint256 internal constant ENCODING_SLOT = 3;

    bytes32[] internal fixtureLeaves;
    bytes32 internal fixtureRoot;

    function _buildFixtureTree() internal {
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            fixtureLeaves.push(_fixtureLeaf(i));
        }
        fixtureRoot = MerkleTreeLib.root(fixtureLeaves);
    }

    function _fixtureAccount(uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("tlmd12.fixture.account", i)))));
    }

    function _fixtureLeaf(uint256 i) internal pure returns (bytes32) {
        return _standardLeaf(i, _fixtureAccount(i));
    }

    /// @dev `LeafEncoding.StandardIndexAccount`, written out independently of the contract.
    function _standardLeaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    /// @dev Reference implementation of every `LeafEncoding`, independent of the contract.
    function _referenceLeaf(TimeLockMerkleDropH12.LeafEncoding encoding, uint256 index, address account)
        internal
        pure
        returns (bytes32)
    {
        if (encoding == TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount) {
            return keccak256(abi.encodePacked(keccak256(abi.encode(index, account))));
        }
        if (encoding == TimeLockMerkleDropH12.LeafEncoding.StandardAccountIndex) {
            return keccak256(abi.encodePacked(keccak256(abi.encode(account, index))));
        }
        if (encoding == TimeLockMerkleDropH12.LeafEncoding.PackedIndexAccount) {
            return keccak256(abi.encodePacked(index, account));
        }
        if (encoding == TimeLockMerkleDropH12.LeafEncoding.PackedAccountIndex) {
            return keccak256(abi.encodePacked(account, index));
        }
        if (encoding == TimeLockMerkleDropH12.LeafEncoding.AbiIndexAccount) {
            return keccak256(abi.encode(index, account));
        }
        if (encoding == TimeLockMerkleDropH12.LeafEncoding.AbiAccountIndex) {
            return keccak256(abi.encode(account, index));
        }
        revert("no reference leaf for Unset");
    }

    /// @notice The owner's one-time call, through the real function.
    function _setEncoding(
        TimeLockMerkleDropH12 target,
        TimeLockMerkleDropH12.LeafEncoding encoding,
        uint256 witnessIndex,
        address witnessAccount,
        bytes32[] memory witnessProof
    ) internal {
        vm.prank(OWNER);
        target.setLeafEncoding(encoding, witnessIndex, witnessAccount, witnessProof);
    }

    /// @notice Configure a contract holding the fixture root, with fixture entry 0 as witness.
    function _configureFixture(TimeLockMerkleDropH12 target) internal {
        _setEncoding(target, TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount, 0, _fixtureAccount(0), _proof(0));
    }

    /// @notice Production bytecode over the tree of `leaves`, configured as StandardIndexAccount
    /// with the entry `(witnessIndex, witnessAccount)` at position `witnessPosition` as witness.
    function _deployConfigured(
        bytes32[] memory leaves,
        uint256 witnessPosition,
        uint256 witnessIndex,
        address witnessAccount
    ) internal returns (TimeLockMerkleDropH12 patched) {
        (patched,) = _deployWithRoot(MerkleTreeLib.root(leaves));
        _setEncoding(
            patched,
            TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount,
            witnessIndex,
            witnessAccount,
            MerkleTreeLib.proof(leaves, witnessPosition)
        );
    }

    /// @dev Puts a contract into its configured state without a witness. For the unmodified
    /// production contract only: no leaf under the production root is known to this repository.
    function _forceEncoding(TimeLockMerkleDropH12 target, TimeLockMerkleDropH12.LeafEncoding encoding) internal {
        vm.store(address(target), bytes32(ENCODING_SLOT), bytes32(uint256(encoding)));
        assertEq(uint256(target.leafEncoding()), uint256(encoding), "leafEncoding slot");
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory) {
        return MerkleTreeLib.proof(fixtureLeaves, i);
    }

    /// @notice Production bytecode with only the root literal swapped for `newRoot`.
    function _deployWithRoot(bytes32 newRoot) internal returns (TimeLockMerkleDropH12 patched, uint256 replaced) {
        patched = new TimeLockMerkleDropH12();
        bytes memory code = address(patched).code;
        replaced = _replacePush32(code, PRODUCTION_ROOT, newRoot);
        require(replaced != 0, "root literal not found in runtime");
        vm.etch(address(patched), code);
    }

    /// @dev Walks opcodes, so only a real `PUSH32 from` instruction is rewritten.
    function _replacePush32(bytes memory code, bytes32 from, bytes32 to) internal pure returns (uint256 replaced) {
        uint256 i;
        while (i < code.length) {
            uint8 op = uint8(code[i]);
            if (op == 0x7f && i + 33 <= code.length) {
                bytes32 word;
                assembly ("memory-safe") {
                    word := mload(add(add(code, 33), i))
                }
                if (word == from) {
                    assembly ("memory-safe") {
                        mstore(add(add(code, 33), i), to)
                    }
                    ++replaced;
                }
            }
            i += (op >= 0x60 && op <= 0x7f) ? uint256(op) - 0x5e : 1;
        }
    }

    function _recipient(uint256 seed) internal pure returns (address payable) {
        return payable(address(uint160(uint256(keccak256(abi.encode("tlmd12.recipient", seed))))));
    }
}
