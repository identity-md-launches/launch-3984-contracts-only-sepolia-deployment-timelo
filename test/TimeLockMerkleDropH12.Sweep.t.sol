// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Refuses every ETH transfer.
contract RejectingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Stands in for the owner and tries to sweep again while it is being paid.
contract ReenteringOwner {
    TimeLockMerkleDropH12 public target;
    uint256 public received;
    uint256 public reentryAttempts;
    bool public reentrySucceeded;
    bytes public reentryRevertData;

    function attack(TimeLockMerkleDropH12 target_) external {
        target = target_;
        target_.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        received += msg.value;
        ++reentryAttempts;
        try target.sweepAfterExpiry(payable(address(this))) {
            reentrySucceeded = true;
        } catch (bytes memory reason) {
            reentryRevertData = reason;
        }
    }
}

/// @notice `sweepAfterExpiry` gating and the optional native ETH balance, on the deployed contract.
contract TimeLockMerkleDropH12SweepTest is DropFixture {
    TimeLockMerkleDropH12 internal drop;
    address payable internal recipient;

    function setUp() public {
        drop = new TimeLockMerkleDropH12();
        recipient = _recipient(1);
    }

    function _fund(uint256 amount) internal {
        address funder = makeAddr("funder");
        vm.deal(funder, amount);
        vm.prank(funder);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok, "funding failed");
    }

    // ------------------------------------------------------------------ receiving

    function test_Receive_AcceptsEthAtAnyTimeAndEmits() public {
        uint256[4] memory stamps = [UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT + 1];
        address funder = makeAddr("funder");
        vm.deal(funder, 4 ether);
        for (uint256 i; i < stamps.length; ++i) {
            vm.warp(stamps[i]);
            vm.expectEmit(true, true, true, true, address(drop));
            emit TimeLockMerkleDropH12.EthReceived(funder, 1 ether);
            vm.prank(funder);
            (bool ok,) = address(drop).call{value: 1 ether}("");
            assertTrue(ok);
        }
        assertEq(address(drop).balance, 4 ether);
    }

    function test_NoFallback_EthWithCalldataIsRejected() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(drop).call{value: 1 ether}(hex"deadbeef");
        assertFalse(ok);
    }

    // ------------------------------------------------------------------ time gate

    function test_Sweep_Reverts_BeforeUnlock() public {
        _fund(1 ether);
        vm.warp(UNLOCK_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
    }

    function test_Sweep_Reverts_DuringWindow() public {
        _fund(1 ether);
        vm.warp(UNLOCK_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
    }

    function test_Sweep_Reverts_AtExpiryMinusOne() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 1 ether);
        assertEq(recipient.balance, 0);
    }

    function test_Sweep_Succeeds_ExactlyAtExpiry() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.SweptAfterExpiry(recipient, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);

        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, 1 ether);
    }

    function test_Sweep_Succeeds_LongAfterExpiry_AndCanRepeat() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT + 3650 days);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether);

        // ETH that arrives later is not stranded.
        _fund(0.25 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1.25 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_Sweep_WithEmptyBalanceIsANoOp() public {
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH12.SweptAfterExpiry(recipient, 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 0);
    }

    function test_Sweep_OwnerMaySweepToItself() public {
        _fund(2 ether);
        vm.warp(EXPIRES_AT);
        uint256 before = OWNER.balance;
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(OWNER.balance - before, 2 ether);
    }

    // ------------------------------------------------------------------ caller gate

    function test_Sweep_Reverts_NotOwner_BeforeAndAfterExpiry() public {
        _fund(1 ether);
        address stranger = makeAddr("stranger");

        vm.warp(UNLOCK_AT);
        vm.prank(stranger);
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.sweepAfterExpiry(payable(stranger));

        vm.warp(EXPIRES_AT);
        vm.prank(stranger);
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.sweepAfterExpiry(payable(stranger));

        // The deployer has no power either.
        vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        drop.sweepAfterExpiry(recipient);

        assertEq(address(drop).balance, 1 ether);
    }

    function test_Sweep_Reverts_ZeroAddress() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.ZeroAddress.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        assertEq(address(drop).balance, 1 ether);
    }

    function test_Sweep_Reverts_WhenRecipientRejects_ThenFundsStayRecoverable() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        address payable rejecting = payable(address(new RejectingReceiver()));

        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.SweepFailed.selector);
        drop.sweepAfterExpiry(rejecting);
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether);
    }

    // ------------------------------------------------------------------ reentrancy

    function test_Sweep_ReentrancyGuardBlocksNestedSweep() public {
        _fund(5 ether);
        vm.warp(EXPIRES_AT);

        // Make the owner a contract that re-enters from its receive hook.
        vm.etch(OWNER, address(new ReenteringOwner()).code);
        ReenteringOwner owner = ReenteringOwner(payable(OWNER));
        uint256 before = OWNER.balance;
        owner.attack(drop);

        assertEq(owner.reentryAttempts(), 1);
        assertFalse(owner.reentrySucceeded());
        assertEq(
            owner.reentryRevertData(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector)
        );
        assertEq(owner.received(), 5 ether);
        assertEq(OWNER.balance - before, 5 ether);
        assertEq(address(drop).balance, 0);

        // The guard is released afterwards.
        _fund(1 ether);
        owner.attack(drop);
        assertEq(owner.received(), 6 ether);
    }

    // ------------------------------------------------------------------ independence from claims

    function test_Sweep_LeavesClaimRecordsUntouched() public {
        _buildFixtureTree();
        (TimeLockMerkleDropH12 patched,) = _deployWithRoot(fixtureRoot);
        _configureFixture(patched);
        vm.deal(address(patched), 1 ether);

        vm.warp(UNLOCK_AT + 10);
        bytes32[] memory proof = _proof(2);
        vm.prank(_fixtureAccount(2));
        patched.claim(2, fixtureLeaves[2], proof);
        assertEq(address(patched).balance, 1 ether, "claim moved ETH");

        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        patched.sweepAfterExpiry(recipient);

        assertTrue(patched.isClaimed(2));
        (address claimant, bytes32 leaf, uint64 claimedAt) = patched.claimRecord(2);
        assertEq(claimant, _fixtureAccount(2));
        assertEq(leaf, fixtureLeaves[2]);
        assertEq(claimedAt, UNLOCK_AT + 10);
        assertEq(recipient.balance, 1 ether);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_Sweep_Gating(uint256 timestamp, address caller, uint96 amount, uint256 recipientSeed) public {
        address payable to = _recipient(recipientSeed);
        vm.assume(caller != to);
        _fund(amount);
        vm.warp(timestamp);

        bool isOwner = caller == OWNER;
        bool expired = timestamp >= EXPIRES_AT;
        uint256 toBefore = to.balance;

        if (!isOwner) vm.expectRevert(TimeLockMerkleDropH12.NotOwner.selector);
        else if (!expired) vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        vm.prank(caller);
        drop.sweepAfterExpiry(to);

        if (isOwner && expired) {
            assertEq(address(drop).balance, 0);
            assertEq(to.balance - toBefore, amount);
        } else {
            assertEq(address(drop).balance, amount);
            assertEq(to.balance, toBefore);
        }
    }

    function testFuzz_Sweep_OwnerBeforeExpiryAlwaysReverts(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, 0, EXPIRES_AT - 1);
        _fund(amount);
        vm.warp(timestamp);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH12.NotExpired.selector);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, amount);
    }

    function testFuzz_Sweep_OwnerFromExpiryOnAlwaysSucceeds(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        _fund(amount);
        vm.warp(timestamp);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(address(drop).balance, 0);
        assertEq(recipient.balance, amount);
    }
}
