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
    uint256 tokenId;
  }

  struct PoolSlot {
    bool used;
    HookVariant variant;
    PoolKey key;
    PositionInfo posBase;
    PositionInfo posLimit;
    int24 alignedTick;
    address engine;
  }

  struct TokenAmount {
    address token;
    uint256 amount;
  }
}

