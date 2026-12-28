# TimeLockMerkleDropH12 (TLMD12)

Hour 12 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
**"Hour 12 — Halfway Around the Mirror (180°): The Shutter Holds"**.

`TimeLockMerkleDropH12` is a single, standalone, non-token claim vault. During one fixed 24-hour
window, anyone holding a leaf and a Merkle proof for it can record a claim on chain. A claim is a
permanent record `(claimant, leaf, claimedAt)` plus a `DropClaimed` event. Nothing is minted,
nothing is paid out, and no fee is taken.

| Property | Value |
| --- | --- |
| Contract (Solidity name) | `TimeLockMerkleDropH12` |
| `symbol()` | `TLMD12` |
| `totalSupply()` | `0`, always |
| Token | none (not an ERC-20: no balances, transfers or approvals) |
| Fees | none; `claim` is non-payable |
| Pausable / upgradeable / proxy | no / no / no |
| Constructor arguments | none |

## Deployment parameters

All parameters are compile-time constants. The constructor takes no arguments, reads no chain
state and makes no call, so it cannot revert on `block.timestamp`: the contract deploys before,
during or after its window (fuzzed over every `uint256` timestamp).

| Constant | Value | Meaning |
| --- | --- | --- |
| `DROP_HOUR` | `12` | position in the 24-hour series; first indexed topic of `DropClaimed` |
| `UNLOCK_AT` | `1798693200` | 2026-12-31T05:00:00Z, first second a claim succeeds |
| `EXPIRES_AT` | `1798779600` | 2027-01-01T05:00:00Z, first second a claim fails |
| `MERKLE_ROOT` | `0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394` | root every proof is checked against |
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | the launch owner; only caller of `sweepAfterExpiry` |

`EXPIRES_AT - UNLOCK_AT` is exactly `86400` seconds. The window is `[UNLOCK_AT, EXPIRES_AT)`:
start inclusive, end exclusive.

| Launch setting | Value |
| --- | --- |
| Chain | Sepolia, chain id `11155111` |
| Contracts deployed | one: `TimeLockMerkleDropH12`, constructor arguments `[]`, zero ETH |
| Compiler | solc `0.8.26` (pinned in `foundry.toml`), optimizer on, 200 runs, EVM `cancun`, `bytecode_hash = "none"` |
| Dependencies | OpenZeppelin Contracts v5.4.0 (`MerkleProof`, `Hashes`, `ReentrancyGuard`) and forge-std v1.9.7 (tests and script only), vendored in `lib/` |

**Compiler note.** The brief asks for a Solidity 0.8.24 contract. The source is written to that
language level (`pragma solidity ^0.8.24`) and the whole test suite also passes when built with
solc 0.8.24 (`forge test --use 0.8.24`). `foundry.toml` pins 0.8.26 because the launch's protected
deployment checks are fixed at `pragma solidity 0.8.26` and must compile in this project; the
deployed bytecode is therefore the 0.8.26 build.

**Owner.** The launch factory is `msg.sender` at deployment and must never own the contract, and
the brief allows no constructor argument, so the launch owner is a constant. There is no ownership
transfer and no renounce. If that key is lost, the only consequence is that ETH sent to the
contract can never be swept; claims are unaffected.

## Interface

```solidity
// views
function symbol() external pure returns (string memory);            // "TLMD12"
function totalSupply() external pure returns (uint256);             // 0
function owner() external pure returns (address);                   // OWNER
function isWindowOpen() external view returns (bool);               // UNLOCK_AT <= now < EXPIRES_AT
function isClaimed(uint256 index) external view returns (bool);
function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt);
function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool);

// actions
function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external;
function sweepAfterExpiry(address payable to) external;             // OWNER only, now >= EXPIRES_AT
receive() external payable;                                         // optional ETH, emits EthReceived

event DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt);
event EthReceived(address indexed from, uint256 amount);
event SweptAfterExpiry(address indexed to, uint256 amount);
```

### `claim(index, leaf, proof)`

Checks run in this order, and the first that fails decides the error:

