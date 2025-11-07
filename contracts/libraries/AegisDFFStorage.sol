// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

import { AegisTypes } from "./AegisTypes.sol";

// FIXME: what's the benefit to having this library and Layout struct?
library AegisDFFStorage {
  bytes32 internal constant STORAGE_SLOT = keccak256("aegis.storage.AegisDFF");

  // FIXME: why do you need this struct that just has a single field?
  struct HookConfig {
    AegisTypes.HookVariant variant;
  }

  uint8 internal constant POOL_CAP = 5;

  // FIXME: I would recommend removing this library AegisDFFStorage
  // adding a PoolRegistry library that has a State struct which keeps track of all the pools and has methods/functions for acting on that
  // this effort will require some refactoring but should be manageable
  struct Layout {
    PoolId[POOL_CAP] poolIds;
    uint8 poolCount;
    mapping(PoolId => AegisTypes.PoolSlot) pools;
    mapping(PoolId => uint8) poolIndex;
    // FIXME: instead of address use IHooks from uniswap/v4-core/src/interfaces/IHooks.sol
    mapping(address => HookConfig) hookConfigs;
    uint32 twapPeriod;
    uint32 redeemTwapPeriod;
    uint32 redeemAuxTwapPeriod;
    // FIXME: we can use int24 for these max twap ticks
    uint256 twapMaxTicks;
    uint256 redeemTwapMaxTicks;
  }

  function layout() internal pure returns (Layout storage l) {
    bytes32 slot = STORAGE_SLOT;
    assembly ("memory-safe") {
      l.slot := slot
    }
  }
}
