// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";

import { AegisParams } from "./AegisParams.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisUnlockHandler } from "./AegisUnlockHandler.sol";
import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { IOracleManager } from "@solo-labs/aegis-engine/contracts/interfaces/IOracleManager.sol";

import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TruncGeoOracleMulti } from "aegis-dfm/TruncGeoOracleMulti.sol";
import { ISpot } from "aegis-dfm/interfaces/ISpot.sol";

/// @notice Delegatecall executor for Uniswap V4 unlock callbacks to reduce vault bytecode.
library AegisDFFUnlockExecutor {
  error HighVolatility(int24 twapTick, int24 spotTick, uint256 threshold);
  error Permit2NotSet();

  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  struct CallbackContext {
    IPoolManager poolManager;
    PoolKey poolKey;
    PoolId poolId;
    Currency currency0;
    Currency currency1;
    address vault;
    address agToken;
    bool agIsToken0;
    IAllowanceTransfer permit2;
  }

  function execute(bytes calldata data, address asset, IAllowanceTransfer permit2) external returns (bytes memory) {
    // Each unlock comes back through the vault, so we reconstruct context and hand off to the shared handler.
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    AegisParams.Action action = AegisParams.peekAction(data);
    PoolId pid = _peekPoolId(data);

    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert IAegisErrors.UnknownPool();
    if (action == AegisParams.Action.Rebalance || action == AegisParams.Action.MintRanges) {
      _enforceTwapGuard(stor, pid, slot);
    }

    CallbackContext memory ctx = _buildContext(stor.poolManager, slot.key, address(this), asset, permit2);

    return AegisUnlockHandler.handle(data, ctx, slot);
  }

  function _peekPoolId(bytes calldata data) private pure returns (PoolId pid) {
    // All unlock payloads are encoded as (Action, Params) where Params' first slot is the PoolId.
    if (data.length < 64) revert IAegisErrors.UnsupportedAction();
    assembly ("memory-safe") {
      pid := calldataload(add(data.offset, 0x20))
    }
  }

  function _enforceTwapGuard(AegisDFFStorage.Layout storage stor, PoolId pid, AegisTypes.PoolSlot storage slot)
    private
    view
  {
    if (stor.twapPeriod == 0 || stor.twapMaxTicks == 0) return;

    int24 twapTick;

    if (slot.variant == AegisTypes.HookVariant.DFM) {
      // DFM pools use TruncGeoOracleMulti
      TruncGeoOracleMulti oracle = ISpot(address(slot.key.hooks)).truncGeoOracle();
      if (address(oracle) == address(0)) revert IAegisErrors.OracleMissing();
      (twapTick,) = oracle.consult(slot.key, stor.twapPeriod);
    } else if (slot.variant == AegisTypes.HookVariant.Engine) {
      // Engine pools use OracleManager
      IOracleManager oracleManager = IAegisHook(address(slot.key.hooks)).ORACLE_MANAGER();
      if (address(oracleManager) == address(0)) revert IAegisErrors.OracleMissing();
      (twapTick,) = oracleManager.consult(slot.key, uint32(stor.twapPeriod));
    } else {
      revert IAegisErrors.InvalidHookVariant();
    }

    (, int24 spotTick,,) = StateLibrary.getSlot0(stor.poolManager, pid);
    int256 diff = int256(spotTick) - int256(twapTick);
    if (diff < 0) diff = -diff;
    // diff is absolute difference between int24 ticks, so it fits within uint24 range.
    // forge-lint: disable-next-line(unsafe-typecast)
    uint256 deviation = uint256(diff);
    if (deviation > stor.twapMaxTicks) {
      revert HighVolatility(twapTick, spotTick, stor.twapMaxTicks);
    }
  }

  function _buildContext(
    IPoolManager poolManager,
    PoolKey memory key,
    address vault,
    address agToken,
    IAllowanceTransfer permit2
  ) private pure returns (CallbackContext memory ctx) {
    if (address(permit2) == address(0)) revert Permit2NotSet();

    ctx.poolManager = poolManager;
    ctx.poolKey = key;
    ctx.poolId = key.toId();
    ctx.currency0 = key.currency0;
    ctx.currency1 = key.currency1;
    ctx.vault = vault;
    ctx.agToken = agToken;
    ctx.agIsToken0 = Currency.unwrap(key.currency0) == agToken;
    ctx.permit2 = permit2;
  }
}
