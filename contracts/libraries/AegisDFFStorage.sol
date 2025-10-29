// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

import { AegisTypes } from "./AegisTypes.sol";

library AegisDFFStorage {
  bytes32 internal constant STORAGE_SLOT = keccak256("aegis.storage.AegisDFF");

  struct HookConfig {
    bool allowed;
    AegisTypes.HookVariant variant;
    address engine;
  }

  uint8 internal constant POOL_CAP = 5;

  struct Layout {
    // Core vault wiring; shared across libraries via layout() accessor.
    IPoolManager poolManager;
    PoolId[POOL_CAP] poolIds;
    uint8 poolCount;
    mapping(PoolId => AegisTypes.PoolSlot) pools;
    mapping(PoolId => uint8) poolIndex;
    uint32 twapPeriod;
    uint256 twapMaxTicks;
    // Hook configuration is keyed by hook address so controllers can be swapped without moving pool state.
    mapping(address => HookConfig) hookConfigs;
    bool depositsEnabled;
  }

  function layout() internal pure returns (Layout storage l) {
    bytes32 slot = STORAGE_SLOT;
    assembly ("memory-safe") {
      l.slot := slot
    }
  }
}
