// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";

library AegisTypes {
  enum HookVariant {
    None,
    V1,
    V2
  }

  struct PoolData {
    bool used;
    HookVariant variant;
    // PoolKey stored in PoolData to support ERC4626 totalAssets() and pool iteration without breaking standard compliance
    PoolKey key;
    uint256 baseId; // Position NFT token ID for base position
    uint256 limitId; // Position NFT token ID for limit position
  }
}

