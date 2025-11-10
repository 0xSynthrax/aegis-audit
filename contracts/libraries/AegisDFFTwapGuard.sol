// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import { TruncGeoOracleMulti } from "aegis-dfm/TruncGeoOracleMulti.sol";
import { ISpot } from "aegis-dfm/interfaces/ISpot.sol";

import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { IOracleManager } from "@solo-labs/aegis-engine/contracts/interfaces/IOracleManager.sol";

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { PoolRegistry } from "./PoolRegistry.sol";

/// @notice Library for TWAP-based price validation guards
/// @dev Prevents price manipulation attacks during rebalancing and redemption operations
library AegisDFFTwapGuard {
  using PoolRegistry for PoolRegistry.State;

  error HighVolatility(int24 twapTick, int24 spotTick, uint256 threshold);
  error OracleUnavailable();

  /// @notice Enforces TWAP guard for a single pool during rebalancing operations
  /// @dev Uses dual TWAP periods (twapPeriod + auxTwapPeriod) with single threshold (twapMaxTicks)
  /// @param poolManager The pool manager
  /// @param twapPeriod Primary TWAP period in seconds
  /// @param auxTwapPeriod Auxiliary TWAP period in seconds
  /// @param twapMaxTicks Maximum allowed tick deviation
  /// @param pid The pool ID to check
  /// @param slot The pool slot containing pool configuration
  function enforceRebalanceTwapGuard(
    IPoolManager poolManager,
    uint32 twapPeriod,
    uint32 auxTwapPeriod,
    uint24 twapMaxTicks,
    PoolId pid,
    AegisTypes.PoolData storage slot
  ) internal view {
    // Skip if guard is disabled (all parameters are zero)
    if (twapPeriod == 0 || auxTwapPeriod == 0 || twapMaxTicks == 0) return;

    // Get TWAPs based on pool variant
    (int24 primaryTwap, int24 auxTwap, bool success) = _getDualTwaps(twapPeriod, auxTwapPeriod, slot);
    if (!success) revert OracleUnavailable();

    // Get current spot tick
    (, int24 spotTick,,) = StateLibrary.getSlot0(poolManager, pid);

    // Validate both TWAPs against current tick
    _validateTwapDeviation(primaryTwap, spotTick, twapMaxTicks);
    _validateTwapDeviation(auxTwap, spotTick, twapMaxTicks);
  }

  /// @notice Enforces TWAP guard for all active pools during redeem/withdraw operations
  /// @dev Uses dual TWAP periods (redeemTwapPeriod + redeemAuxTwapPeriod) with single threshold
  /// @param poolManager The pool manager
  /// @param poolRegistry Pool registry containing all active pools
  /// @param redeemTwapPeriod Primary TWAP period in seconds
  /// @param redeemAuxTwapPeriod Auxiliary TWAP period in seconds
  /// @param redeemTwapMaxTicks Maximum allowed tick deviation
  function enforceRedeemTwapGuard(
    IPoolManager poolManager,
    PoolRegistry.State storage poolRegistry,
    uint32 redeemTwapPeriod,
    uint32 redeemAuxTwapPeriod,
    uint24 redeemTwapMaxTicks
  ) internal view {
    // Skip if guard is disabled (any parameter is zero)
    if (redeemTwapPeriod == 0 || redeemAuxTwapPeriod == 0 || redeemTwapMaxTicks == 0) {
      return;
    }

    uint8 n = poolRegistry.count();
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = poolRegistry.getPoolId(i);
      AegisTypes.PoolData storage slot = poolRegistry.getData(pid);
      if (!slot.used) continue;

      _checkPoolDualTwap(poolManager, redeemTwapPeriod, redeemAuxTwapPeriod, redeemTwapMaxTicks, pid, slot);
    }
  }

  /// @dev Checks a single pool against both TWAP timeframes (for redeem operations)
  function _checkPoolDualTwap(
    IPoolManager poolManager,
    uint32 redeemTwapPeriod,
    uint32 redeemAuxTwapPeriod,
    uint24 redeemTwapMaxTicks,
    PoolId pid,
    AegisTypes.PoolData storage slot
  ) private view {
    // Get TWAPs based on pool variant
    (int24 redeemTwap, int24 auxTwap, bool success) = _getDualTwaps(redeemTwapPeriod, redeemAuxTwapPeriod, slot);
    if (!success) revert OracleUnavailable();

    // Get current spot tick
    (, int24 spotTick,,) = StateLibrary.getSlot0(poolManager, pid);

    // Validate both TWAPs against current tick
    _validateTwapDeviation(redeemTwap, spotTick, redeemTwapMaxTicks);
    _validateTwapDeviation(auxTwap, spotTick, redeemTwapMaxTicks);
  }

  /// @dev Retrieves a single TWAP tick from the appropriate oracle for the pool
  function _getSingleTwap(AegisTypes.PoolData storage slot, uint32 twapPeriod) private view returns (int24 twapTick) {
    if (slot.variant == AegisTypes.HookVariant.V1) {
      // V1 pools use TruncGeoOracleMulti
      TruncGeoOracleMulti oracle = ISpot(address(slot.key.hooks)).truncGeoOracle();
      if (address(oracle) == address(0)) revert IAegisErrors.OracleMissing();
      (twapTick,) = oracle.consult(slot.key, twapPeriod);
    } else if (slot.variant == AegisTypes.HookVariant.V2) {
      // V2 pools use OracleManager
      IOracleManager oracleManager = IAegisHook(address(slot.key.hooks)).ORACLE_MANAGER();
      if (address(oracleManager) == address(0)) revert IAegisErrors.OracleMissing();
      (twapTick,) = oracleManager.consult(slot.key, uint32(twapPeriod));
    } else {
      revert IAegisErrors.InvalidHookVariant();
    }
  }

  /// @dev Retrieves dual TWAP ticks from the appropriate oracle for the pool
  function _getDualTwaps(uint32 redeemTwapPeriod, uint32 redeemAuxTwapPeriod, AegisTypes.PoolData storage slot)
    private
    view
    returns (int24 redeemTwap, int24 auxTwap, bool success)
  {
    if (slot.variant == AegisTypes.HookVariant.V1) {
      TruncGeoOracleMulti oracle = ISpot(address(slot.key.hooks)).truncGeoOracle();
      if (address(oracle) == address(0)) return (0, 0, false);

      (redeemTwap,) = oracle.consult(slot.key, redeemTwapPeriod);
      (auxTwap,) = oracle.consult(slot.key, redeemAuxTwapPeriod);
      return (redeemTwap, auxTwap, true);
    }

    if (slot.variant == AegisTypes.HookVariant.V2) {
      IOracleManager oracleManager = IAegisHook(address(slot.key.hooks)).ORACLE_MANAGER();
      if (address(oracleManager) == address(0)) return (0, 0, false);

      (redeemTwap,) = oracleManager.consult(slot.key, redeemTwapPeriod);
      (auxTwap,) = oracleManager.consult(slot.key, redeemAuxTwapPeriod);
      return (redeemTwap, auxTwap, true);
    }

    return (0, 0, false); // Unknown variant
  }

  /// @dev Validates that the spot tick doesn't deviate from TWAP by more than threshold
  function _validateTwapDeviation(int24 twapTick, int24 spotTick, uint24 maxTicks) private pure {
    int256 diff = int256(spotTick) - int256(twapTick);
    if (diff < 0) diff = -diff;
    uint256 deviation = uint256(diff);

    if (deviation > maxTicks) {
      revert HighVolatility(twapTick, spotTick, maxTicks);
    }
  }
}

