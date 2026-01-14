// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { AegisDFFDependencies } from "../../contracts/AegisDFFDependencies.sol";
import { AegisToken } from "../../contracts/AegisToken.sol";
import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { AegisShares } from "../../contracts/AegisShares.sol";
import { AegisDFFView } from "../../contracts/AegisDFFView.sol";
import { AegisWithdrawal } from "../../contracts/AegisWithdrawal.sol";

/// @title Create2AddressLib
/// @notice Library for computing deterministic CREATE2 addresses for AEGIS_DFF contracts
/// @dev All contracts use Nick's deterministic deployment proxy (0x4e59b44847b379578588920cA78FbF26c0B4956C)
library Create2AddressLib {
  /// @notice Nick's deterministic deployment proxy (same on all EVM chains)
  address internal constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

  /// @notice Salt version prefix for this deployment version
  string internal constant SALT_PREFIX = "AEGIS_DFF_V1.0.0_";

  /// @notice Computes the CREATE2 address for AegisDFFDependencies
  /// @param salt The deployment salt
  /// @return The predicted address
  function computeDependenciesAddress(bytes32 salt) internal pure returns (address) {
    bytes32 initCodeHash = keccak256(type(AegisDFFDependencies).creationCode);
    return _computeCreate2Address(salt, initCodeHash);
  }

  /// @notice Computes the CREATE2 address for AegisToken
  /// @param salt The deployment salt
  /// @return The predicted address
  function computeTokenAddress(bytes32 salt) internal pure returns (address) {
    bytes32 initCodeHash = keccak256(type(AegisToken).creationCode);
    return _computeCreate2Address(salt, initCodeHash);
  }

  /// @notice Computes the CREATE2 address for AegisDFF
  /// @param salt The deployment salt
  /// @param deps The dependencies contract address (used to construct init code)
  /// @return The predicted address
  function computeDFFAddress(bytes32 salt, address deps) internal pure returns (address) {
    bytes memory initCode = abi.encodePacked(type(AegisDFF).creationCode, abi.encode(deps));
    bytes32 initCodeHash = keccak256(initCode);
    return _computeCreate2Address(salt, initCodeHash);
  }

  /// @notice Computes the CREATE2 address for AegisShares
  /// @param salt The deployment salt
  /// @param deps The dependencies contract address
  /// @param aegisDff The AegisDFF contract address
  /// @return The predicted address
  function computeSharesAddress(bytes32 salt, address deps, address aegisDff) internal pure returns (address) {
    bytes memory initCode = abi.encodePacked(type(AegisShares).creationCode, abi.encode(deps, aegisDff));
    bytes32 initCodeHash = keccak256(initCode);
    return _computeCreate2Address(salt, initCodeHash);
  }

  /// @notice Computes the CREATE2 address for AegisDFFView
  /// @param salt The deployment salt
  /// @param deps The dependencies contract address
  /// @param aegisDff The AegisDFF contract address
  /// @return The predicted address
  function computeViewAddress(bytes32 salt, address deps, address aegisDff) internal pure returns (address) {
    bytes memory initCode = abi.encodePacked(type(AegisDFFView).creationCode, abi.encode(deps, aegisDff));
    bytes32 initCodeHash = keccak256(initCode);
    return _computeCreate2Address(salt, initCodeHash);
  }

  /// @notice Computes the CREATE2 address for AegisWithdrawal
  /// @param salt The deployment salt
  /// @param deps The dependencies contract address
  /// @param shares The AegisShares contract address
  /// @param aegisDff The AegisDFF contract address
  /// @return The predicted address
  function computeWithdrawalAddress(bytes32 salt, address deps, address shares, address aegisDff)
    internal
    pure
    returns (address)
  {
    bytes memory initCode = abi.encodePacked(type(AegisWithdrawal).creationCode, abi.encode(deps, shares, aegisDff));
    bytes32 initCodeHash = keccak256(initCode);
    return _computeCreate2Address(salt, initCodeHash);
  }

  /// @notice Generates a salt from a string identifier
  /// @param identifier The identifier (e.g., "DEPS", "TOKEN", "DFF")
  /// @return The salt as bytes32
  function generateSalt(string memory identifier) internal pure returns (bytes32) {
    return keccak256(abi.encodePacked(SALT_PREFIX, identifier));
  }

  /// @notice Internal CREATE2 address computation
  /// @dev Uses the standard CREATE2 formula: keccak256(0xff ++ factory ++ salt ++ initCodeHash)
  function _computeCreate2Address(bytes32 salt, bytes32 initCodeHash) private pure returns (address) {
    return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_FACTORY, salt, initCodeHash)))));
  }
}