1. `block.timestamp < UNLOCK_AT` → `NotYetUnlocked()`
2. `block.timestamp >= EXPIRES_AT` → `DropExpired()`
3. `index` already claimed → `AlreadyClaimed()`
4. `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false → `InvalidProof()`

On success the contract sets bit `index & 0xff` of bitmap word `index >> 8` (256 indices per
storage slot), stores `msg.sender` and `uint64(block.timestamp)` packed in one slot and `leaf` in
the next, and emits `DropClaimed(12, index, msg.sender, leaf, uint64(block.timestamp))`. It makes
no external call and moves no value. A failed attempt changes nothing, so it does not burn the
index. Records stay readable forever, including after expiry.

`verifyLeaf` is the same proof check as step 4, without the time and claim-state checks.

Proof format: OpenZeppelin's standard tree, where each parent is `keccak256` of the two children
sorted ascending, as produced by `@openzeppelin/merkle-tree`.

### `sweepAfterExpiry(to)`

The only privileged function. Checks, in order: caller is `OWNER` (`NotOwner()`),
`block.timestamp >= EXPIRES_AT` (`NotExpired()`), `to != address(0)` (`ZeroAddress()`). It then
sends the contract's entire native ETH balance to `to` and emits `SweptAfterExpiry`; if `to`
rejects the transfer the call reverts with `SweepFailed()` and the ETH stays recoverable. It is
protected by OpenZeppelin `ReentrancyGuard`, can be called again for ETH that arrives later, and
never touches claim records.

## Administrative powers and trust assumptions

- `OWNER` can do exactly one thing: move the contract's ETH balance, and only from `EXPIRES_AT`
  on. Before that, nobody can move it, the owner included.
- Nobody can pause claims, change the root or the window, upgrade the code, mint anything, or
  alter or delete a claim record. Those functions do not exist, and there is no fallback.
- ETH is optional. Anyone may send it; it is not owed to claimants and claims never pay it out.
  Whoever sends ETH is giving it to `OWNER`, claimable after expiry.

## Assumptions and known limitations

These follow from the behaviour the brief fixes. They are pinned by tests named `test_Documented_*`
so they are not mistaken for regressions. **Read them before relying on claim records.**

1. **A leaf is bound to neither `index` nor the caller.** The brief defines the proof check as
   `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` on a caller-supplied `leaf`, and the leaf
   pre-image is not known to this repository, so the contract cannot check that a leaf "belongs"
   to an index or an address. Consequences: the claimant is whoever submits first; a leaf and
   proof seen in the mempool or in an earlier transaction can be reused by anyone at any unclaimed
   index; the same leaf can be recorded at several indices; and someone can occupy an index before
   its intended claimant (who can still claim at another index).
2. **The root and inner nodes verify as leaves.** With `MerkleProof.verify`, `MERKLE_ROOT` itself
   verifies with an empty proof, and any inner node verifies with a shortened one. Rejecting empty
   proofs on chain would break a legitimate single-leaf tree, whose root is its leaf, so the
   contract keeps the brief's check unchanged.
3. **What to rely on instead.** Treat the contract as a time-locked, append-only attestation log.
   Anything that gives a claim meaning off chain (a reveal, a gift, a leaderboard) must check the
   record itself: that `leaf` is one of the published leaves, that `index` and `claimant` are the
   ones that leaf was issued for, and, if only one claim per leaf should count, take the earliest
   `DropClaimed` for that leaf. No funds are at risk from 1 and 2, because a claim pays nothing.
4. **Time source.** The window is measured with `block.timestamp`, which a block proposer can
   shift by a few seconds. Claims in the first or last seconds of the window may land on either
   side of the boundary.
5. **Fixed forever.** Root, window and owner cannot be corrected after deployment. A wrong root
   means deploying a new contract.

## Operational responsibilities

Before the window (requester):

- Confirm that `MERKLE_ROOT` above is the root of the Hour 12 tree, built with sorted-pair
  `keccak256`. Leaves should be 32-byte hashes of data that cannot be mistaken for an inner node
  (the usual double hash, `keccak256(bytes.concat(keccak256(abi.encode(...))))`).
- Give each participant their `(index, leaf, proof)`, and decide how off-chain consumers validate
  records (limitation 3).
- Deploy before `UNLOCK_AT` (2026-12-31T05:00:00Z). A later deployment still succeeds but
  shortens the usable window; from `EXPIRES_AT` on, a fresh deployment can never accept a claim.

At launch (IMD's deployer, not this repository): the contract is deployed through the project
factory from the bytecode this repository builds, and verified on the explorer. Nothing in this
repository holds a key, signs or broadcasts.

After the window (owner): if the contract holds ETH, call `sweepAfterExpiry(to)` from `OWNER`
with a recipient that accepts ETH.

### After launch

There is nothing to configure: the contract has no setter and no initialisation step.

## Repository layout

```
src/TimeLockMerkleDropH12.sol              the contract
script/Deploy.s.sol                        reviewable standalone deployment (Sepolia only)
test/TimeLockMerkleDropH12.t.sol           parameters, views, time gates on the deployed contract
test/TimeLockMerkleDropH12.Claim.t.sol     claims with real multi-level proofs, storage layout, fuzz
test/TimeLockMerkleDropH12.Sweep.t.sol     ETH receipt, sweepAfterExpiry gating, reentrancy
test/TimeLockMerkleDropH12.Invariant.t.sol stateful invariants
test/Deploy.t.sol                          deploy script
test/utils/                                Merkle tree builder and shared fixture
lib/forge-std, lib/openzeppelin-contracts  vendored dependencies (plain files, no submodules)
```

`script/Deploy.s.sol` is for anyone who wants to reproduce the deployment independently:
`forge script script/Deploy.s.sol --rpc-url <sepolia rpc> --broadcast` with their own signer. It
reads no environment variable, refuses any chain but Sepolia, and the result does not depend on
who runs it, because the owner is a constant.

## Building and testing

```
forge build
forge test
forge fmt --check
```

No network, `ffi`, file access or environment variable is used. Fuzz tests run 256 inputs each;
the invariant suite runs 64 sequences of 100 calls.

What the tests prove:

| Requirement | Tests |
| --- | --- |
| revert at `UNLOCK_AT - 1` | `test_Claim_Reverts_AtUnlockMinusOne`, `testFuzz_Claim_RevertsBeforeUnlock` |
| valid claim at `UNLOCK_AT` | `test_Claim_Succeeds_AtUnlock` |
| valid claim at `EXPIRES_AT - 1` | `test_Claim_Succeeds_AtExpiryMinusOne` |
| duplicate claim reverts | `test_Claim_Reverts_Duplicate`, `testFuzz_Claim_AnywhereInsideWindow` |
| revert at `EXPIRES_AT` | `test_Claim_Reverts_AtExpiry`, `testFuzz_Claim_RevertsFromExpiryOn` |
| invalid proof reverts | `test_Claim_Reverts_InvalidProof`, `testFuzz_Claim_TamperedProofReverts`, `testFuzz_Claim_RevertsInvalidProof_InsideWindow` |
| order of checks | `test_Claim_CheckOrder` |
| event, record, packed bitmap | `test_Claim_Succeeds_AtUnlock`, `test_Bitmap_IsPacked256IndicesPerWord`, `test_Record_PacksClaimantAndTimestampInOneSlot` |
| `sweepAfterExpiry` gating | `test_Sweep_Reverts_AtExpiryMinusOne`, `test_Sweep_Succeeds_ExactlyAtExpiry`, `test_Sweep_Reverts_NotOwner_BeforeAndAfterExpiry`, `testFuzz_Sweep_Gating` |
| reentrancy guard | `test_Sweep_ReentrancyGuardBlocksNestedSweep` |
| constructor never reverts on time | `testFuzz_ConstructorNeverRevertsOnTimestamp`, `test_ConstructorAtBoundaryTimestamps` |
| no pause, upgrade, mint or admin surface | `test_NoPauseUpgradeMintOrAdminSurface` |
| no fee, no value moved by claims | `test_Claim_IsNotPayable_AndMovesNoValue`, `invariant_EthIsConserved` |

**How valid claims are tested.** Only the production root was supplied, not the leaves under it,
so no genuine multi-level proof exists for the deployed contract. The claim tests therefore deploy
the production contract and rewrite only the 32-byte `MERKLE_ROOT` literal in its runtime code to
the root of a tree built in the test (`DropFixture._deployWithRoot`).
`test_Fixture_IsProductionBytecodeWithOnlyTheRootSwapped` proves that swapping the literal back
gives the production runtime byte for byte, so every other instruction under test is the code
that launches. The time gates, views, sweep and the invalid-proof path are also tested on the
unmodified contract with the production root.

What the tests do not cover:

- No proof generated from the real Hour 12 tree has been run against the contract. Before the
  window opens, check one real `(leaf, proof)` with `verifyLeaf` on the deployed contract.
- Passing tests are not a security audit. No independent review, Slither or other static analysis
  was run as part of this work.
- Nothing was deployed or broadcast from this repository.
