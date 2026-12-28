// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BriefBase, IBriefDrop} from "./BriefBase.sol";
import {Relay} from "./Claim.independent.t.sol";
import {WalletGas} from "./WalletGas.sol";

/// @dev Does real work when paid, and spends or refuses on request.
contract Payee {
    uint256 public payments;
    uint256 public total;
    uint8 public mood; // 0 accept, 1 burn all gas, 2 send half back

    function setMood(uint8 mood_) external {
        mood = mood_;
    }

    receive() external payable {
        if (mood == 1) {
            while (true) {}
        }
        ++payments;
        total += msg.value;
        if (mood == 2) {
            (bool ok,) = msg.sender.call{value: msg.value / 2}("");
            require(ok, "bounce refused");
        }
    }
}

/// @dev Uses the callback of a sweep to try every other door.
contract NosyPayee {
    bytes4 public sweepError;
    bytes4 public claimError;
    uint256 public seenBalance;

    receive() external payable {
        seenBalance = msg.sender.balance;
        (bool ok, bytes memory out) =
            msg.sender.call(abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(address(this)))));
        if (!ok) sweepError = bytes4(out);
        (ok, out) = msg.sender.call(abi.encodeCall(IBriefDrop.claim, (0, bytes32(0), new bytes32[](0))));
        if (!ok) claimError = bytes4(out);
    }
}

