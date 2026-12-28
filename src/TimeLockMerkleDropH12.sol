// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH12 (TLMD12)
/// @notice Hour 12 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 12 - Halfway Around the Mirror (180 degrees): The Shutter Holds".
///
/// A non-token, time-locked Merkle claim vault. A claim is a permanent on-chain record that
/// `claimant` proved the leaf issued to `(index, claimant)` against `MERKLE_ROOT` inside the
/// 24-hour window `[UNLOCK_AT, EXPIRES_AT)`. The contract mints nothing, charges nothing, cannot
/// be paused and cannot be upgraded. `OWNER` has two powers: `setLeafEncoding`, which states once
/// how the tree's leaves were hashed and is accepted only with a leaf that proves it, and
/// `sweepAfterExpiry`, which moves any native ETH the contract happens to hold once the window
/// has closed.
///
/// @dev Every parameter is a compile-time constant, so the constructor takes no arguments, reads
/// no chain state and cannot revert on `block.timestamp`: the contract deploys before, during or
/// after its window.
contract TimeLockMerkleDropH12 is ReentrancyGuard {
    // ---------------------------------------------------------------------------------------
    // Baked-in parameters
    // ---------------------------------------------------------------------------------------

    /// @notice Position of this drop in the 24-hour series.
    uint8 public constant DROP_HOUR = 12;

    /// @notice First second at which `claim` succeeds: 2026-12-31T05:00:00Z.
    uint256 public constant UNLOCK_AT = 1_798_693_200;

    /// @notice First second at which `claim` no longer succeeds: 2027-01-01T05:00:00Z.
    /// @dev `EXPIRES_AT - UNLOCK_AT == 86_400`: the window is exactly 24 hours, end exclusive.
    uint256 public constant EXPIRES_AT = 1_798_779_600;

    /// @notice Root every claim is proven against.
    bytes32 public constant MERKLE_ROOT = 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394;

    /// @notice The launch owner: the only account that may call `setLeafEncoding` and `sweepAfterExpiry`.
    /// @dev A constant rather than `msg.sender`, because the launch factory is the deployer and
    /// must never own the contract. It cannot be transferred or renounced.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    // ---------------------------------------------------------------------------------------
    // Leaf encodings
    // ---------------------------------------------------------------------------------------

    /// @notice How a leaf of the tree is derived from `(index, account)`.
    /// @dev The brief gives only the root, and the pre-image of its leaves cannot be derived from
    /// it, so the owner states it once after deployment (`setLeafEncoding`). Every option commits
    /// to both the index and the account, which is what stops a leaf being used by anyone else or
    /// at any other index.
    enum LeafEncoding {
        // Not configured yet: every claim reverts `LeafEncodingNotSet`.
        Unset,
        // keccak256(bytes.concat(keccak256(abi.encode(index, account)))):
        // @openzeppelin/merkle-tree StandardMerkleTree over ["uint256", "address"].
        StandardIndexAccount,
        // keccak256(bytes.concat(keccak256(abi.encode(account, index)))):
        // StandardMerkleTree over ["address", "uint256"].
        StandardAccountIndex,
        // keccak256(abi.encodePacked(index, account)): 52-byte pre-image, hashed once.
        PackedIndexAccount,
        // keccak256(abi.encodePacked(account, index)): 52-byte pre-image, hashed once.
        PackedAccountIndex,
        // keccak256(abi.encode(index, account)): 64-byte pre-image, hashed once.
        AbiIndexAccount,
        // keccak256(abi.encode(account, index)): 64-byte pre-image, hashed once.
        AbiAccountIndex
    }

    // ---------------------------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------------------------

    struct ClaimRecord {
        address claimant; // 20 bytes \ one slot
        uint64 claimedAt; //  8 bytes /
        bytes32 leaf;
    }

    /// @dev Packed claim bitmap: bit `index & 0xff` of word `index >> 8`.
    mapping(uint256 wordIndex => uint256 word) private _claimedBitmap;

    mapping(uint256 index => ClaimRecord record) private _records;

    /// @notice The leaf encoding claims are checked with; `Unset` until the owner states it.
    /// @dev Written once by `setLeafEncoding` and never again.
    LeafEncoding public leafEncoding;

    // ---------------------------------------------------------------------------------------
    // Events and errors
    // ---------------------------------------------------------------------------------------

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH arrived. It stays locked until `EXPIRES_AT`, then only `OWNER` can sweep it.
    event EthReceived(address indexed from, uint256 amount);

    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @notice The owner fixed the leaf encoding, proving it with the leaf of `(witnessIndex, witnessAccount)`.
    event LeafEncodingSet(LeafEncoding indexed encoding, uint256 witnessIndex, address witnessAccount);

    /// @notice `block.timestamp < UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice `block.timestamp >= EXPIRES_AT`.
    error DropExpired();
    /// @notice `index` already has a claim record.
    error AlreadyClaimed();
    /// @notice `leaf` is not the leaf of `(index, msg.sender)`, or
    /// `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false.
    error InvalidProof();
    /// @notice The owner has not called `setLeafEncoding` yet, so no claim can be checked.
    error LeafEncodingNotSet();
    /// @notice `setLeafEncoding` already succeeded once; the encoding cannot change.
    error LeafEncodingAlreadySet();
    /// @notice `setLeafEncoding` was given `LeafEncoding.Unset`.
    error InvalidLeafEncoding();
    /// @notice The witness leaf, hashed with the proposed encoding, is not in the tree.
    error WitnessNotInTree();
    /// @notice The caller is not `OWNER`.
    error NotOwner();
    /// @notice `sweepAfterExpiry` was called while `block.timestamp < EXPIRES_AT`.
    error NotExpired();
    /// @notice `sweepAfterExpiry` was given the zero address.
    error ZeroAddress();
    /// @notice The recipient rejected the swept ETH.
    error SweepFailed();

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    /// @notice Identifier of this drop. This is not an ERC-20: there is no balance and no transfer.
    function symbol() external pure returns (string memory) {
        return "TLMD12";
    }

    /// @notice Always zero: the vault mints no token.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice The account allowed to call `sweepAfterExpiry`.
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice True exactly when `claim` passes its time checks: `UNLOCK_AT <= now < EXPIRES_AT`.
    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) public view returns (bool) {
        return _claimedBitmap[index >> 8] & (uint256(1) << (index & 0xff)) != 0;
    }

    /// @notice The record written when `index` was claimed; all zero while it is unclaimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `proof` proves `leaf` against `MERKLE_ROOT` (OpenZeppelin sorted-pair keccak256).
    /// @dev Independent of time and of claim state. Membership only: `claim` additionally requires
    /// `leaf` to be the leaf of `(index, msg.sender)`, so a `true` here for the root itself or for
    /// an inner node does not make it claimable.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool) {
        return _inTree(leaf, proof);
    }

    /// @dev The one membership check, shared by `verifyLeaf`, `claim` and `setLeafEncoding`.
    function _inTree(bytes32 leaf, bytes32[] calldata proof) private pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice The leaf of `(index, account)` under `encoding`. Reverts for `LeafEncoding.Unset`.
    /// @dev Lets the owner compare each option with the real tree before `setLeafEncoding`.
    function previewLeaf(LeafEncoding encoding, uint256 index, address account) external pure returns (bytes32) {
        return _leafOf(encoding, index, account);
    }

    /// @notice The leaf `account` must present to claim `index`. Reverts until the encoding is set.
    function leafFor(uint256 index, address account) external view returns (bytes32) {
        LeafEncoding encoding = leafEncoding;
        if (encoding == LeafEncoding.Unset) revert LeafEncodingNotSet();
        return _leafOf(encoding, index, account);
    }

    function _leafOf(LeafEncoding encoding, uint256 index, address account) private pure returns (bytes32) {
        if (encoding == LeafEncoding.StandardIndexAccount) {
            return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
        }
        if (encoding == LeafEncoding.StandardAccountIndex) {
            return keccak256(bytes.concat(keccak256(abi.encode(account, index))));
        }
        if (encoding == LeafEncoding.PackedIndexAccount) {
            return keccak256(bytes.concat(bytes32(index), bytes20(account)));
        }
        if (encoding == LeafEncoding.PackedAccountIndex) {
            return keccak256(bytes.concat(bytes20(account), bytes32(index)));
        }
        if (encoding == LeafEncoding.AbiIndexAccount) {
            return keccak256(abi.encode(index, account));
        }
        if (encoding == LeafEncoding.AbiAccountIndex) {
            return keccak256(abi.encode(account, index));
        }
        revert InvalidLeafEncoding();
    }

    // ---------------------------------------------------------------------------------------
    // One-time configuration
    // ---------------------------------------------------------------------------------------

    /// @notice State, once and for good, how the leaves under `MERKLE_ROOT` were hashed.
    /// @dev Only `OWNER`, at any time, and only while the encoding is unset. The call must carry a
    /// witness: one real entry of the tree. It is accepted only if the leaf of
    /// `(witnessIndex, witnessAccount)` under `encoding` verifies against `MERKLE_ROOT` with
    /// `witnessProof`, so an encoding that does not match the tree cannot be locked in by mistake.
    /// A failed call changes nothing and may be retried with another encoding.
    /// @param encoding The encoding the tree was built with; not `Unset`.
    /// @param witnessIndex Index of any one entry of the tree.
    /// @param witnessAccount Account that entry was issued to. It need not be the caller.
    /// @param witnessProof That entry's Merkle proof.
    function setLeafEncoding(
        LeafEncoding encoding,
        uint256 witnessIndex,
        address witnessAccount,
        bytes32[] calldata witnessProof
    ) external {
        if (msg.sender != OWNER) revert NotOwner();
        if (leafEncoding != LeafEncoding.Unset) revert LeafEncodingAlreadySet();
        if (encoding == LeafEncoding.Unset) revert InvalidLeafEncoding();
        if (!_inTree(_leafOf(encoding, witnessIndex, witnessAccount), witnessProof)) revert WitnessNotInTree();

        leafEncoding = encoding;
        emit LeafEncodingSet(encoding, witnessIndex, witnessAccount);
    }

    // ---------------------------------------------------------------------------------------
    // Claim
    // ---------------------------------------------------------------------------------------

    /// @notice Record a claim of `index` by the caller.
    /// @dev Checks run in this order: NotYetUnlocked, DropExpired, LeafEncodingNotSet,
    /// AlreadyClaimed, InvalidProof. No external call is made and no value moves.
    ///
    /// `leaf` must be the leaf of `(index, msg.sender)` under `leafEncoding`. That binds a claim
    /// to the account and the index it was issued for: a copy of someone else's pending claim,
    /// a published leaf replayed at another index, an inner node of the tree and the root itself
    /// are all refused, because none of them is the hash of the caller's own `(index, address)`.
    /// @param index Index the leaf was issued for; each index can be claimed once.
    /// @param leaf Leaf being proven; must equal `leafFor(index, msg.sender)`.
    /// @param proof Sibling hashes from `leaf` up to `MERKLE_ROOT`.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();

        LeafEncoding encoding = leafEncoding;
        if (encoding == LeafEncoding.Unset) revert LeafEncodingNotSet();

        uint256 wordIndex = index >> 8;
        uint256 mask = uint256(1) << (index & 0xff);
        uint256 word = _claimedBitmap[wordIndex];
        if (word & mask != 0) revert AlreadyClaimed();

        if (leaf != _leafOf(encoding, index, msg.sender)) revert InvalidProof();
        if (!_inTree(leaf, proof)) revert InvalidProof();

        // Inside the window block.timestamp < EXPIRES_AT < 2**64, so the cast cannot truncate.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 claimedAt = uint64(block.timestamp);
        _claimedBitmap[wordIndex] = word | mask;
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    // ---------------------------------------------------------------------------------------
    // Native ETH
    // ---------------------------------------------------------------------------------------

    /// @notice Accept optional native ETH. Claims never pay it out.
    receive() external payable {
        emit EthReceived(msg.sender, msg.value);
    }

    /// @notice Send the contract's whole native ETH balance to `to`.
    /// @dev Only `OWNER`, and only when `block.timestamp >= EXPIRES_AT`. Claim records are untouched.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0)) revert ZeroAddress();

        uint256 amount = address(this).balance;
        emit SweptAfterExpiry(to, amount);

        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed();
    }
}
