// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IAegisDFFDependencies } from "../../contracts/interfaces/IAegisDFFDependencies.sol";

/// @title DFFDeployConfig
/// @notice Chain-specific configuration for AEGIS_DFF deployments
/// @dev Provides InitParams for each supported chain to initialize AegisDFFDependencies
library DFFDeployConfig {
  /// @notice Get InitParams for the current chain
  /// @return params The initialization parameters for AegisDFFDependencies
  function getChainConfig() internal view returns (IAegisDFFDependencies.InitParams memory params) {
    if (block.chainid == 130) return _unichain();
    if (block.chainid == 8453) return _base();
    if (block.chainid == 10) return _optimism();
    if (block.chainid == 57073) return _ink();

    revert("DFFDeployConfig: chain not supported");
  }

  /// @notice Unichain configuration (chainId: 130)
  function _unichain() private pure returns (IAegisDFFDependencies.InitParams memory) {
    return IAegisDFFDependencies.InitParams({
      agToken: address(0), // Set after AegisToken deployment
      poolManager: 0x1F98400000000000000000000000000000000004,
      positionManager: 0x4529A01c7A0410167c5740C487A8DE60232617bf,
      permit2: 0x000000000022D473030F116dDEE9F6B43aC78BA3,
      universalRouter: 0xEf740bf23aCaE26f6492B10de645D6B98dC8Eaf3,
      aegisV1Hook: 0x88C9fF9FC0B22cCa42265d3f1D1C2C39E41cDACC,
      emergencyOwner: 0xAF678e141BC53C821F4e87c90468ee7f2f6a680d,
      protocolOwner: 0xAF678e141BC53C821F4e87c90468ee7f2f6a680d,
      chainName: "Unichain",
      rebalanceDelaySeconds: 30,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100,
      vestingDurationDays: 1825, // 5 years
      vestingCommencementDelay: 1 hours
    });
  }

  /// @notice Base configuration (chainId: 8453)
  function _base() private pure returns (IAegisDFFDependencies.InitParams memory) {
    return IAegisDFFDependencies.InitParams({
      agToken: address(0), // Set after AegisToken deployment
      poolManager: address(0), // TODO: Set Base v4 PoolManager
      positionManager: address(0), // TODO: Set Base v4 PositionManager
      permit2: 0x000000000022D473030F116dDEE9F6B43aC78BA3, // Canonical Permit2
      universalRouter: address(0), // TODO: Set Base UniversalRouter
      aegisV1Hook: address(0), // TODO: Deploy V1 hook on Base
      emergencyOwner: address(0), // TODO: Set emergency owner
      protocolOwner: address(0), // TODO: Set protocol owner
      chainName: "Base",
      rebalanceDelaySeconds: 30,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100,
      vestingDurationDays: 1825, // 5 years
      vestingCommencementDelay: 1 hours
    });
  }

  /// @notice Optimism configuration (chainId: 10)
  function _optimism() private pure returns (IAegisDFFDependencies.InitParams memory) {
    return IAegisDFFDependencies.InitParams({
      agToken: address(0), // Set after AegisToken deployment
      poolManager: address(0), // TODO: Set Optimism v4 PoolManager
      positionManager: address(0), // TODO: Set Optimism v4 PositionManager
      permit2: 0x000000000022D473030F116dDEE9F6B43aC78BA3, // Canonical Permit2
      universalRouter: address(0), // TODO: Set Optimism UniversalRouter
      aegisV1Hook: address(0), // TODO: Deploy V1 hook on Optimism
      emergencyOwner: address(0), // TODO: Set emergency owner
      protocolOwner: address(0), // TODO: Set protocol owner
      chainName: "Optimism",
      rebalanceDelaySeconds: 30,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100,
      vestingDurationDays: 1825, // 5 years
      vestingCommencementDelay: 1 hours
    });
  }

  /// @notice Ink configuration (chainId: 57073)
  function _ink() private pure returns (IAegisDFFDependencies.InitParams memory) {
    return IAegisDFFDependencies.InitParams({
      agToken: address(0), // Set after AegisToken deployment
      poolManager: address(0), // TODO: Set Ink v4 PoolManager
      positionManager: address(0), // TODO: Set Ink v4 PositionManager
      permit2: 0x000000000022D473030F116dDEE9F6B43aC78BA3, // Canonical Permit2
      universalRouter: address(0), // TODO: Set Ink UniversalRouter
      aegisV1Hook: address(0), // TODO: Deploy V1 hook on Ink
      emergencyOwner: address(0), // TODO: Set emergency owner
      protocolOwner: address(0), // TODO: Set protocol owner
      chainName: "Ink",
      rebalanceDelaySeconds: 30,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100,
      vestingDurationDays: 1825, // 5 years
      vestingCommencementDelay: 1 hours
    });
  }

  /// @notice Get chain config with a specific agToken address override
  /// @param agToken The deployed AegisToken address
  /// @return params The initialization parameters with agToken set
  function getChainConfigWithToken(address agToken)
    internal
    view
    returns (IAegisDFFDependencies.InitParams memory params)
  {
    params = getChainConfig();
    params.agToken = agToken;
  }
}
