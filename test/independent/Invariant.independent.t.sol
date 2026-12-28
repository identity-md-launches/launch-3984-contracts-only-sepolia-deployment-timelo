// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BriefBase, IBriefDrop} from "./BriefBase.sol";

/// @dev A recipient the owner might pick: it can refuse, or try to sweep again while being paid.
contract SweepTarget {
    bool public refuses;
    uint256 public reentriesThatWorked;

    constructor(bool refuses_) {
        refuses = refuses_;
    }

    receive() external payable {
        require(!refuses, "refused");
        (bool ok,) = msg.sender.call(abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(address(this)))));
        if (ok) ++reentriesThatWorked;
    }
}

/// @notice Drives the drop with genuine and hostile calls and predicts each one, down to which error
/// it reverts with. A wrong prediction is recorded rather than thrown, so no runner setting hides it.
contract DropActor is BriefBase {
    IBriefDrop public immutable drop;
    SweepTarget public immutable greedy = new SweepTarget(false);
    SweepTarget public immutable refusing = new SweepTarget(true);
    address payable public immutable treasury = payable(address(0x7EA5));

    uint256[] public indices;
    address[] public accounts;
    bytes32[] public leaves;

    uint256 public clock = UNLOCK - 1 days;

    // What the drop should hold and remember.
    bool public configured;
    uint256 public ethIn;
    uint256 public ethOut;
    uint256 public claims;
    uint256 public sweeps;
    uint256 public claimsWhenExpired;
    bool public expiredSeen;
    mapping(uint256 row => uint256) public claimedAtOf;

    uint256 public mistakes;
    string public lastMistake;

    constructor(IBriefDrop drop_, uint256[] memory indices_, address[] memory accounts_) {
        drop = drop_;
        indices = indices_;
        accounts = accounts_;
        for (uint256 i; i < indices_.length; ++i) {
            leaves.push(_leaf(STANDARD_INDEX_ACCOUNT, indices_[i], accounts_[i]));
        }
    }

    function rows() external view returns (uint256) {
        return indices.length;
    }

    /// @dev The time is kept here and set again on every call, so it never depends on the runner.
    modifier timed() {
        vm.warp(clock);
        if (clock >= EXPIRY && !expiredSeen) {
            expiredSeen = true;
            claimsWhenExpired = claims;
        }
        _;
    }

    function _check(bool ok, bytes4 got, bytes4 expected, string memory what) internal {
        if (ok == (expected == 0) && got == expected) return;
        ++mistakes;
        lastMistake = what;
    }

    /// @dev What the time and the configuration alone make of a claim; zero when they allow it.
    function _gate() internal view returns (bytes4) {
        if (clock < UNLOCK) return NOT_YET_UNLOCKED;
        if (clock >= EXPIRY) return DROP_EXPIRED;
        if (!configured) return ENCODING_NOT_SET;
        return 0;
    }

    // ------------------------------------------------------------------ actions

    /// @dev Mostly small steps, sometimes a jump onto an edge that lies ahead. Never backwards.
    function passTime(uint256 step, uint8 kind) external {
        uint256[4] memory edges = [UNLOCK - 1, UNLOCK, EXPIRY - 1, EXPIRY];
        uint256 edge = edges[(kind / 8) % 4];
        if (kind % 8 == 0 && edge > clock) clock = edge;
        else clock += bound(step, 0, 3 hours);
        vm.warp(clock);
    }

    /// @dev The witness is always one of the rows with an everyday index (0, 1, 255, 256).
    function configure(uint8 encoding, uint256 row, uint8 kind) external timed {
        row = bound(row, 0, 3);
        bool asOwner = kind % 4 != 0;
        encoding = kind % 2 == 0 ? STANDARD_INDEX_ACCOUNT : uint8(bound(encoding, 1, 6));
        bytes4 expected;
        if (!asOwner) expected = NOT_OWNER;
        else if (configured) expected = ENCODING_ALREADY_SET;
        else if (encoding != STANDARD_INDEX_ACCOUNT) expected = WITNESS_NOT_IN_TREE;

        bytes memory data = abi.encodeCall(
            IBriefDrop.setLeafEncoding, (encoding, indices[row], accounts[row], _proofOf(_tree(leaves), row))
        );
        (bool ok, bytes4 got) = _try(asOwner ? OWNER : accounts[row], address(drop), 0, data);
        _check(ok, got, expected, "setLeafEncoding");
        if (ok) configured = true;
    }

    function claimOwn(uint256 row) external timed {
        row = bound(row, 0, indices.length - 1);
        bytes4 expected = _gate();
        if (expected == 0 && claimedAtOf[row] != 0) expected = ALREADY_CLAIMED;
        (bool ok, bytes4 got) =
            _try(accounts[row], address(drop), 0, _claimData(indices[row], leaves[row], _proofOf(_tree(leaves), row)));
        _check(ok, got, expected, "claimOwn");
        if (ok) {
            ++claims;
            claimedAtOf[row] = clock;
        }
    }

    /// @dev Someone else's leaf, someone else's index, the root, or an inner node.
    function claimHostile(uint256 row, uint256 other, uint8 kind) external timed {
        row = bound(row, 0, indices.length - 1);
        other = (row + bound(other, 1, indices.length - 1)) % indices.length;
        Tree memory tree = _tree(leaves);
        uint256 target = row;
        address sender = accounts[row];
        bytes32 leaf = leaves[row];
        bytes32[] memory proof = _proofOf(tree, row);
        kind = kind % 4;
        if (kind == 0) {
            sender = accounts[other]; // a copied transaction
        } else if (kind == 1) {
            target = other; // a replay at another index
        } else if (kind == 2) {
            leaf = tree.nodes[0];
            proof = new bytes32[](0);
        } else {
            leaf = tree.nodes[1];
            proof = new bytes32[](1);
            proof[0] = tree.nodes[2];
        }
        bytes4 expected = _gate();
        if (expected == 0) expected = claimedAtOf[target] != 0 ? ALREADY_CLAIMED : INVALID_PROOF;
        (bool ok, bytes4 got) = _try(sender, address(drop), 0, _claimData(indices[target], leaf, proof));
        _check(ok, got, expected, "claimHostile");
    }

    function sendEth(uint96 amount) external timed {
        address donor = address(0xD0);
        vm.deal(donor, amount);
        (bool ok, bytes4 got) = _try(donor, address(drop), amount, "");
        _check(ok, got, 0, "receive");
        if (ok) ethIn += amount;
    }

    /// @dev What a block reward or a self-destructing contract does: credit without a call.
    function forceEth(uint96 amount) external timed {
        vm.deal(address(drop), address(drop).balance + amount);
        ethIn += amount;
    }

    function sweep(uint8 who, uint8 where) external timed {
        address caller = who % 4 != 0 ? OWNER : accounts[who % accounts.length];
        address[5] memory places = [address(treasury), address(greedy), address(refusing), address(0), treasury];
        address to = places[where % 5];
        bytes4 expected;
        if (caller != OWNER) expected = NOT_OWNER;
        else if (clock < EXPIRY) expected = NOT_EXPIRED;
        else if (to == address(0)) expected = ZERO_ADDRESS;
        else if (to == address(refusing)) expected = SWEEP_FAILED;

        uint256 held = address(drop).balance;
        (bool ok, bytes4 got) =
            _try(caller, address(drop), 0, abi.encodeCall(IBriefDrop.sweepAfterExpiry, (payable(to))));
        _check(ok, got, expected, "sweepAfterExpiry");
        if (ok) {
            ++sweeps;
            ethOut += held;
        }
    }
}

