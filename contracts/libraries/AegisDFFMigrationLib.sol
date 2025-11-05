// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { TruncGeoOracleMulti } from "aegis-dfm/TruncGeoOracleMulti.sol";
import { ISpot } from "aegis-dfm/interfaces/ISpot.sol";

import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { IOracleManager } from "@solo-labs/aegis-engine/contracts/interfaces/IOracleManager.sol";

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisDFFEngineLib } from "./AegisDFFEngineLib.sol";
import { AegisUnlockHandler } from "./AegisUnlockHandler.sol";
import { AegisParams } from "./AegisParams.sol";
import { console2 } from "forge-std/console2.sol";

/// @notice Library for migrating liquidity from DFM pools to Engine pools
/// @dev Handles closing positions in source pool and redeploying to destination pool
library AegisDFFMigrationLib {
  using CurrencyLibrary for Currency;

  error HighVolatility(int24 twapTick, int24 spotTick, uint256 maxTicks);

  /// @notice Migrates liquidity from a DFM pool to an Engine pool
  /// @dev Closes DFM positions, deposits to engine, creates tail with remainder
  /// @param dfmPid The source DFM pool ID
  /// @param enginePid The destination Engine pool ID
  /// @param agToken The AG token address
  /// @param vault The vault address
  /// @param engineCtx Engine context for deposit operations
  /// @param rebalanceStart The rebalance start timestamp for rate limiting
  /// @return baseLiquidity The amount of base liquidity created in engine
  /// @return tailLiquidity The amount of tail liquidity created from remainder
  ///                       (single-sided from current tick to 0 or infinity)
  function migratePoolToEngine(
    PoolId dfmPid,
    PoolId enginePid,
    address agToken,
    address vault,
    AegisDFFEngineLib.EngineContext memory engineCtx,
    uint256 rebalanceStart
  ) external returns (uint128 baseLiquidity, uint128 tailLiquidity) {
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

    // Enforce TWAP guard on both source (DFM) and destination (Engine) pools before migration
    _enforceTwapGuardForPool(stor, dfmPid, fromSlot);
    _enforceTwapGuardForPool(stor, enginePid, toSlot);

    (uint256 delta0, uint256 delta1, bool agIsToken0) = _closeDfmPosition(manager, fromSlot, dfmPid, agToken);
    console2.log("[Migration] Closed DFM positions, delta0:", delta0);
    console2.log("[Migration] Closed DFM positions, delta1:", delta1);

    _removePool(stor, dfmPid, true, vault);

    // Deposit only the tokens from closing DFM (not all vault balance)
    (baseLiquidity, tailLiquidity) =
      _finalizeEngineMigration(toSlot, enginePid, engineCtx, rebalanceStart, delta0, delta1, agIsToken0);

    console2.log("[Migration] baseLiquidity created:", baseLiquidity);
    console2.log("[Migration] tailLiquidity created:", tailLiquidity);
  }

  /// @dev Deposits tokens from closed DFM positions to engine and creates tail with remainder
  function _finalizeEngineMigration(
    AegisTypes.PoolSlot storage toSlot,
    PoolId enginePid,
    AegisDFFEngineLib.EngineContext memory engineCtx,
    uint256, // rebalanceStart - unused
    uint256 delta0,
    uint256 delta1,
    bool agIsToken0
  ) private returns (uint128 baseLiquidity, uint128 tailLiquidity) {
    address token0 = Currency.unwrap(toSlot.key.currency0);
    address token1 = Currency.unwrap(toSlot.key.currency1);

    // delta0 and delta1 are our migration budgets from dismantling DFM
    uint256 agBudget = agIsToken0 ? delta0 : delta1;
    uint256 otherBudget = agIsToken0 ? delta1 : delta0;

    console2.log("[Migration] Migration budget - AG:", agBudget);
    console2.log("[Migration] Migration budget - Other:", otherBudget);

    // Capture vault balances immediately before engine deposit
    uint256 vault0Before = IERC20(token0).balanceOf(engineCtx.vault);
    uint256 vault1Before = IERC20(token1).balanceOf(engineCtx.vault);

    // Deposit to engine - this will consume part of our migration budget
    (uint128 liquidityMinted, uint256 agSpent) =
      AegisDFFEngineLib.depositFullRange(toSlot, enginePid, engineCtx, agBudget, otherBudget);

    baseLiquidity = liquidityMinted;
    console2.log("[Migration] Engine liquidityMinted:", liquidityMinted);
    console2.log("[Migration] AG spent by engine:", agSpent);

    // Calculate what was consumed from our migration budget
    uint256 vault0After = IERC20(token0).balanceOf(engineCtx.vault);
    uint256 vault1After = IERC20(token1).balanceOf(engineCtx.vault);

    uint256 consumed0 = vault0Before - vault0After;
    uint256 consumed1 = vault1Before - vault1After;

    // Remainder from migration budget = budget - consumed
    uint256 remaining0 = delta0 > consumed0 ? delta0 - consumed0 : 0;
    uint256 remaining1 = delta1 > consumed1 ? delta1 - consumed1 : 0;

    console2.log("[Migration] Consumed from budget - token0:", consumed0);
    console2.log("[Migration] Consumed from budget - token1:", consumed1);
    console2.log("[Migration] Remaining from budget - token0:", remaining0);
    console2.log("[Migration] Remaining from budget - token1:", remaining1);

    // If there's meaningful remainder from migration, create a tail position
    // Skip if both remainders are dust (less than reasonable minimum)
    if (remaining0 > 1000 || remaining1 > 1000) {
      console2.log("[Migration] Creating tail with migration remainder...");
      tailLiquidity = _createMigrationTail(toSlot, enginePid, engineCtx, remaining0, remaining1);
      console2.log("[Migration] Tail liquidity created:", tailLiquidity);
    } else {
      console2.log("[Migration] Remainder too small, skipping tail creation");
      tailLiquidity = 0;
    }
  }

  /// @dev Creates a tail position with the migration remainder tokens
  /// @dev Tail is single-sided from current tick to 0 or MAX_TICK depending on which token remains
  function _createMigrationTail(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    AegisDFFEngineLib.EngineContext memory engineCtx,
    uint256 remaining0,
    uint256 remaining1
  ) private returns (uint128 tailLiquidity) {
    // Get current tick to determine tail range
    (uint160 sqrtPriceX96, int24 currentTick,,) = StateLibrary.getSlot0(engineCtx.poolManager, pid);
    int24 tickSpacing = slot.key.tickSpacing;

    // Calculate potential tail ranges for both tokens
    int24 upperTickLower = _alignTickUp(currentTick, tickSpacing) + tickSpacing;
    int24 upperTickUpper = _alignTickDown(TickMath.MAX_TICK, tickSpacing);
    int24 lowerTickLower = _alignTickUp(TickMath.MIN_TICK, tickSpacing);
    int24 lowerTickUpper = _alignTickDown(currentTick, tickSpacing) - tickSpacing;

    // Calculate sqrt prices for the ranges
    uint160 sqrtUpperLower = TickMath.getSqrtPriceAtTick(upperTickLower);
    uint160 sqrtUpperUpper = TickMath.getSqrtPriceAtTick(upperTickUpper);
    uint160 sqrtLowerLower = TickMath.getSqrtPriceAtTick(lowerTickLower);
    uint160 sqrtLowerUpper = TickMath.getSqrtPriceAtTick(lowerTickUpper);

    // Calculate liquidity each token would provide in its respective range.

    // Avoids potential dust positions left over from adding liquidity to full range.

    // Token0 upper range: only uses token0 (above current price)
    uint128 liquidityFromToken0 = LiquidityAmounts.getLiquidityForAmount0(sqrtUpperLower, sqrtUpperUpper, remaining0);

    // Token1 lower range: only uses token1 (below current price)
    uint128 liquidityFromToken1 = LiquidityAmounts.getLiquidityForAmount1(sqrtLowerLower, sqrtLowerUpper, remaining1);

    console2.log("[MigrationTail] liquidityFromToken0:", liquidityFromToken0);
    console2.log("[MigrationTail] liquidityFromToken1:", liquidityFromToken1);

    // If both liquidities are 0 or dust, return 0 (shouldn't happen due to caller check, but defensive)
    if (liquidityFromToken0 == 0 && liquidityFromToken1 == 0) {
      console2.log("[MigrationTail] Both liquidities are 0, skipping tail");
      return 0;
    }

    // Use whichever token would create more liquidity
    bool useToken0 = liquidityFromToken0 > liquidityFromToken1;

    // Set tail ticks based on which token creates more liquidity
    int24 tickLower;
    int24 tickUpper;

    if (useToken0) {
      // Token0 tail goes ABOVE current price (already calculated)
      tickLower = upperTickLower;
      tickUpper = upperTickUpper;
    } else {
      // Token1 tail goes BELOW current price (already calculated)
      tickLower = lowerTickLower;
      tickUpper = lowerTickUpper;
    }

    console2.log("[MigrationTail] currentTick:", currentTick);
    console2.log("[MigrationTail] tickLower:", tickLower);
    console2.log("[MigrationTail] tickUpper:", tickUpper);
    console2.log("[MigrationTail] useToken0 for tail:", useToken0);
    console2.log("[MigrationTail] remaining0:", remaining0);
    console2.log("[MigrationTail] remaining1:", remaining1);

    // Create tail position via unlock using Mint action
    // We use the AG budget from remainder for the tail
    bytes memory payload = AegisParams.encodeMint(
      AegisParams.MintParams({
        pid: pid,
        agBudget: useToken0 ? remaining0 : remaining1,
        base: AegisParams.RangeParams({ enabled: false, tickLower: 0, tickUpper: 0, salt: bytes32(0) }),
        limit: AegisParams.RangeParams({
          enabled: true,
          tickLower: tickLower,
          tickUpper: tickUpper,
          salt: bytes32(uint256(1)) // Use salt=1 for migration tail
        })
      })
    );

    bytes memory response = engineCtx.poolManager.unlock(payload);
    AegisUnlockHandler.MintResult memory result = abi.decode(response, (AegisUnlockHandler.MintResult));

    // Store tail position info
    slot.posLimit = AegisTypes.PositionInfo({
      tickLower: tickLower, tickUpper: tickUpper, liquidity: result.limitLiquidity, salt: bytes32(uint256(1))
    });

    console2.log("[MigrationTail] liquidityMinted:", result.limitLiquidity);

    return result.limitLiquidity;
  }

  /// @dev Aligns tick up to nearest valid tick for the tick spacing
  function _alignTickUp(int24 tick, int24 tickSpacing) private pure returns (int24) {
    int24 mod = tick % tickSpacing;
    if (mod == 0) return tick;
    if (tick > 0) {
      return tick + (tickSpacing - mod);
    } else {
      return tick - mod;
    }
  }

  /// @dev Aligns tick down to nearest valid tick for the tick spacing
  function _alignTickDown(int24 tick, int24 tickSpacing) private pure returns (int24) {
    int24 mod = tick % tickSpacing;
    if (mod == 0) return tick;
    if (tick > 0) {
      return tick - mod;
    } else {
      return tick - (tickSpacing + mod);
    }
  }

  /// @dev Closes all positions in the DFM pool and returns withdrawn token amounts
  /// @return delta0 Amount of token0 withdrawn from positions
  /// @return delta1 Amount of token1 withdrawn from positions
  /// @return agIsToken0 Whether AG token is token0 in the pool
  function _closeDfmPosition(IPoolManager manager, AegisTypes.PoolSlot storage fromSlot, PoolId dfmPid, address agToken)
    private
    returns (uint256 delta0, uint256 delta1, bool agIsToken0)
  {
    address token0 = Currency.unwrap(fromSlot.key.currency0);
    address token1 = Currency.unwrap(fromSlot.key.currency1);

    console2.log("[CloseDFM] posBase.liquidity before close:", fromSlot.posBase.liquidity);
    console2.log("[CloseDFM] posLimit.liquidity before close:", fromSlot.posLimit.liquidity);

    uint256 balance0Before = IERC20(token0).balanceOf(address(this));
    uint256 balance1Before = IERC20(token1).balanceOf(address(this));
    console2.log("[CloseDFM] balance0Before:", balance0Before);
    console2.log("[CloseDFM] balance1Before:", balance1Before);

    // Use dismantle to properly burn positions and return tokens
    bytes memory closePayload = AegisParams.encodeDismantle(AegisParams.DismantleParams({ pid: dfmPid }));
    manager.unlock(closePayload);

    uint256 balance0After = IERC20(token0).balanceOf(address(this));
    uint256 balance1After = IERC20(token1).balanceOf(address(this));
    console2.log("[CloseDFM] balance0After:", balance0After);
    console2.log("[CloseDFM] balance1After:", balance1After);

    unchecked {
      delta0 = balance0After - balance0Before;
      delta1 = balance1After - balance1Before;
    }

    agIsToken0 = token0 == agToken;
  }

  function _removePool(AegisDFFStorage.Layout storage stor, PoolId pid, bool force, address vault)
    private
    returns (uint8 idx)
  {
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

  /// @dev Enforces TWAP guard for a specific pool during migration
  function _enforceTwapGuardForPool(AegisDFFStorage.Layout storage stor, PoolId pid, AegisTypes.PoolSlot storage slot)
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
    uint256 deviation = uint256(diff);
    if (deviation > stor.twapMaxTicks) {
      revert HighVolatility(twapTick, spotTick, stor.twapMaxTicks);
    }
  }
}
