// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";

library AegisTypes {
  enum HookVariant {
    None,
    V1,
    V2
  }

  struct PositionInfo {
    uint256 tokenId;
  }

  struct PoolSlot {
    bool used;
    HookVariant variant;
    PoolKey key; // FIXME: you don't have to store the PoolKey when you can pass it as a calldata parameter to all the stateful functions that require a PoolKey
    PositionInfo posBase;
    PositionInfo posLimit;
    address engine;
  }

  struct TokenAmount {
    address token; // FIXME: If you can use the Currency user defined type here please do
    uint256 amount;
  }
}

