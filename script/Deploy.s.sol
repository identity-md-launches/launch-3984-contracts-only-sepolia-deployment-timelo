// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH12} from "../src/TimeLockMerkleDropH12.sol";

/// @notice Reviewable deployment of TimeLockMerkleDropH12. The contract has no constructor
/// arguments and a constant owner, so nothing here depends on the environment or on the caller.
contract Deploy is Script {
    uint256 internal constant SEPOLIA_CHAIN_ID = 11_155_111;

    error WrongChain(uint256 expected, uint256 actual);

    /// @notice Broadcast entry point: `forge script script/Deploy.s.sol --rpc-url <sepolia> --broadcast`.
    function run() external returns (TimeLockMerkleDropH12 drop) {
        if (block.chainid != SEPOLIA_CHAIN_ID) revert WrongChain(SEPOLIA_CHAIN_ID, block.chainid);
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }

    /// @notice The deployment itself, callable directly from tests.
    function deploy() public returns (TimeLockMerkleDropH12 drop) {
        drop = new TimeLockMerkleDropH12();
    }
}
