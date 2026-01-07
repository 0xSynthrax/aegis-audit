// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";

import { AegisToken } from "../contracts/AegisToken.sol";

/// @notice Deterministic (CREATE2) deploy of AG token via Nick's factory.
/// @dev Run this first on each chain. The token will have the same address on all chains.
///
/// Usage:
///   SALT_AG=0x... forge script script/DeployAgToken.s.sol --rpc-url $RPC_URL --broadcast
///
/// To find a vanity salt, use: npx ts-node scripts/findAgSalt.ts
contract DeployAgToken is Script {
  error Create2DeploymentFailed();
  error SaltNotSet();

  function run() external {
    uint256 deployerPk = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);

    // Salt is now provided via environment variable (found using findAgSalt.ts)
    bytes32 salt = vm.envBytes32("SALT_AG");
    if (salt == bytes32(0)) revert SaltNotSet();

    bytes memory initCode = type(AegisToken).creationCode;
    bytes32 initCodeHash = keccak256(initCode);
    address predicted = vm.computeCreate2Address(salt, initCodeHash, CREATE2_FACTORY);

    console2.log("Deployer EOA:", deployer);
    console2.log("Chain ID:", block.chainid);
    console2.log("Salt:", vm.toString(salt));
    console2.log("Init code hash:", vm.toString(initCodeHash));
    console2.log("Predicted AG token address:", predicted);
    console2.log("Using factory:", CREATE2_FACTORY);

    if (predicted.code.length != 0) {
      console2.log("AG token already deployed at predicted address; skipping deployment.");
      return;
    }

    vm.startBroadcast(deployerPk);
    address agAddr = _deployViaFactory(salt, initCode);
    vm.stopBroadcast();

    require(agAddr == predicted, "Deployed address mismatch");
    console2.log("AG token deployed (CREATE2):", agAddr);
  }

  /// @notice Deploy via Nick's deterministic deployment proxy
  /// @dev The factory expects: abi.encodePacked(salt, initCode)
  ///      Returns the deployed contract address in the first 20 bytes of the response
  function _deployViaFactory(bytes32 salt, bytes memory initCode) internal returns (address deployed) {
    (bool success, bytes memory result) = CREATE2_FACTORY.call(abi.encodePacked(salt, initCode));
    if (!success || result.length < 20) revert Create2DeploymentFailed();
    deployed = address(bytes20(result));
  }
}
