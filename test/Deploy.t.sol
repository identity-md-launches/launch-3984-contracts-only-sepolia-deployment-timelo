// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";

contract DeployTest is Test {
    Deploy internal script;

    function setUp() public {
        script = new Deploy();
    }

    function _assertDeployed(TimeLockMerkleDropH12 drop) internal view {
        assertGt(address(drop).code.length, 0);
        assertEq(drop.symbol(), "TLMD12");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.DROP_HOUR(), 12);
        assertEq(drop.UNLOCK_AT(), 1_798_693_200);
        assertEq(drop.EXPIRES_AT(), 1_798_779_600);
        assertEq(drop.MERKLE_ROOT(), 0x5d8f7097e33001feaf93a78fb4b128e1ef8ae1e1dbe6a888103edf38e09b4394);
        assertEq(drop.owner(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertTrue(drop.owner() != address(script));
    }

    function test_Deploy_ProducesConfiguredContract() public {
        _assertDeployed(script.deploy());
    }

    function testFuzz_Deploy_OwnerDoesNotDependOnCaller(address caller) public {
        vm.prank(caller);
        _assertDeployed(script.deploy());
    }

    function test_Run_RefusesAnyChainButSepolia() public {
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(Deploy.WrongChain.selector, 11_155_111, 1));
        script.run();
    }

    function test_Run_DeploysOnSepolia() public {
        vm.chainId(11_155_111);
        _assertDeployed(script.run());
    }
}
