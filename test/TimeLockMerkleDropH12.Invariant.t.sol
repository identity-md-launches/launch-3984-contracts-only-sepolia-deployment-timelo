// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Drives the one-time configuration, claims, funding, sweeps and the clock in random order,
/// and predicts every outcome. Entry `i` of the tree is issued to `(index i, accounts[i])`.
contract DropHandler is Test {
    uint256 internal constant UNLOCK_AT = 1_798_693_200;
    uint256 internal constant EXPIRES_AT = 1_798_779_600;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    /// @dev Small on purpose, so a mismatched attempt often lands on an index that was issued.
    uint256 internal constant INDEX_SPACE = 12;

    struct Expected {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH12 public immutable drop;
    bytes32[] internal leaves;
    address[] internal accounts;

    uint256 public currentTime = UNLOCK_AT - 6 hours;
    uint256 public mispredictions;
    uint256 public ethIn;
    uint256 public ethSwept;
    uint256 public successfulClaims;
    uint256 public successfulSweeps;
    uint256 public successfulConfigurations;
    uint256 public claimsWhileUnset;

    uint256[] internal claimedIndices;
    mapping(uint256 index => Expected expected) internal expectedRecords;

    constructor(TimeLockMerkleDropH12 drop_, bytes32[] memory leaves_, address[] memory accounts_) {
        drop = drop_;
        leaves = leaves_;
        accounts = accounts_;
    }

    /// @dev The owner (or someone else) states the encoding, right or wrong, with a real witness.
    function configure(bool asOwner, uint8 encodingSeed, uint256 witnessSeed) external {
        vm.warp(currentTime);
        uint256 witness = witnessSeed % leaves.length;
        // The tree's own encoding a third of the time, any of the seven values otherwise.
        TimeLockMerkleDropH12.LeafEncoding encoding = encodingSeed % 3 == 0
            ? TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount
            : TimeLockMerkleDropH12.LeafEncoding(encodingSeed % 7);
        bool wasUnset = drop.leafEncoding() == TimeLockMerkleDropH12.LeafEncoding.Unset;
        bool shouldSucceed = asOwner && wasUnset && encoding == TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount;

        vm.prank(asOwner ? OWNER : accounts[witness]);
        try drop.setLeafEncoding(encoding, witness, accounts[witness], MerkleTreeLib.proof(leaves, witness)) {
            if (!shouldSucceed) ++mispredictions;
            ++successfulConfigurations;
        } catch {
            if (shouldSucceed) ++mispredictions;
        }
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndices.length;
    }

    function claimedIndexAt(uint256 i) external view returns (uint256) {
        return claimedIndices[i];
    }

    function expectedRecord(uint256 index) external view returns (Expected memory) {
        return expectedRecords[index];
    }

    function advance(uint256 delta) external {
        currentTime += bound(delta, 0, 6 hours);
        vm.warp(currentTime);
    }

    function claim(uint256 index, uint256 leafSeed, uint160 actorSeed, uint8 corruptSeed) external {
        vm.warp(currentTime);
        uint256 leafIndex = leafSeed % leaves.length;
        // Most attempts are the genuine one; the rest use any index and any caller, including
        // other participants. One attempt in four presents a leaf that is not in the tree.
        bool corrupt = corruptSeed % 4 == 0;
        address actor;
        if (actorSeed % 4 != 0) {
            index = leafIndex;
            actor = accounts[leafIndex];
        } else {
            index = bound(index, 0, INDEX_SPACE - 1);
            actor = actorSeed % 8 == 0
                ? accounts[(actorSeed >> 3) % accounts.length]
                : address(uint160(bound(actorSeed, 0x1000, type(uint160).max)));
        }
        bytes32 leaf = corrupt ? keccak256(abi.encode(leaves[leafIndex])) : leaves[leafIndex];
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, leafIndex);

        bool open = currentTime >= UNLOCK_AT && currentTime < EXPIRES_AT;
        bool configured = drop.leafEncoding() != TimeLockMerkleDropH12.LeafEncoding.Unset;
        bool genuine = index == leafIndex && actor == accounts[leafIndex];
        bool shouldSucceed = open && configured && !drop.isClaimed(index) && genuine && !corrupt;
        if (drop.isWindowOpen() != open) ++mispredictions;

        vm.prank(actor);
        try drop.claim(index, leaf, proof) {
            if (!shouldSucceed) ++mispredictions;
            if (!configured) ++claimsWhileUnset;
            ++successfulClaims;
            claimedIndices.push(index);
            expectedRecords[index] = Expected(actor, leaf, uint64(currentTime));
        } catch {
            if (shouldSucceed) ++mispredictions;
        }
    }

    function fund(uint96 amount) external {
        vm.warp(currentTime);
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        if (ok) ethIn += amount;
        else ++mispredictions;
    }

    function sweep(bool asOwner, uint256 recipientSeed) external {
        vm.warp(currentTime);
        address payable to =
            payable(address(uint160(uint256(keccak256(abi.encode("handler.recipient", recipientSeed))))));
        address caller = asOwner ? OWNER : to;
        bool shouldSucceed = asOwner && currentTime >= EXPIRES_AT;
        uint256 balance = address(drop).balance;

        vm.prank(caller);
        try drop.sweepAfterExpiry(to) {
            if (!shouldSucceed) ++mispredictions;
            ++successfulSweeps;
            ethSwept += balance;
        } catch {
            if (shouldSucceed) ++mispredictions;
        }
    }
}

