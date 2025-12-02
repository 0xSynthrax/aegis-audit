// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { AegisTypes } from "./AegisTypes.sol";

/// @title PoolRegistry
/// @notice Library for managing pool registration and lookup
/// @dev Encapsulates all pool management logic including addition, removal, and iteration
library PoolRegistry {
  using PoolIdLibrary for PoolKey;

  uint8 internal constant MAX_POOLS = 5;

  /// @notice Registry state for pool management
  struct State {
    PoolId[MAX_POOLS] poolIds;
    uint8 poolCount;
    mapping(PoolId => AegisTypes.PoolData) pools;
    mapping(PoolId => uint8) poolIndex;
  }

  error MaxPoolsExceeded();
  error PoolAlreadyExists();
  error UnknownPool();
  error ActivePositions();

  function _at(bytes32 slot) private pure returns (State storage self) {
    assembly {
      self.slot := slot
    }
  }

  /// @notice Adds a new pool to the registry
  /// @param slot Storage slot of the registry state
  /// @param key Pool key
  /// @param variant Hook variant for the pool
  /// @return pid Pool ID
  /// @return idx Index in poolIds array
  function add(bytes32 slot, PoolKey calldata key, AegisTypes.HookVariant variant)
    external
    returns (PoolId pid, uint8 idx)
  {
    State storage self = _at(slot);
    if (self.poolCount >= MAX_POOLS) revert MaxPoolsExceeded();

    pid = key.toId();
    if (self.pools[pid].used) revert PoolAlreadyExists();

    idx = self.poolCount;
    self.poolIds[idx] = pid;
    self.poolIndex[pid] = idx;
    self.poolCount = idx + 1;

    self.pools[pid] = AegisTypes.PoolData({ used: true, variant: variant, key: key, baseId: 0, limitId: 0 });
  }

  /// @notice Removes a pool from the registry
  /// @param slot Storage slot of the registry state
  /// @param pid Pool ID to remove
  /// @return idx Index of removed pool
  function remove(bytes32 slot, PoolId pid) external returns (uint8 idx) {
    State storage self = _at(slot);
    AegisTypes.PoolData storage data = self.pools[pid];
    if (!data.used) revert UnknownPool();
    if (data.baseId != 0 || data.limitId != 0) revert ActivePositions();

    idx = self.poolIndex[pid];
    uint8 lastIdx = self.poolCount - 1;

    // Swap with last element if not already last
    if (idx != lastIdx) {
      PoolId lastPid = self.poolIds[lastIdx];
      self.poolIds[idx] = lastPid;
      self.poolIndex[lastPid] = idx;
    }

    self.poolIds[lastIdx] = PoolId.wrap(bytes32(0));
    delete self.poolIndex[pid];
    delete self.pools[pid];
    self.poolCount = lastIdx;
  }

  /// @notice Gets pool data for a pool ID
  /// @param self Registry state
  /// @param pid Pool ID
  /// @return Pool data storage pointer
  function getData(State storage self, PoolId pid) internal view returns (AegisTypes.PoolData storage) {
    return self.pools[pid];
  }

  /// @notice Checks if a pool is active
  /// @param self Registry state
  /// @param pid Pool ID
  /// @return True if pool exists and is used
  function isActive(State storage self, PoolId pid) internal view returns (bool) {
    return self.pools[pid].used;
  }

  /// @notice Gets the number of active pools
  /// @param self Registry state
  /// @return Number of pools
  function count(State storage self) internal view returns (uint8) {
    return self.poolCount;
  }

  /// @notice Gets the index of a pool in the poolIds array
  /// @param self Registry state
  /// @param pid Pool ID
  /// @return Index in array
  function getIndex(State storage self, PoolId pid) internal view returns (uint8) {
    return self.poolIndex[pid];
  }

  /// @notice Gets pool ID at a specific index
  /// @param self Registry state
  /// @param idx Index in poolIds array
  /// @return Pool ID
  function getPoolId(State storage self, uint8 idx) internal view returns (PoolId) {
    return self.poolIds[idx];
  }

  /// @notice Lists all active pools
  /// @param self Registry state
  /// @return ids Array of pool IDs
  /// @return keys Array of pool keys
  function listAll(State storage self) internal view returns (PoolId[] memory ids, PoolKey[] memory keys) {
    uint8 n = self.poolCount;
    ids = new PoolId[](n);
    keys = new PoolKey[](n);

    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = self.poolIds[i];
      ids[i] = pid;
      keys[i] = self.pools[pid].key;
    }
  }
}
