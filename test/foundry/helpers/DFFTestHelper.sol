// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Test, Vm } from "forge-std/Test.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisDFFDependencies } from "../../../contracts/AegisDFFDependencies.sol";
import { IAegisDFFDependencies } from "../../../contracts/interfaces/IAegisDFFDependencies.sol";
import { IUniversalRouter } from "../../../contracts/interfaces/external/IUniversalRouter.sol";

/// @title DFFTestHelper
/// @notice Helper library for deploying AegisDFF with dependencies in tests
library DFFTestHelper {
  /// @notice Deploy and initialize AegisDFFDependencies for testing
  /// @param vm The Vm instance from forge-std
  /// @param agToken The AG token address
  /// @param poolManager The Uniswap v4 PoolManager
  /// @param positionManager The Uniswap v4 PositionManager
  /// @param permit2 The Permit2 contract
  /// @param universalRouter The Universal Router
  /// @param hook The Aegis V1 Hook address
  /// @param owner The protocol owner address
  /// @return deps The initialized AegisDFFDependencies contract
  function deployDeps(
    Vm vm,
    address agToken,
    address poolManager,
    address positionManager,
    address permit2,
    address universalRouter,
    address hook,
    address owner
  ) internal returns (AegisDFFDependencies deps) {
    deps = new AegisDFFDependencies();

    vm.prank(deps.AEGIS_INITIALIZER());
    deps.initialize(
      IAegisDFFDependencies.InitParams({
        agToken: agToken,
        poolManager: poolManager,
        positionManager: positionManager,
        permit2: permit2,
        universalRouter: universalRouter,
        aegisV1Hook: hook,
        emergencyOwner: owner,
        protocolOwner: owner,
        chainName: "Test",
        rebalanceDelaySeconds: 0, // No delay for tests
        twapPeriod: 60,
        twapAuxPeriod: 300,
        rebalanceTwapMaxTicks: 10,
        redeemTwapMaxTicks: 100,
        vestingDurationDays: 1460,
        vestingCommencementDelay: 1 days
      })
    );
  }

  /// @notice Deploy AegisDFF with fresh dependencies
  /// @dev DFF shares are minted to AEGIS_INITIALIZER in the constructor, then transferred to owner
  /// @param vm The Vm instance from forge-std
  /// @param agToken The AG token address
  /// @param poolManager The Uniswap v4 PoolManager
  /// @param positionManager The Uniswap v4 PositionManager
  /// @param permit2 The Permit2 contract
  /// @param universalRouter The Universal Router
  /// @param hook The Aegis V1 Hook address
  /// @param owner The protocol owner address
  /// @return vault The deployed AegisDFF contract
  /// @return deps The initialized AegisDFFDependencies contract
  function deployVault(
    Vm vm,
    address agToken,
    address poolManager,
    address positionManager,
    address permit2,
    address universalRouter,
    address hook,
    address owner
  ) internal returns (AegisDFF vault, AegisDFFDependencies deps) {
    deps = deployDeps(vm, agToken, poolManager, positionManager, permit2, universalRouter, hook, owner);
    vault = new AegisDFF(deps);

    // Transfer DFF shares from AEGIS_INITIALIZER to owner for test setup
    // In production, AEGIS_INITIALIZER would manage distribution differently
    address initializer = deps.AEGIS_INITIALIZER();
    uint256 initializerBalance = vault.balanceOf(initializer);
    if (initializerBalance > 0) {
      vm.prank(initializer);
      vault.transfer(owner, initializerBalance);
    }
  }
}
