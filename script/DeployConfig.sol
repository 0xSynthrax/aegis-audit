// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/// @notice Chain-specific addresses used by deployment scripts.
/// @dev Extend `forChain` with additional chain IDs as you prepare new deployments.
library DeployConfig {
  struct ChainConfig {
    string name;
    uint256 chainId;
    bytes32 saltAg;
    address agToken;
    address permit2;
    address poolManager;
    address positionManager;
    address universalRouter;
    address aegisV1Hook;
    address emergencyOwner;
    address transferOwner;
    uint256 rebalanceDelaySeconds;
    uint16 agDffTransferBps;
    uint32 twapPeriod;
    uint32 twapAuxPeriod;
    uint24 rebalanceTwapMaxTicks;
    uint24 redeemTwapMaxTicks;
  }

  function unichain() internal pure returns (ChainConfig memory) {
    return ChainConfig({
      name: "Unichain",
      chainId: 130,
      saltAg: 0x0000000000000000000000000000000000000000000000000000000000006f65,
      agToken: 0x7Ca6Ca903C018EBdAa182D66675959E4C60703D3,
      permit2: 0x000000000022D473030F116dDEE9F6B43aC78BA3, // Canonical Permit2
      poolManager: 0x1F98400000000000000000000000000000000004, // Unichain v4 PoolManager
      positionManager: 0x4529A01c7A0410167c5740C487A8DE60232617bf, // Unichain v4 PositionManager
      universalRouter: 0xEf740bf23aCaE26f6492B10de645D6B98dC8Eaf3, // Unichain UniversalRouter
      aegisV1Hook: 0x88C9fF9FC0B22cCa42265d3f1D1C2C39E41cDACC, // Valid V1 Hook
      emergencyOwner: 0xAF678e141BC53C821F4e87c90468ee7f2f6a680d,
      transferOwner: 0xAF678e141BC53C821F4e87c90468ee7f2f6a680d,
      rebalanceDelaySeconds: 30,
      agDffTransferBps: 10_000,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100
    });
  }

  function base() internal pure returns (ChainConfig memory) {
    return ChainConfig({
      name: "Base",
      chainId: 8453,
      saltAg: 0x0000000000000000000000000000000000000000000000000000000000006f65,
      agToken: address(0),
      permit2: address(0),
      poolManager: address(0),
      positionManager: address(0),
      universalRouter: address(0),
      aegisV1Hook: address(0),
      emergencyOwner: address(0),
      transferOwner: address(0),
      rebalanceDelaySeconds: 30,
      agDffTransferBps: 10_000,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100
    });
  }

  function optimism() internal pure returns (ChainConfig memory) {
    return ChainConfig({
      name: "Optimism",
      chainId: 10,
      saltAg: 0x0000000000000000000000000000000000000000000000000000000000006f65,
      agToken: address(0),
      permit2: address(0),
      poolManager: address(0),
      positionManager: address(0),
      universalRouter: address(0),
      aegisV1Hook: address(0),
      emergencyOwner: address(0),
      transferOwner: address(0),
      rebalanceDelaySeconds: 30,
      agDffTransferBps: 10_000,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100
    });
  }

  function ink() internal pure returns (ChainConfig memory) {
    return ChainConfig({
      name: "Ink",
      chainId: 57073,
      saltAg: 0x0000000000000000000000000000000000000000000000000000000000006f65,
      agToken: address(0),
      permit2: address(0),
      poolManager: address(0),
      positionManager: address(0),
      universalRouter: address(0),
      aegisV1Hook: address(0),
      emergencyOwner: address(0),
      transferOwner: address(0),
      rebalanceDelaySeconds: 30,
      agDffTransferBps: 10_000,
      twapPeriod: 60,
      twapAuxPeriod: 300,
      rebalanceTwapMaxTicks: 10,
      redeemTwapMaxTicks: 100
    });
  }

  function forChain(uint256 chainId) internal pure returns (ChainConfig memory config) {
    if (chainId == 130) {
      return unichain();
    }
    if (chainId == 8453) {
      return base();
    }
    if (chainId == 10) {
      return optimism();
    }
    if (chainId == 57073) {
      return ink();
    }

    revert("DeployConfig: chain not configured");
  }
}