/// @notice What must hold after any sequence of calls, with time running forwards.
contract DropInvariantIndependentTest is BriefBase {
    IBriefDrop internal drop;
    DropActor internal actor;

    function setUp() public {
        uint256[] memory indices = new uint256[](6);
        address[] memory accounts = new address[](6);
        uint256[6] memory chosen = [uint256(0), 1, 255, 256, 1 << 200, type(uint256).max];
        for (uint256 i; i < 6; ++i) {
            indices[i] = chosen[i];
            accounts[i] = vm.addr(i + 1);
        }
        bytes32[] memory leaves = new bytes32[](6);
        for (uint256 i; i < 6; ++i) {
            leaves[i] = _leaf(STANDARD_INDEX_ACCOUNT, indices[i], accounts[i]);
        }
        drop = _overTree(_tree(leaves).nodes[0]);
        actor = new DropActor(drop, indices, accounts);

        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = DropActor.passTime.selector;
        selectors[1] = DropActor.passTime.selector;
        selectors[2] = DropActor.configure.selector;
        selectors[3] = DropActor.claimOwn.selector;
        selectors[4] = DropActor.claimOwn.selector;
        selectors[5] = DropActor.claimHostile.selector;
        selectors[6] = DropActor.sendEth.selector;
        selectors[7] = DropActor.forceEth.selector;
        selectors[8] = DropActor.sweep.selector;
        selectors[9] = DropActor.sweep.selector;
        targetContract(address(actor));
        targetSelector(FuzzSelector({addr: address(actor), selectors: selectors}));
    }

    /// forge-config: default.invariant.runs = 256
    function invariant_EveryCallEndsAsPredicted() public view {
        assertEq(actor.mistakes(), 0, actor.lastMistake());
    }

    /// @dev Everything received is either still held or in the hands of a recipient the owner named.
    /// forge-config: default.invariant.runs = 256
    function invariant_EthIsConservedAndLockedUntilExpiry() public view {
        uint256 paid = actor.treasury().balance + address(actor.greedy()).balance;
        assertEq(address(drop).balance + paid, actor.ethIn());
        assertEq(paid, actor.ethOut());
        assertEq(address(actor.refusing()).balance, 0);
        assertEq(actor.greedy().reentriesThatWorked(), 0);
        if (actor.clock() < EXPIRY) assertEq(paid, 0, "ETH left before expiry");
    }

    /// @dev One record per claimed row, equal to the one first written; nothing beside them.
    /// forge-config: default.invariant.runs = 256
    function invariant_RecordsMatchHistory() public view {
        uint256 seen;
        for (uint256 i; i < actor.rows(); ++i) {
            uint256 at = actor.claimedAtOf(i);
            if (at == 0) {
                _assertNoRecord(drop, actor.indices(i));
                continue;
            }
            ++seen;
            _assertRecord(drop, actor.indices(i), actor.accounts(i), actor.leaves(i), at);
            assertGe(at, UNLOCK);
            assertLt(at, EXPIRY);
        }
        assertEq(seen, actor.claims());
        _assertNoRecord(drop, 2);
        _assertNoRecord(drop, 254);
        _assertNoRecord(drop, 257);
        _assertNoRecord(drop, type(uint256).max - 1);
        assertEq(drop.totalSupply(), 0);
    }

    /// @dev Once expired, the number of claims never moves again; without configuration there is none.
    /// forge-config: default.invariant.runs = 256
    function invariant_AFinishedDropStaysFinished() public view {
        if (actor.expiredSeen()) {
            assertFalse(drop.isWindowOpen());
            assertEq(actor.claims(), actor.claimsWhenExpired());
        }
        assertEq(drop.leafEncoding(), actor.configured() ? STANDARD_INDEX_ACCOUNT : 0);
        if (!actor.configured()) assertEq(actor.claims(), 0);
    }

    /// @dev The handler can reach a claim, a refusal of each kind, a sweep and a re-entry, so the
    /// invariants above are not true for want of anything happening.
    function test_TheActorReachesWhatTheInvariantsTalkAbout() public {
        actor.claimOwn(0); // too early
        actor.configure(0, 3, 2);
        actor.passTime(0, 8); // onto UNLOCK_AT
        assertEq(actor.clock(), UNLOCK);
        for (uint8 kind; kind < 4; ++kind) {
            actor.claimHostile(0, 1, kind);
        }
        assertEq(actor.claims(), 0);
        for (uint256 i; i < 6; ++i) {
            actor.claimOwn(i);
            actor.claimOwn(i);
        }
        assertEq(actor.claims(), 6);
        actor.sendEth(1 ether);
        actor.forceEth(1 ether);
        actor.sweep(1, 0); // the owner, too early
        assertEq(actor.sweeps(), 0);
        actor.passTime(0, 24); // onto EXPIRES_AT
        assertEq(actor.clock(), EXPIRY);
        actor.sweep(0, 0); // a participant
        actor.sweep(1, 2); // refused
        actor.sweep(1, 3); // zero address
        assertEq(actor.sweeps(), 0);
        actor.sweep(1, 1); // re-enters
        assertEq(actor.sweeps(), 1);
        assertEq(address(actor.greedy()).balance, 2 ether);
        actor.claimOwn(0);
        invariant_EveryCallEndsAsPredicted();
        invariant_EthIsConservedAndLockedUntilExpiry();
        invariant_RecordsMatchHistory();
        invariant_AFinishedDropStaysFinished();
    }
}