/// @notice The contract exactly as launched: its whole ABI, ETH custody and sweep.
contract SurfaceIndependentTest is BriefBase {
    IBriefDrop internal drop;

    function setUp() public {
        drop = _production();
    }

    function _sweepData(address to) internal pure returns (bytes memory) {
        return abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(to)));
    }

    function test_ConstantsAreTheOnesInTheBrief() public view {
        assertEq(drop.DROP_HOUR(), 12);
        assertEq(drop.UNLOCK_AT(), 1_798_693_200);
        assertEq(drop.EXPIRES_AT(), 1_798_779_600);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86_400);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.symbol(), "TLMD12");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
    }

    /// @dev The dates the brief writes in words are the numbers it writes in seconds. 2026-12-31 is
    /// 20,818 days after 1970-01-01: 56 years of 365 days, 14 leap days, then 364 days.
    function test_TheWindowIsTheDatesInTheBrief() public view {
        uint256 day = uint256(56) * 365 + 14 + 364;
        assertEq(drop.UNLOCK_AT(), day * 1 days + 5 hours, "2026-12-31T05:00:00Z");
        assertEq(drop.EXPIRES_AT(), (day + 1) * 1 days + 5 hours, "2027-01-01T05:00:00Z");
    }

    /// @dev The constructor must not care about the time, and what it leaves does not depend on it.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_DeploysAtAnyTime(uint256 timestamp, bool near) public {
        if (near) timestamp = bound(timestamp, UNLOCK - 2, EXPIRY + 2);
        vm.warp(timestamp);
        IBriefDrop fresh = _production();
        assertEq(address(fresh).codehash, address(drop).codehash);
        assertEq(fresh.isWindowOpen(), timestamp >= UNLOCK && timestamp < EXPIRY);
        assertEq(fresh.UNLOCK_AT(), UNLOCK);
        assertEq(fresh.EXPIRES_AT(), EXPIRY);
    }

    function test_DeploysOnEachEdge() public {
        uint256[7] memory stamps = [uint256(0), UNLOCK - 1, UNLOCK, EXPIRY - 1, EXPIRY, EXPIRY + 1, type(uint256).max];
        for (uint256 i; i < stamps.length; ++i) {
            vm.warp(stamps[i]);
            assertEq(address(_production()).codehash, address(drop).codehash);
        }
    }

    /// @dev Every selector the runtime compares against, read from the bytecode. A guess list of names
    /// cannot find a function nobody thought of; this can.
    function test_TheRuntimeDispatchesNothingBeyondTheDocumentedAbi() public view {
        string[17] memory known = [
            "DROP_HOUR()",
            "UNLOCK_AT()",
            "EXPIRES_AT()",
            "MERKLE_ROOT()",
            "OWNER()",
            "owner()",
            "symbol()",
            "totalSupply()",
            "isWindowOpen()",
            "isClaimed(uint256)",
            "claimRecord(uint256)",
            "verifyLeaf(bytes32,bytes32[])",
            "claim(uint256,bytes32,bytes32[])",
            "sweepAfterExpiry(address)",
            "leafEncoding()",
            "leafFor(uint256,address)",
            "previewLeaf(uint8,uint256,address)"
        ];
        bytes4 setter = bytes4(keccak256("setLeafEncoding(uint8,uint256,address,bytes32[])"));
        bytes memory code = address(drop).code;
        uint256 found;
        for (uint256 i; i + 5 < code.length; ++i) {
            uint8 op = uint8(code[i]);
            // PUSH4 selector, EQ: a dispatcher comparison.
            if (op == 0x63 && uint8(code[i + 5]) == 0x14) {
                bytes4 selector;
                assembly ("memory-safe") {
                    selector := mload(add(add(code, 33), i))
                }
                bool documented = selector == setter;
                for (uint256 k; k < known.length && !documented; ++k) {
                    documented = selector == bytes4(keccak256(bytes(known[k])));
                }
                assertTrue(documented, "undocumented function in the runtime");
                ++found;
            }
            if (op >= 0x60 && op <= 0x7f) i += op - 0x5f;
        }
        assertEq(found, known.length + 1, "every documented function was seen, so the scan works");
    }

    function test_UnknownCallsRevert() public {
        vm.deal(address(this), 2);
        bytes[3] memory calls = [bytes(hex"00"), hex"ffffffff", hex"379607"]; // stray byte, unknown, cut
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(drop).call(calls[i]);
            assertFalse(ok);
            (ok,) = address(drop).call{value: 1}(calls[i]);
            assertFalse(ok);
        }
        assertEq(address(drop).balance, 0);
    }

    /// @dev The one membership view the brief defines, on the production root.
    function testFuzz_VerifyLeafIsTimeless(uint256 timestamp, bytes32 leaf, bytes32[] calldata proof) public {
        bytes32 node = leaf;
        for (uint256 i; i < proof.length; ++i) {
            node = _pair(node, proof[i]);
        }
        vm.warp(timestamp);
        assertEq(drop.verifyLeaf(leaf, proof), node == ROOT);
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
    }

    // ------------------------------------------------------------------ owner checks

    function test_TheOwnerAsOriginIsNotTheOwnerAsCaller() public {
        Relay relay = new Relay();
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRY);
        vm.prank(OWNER, OWNER);
        (bool ok, bytes memory out) = relay.forward(address(drop), _sweepData(address(relay)));
        assertFalse(ok);
        assertEq(bytes4(out), NOT_OWNER);

        bytes memory set = abi.encodeCall(IBriefDrop.setLeafEncoding, (1, 0, OWNER, new bytes32[](0)));
        vm.prank(OWNER, OWNER);
        (ok, out) = relay.forward(address(drop), set);
        assertFalse(ok);
        assertEq(bytes4(out), NOT_OWNER);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_TheDeployerHasNoPower() public {
        vm.warp(EXPIRY);
        _assertReverts(address(this), drop, _sweepData(address(this)), NOT_OWNER, "deployer");
    }

    // ------------------------------------------------------------------ sweep

    function test_SweepOpensExactlyWhenClaimsClose() public {
        address to = makeAddr("treasury");
        vm.deal(address(drop), 3 ether);
        uint256[4] memory closed = [uint256(0), UNLOCK - 1, UNLOCK, EXPIRY - 1];
        for (uint256 i; i < closed.length; ++i) {
            vm.warp(closed[i]);
            _assertReverts(OWNER, drop, _sweepData(to), NOT_EXPIRED, "owner before expiry");
        }
        vm.warp(EXPIRY);
        assertFalse(drop.isWindowOpen());
        (bool ok,) = _try(OWNER, address(drop), 0, _sweepData(to));
        assertTrue(ok);
        assertEq(to.balance, 3 ether);
        assertEq(address(drop).balance, 0);
    }

    /// @dev ETH that was at the address before the code, or was forced in without `receive`, is swept too.
    function test_EthThatNeverPassedThroughReceiveIsNotStranded() public {
        address future = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.deal(future, 1 ether);
        IBriefDrop late = _production();
        assertEq(address(late), future);
        assertEq(address(late).balance, 1 ether, "the constructor does not mind a balance");
        vm.deal(address(late), 1 ether + 1);
        vm.warp(EXPIRY);
        address to = makeAddr("treasury");
        (bool ok,) = _try(OWNER, address(late), 0, _sweepData(to));
        assertTrue(ok);
        assertEq(to.balance, 1 ether + 1);
    }

    function test_SweepRefusesZeroDirtyAndPaidCalls() public {
        vm.deal(address(drop), 1 ether);
        vm.deal(OWNER, 1 ether);
        vm.warp(EXPIRY);
        _assertReverts(OWNER, drop, _sweepData(address(0)), ZERO_ADDRESS, "zero recipient");
        bytes memory dirty =
            abi.encodeWithSelector(IBriefDrop.sweepAfterExpiry.selector, (uint256(1) << 160) | uint160(OWNER));
        (bool ok,) = _try(OWNER, address(drop), 0, dirty);
        assertFalse(ok, "an address with dirty upper bits");
        (ok,) = _try(OWNER, address(drop), 1, _sweepData(OWNER));
        assertFalse(ok, "sweep is not payable");
        assertEq(address(drop).balance, 1 ether);
    }

    function test_ARecipientThatBurnsAllGasLosesNothing() public {
        Payee payee = new Payee();
        payee.setMood(1);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRY);
        bytes memory data = _sweepData(address(payee));
        vm.prank(OWNER);
        (bool ok, bytes memory out) = address(drop).call{gas: 2_000_000}(data);
        assertFalse(ok);
        assertEq(bytes4(out), SWEEP_FAILED);
        assertEq(address(drop).balance, 1 ether);

        payee.setMood(0);
        (ok,) = _try(OWNER, address(drop), 0, data);
        assertTrue(ok, "the guard is free again");
        assertEq(payee.total(), 1 ether);
    }

    function test_ARecipientThatSendsHalfBackLeavesItSweepable() public {
        Payee payee = new Payee();
        payee.setMood(2);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRY);
        (bool ok,) = _try(OWNER, address(drop), 0, _sweepData(address(payee)));
        assertTrue(ok);
        assertEq(address(drop).balance, 0.5 ether);
        assertEq(address(payee).balance, 0.5 ether);
        address to = makeAddr("treasury");
        (ok,) = _try(OWNER, address(drop), 0, _sweepData(to));
        assertTrue(ok);
        assertEq(to.balance, 0.5 ether);
    }

    function test_DuringASweepEveryOtherDoorIsShut() public {
        NosyPayee nosy = new NosyPayee();
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRY);
        (bool ok,) = _try(OWNER, address(drop), 0, _sweepData(address(nosy)));
        assertTrue(ok);
        assertEq(nosy.sweepError(), REENTRANT);
        assertEq(nosy.claimError(), DROP_EXPIRED);
        assertEq(nosy.seenBalance(), 0, "nothing is left to take in the callback");
        assertEq(address(nosy).balance, 1 ether);
    }

    /// @dev Boundary-heavy: any amount, any caller kind, times on both sides of expiry.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_SweepNeedsTheOwnerAndTheHour(uint256 timestamp, bool near, bool asOwner, uint128 amount) public {
        if (near) timestamp = bound(timestamp, EXPIRY - 3, EXPIRY + 3);
        vm.warp(timestamp);
        vm.deal(address(drop), amount);
        address to = makeAddr("treasury");
        address caller = asOwner ? OWNER : makeAddr("stranger");
        if (!asOwner) {
            _assertReverts(caller, drop, _sweepData(to), NOT_OWNER, "stranger");
        } else if (timestamp < EXPIRY) {
            _assertReverts(caller, drop, _sweepData(to), NOT_EXPIRED, "early");
        } else {
            (bool ok,) = _try(caller, address(drop), 0, _sweepData(to));
            assertTrue(ok);
            assertEq(to.balance, amount);
        }
        assertEq(address(drop).balance + to.balance, amount, "ETH is conserved");
    }
}

