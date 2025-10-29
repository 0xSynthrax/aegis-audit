// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";

library AegisTypes {
  enum HookVariant {
    None,
    DFM,
    Engine
  }

  struct PositionInfo {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    bytes32 salt;
  }

  struct PoolSlot {
    bool used;
    HookVariant variant;
    PoolKey key;
    PositionInfo posBase;
    PositionInfo posLimit;
    int24 alignedTick;
    address engine;
    uint256 baseline0;
    uint256 baseline1;
    bool baselineInitialized;
  }

  struct TokenAmount {
    address token;
    uint256 amount;
  }
}