/// @notice Stateful properties over production bytecode with the fixture root.
contract TimeLockMerkleDropH12InvariantTest is DropFixture {
    TimeLockMerkleDropH12 internal drop;
    DropHandler internal handler;

    function setUp() public {
        _buildFixtureTree();
        (drop,) = _deployWithRoot(fixtureRoot);
        address[] memory accounts = new address[](FIXTURE_LEAVES);
        for (uint256 i; i < FIXTURE_LEAVES; ++i) {
            accounts[i] = _fixtureAccount(i);
        }
        handler = new DropHandler(drop, fixtureLeaves, accounts);
        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = DropHandler.advance.selector;
        selectors[1] = DropHandler.claim.selector;
        selectors[2] = DropHandler.fund.selector;
        selectors[3] = DropHandler.sweep.selector;
        selectors[4] = DropHandler.configure.selector;
        // Claims are weighted double, so sequences do more than configure and wait.
        selectors[5] = DropHandler.claim.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @dev Every claim and sweep succeeded or reverted exactly as the rules predict.
    function invariant_OutcomesMatchTheRules() public view {
        assertEq(handler.mispredictions(), 0);
    }

    /// @dev A claim record is written once, inside the window, and never changes afterwards.
    function invariant_RecordsAreWriteOnceAndInsideTheWindow() public view {
        uint256 count = handler.claimedCount();
        assertEq(count, handler.successfulClaims());
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndexAt(i);
            DropHandler.Expected memory expected = handler.expectedRecord(index);
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertTrue(drop.isClaimed(index));
            assertEq(claimant, expected.claimant);
            assertEq(claimant, _fixtureAccount(index), "recorded for an account the index was not issued to");
            assertEq(leaf, fixtureLeaves[index], "recorded a leaf the index was not issued");
            assertEq(leaf, expected.leaf);
            assertEq(claimedAt, expected.claimedAt);
            assertGe(claimedAt, UNLOCK_AT);
            assertLt(claimedAt, EXPIRES_AT);
        }
    }

    /// @dev ETH only leaves through a sweep: the balance is everything received minus everything swept.
    function invariant_EthIsConserved() public view {
        assertEq(address(drop).balance, handler.ethIn() - handler.ethSwept());
        if (handler.currentTime() < EXPIRES_AT) {
            assertEq(handler.successfulSweeps(), 0);
            assertEq(handler.ethSwept(), 0);
        }
    }

    /// @dev The encoding is written at most once, only to the one that matches the tree, and no
    /// claim exists before it is written.
    function invariant_EncodingIsWriteOnceAndGatesClaims() public view {
        assertLe(handler.successfulConfigurations(), 1);
        assertEq(handler.claimsWhileUnset(), 0);
        TimeLockMerkleDropH12.LeafEncoding encoding = drop.leafEncoding();
        if (handler.successfulConfigurations() == 0) {
            assertEq(uint256(encoding), uint256(TimeLockMerkleDropH12.LeafEncoding.Unset));
            assertEq(handler.successfulClaims(), 0);
        } else {
            assertEq(uint256(encoding), uint256(TimeLockMerkleDropH12.LeafEncoding.StandardIndexAccount));
        }
    }

    function invariant_NothingIsEverMinted() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD12");
    }
}