/// @notice `sweepAfterExpiry` catches a failed call, so it is held to a wallet's gas; so are the other
/// two transactions and a plain transfer in.
contract WalletGasIndependentTest is BriefBase, WalletGas {
    IBriefDrop internal drop;
    address internal alice = makeAddr("alice");
    bytes32[] internal leaves;

    function setUp() public {
        leaves.push(_leaf(STANDARD_INDEX_ACCOUNT, 0, alice));
        for (uint256 i = 1; i < 20; ++i) {
            leaves.push(_leaf(STANDARD_INDEX_ACCOUNT, i, vm.addr(i)));
        }
        drop = _overTree(_tree(leaves).nodes[0]);
        vm.deal(address(drop), 1 ether);
    }

    function _proof() internal view returns (bytes32[] memory) {
        return _proofOf(_tree(leaves), 0);
    }

    function test_SweepToAnAccount() public {
        vm.warp(EXPIRY);
        bytes memory data = abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(makeAddr("treasury"))));
        assertSameAtWalletGas(OWNER, address(drop), data);
    }

    /// @dev The recipient stores two words, so a 2,300 gas stipend would not do.
    function test_SweepToAContractThatDoesWork() public {
        Payee payee = new Payee();
        vm.warp(EXPIRY);
        bytes memory data = abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(address(payee))));
        assertSameAtWalletGas(OWNER, address(drop), data);
        (bool ok,) = _try(OWNER, address(drop), 0, data);
        assertTrue(ok);
        assertEq(payee.total(), 1 ether);
    }

    /// @dev At every limit the sweep either moves everything or reverts: it never succeeds unpaid.
    function testFuzz_SweepIsAllOrNothingAtAnyGas(uint256 gasLimit) public {
        Payee payee = new Payee();
        vm.warp(EXPIRY);
        bytes memory data = abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(address(payee))));
        gasLimit = bound(gasLimit, 0, 150_000);
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{gas: gasLimit}(data);
        assertEq(address(payee).balance, ok ? 1 ether : 0);
        assertEq(address(drop).balance, ok ? 0 : 1 ether);
        assertEq(payee.total(), ok ? 1 ether : 0);
    }

    function test_SetLeafEncodingAndClaim() public {
        bytes32[] memory proof = _proof();
        assertSameAtWalletGas(
            OWNER, address(drop), abi.encodeCall(IBriefDrop.setLeafEncoding, (STANDARD_INDEX_ACCOUNT, 0, alice, proof))
        );
        _configure(drop, STANDARD_INDEX_ACCOUNT, 0, alice, proof);
        vm.warp(UNLOCK);
        assertSameAtWalletGas(alice, address(drop), _claimData(0, leaves[0], proof));
    }

    function test_SendingEthIn() public {
        vm.deal(alice, 1 ether);
        assertSameAtWalletGas(alice, address(drop), 1 ether, "");
    }
}
