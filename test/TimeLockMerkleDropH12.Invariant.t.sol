// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Drives claims, funding, sweeps and the clock in random order, and predicts every outcome.
contract DropHandler is Test {
    uint256 internal constant UNLOCK_AT = 1_798_693_200;
    uint256 internal constant EXPIRES_AT = 1_798_779_600;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 internal constant INDEX_SPACE = 600;

    struct Expected {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH12 public immutable drop;
    bytes32[] internal leaves;

    uint256 public currentTime = UNLOCK_AT - 6 hours;
    uint256 public mispredictions;
    uint256 public ethIn;
    uint256 public ethSwept;
    uint256 public successfulClaims;
    uint256 public successfulSweeps;

    uint256[] internal claimedIndices;
    mapping(uint256 index => Expected expected) internal expectedRecords;

    constructor(TimeLockMerkleDropH12 drop_, bytes32[] memory leaves_) {
        drop = drop_;
        leaves = leaves_;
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

    function claim(uint256 index, uint256 leafSeed, uint160 actorSeed, bool corrupt) external {
        vm.warp(currentTime);
        index = bound(index, 0, INDEX_SPACE - 1);
        uint256 leafIndex = leafSeed % leaves.length;
        address actor = address(uint160(bound(actorSeed, 0x1000, type(uint160).max)));
        bytes32 leaf = corrupt ? keccak256(abi.encode(leaves[leafIndex])) : leaves[leafIndex];
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, leafIndex);

        bool open = currentTime >= UNLOCK_AT && currentTime < EXPIRES_AT;
        bool shouldSucceed = open && !drop.isClaimed(index) && !corrupt;
        if (drop.isWindowOpen() != open) ++mispredictions;

        vm.prank(actor);
        try drop.claim(index, leaf, proof) {
            if (!shouldSucceed) ++mispredictions;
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
        handler = new DropHandler(drop, fixtureLeaves);
        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = DropHandler.advance.selector;
        selectors[1] = DropHandler.claim.selector;
        selectors[2] = DropHandler.fund.selector;
        selectors[3] = DropHandler.sweep.selector;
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

    function invariant_NothingIsEverMinted() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD12");
    }
}
