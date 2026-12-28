# TimeLockMerkleDropH12 (TLMD12)

Hour 12 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
**"Hour 12 — Halfway Around the Mirror (180°): The Shutter Holds"**.

`TimeLockMerkleDropH12` is a single, standalone, non-token claim vault. During one fixed 24-hour
window, each account in the Hour 12 Merkle tree can record its claim on chain, at the index it was
issued and with its own leaf and proof. A claim is a permanent record `(claimant, leaf, claimedAt)`
plus a `DropClaimed` event. Nothing is minted, nothing is paid out, and no fee is taken.

> **One action is required from the owner before anyone can claim.** The brief gives the Merkle
> root but not how its leaves were hashed. The owner states that once, on chain, with
> `setLeafEncoding` (see [After launch](#after-launch)). Until then every claim reverts
> `LeafEncodingNotSet`.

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

One value is not a constant, because nobody but the requester knows it: `leafEncoding`, the way a
leaf is derived from `(index, account)`. It starts `Unset` and the owner writes it once after
launch.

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
transfer and no renounce. If that key is lost before `setLeafEncoding` has been called, no claim
can ever be made; if it is lost afterwards, the only consequence is that ETH sent to the contract
can never be swept.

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
function leafEncoding() external view returns (LeafEncoding);       // Unset (0) until the owner sets it
function leafFor(uint256 index, address account) external view returns (bytes32);
function previewLeaf(LeafEncoding encoding, uint256 index, address account) external pure returns (bytes32);

// actions
function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external;
function setLeafEncoding(LeafEncoding encoding, uint256 witnessIndex, address witnessAccount, bytes32[] calldata witnessProof) external; // OWNER only, once
function sweepAfterExpiry(address payable to) external;             // OWNER only, now >= EXPIRES_AT
receive() external payable;                                         // optional ETH, emits EthReceived

event DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt);
event LeafEncodingSet(LeafEncoding indexed encoding, uint256 witnessIndex, address witnessAccount);
event EthReceived(address indexed from, uint256 amount);
event SweptAfterExpiry(address indexed to, uint256 amount);
```

The ABI the brief specifies (`claim`, the views, `DropClaimed`, the four claim errors) is unchanged.

### `claim(index, leaf, proof)`

Checks run in this order, and the first that fails decides the error:

1. `block.timestamp < UNLOCK_AT` → `NotYetUnlocked()`
2. `block.timestamp >= EXPIRES_AT` → `DropExpired()`
3. the owner has not set the leaf encoding yet → `LeafEncodingNotSet()`
4. `index` already claimed → `AlreadyClaimed()`
5. `leaf` is not the leaf of `(index, msg.sender)` under `leafEncoding` → `InvalidProof()`
6. `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false → `InvalidProof()`

Step 5 binds every claim to the account and the index it was issued for. The contract recomputes
the leaf from `(index, msg.sender)` itself, so the `leaf` argument can only be the caller's own.
That is what refuses:

- a copy of someone's pending claim sent first by another account (front-running),
- a leaf and proof that are already public, replayed by anyone at another index,
- an inner node of the tree presented as a leaf with a shortened proof,
- `MERKLE_ROOT` itself with an empty proof.

None of these is the hash of the caller's own `(index, address)`. Empty proofs are not banned
outright, so a tree with a single entry still works: its participant claims with an empty proof,
and nobody else can.

On success the contract sets bit `index & 0xff` of bitmap word `index >> 8` (256 indices per
storage slot), stores `msg.sender` and `uint64(block.timestamp)` packed in one slot and `leaf` in
the next, and emits `DropClaimed(12, index, msg.sender, leaf, uint64(block.timestamp))`. It makes
no external call and moves no value. A failed attempt changes nothing, so it does not burn the
index. Records stay readable forever, including after expiry.

`verifyLeaf` is the membership check of step 6 alone, exactly as the brief defines it
(`MerkleProof.verify(proof, MERKLE_ROOT, leaf)`). It is `true` for the root with an empty proof and
for inner nodes with a shortened one; that says they are nodes of the tree, not that they can be
claimed. Use `leafFor(index, account)` to get the leaf a given account must present.

Proof format: OpenZeppelin's standard tree, where each parent is `keccak256` of the two children
sorted ascending, as produced by `@openzeppelin/merkle-tree`.

### `setLeafEncoding(encoding, witnessIndex, witnessAccount, witnessProof)`

The owner's one-time statement of how the leaves under `MERKLE_ROOT` were hashed.

| `LeafEncoding` | Value | Leaf of `(index, account)` | Typical source |
| --- | --- | --- | --- |
| `Unset` | 0 | none: claims revert | state after deployment |
| `StandardIndexAccount` | 1 | `keccak256(bytes.concat(keccak256(abi.encode(index, account))))` | `@openzeppelin/merkle-tree` `StandardMerkleTree.of(rows, ["uint256", "address"])` |
| `StandardAccountIndex` | 2 | `keccak256(bytes.concat(keccak256(abi.encode(account, index))))` | `StandardMerkleTree.of(rows, ["address", "uint256"])` |
| `PackedIndexAccount` | 3 | `keccak256(abi.encodePacked(index, account))` | hand-built trees, `solidityPackedKeccak256(["uint256", "address"], ...)` |
| `PackedAccountIndex` | 4 | `keccak256(abi.encodePacked(account, index))` | same, account first |
| `AbiIndexAccount` | 5 | `keccak256(abi.encode(index, account))` | single hash of the ABI encoding |
| `AbiAccountIndex` | 6 | `keccak256(abi.encode(account, index))` | same, account first |

`index` is a `uint256` and `account` an `address` in all of them. Checks, in order: caller is
`OWNER` (`NotOwner()`), the encoding is still unset (`LeafEncodingAlreadySet()`), `encoding` is
not `Unset` (`InvalidLeafEncoding()`), and the **witness** verifies (`WitnessNotInTree()`).

The witness is any one real entry of the tree: its index, the account it was issued to and its
proof. The call succeeds only if the leaf of `(witnessIndex, witnessAccount)` under the proposed
encoding verifies against `MERKLE_ROOT`. So an encoding that does not match the real tree cannot
be locked in by mistake: the call reverts, nothing changes, and the owner tries the next option.
Once a call succeeds it emits `LeafEncodingSet` and the encoding can never be changed, cleared or
set again. It can be called at any time, including inside the window; it never opens the vault
early, extends it or records a claim.

### `sweepAfterExpiry(to)`

Checks, in order: caller is `OWNER` (`NotOwner()`),
`block.timestamp >= EXPIRES_AT` (`NotExpired()`), `to != address(0)` (`ZeroAddress()`). It then
sends the contract's entire native ETH balance to `to` and emits `SweptAfterExpiry`; if `to`
rejects the transfer the call reverts with `SweepFailed()` and the ETH stays recoverable. It is
protected by OpenZeppelin `ReentrancyGuard`, can be called again for ETH that arrives later, and
never touches claim records.

## Administrative powers and trust assumptions

- `OWNER` can do exactly two things:
  1. state the leaf encoding, once, and only one that a real leaf of the tree proves
     (`setLeafEncoding`). The owner cannot choose who may claim with it: the root fixes that, and
     the witness check means the only encoding that can be set is the tree's own. What the owner
     does control is *when* claims become possible. Until the call is made, there are none.
  2. move the contract's ETH balance, and only from `EXPIRES_AT` on (`sweepAfterExpiry`). Before
     that, nobody can move it, the owner included.
- The brief asks for no admin beyond the post-expiry sweep. `setLeafEncoding` is the one addition,
  and it exists because of a gap in the brief; see
  [Decisions taken without the requester](#decisions-taken-without-the-requester).
- Nobody can pause claims, change the root or the window, upgrade the code, mint anything, change
  the encoding after it is set, or alter or delete a claim record. Those functions do not exist,
  and there is no fallback.
- ETH is optional. Anyone may send it; it is not owed to claimants and claims never pay it out.
  Whoever sends ETH is giving it to `OWNER`, claimable after expiry.

## Decisions taken without the requester

An earlier version of this contract checked only `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` on
a caller-supplied `leaf`, as the brief words it. An independent review reproduced two defects in
that: anyone could claim every index with the public root and an empty proof, and a leaf was bound
to neither an index nor a caller, so claims could be front-run and replayed. Both are closed only
by recomputing the leaf on chain from `(index, msg.sender)`, which needs the leaf pre-image of the
Hour 12 tree. The brief gives only the root. The requester was asked and no answer is available,
so these were decided here:

| Open question | Decision | Why |
| --- | --- | --- |
| How are the leaves under `MERKLE_ROOT` hashed? | Not guessed. `leafEncoding` is an owner-only setting, written once after launch, chosen from six encodings of `(uint256 index, address account)`. | A hard-coded guess that is wrong makes every genuine claim revert on a contract that cannot be changed. The owner holds the tree and knows. |
| What stops the owner locking in the wrong one? | `setLeafEncoding` requires a witness: a real `(index, account, proof)` that verifies under the proposed encoding. | The setting is irreversible, so it is only accepted with proof that it matches the real tree. |
| What happens before it is set? | Every claim reverts `LeafEncodingNotSet`. | An unchecked claim is exactly the reviewed defect; waiting loses nothing, since a failed claim burns no index. |
| The brief says no admin beyond the sweep. | One more owner-only function, `setLeafEncoding`, usable once. | Without it the two defects cannot be fixed. It cannot pick claimants, move the window or touch records. |
| Should empty proofs be rejected? | No. | With the leaf recomputed from the caller, the root is not claimable, and a legitimate one-entry tree keeps working. |
| Compiler: brief says 0.8.24, `foundry.toml` pins 0.8.26. | Kept 0.8.26; the source is `^0.8.24` and the suite also passes with `--use 0.8.24`. | See the compiler note above. |

**If the Hour 12 tree does not fit.** Claims can only work if each leaf commits to an index and
an account in one of the six encodings above. If the leaves contain anything else (an amount, a
secret, a gift id, no address at all), no witness will verify, `setLeafEncoding` cannot succeed
and this deployment will never accept a claim. The tree then has to be rebuilt with one of the
encodings, which changes the root, and a new contract deployed with that root. `previewLeaf`
makes this checkable before the window, and before launch with any local build.

## Assumptions and known limitations

1. **One claim per issued `(index, account)`.** The claimant recorded for an index is always the
   account the tree issued that index to; the contract proves this for every record. An index
   that appears in the tree for two different accounts can be claimed by only the first of them,
   so indices must be unique in the tree. An account listed at several indices can claim each.
2. **Claims are made by the participant's own account.** There is no relayed or delegated claim:
   `msg.sender` must be the account in the leaf. A participant whose account cannot send a
   transaction on Sepolia cannot claim.
3. **Single-hash 64-byte encodings.** `AbiIndexAccount` and `AbiAccountIndex` hash 64 bytes once,
   the same length as an inner node's pre-image. Passing an inner node off as a leaf would need a
   node hash whose value is a valid left-padded address equal to the caller's, which is not
   feasible, and the tests replay every inner node against every encoding. The double-hashed
   `Standard*` encodings rule it out by construction and are the ones to prefer for new trees.
4. **Time source.** The window is measured with `block.timestamp`, which a block proposer can
   shift by a few seconds. Claims in the first or last seconds of the window may land on either
   side of the boundary.
5. **Fixed forever.** Root, window and owner cannot be corrected after deployment, and neither
   can the leaf encoding once set. A wrong root means deploying a new contract.

## Operational responsibilities

Before the window (requester):

- Confirm that `MERKLE_ROOT` above is the root of the Hour 12 tree, built with sorted-pair
  `keccak256`, and that each leaf is one of the six encodings of `(index, account)` listed under
  `setLeafEncoding`, with every index used once.
- **Call `setLeafEncoding` from `OWNER`** ([After launch](#after-launch)), ideally before
  `UNLOCK_AT`. Claims are off until this is done.
- Give each participant their `(index, leaf, proof)`. They must claim from the account in their
  leaf.
- Deploy before `UNLOCK_AT` (2026-12-31T05:00:00Z). A later deployment still succeeds but
  shortens the usable window; from `EXPIRES_AT` on, a fresh deployment can never accept a claim.

At launch (IMD's deployer, not this repository): the contract is deployed through the project
factory from the bytecode this repository builds, and verified on the explorer. Nothing in this
repository holds a key, signs or broadcasts.

After the window (owner): if the contract holds ETH, call `sweepAfterExpiry(to)` from `OWNER`
with a recipient that accepts ETH.

### After launch

One setting, written once, by `OWNER` (`0x293a101C65A367263141E0F354f1c6fCD190CEf3`):

| Setting | Setter | What to set it to | Where the owner gets it |
| --- | --- | --- | --- |
| `leafEncoding` | `setLeafEncoding(encoding, witnessIndex, witnessAccount, witnessProof)` | the `LeafEncoding` value (1 to 6) the Hour 12 tree was built with | from the script or tool that built the tree behind `MERKLE_ROOT`; the witness is any one row of that tree with its proof |

Steps:

1. Take any row `(index, account)` of the Hour 12 tree and its proof.
2. For each encoding 1 to 6, call the view `previewLeaf(encoding, index, account)` and compare
   the result with that row's leaf in the tree. Exactly one should match.
3. Send `setLeafEncoding(<that encoding>, index, account, proof)` from `OWNER`. If the encoding
   or the witness is wrong the transaction reverts `WitnessNotInTree()` and nothing changes.
4. Check `leafEncoding()` returns the value and `LeafEncodingSet` was emitted. After that,
   `leafFor(index, account)` returns the leaf each participant must present.

The witness row becomes public with this transaction. That reveals one participant's index and
address ahead of the window but gives nobody the ability to claim it: only that account can.

If no encoding matches, see "If the Hour 12 tree does not fit" above. Do not expect claims to work.

## Repository layout

```
src/TimeLockMerkleDropH12.sol              the contract
script/Deploy.s.sol                        reviewable standalone deployment (Sepolia only)
test/TimeLockMerkleDropH12.t.sol           parameters, views, time gates on the deployed contract
test/TimeLockMerkleDropH12.Claim.t.sol     claims with real multi-level proofs, leaf binding, storage layout, fuzz
test/TimeLockMerkleDropH12.Encoding.t.sol  setLeafEncoding (unset and set), claims under every encoding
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
| invalid proof reverts | `test_Claim_Reverts_InvalidProof`, `testFuzz_Claim_TamperedProofReverts`, `testFuzz_Claim_RevertsInvalidProof_InsideWindow`, `testFuzz_Claim_RevertsInvalidProof_ForOwnLeafNotInTheTree` |
| root with an empty proof never claims | `test_Claim_RootWithEmptyProofNeverClaims_OnProductionRoot`, `testFuzz_Claim_RootWithEmptyProofNeverClaims`, `test_Claim_Reverts_WhenTheRootIsPresentedWithAnEmptyProof` |
| a copied (front-run) claim is refused | `test_Claim_Reverts_WhenAnotherCallerCopiesAPendingClaim` |
| a leaf cannot be replayed at another index or by another caller | `test_Claim_Reverts_WhenALeafIsReplayedAtAnotherIndex`, `testFuzz_Claim_OnlyTheIssuedAccountAtTheIssuedIndex`, `testFuzz_EveryEncoding_OnlyTheIssuedAccountAtTheIssuedIndex` |
| an inner node is not a leaf | `test_Claim_Reverts_WhenAnInnerNodeIsPresentedAsALeaf`, `test_EveryEncoding_ConfiguresClaimsAndBinds` |
| single-entry tree still claimable, by its participant only | `test_Claim_SingleLeafTree_OnlyItsParticipantClaimsWithAnEmptyProof` |
| encoding unset: claims wait, then work | `test_Unset_GenuineClaimWaits_ThenSucceedsOnceSet`, `testFuzz_Unset_NothingClaims`, `test_Unset_TimeErrorsComeFirst` |
| `setLeafEncoding`: owner only, once, witness required | `test_Set_OwnerOnly`, `testFuzz_Set_RevertsForAnyoneButTheOwner`, `test_Set_OnlyOnce`, `test_Set_RevertsWhenTheEncodingDoesNotMatchTheTree_ThenRetrySucceeds`, `test_Set_RevertsForABadWitness`, `testFuzz_Set_RevertsForAWitnessNotInTheTree`, `testFuzz_Set_WorksAtAnyTime_AndNeverMovesTheWindow` |
| each of the six encodings | `test_EveryEncoding_ConfiguresClaimsAndBinds`, `testFuzz_PreviewLeaf_MatchesTheReference`, `test_PreviewLeaf_KnownVectors` |
| stateful: every record belongs to the account its index was issued to | `invariant_RecordsAreWriteOnceAndInsideTheWindow`, `invariant_EncodingIsWriteOnceAndGatesClaims`, `invariant_OutcomesMatchTheRules` |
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
that launches. In those tests the encoding is set through the real `setLeafEncoding` with a real
witness. The time gates, views, sweep, the unset state and the refusal paths are also tested on
the unmodified contract with the production root; since no witness exists for it here, the tests
that need it configured write the `leafEncoding` storage slot directly, and they are all
negative tests.

What the tests do not cover:

- No proof generated from the real Hour 12 tree has been run against the contract, and which
  encoding that tree uses is unknown here. The `setLeafEncoding` witness is that check: it
  succeeds only with a real leaf.
- No successful claim has been made against the production root, for the same reason. Successful
  claims are shown on production bytecode with fixture roots.
- Passing tests are not a security audit. The two defects an independent review reported are
  fixed and covered above; Slither and other static analysis were not run as part of this work.
- Nothing was deployed or broadcast from this repository.
