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
import { AegisDFFStorage } from "./AegisDFFStorage.sol";

/// @notice Library for TWAP-based price validation guards
/// @dev Prevents price manipulation attacks during rebalancing and redemption operations
library AegisDFFTwapGuard {
  error HighVolatility(int24 twapTick, int24 spotTick, uint256 threshold);
  error OracleUnavailable();

  /// @notice Enforces TWAP guard for a single pool during rebalancing operations
  /// @dev Uses single TWAP period (twapPeriod) with single threshold (twapMaxTicks)
  /// @param poolManager The pool manager
  /// @param stor Storage layout containing guard parameters
  /// @param pid The pool ID to check
  /// @param slot The pool slot containing pool configuration
  function enforceRebalanceTwapGuard(
    IPoolManager poolManager,
    AegisDFFStorage.Layout storage stor,
    PoolId pid,
    AegisTypes.PoolSlot storage slot
  ) internal view {
    // Skip if guard is disabled
    if (stor.twapPeriod == 0 || stor.twapMaxTicks == 0) return;

    int24 twapTick = _getSingleTwap(slot, stor.twapPeriod);
    (, int24 spotTick,,) = StateLibrary.getSlot0(poolManager, pid);

    _validateTwapDeviation(twapTick, spotTick, stor.twapMaxTicks);
  }

  /// @notice Enforces TWAP guard for all active pools during redeem/withdraw operations
  /// @dev Uses dual TWAP periods (redeemTwapPeriod + redeemAuxTwapPeriod) with single threshold
  /// @param poolManager The pool manager
  /// @param stor Storage layout containing guard parameters and pool list
  function enforceRedeemTwapGuard(IPoolManager poolManager, AegisDFFStorage.Layout storage stor) internal view {
    // Skip if guard is disabled (any parameter is zero)
    if (stor.redeemTwapPeriod == 0 || stor.redeemAuxTwapPeriod == 0 || stor.redeemTwapMaxTicks == 0) {
      return;
    }

    uint8 n = stor.poolCount;
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;

      _checkPoolDualTwap(poolManager, stor, pid, slot);
    }
  }

  /// @dev Checks a single pool against both TWAP timeframes (for redeem operations)
  function _checkPoolDualTwap(
    IPoolManager poolManager,
    AegisDFFStorage.Layout storage stor,
    PoolId pid,
    AegisTypes.PoolSlot storage slot
  ) private view {
    // Get TWAPs based on pool variant
    (int24 redeemTwap, int24 auxTwap, bool success) = _getDualTwaps(stor, slot);
    if (!success) revert OracleUnavailable();

    // Get current spot tick
    (, int24 spotTick,,) = StateLibrary.getSlot0(poolManager, pid);

    // Validate both TWAPs against current tick
    _validateTwapDeviation(redeemTwap, spotTick, stor.redeemTwapMaxTicks);
    _validateTwapDeviation(auxTwap, spotTick, stor.redeemTwapMaxTicks);
  }

  /// @dev Retrieves a single TWAP tick from the appropriate oracle for the pool
  function _getSingleTwap(AegisTypes.PoolSlot storage slot, uint32 twapPeriod)
    private
    view
    returns (int24 twapTick)
  {
    if (slot.variant == AegisTypes.HookVariant.DFM) {
      // DFM pools use TruncGeoOracleMulti
      TruncGeoOracleMulti oracle = ISpot(address(slot.key.hooks)).truncGeoOracle();
      if (address(oracle) == address(0)) revert IAegisErrors.OracleMissing();
      (twapTick,) = oracle.consult(slot.key, twapPeriod);
    } else if (slot.variant == AegisTypes.HookVariant.Engine) {
      // Engine pools use OracleManager
      IOracleManager oracleManager = IAegisHook(address(slot.key.hooks)).ORACLE_MANAGER();
      if (address(oracleManager) == address(0)) revert IAegisErrors.OracleMissing();
      (twapTick,) = oracleManager.consult(slot.key, uint32(twapPeriod));
    } else {
      revert IAegisErrors.InvalidHookVariant();
    }
  }

  /// @dev Retrieves dual TWAP ticks from the appropriate oracle for the pool
  function _getDualTwaps(AegisDFFStorage.Layout storage stor, AegisTypes.PoolSlot storage slot)
    private
    view
    returns (int24 redeemTwap, int24 auxTwap, bool success)
  {
    if (slot.variant == AegisTypes.HookVariant.DFM) {
      TruncGeoOracleMulti oracle = ISpot(address(slot.key.hooks)).truncGeoOracle();
      if (address(oracle) == address(0)) return (0, 0, false);

      (redeemTwap,) = oracle.consult(slot.key, stor.redeemTwapPeriod);
      (auxTwap,) = oracle.consult(slot.key, stor.redeemAuxTwapPeriod);
      return (redeemTwap, auxTwap, true);
    }

    if (slot.variant == AegisTypes.HookVariant.Engine) {
      IOracleManager oracleManager = IAegisHook(address(slot.key.hooks)).ORACLE_MANAGER();
      if (address(oracleManager) == address(0)) return (0, 0, false);

      (redeemTwap,) = oracleManager.consult(slot.key, stor.redeemTwapPeriod);
      (auxTwap,) = oracleManager.consult(slot.key, stor.redeemAuxTwapPeriod);
      return (redeemTwap, auxTwap, true);
    }

    return (0, 0, false); // Unknown variant
  }

  /// @dev Validates that the spot tick doesn't deviate from TWAP by more than threshold
  function _validateTwapDeviation(int24 twapTick, int24 spotTick, uint256 maxTicks) private pure {
    int256 diff = int256(spotTick) - int256(twapTick);
    if (diff < 0) diff = -diff;
    uint256 deviation = uint256(diff);

    if (deviation > maxTicks) {
      revert HighVolatility(twapTick, spotTick, maxTicks);
    }
  }
}

