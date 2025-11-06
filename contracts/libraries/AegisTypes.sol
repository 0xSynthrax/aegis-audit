// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";

library AegisTypes {
  enum HookVariant {
    None,
    V1,
    V2
  }

  struct PoolSlot {
    bool used;
    HookVariant variant;
    PoolKey key;
    uint256 posBase;
    uint256 posLimit;
  }
}

