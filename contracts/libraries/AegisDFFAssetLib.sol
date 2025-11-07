// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { PositionInfo } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";

import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { AegisStateLibrary } from "@solo-labs/aegis-engine/contracts/libraries/ae/state/AegisStateLibrary.sol";

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";

import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisTypes } from "./AegisTypes.sol";

library AegisDFFAssetLib {
  // FIXME: consider overhauling the implementation of this calc context and its usage in the business logic
  struct AssetCalcContext {
    // FIXME: let's use the Currency user defined type here
    address agToken;
    address[] countedTokens;
    uint256[] numerators;
    uint256[] denominators;
    uint8 counted;
    uint256 agTotal;
  }

  struct V2Context {
    IPoolManager poolManager;
    // FIXME: let's use the Currency type here
    address asset;
    // Let's use the IAegisEngine interface type here
    address engine;
  }

  function computeTotalAssets(
    address agToken,
    IPoolManager poolManager,
    IPositionManager positionManager,
    address engineAddr
  ) external view returns (uint256) {
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    uint8 n = stor.poolCount;

    uint256 agTotal = Currency.wrap(agToken).balanceOfSelf();
    if (n == 0 || address(poolManager) == address(0)) {
      return agTotal;
    }

    AssetCalcContext memory ctx = AssetCalcContext({
      agToken: agToken,
      countedTokens: new address[](n),
      numerators: new uint256[](n),
      denominators: new uint256[](n),
      counted: 0,
      agTotal: 0
    });

    V2Context memory v2Ctx = V2Context({ poolManager: poolManager, asset: agToken, engine: engineAddr });

    for (uint8 i = 0; i < n; ++i) {
      _processPoolAssets(stor, poolManager, positionManager, i, ctx, v2Ctx);
    }

    ctx.agTotal += _calculateIdleTokenValues(ctx.countedTokens, ctx.numerators, ctx.denominators, ctx.counted);
    return agTotal + ctx.agTotal;
  }

  function _processPoolAssets(
    AegisDFFStorage.Layout storage stor,
    IPoolManager manager,
    IPositionManager positionManager,
    uint8 index,
    AssetCalcContext memory ctx,
    V2Context memory v2Ctx
  ) private view {
    PoolId pid = stor.poolIds[index];
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) return;

    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(manager, pid);
    if (sqrtPriceX96 == 0) return;

    uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
    bool agIsToken0 = Currency.unwrap(slot.key.currency0) == ctx.agToken;

    ctx.agTotal += _positionAgValue(slot.posBase, sqrtPriceX96, priceX192, agIsToken0, positionManager);
    ctx.agTotal += _positionAgValue(slot.posLimit, sqrtPriceX96, priceX192, agIsToken0, positionManager);

    if (slot.variant == AegisTypes.HookVariant.V2) {
      ctx.agTotal += _v2AssetValue(slot, pid, v2Ctx, sqrtPriceX96, priceX192, agIsToken0);
    }

    _recordTokenPricing(slot, ctx, agIsToken0, priceX192);
  }

  function _recordTokenPricing(
    AegisTypes.PoolSlot storage slot,
    AssetCalcContext memory ctx,
    bool agIsToken0,
    uint256 priceX192
  ) private view {
    address nonAgToken = agIsToken0 ? Currency.unwrap(slot.key.currency1) : Currency.unwrap(slot.key.currency0);
    if (priceX192 == 0 || _tokenSeen(ctx.countedTokens, ctx.counted, nonAgToken)) {
      return;
    }

    ctx.countedTokens[ctx.counted] = nonAgToken;
    if (agIsToken0) {
      ctx.numerators[ctx.counted] = uint256(1) << 192;
      ctx.denominators[ctx.counted] = priceX192;
    } else {
      ctx.numerators[ctx.counted] = priceX192;
      ctx.denominators[ctx.counted] = uint256(1) << 192;
    }
    ctx.counted++;
  }

  function _calculateIdleTokenValues(
    address[] memory countedTokens,
    uint256[] memory numerators,
    uint256[] memory denominators,
    uint8 counted
  ) private view returns (uint256 agTotal) {
    for (uint8 j = 0; j < counted; ++j) {
      uint256 balance = Currency.wrap(countedTokens[j]).balanceOfSelf();
      if (balance == 0) continue;
      agTotal += FullMath.mulDiv(balance, numerators[j], denominators[j]);
    }
  }

  // FIXME: this can be cleaned up, need to refactor this. You can use the aegis-engine/contracts/libraries/uniswap/OracleLibrary.sol getQuoteAtSqrtPrice function
  function _positionAgValue(
    uint256 tokenId,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0,
    IPositionManager positionManager
  ) private view returns (uint256) {
    if (tokenId == 0) return 0;

    uint128 liquidity = positionManager.getPositionLiquidity(tokenId);
    if (liquidity == 0) return 0;

    (, PositionInfo posInfo) = positionManager.getPoolAndPositionInfo(tokenId);
    int24 tickLower = posInfo.tickLower();
    int24 tickUpper = posInfo.tickUpper();

    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
    (uint256 amount0, uint256 amount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, liquidity);
    return _tokenPairToAg(amount0, amount1, priceX192, agIsToken0);
  }

  function _tokenPairToAg(uint256 amount0, uint256 amount1, uint256 priceX192, bool agIsToken0)
    private
    pure
    returns (uint256)
  {
    if (amount0 == 0 && amount1 == 0) return 0;
    uint256 q192 = uint256(1) << 192;
    if (agIsToken0) {
      uint256 agFromToken1 = amount1 == 0 ? 0 : FullMath.mulDiv(amount1, q192, priceX192);
      return amount0 + agFromToken1;
    }
    uint256 agFromToken0 = amount0 == 0 ? 0 : FullMath.mulDiv(amount0, priceX192, q192);
    return amount1 + agFromToken0;
  }

  function _tokenSeen(address[] memory tokens, uint256 length, address token) private pure returns (bool) {
    for (uint256 i = 0; i < length; ++i) {
      if (tokens[i] == token) return true;
    }
    return false;
  }

  // -------------------------------------------------------------------------
  // V2 helpers (migrated from AegisDFFEngineLib)
  // -------------------------------------------------------------------------

  function v2ShareInfo(AegisTypes.PoolSlot storage slot, PoolId pid, address engineAddr)
    internal
    view
    returns (uint256 shareBalance, uint256 totalShares)
  {
    if (engineAddr == address(0)) revert IAegisErrors.EngineNotConfigured();
    IAegisEngine engine = IAegisEngine(engineAddr);
    uint256 shareId = uint256(PoolId.unwrap(pid));
    shareBalance = engine.balanceOf(address(this), shareId);
    totalShares = AegisStateLibrary.getTotalSupply(engine, shareId);
  }

  function _v2AssetValue(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    V2Context memory ctx,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0
  ) private view returns (uint256) {
    (uint256 shareBalance, uint256 totalShares) = v2ShareInfo(slot, pid, ctx.engine);
    if (shareBalance == 0 || totalShares == 0) return 0;

    uint256 value = _v2LiquidityValue(slot, pid, ctx, sqrtPriceX96, priceX192, agIsToken0, shareBalance, totalShares);
    value += _v2IdleValue(slot, priceX192, agIsToken0, shareBalance, totalShares, ctx.engine);
    return value;
  }

  function _v2LiquidityValue(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    V2Context memory ctx,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0,
    uint256 shareBalance,
    uint256 totalShares
  ) private view returns (uint256) {
    uint128 totalLiq = _v2TotalLiquidity(slot, pid, ctx);
    if (totalLiq == 0) return 0;

    uint256 ownedLiq = FullMath.mulDiv(totalLiq, shareBalance, totalShares);
    if (ownedLiq == 0) return 0;

    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(TickMath.MIN_TICK);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(TickMath.MAX_TICK);
    (uint256 amount0, uint256 amount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, uint128(ownedLiq));
    return _tokenPairToAg(amount0, amount1, priceX192, agIsToken0);
  }

  function _v2IdleValue(
    AegisTypes.PoolSlot storage slot,
    uint256 priceX192,
    bool agIsToken0,
    uint256 shareBalance,
    uint256 totalShares,
    address engineAddr
  ) private view returns (uint256) {
    uint256 idle0 = slot.key.currency0.balanceOf(engineAddr);
    if (idle0 != 0) {
      idle0 = FullMath.mulDiv(idle0, shareBalance, totalShares);
    }

    uint256 idle1 = slot.key.currency1.balanceOf(engineAddr);
    if (idle1 != 0) {
      idle1 = FullMath.mulDiv(idle1, shareBalance, totalShares);
    }

    if (idle0 == 0 && idle1 == 0) return 0;
    return _tokenPairToAg(idle0, idle1, priceX192, agIsToken0);
  }

  // slot parameter is NOT used so can be removed
  function _v2TotalLiquidity(AegisTypes.PoolSlot storage slot, PoolId pid, V2Context memory ctx)
    private
    view
    returns (uint128 liquidity)
  {
    // FIXME: engine should never be undefined for V2 so this can be removed
    if (ctx.engine == address(0)) return 0;

    (liquidity,,) =
      StateLibrary.getPositionInfo(ctx.poolManager, pid, ctx.engine, TickMath.MIN_TICK, TickMath.MAX_TICK, bytes32(0));
  }
}

