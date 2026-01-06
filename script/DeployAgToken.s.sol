// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";

import { AegisToken } from "../contracts/AegisToken.sol";
import { DeployConfig } from "./DeployConfig.sol";

/// @notice Deterministic (CREATE2) deploy of AG token only. Run this first on each chain.
contract DeployAgToken is Script {

  function run() external {
    uint256 deployerPk = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);
    DeployConfig.ChainConfig memory chain = DeployConfig.forChain(block.chainid);
    bytes32 salt = chain.saltAg;
    if (salt == bytes32(0)) revert("saltAg not set in DeployConfig");
    address predicted = _predictedAddress(CREATE2_FACTORY, salt);

    console2.log("Deployer:", deployer);
    console2.log("Chain ID:", block.chainid);
    console2.log("Predicted AG token address:", predicted);
    console2.log("Using factory:", CREATE2_FACTORY);

    if (predicted.code.length != 0) {
      console2.log("AG token already deployed at predicted address; skipping deployment.");
      return;
    }

    vm.startBroadcast(deployerPk);
    address agAddr = _deploy(salt);
    vm.stopBroadcast();

    console2.log("AG token deployed (CREATE2):", agAddr);
  }

  function _predictedAddress(address deployer, bytes32 salt) internal view returns (address) {
    bytes32 initCodeHash = keccak256(type(AegisToken).creationCode);
    return vm.computeCreate2Address(salt, initCodeHash, deployer);
  }

  function _deploy(bytes32 salt) internal returns (address deployed) {
    deployed = address(new AegisToken{ salt: salt }());
  }
}
