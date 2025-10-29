// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisDFFEngineLib } from "./AegisDFFEngineLib.sol";
import { AegisParams } from "./AegisParams.sol";

/// @notice Library for migrating liquidity from DFM pools to Engine pools
/// @dev Handles closing positions in source pool and redeploying to destination pool
library AegisDFFMigrationLib {
  using CurrencyLibrary for Currency;

  /// @notice Migrates all liquidity from a DFM pool to an Engine pool
  /// @dev Validates pool types and token compatibility, closes DFM positions, removes pool, and deposits to Engine
  /// @param dfmPid The source DFM pool ID
  /// @param enginePid The destination Engine pool ID
  /// @param agToken The AG token address
  /// @param vault The vault address
  /// @param engineCtx Engine context for deposit operations
  function migratePoolToEngine(
    PoolId dfmPid,
    PoolId enginePid,
    address agToken,
    address vault,
    AegisDFFEngineLib.EngineContext memory engineCtx
  ) external {
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    IPoolManager manager = stor.poolManager;
    AegisTypes.PoolSlot storage fromSlot = stor.pools[dfmPid];
    AegisTypes.PoolSlot storage toSlot = stor.pools[enginePid];
    if (!fromSlot.used || !toSlot.used) revert IAegisErrors.UnknownPool();
    if (fromSlot.variant != AegisTypes.HookVariant.DFM || toSlot.variant != AegisTypes.HookVariant.Engine) {
      revert IAegisErrors.InvalidHookVariant();
    }

    PoolKey memory fromKey = fromSlot.key;
    PoolKey memory toKey = toSlot.key;
    if (
      Currency.unwrap(fromKey.currency0) != Currency.unwrap(toKey.currency0)
        || Currency.unwrap(fromKey.currency1) != Currency.unwrap(toKey.currency1)
    ) revert IAegisErrors.PoolTokenMismatch();

    (uint256 delta0, uint256 delta1, bool agIsToken0) = _closeDfmPosition(manager, fromSlot, dfmPid, agToken);

    _removePool(stor, dfmPid, true, vault);

    uint256 agBudget = agIsToken0 ? delta0 : delta1;
    uint256 otherBudget = agIsToken0 ? delta1 : delta0;
    _finalizeEngineMigration(toSlot, enginePid, agBudget, otherBudget, engineCtx);
  }

  /// @dev Closes all positions in the DFM pool and returns withdrawn token amounts
  /// @return delta0 Amount of token0 withdrawn from positions
  /// @return delta1 Amount of token1 withdrawn from positions
  /// @return agIsToken0 Whether AG token is token0 in the pool
  function _closeDfmPosition(
    IPoolManager manager,
    AegisTypes.PoolSlot storage fromSlot,
    PoolId dfmPid,
    address agToken
  ) private returns (uint256 delta0, uint256 delta1, bool agIsToken0) {
    address token0 = Currency.unwrap(fromSlot.key.currency0);
    address token1 = Currency.unwrap(fromSlot.key.currency1);

    uint256 balance0Before = IERC20(token0).balanceOf(address(this));
    uint256 balance1Before = IERC20(token1).balanceOf(address(this));

    bytes memory closePayload = AegisParams.encodeRebalance(
      AegisParams.RebalanceParams({
        pid: dfmPid,
        baseAgBudget: 0,
        swapAmount: 0,
        zeroForOne: false,
        base: AegisParams.RangeParams({ enabled: false, tickLower: 0, tickUpper: 0, salt: bytes32(0) }),
        limit: AegisParams.RangeParams({ enabled: false, tickLower: 0, tickUpper: 0, salt: bytes32(0) })
      })
    );
    manager.unlock(closePayload);

    uint256 balance0After = IERC20(token0).balanceOf(address(this));
    uint256 balance1After = IERC20(token1).balanceOf(address(this));

    unchecked {
      delta0 = balance0After - balance0Before;
      delta1 = balance1After - balance1Before;
    }

    agIsToken0 = token0 == agToken;
  }

  /// @dev Deposits withdrawn tokens into the Engine pool to complete migration
  function _finalizeEngineMigration(
    AegisTypes.PoolSlot storage toSlot,
    PoolId enginePid,
    uint256 agBudget,
    uint256 otherBudget,
    AegisDFFEngineLib.EngineContext memory engineCtx
  ) private {
    address agToken = engineCtx.asset;
    bool agIsToken0 = Currency.unwrap(toSlot.key.currency0) == agToken;
    address otherToken = agIsToken0 ? Currency.unwrap(toSlot.key.currency1) : Currency.unwrap(toSlot.key.currency0);

    uint256 availableAg = IERC20(agToken).balanceOf(engineCtx.vault);
    uint256 availableOther = IERC20(otherToken).balanceOf(engineCtx.vault);

    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(TickMath.MIN_TICK);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(TickMath.MAX_TICK);

    uint256 minAgRequired = agIsToken0
      ? LiquidityAmounts.getAmount0ForLiquidity(sqrtLower, sqrtUpper, 1)
      : LiquidityAmounts.getAmount1ForLiquidity(sqrtLower, sqrtUpper, 1);
    uint256 minOtherRequired = agIsToken0
      ? LiquidityAmounts.getAmount1ForLiquidity(sqrtLower, sqrtUpper, 1)
      : LiquidityAmounts.getAmount0ForLiquidity(sqrtLower, sqrtUpper, 1);
    minAgRequired += 1;
    minOtherRequired += 1;

    if (agBudget < minAgRequired && availableAg >= minAgRequired) {
      agBudget = minAgRequired;
    }
    if (otherBudget < minOtherRequired && availableOther >= minOtherRequired) {
      otherBudget = minOtherRequired;
    }

    AegisDFFEngineLib.depositFullRange(toSlot, enginePid, engineCtx, agBudget, otherBudget);
  }

  function _removePool(
    AegisDFFStorage.Layout storage stor,
    PoolId pid,
    bool force,
    address vault
  ) private returns (uint8 idx) {
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert IAegisErrors.UnknownPool();
    if (!force) {
      if (slot.posBase.liquidity != 0 || slot.posLimit.liquidity != 0) revert IAegisErrors.ActivePositions();
      if (slot.variant == AegisTypes.HookVariant.Engine) {
        (uint256 shareBalance,) = AegisDFFEngineLib.shareInfo(slot, pid, vault);
        if (shareBalance != 0) revert IAegisErrors.ActivePositions();
      }
    }

    idx = stor.poolIndex[pid];
    uint8 last = stor.poolCount - 1;
    if (idx != last) {
      PoolId tail = stor.poolIds[last];
      stor.poolIds[idx] = tail;
      stor.poolIndex[tail] = idx;
    }
    stor.poolIds[last] = PoolId.wrap(bytes32(0));
    stor.poolCount = last;

    delete stor.poolIndex[pid];
    delete stor.pools[pid];
  }
}
