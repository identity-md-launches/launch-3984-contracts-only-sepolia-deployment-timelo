// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH12 (TLMD12)
/// @notice Hour 12 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 12 - Halfway Around the Mirror (180 degrees): The Shutter Holds".
///
/// A non-token, time-locked Merkle claim vault. A claim is a permanent on-chain record that
/// `claimant` presented `leaf` with a proof against `MERKLE_ROOT` inside the 24-hour window
/// `[UNLOCK_AT, EXPIRES_AT)`. The contract mints nothing, charges nothing, cannot be paused and
/// cannot be upgraded. Its only privileged function is `sweepAfterExpiry`, which lets `OWNER`
/// move any native ETH the contract happens to hold, and only once the window has closed.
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

    /// @notice The launch owner: the only account that may call `sweepAfterExpiry`.
    /// @dev A constant rather than `msg.sender`, because the launch factory is the deployer and
    /// must never own the contract. It cannot be transferred or renounced.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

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

    // ---------------------------------------------------------------------------------------
    // Events and errors
    // ---------------------------------------------------------------------------------------

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH arrived. It stays locked until `EXPIRES_AT`, then only `OWNER` can sweep it.
    event EthReceived(address indexed from, uint256 amount);

    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @notice `block.timestamp < UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice `block.timestamp >= EXPIRES_AT`.
    error DropExpired();
    /// @notice `index` already has a claim record.
    error AlreadyClaimed();
    /// @notice `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false.
    error InvalidProof();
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
    /// @dev Independent of time and of claim state.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    // ---------------------------------------------------------------------------------------
    // Claim
    // ---------------------------------------------------------------------------------------

    /// @notice Record a claim of `index` by the caller.
    /// @dev Checks run in this order: NotYetUnlocked, DropExpired, AlreadyClaimed, InvalidProof.
    /// No external call is made and no value moves.
    /// @param index Slot in the claim bitmap; each index can be claimed once.
    /// @param leaf Leaf being proven.
    /// @param proof Sibling hashes from `leaf` up to `MERKLE_ROOT`.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();

        uint256 wordIndex = index >> 8;
        uint256 mask = uint256(1) << (index & 0xff);
        uint256 word = _claimedBitmap[wordIndex];
        if (word & mask != 0) revert AlreadyClaimed();

        if (!MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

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
