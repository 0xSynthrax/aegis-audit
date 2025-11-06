// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";
import { AegisRouterActions } from "@solo-labs/aegis-engine/contracts/libraries/router/AegisRouterActions.sol";

/// @notice Library for managing positions via PositionManager NFTs
/// @dev Replaces direct PoolManager unlock callbacks with PositionManager actions
library AegisDFFPositionLib {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using StateLibrary for IPoolManager;

  /// @notice Context for rebalancing operations
  struct RebalanceContext {
    IPositionManager positionManager;
    IAllowanceTransfer permit2;
    IPoolManager poolManager;
    IAegisRouterV1 aegisRouter;
    address agToken;
    uint160 sqrtPriceX96;
    int24 currentTick;
    bool agIsToken0;
  }

  /// @notice Mints a position (simple version for seed pool)
  /// @param positionManager The PositionManager contract
  /// @param poolKey The pool key
  /// @param tickLower Lower tick
  /// @param tickUpper Upper tick
  /// @param liquidity The amount of liquidity to mint
  /// @param amount0Max Maximum amount of token0
  /// @param amount1Max Maximum amount of token1
  /// @param recipient The recipient of the NFT
  /// @return tokenId The minted NFT tokenId
  function mintPosition(
    IPositionManager positionManager,
    PoolKey memory poolKey,
    int24 tickLower,
    int24 tickUpper,
    uint256 liquidity,
    uint128 amount0Max,
    uint128 amount1Max,
    address recipient
  ) external returns (uint256 tokenId) {
    return _mintPosition(positionManager, poolKey, tickLower, tickUpper, liquidity, amount0Max, amount1Max, recipient);
  }

  function _mintPosition(
    IPositionManager positionManager,
    PoolKey memory poolKey,
    int24 tickLower,
    int24 tickUpper,
    uint256 liquidity,
    uint128 amount0Max,
    uint128 amount1Max,
    address recipient
  ) private returns (uint256 tokenId) {
    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(Actions.MINT_POSITION));
    actions[1] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    actions[2] = bytes1(uint8(Actions.CLOSE_CURRENCY));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(poolKey, tickLower, tickUpper, liquidity, amount0Max, amount1Max, recipient, bytes(""));
    params[1] = abi.encode(poolKey.currency0);
    params[2] = abi.encode(poolKey.currency1);

    tokenId = positionManager.nextTokenId();
    positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
  }

  /// @notice Mints a position with approvals and stores the tokenId (for rebalancing)
  /// @param ctx Rebalance context
  /// @param slot Pool slot storage
  /// @param tickLower Lower tick
  /// @param tickUpper Upper tick
  /// @param liquidity Liquidity amount
  /// @param isBase Whether this is a base position (true) or limit position (false)
  /// @return tokenId The minted tokenId
  /// @return liquidityMinted The actual liquidity minted
  function _mintPositionAndStore(
    RebalanceContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    int24 tickLower,
    int24 tickUpper,
    uint128 liquidity,
    bool isBase
  ) private returns (uint256 tokenId, uint128 liquidityMinted) {
    if (liquidity == 0) return (0, 0);

    // Get amounts needed
    (uint256 amount0Needed, uint256 amount1Needed) =
      getAmountsForLiquidity(ctx.sqrtPriceX96, tickLower, tickUpper, liquidity);

    // Note: Permit2 approvals for both tokens are done once in addPool()
    // No need to approve on every position mint

    // Mint position
    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(Actions.MINT_POSITION));
    actions[1] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    actions[2] = bytes1(uint8(Actions.CLOSE_CURRENCY));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(
      slot.key,
      tickLower,
      tickUpper,
      uint256(liquidity),
      amount0Needed >= type(uint128).max ? type(uint128).max : uint128(amount0Needed + 1),
      amount1Needed >= type(uint128).max ? type(uint128).max : uint128(amount1Needed + 1),
      address(this),
      bytes("")
    );
    params[1] = abi.encode(slot.key.currency0);
    params[2] = abi.encode(slot.key.currency1);

    tokenId = ctx.positionManager.nextTokenId();
    ctx.positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);

    // Store tokenId
    if (isBase) {
      slot.posBase.tokenId = tokenId;
    } else {
      slot.posLimit.tokenId = tokenId;
    }

    return (tokenId, liquidity);
  }

  /// @notice Decreases liquidity from a position and collects tokens
  /// @param positionManager The PositionManager contract
  /// @param poolKey The pool key
  /// @param tokenId The NFT tokenId
  /// @param liquidity The amount of liquidity to decrease
  /// @param amount0Min Minimum amount of token0 to receive
  /// @param amount1Min Minimum amount of token1 to receive
  /// @param burnPosition Whether to burn the NFT after decreasing
  function decreasePosition(
    IPositionManager positionManager,
    PoolKey memory poolKey,
    uint256 tokenId,
    uint128 liquidity,
    uint128 amount0Min,
    uint128 amount1Min,
    bool burnPosition
  ) external {
    _decreasePosition(positionManager, poolKey, tokenId, liquidity, amount0Min, amount1Min, burnPosition);
  }

  function _decreasePosition(
    IPositionManager positionManager,
    PoolKey memory poolKey,
    uint256 tokenId,
    uint128 liquidity,
    uint128 amount0Min,
    uint128 amount1Min,
    bool burnPosition
  ) private {
    uint256 numActions = burnPosition ? 4 : 3;
    bytes memory actions = new bytes(numActions);
    bytes[] memory params = new bytes[](numActions);

    actions[0] = bytes1(uint8(Actions.DECREASE_LIQUIDITY));
    params[0] = abi.encode(tokenId, uint256(liquidity), amount0Min, amount1Min, bytes(""));

    actions[1] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    params[1] = abi.encode(poolKey.currency0);

    actions[2] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    params[2] = abi.encode(poolKey.currency1);

    if (burnPosition) {
      actions[3] = bytes1(uint8(Actions.BURN_POSITION));
      params[3] = abi.encode(tokenId, uint128(0), uint128(0), bytes(""));
    }

    positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
  }

  /// @notice Pulls liquidity from a position and burns the NFT
  /// @param positionManager The position manager
  /// @param pid The pool id linked to the slot
  /// @param tokenId The position tokenId to pull
  function pullPosition(IPositionManager positionManager, PoolId pid, uint256 tokenId) external {
    AegisTypes.PoolSlot storage slot = AegisDFFStorage.layout().pools[pid];
    _pullPosition(positionManager, slot, tokenId);
  }

  function _pullPosition(IPositionManager positionManager, AegisTypes.PoolSlot storage slot, uint256 tokenId) private {
    // Get position liquidity
    uint128 liquidity = positionManager.getPositionLiquidity(tokenId);
    if (liquidity == 0) return; // FIXME: if liquidity is == 0 don't we still want to burn the NFT?

    // Decrease position and burn NFT
    _decreasePosition(positionManager, slot.key, tokenId, liquidity, 0, 0, true);
  }

  /// @notice Increases liquidity in an existing position
  /// @param positionManager The PositionManager contract
  /// @param poolKey The pool key
  /// @param tokenId The NFT tokenId
  /// @param liquidity The amount of liquidity to add
  /// @param amount0Max Maximum amount of token0
  /// @param amount1Max Maximum amount of token1
  function increaseLiquidity(
    IPositionManager positionManager,
    PoolKey memory poolKey,
    uint256 tokenId,
    uint256 liquidity,
    uint128 amount0Max,
    uint128 amount1Max
  ) internal {
    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(Actions.INCREASE_LIQUIDITY));
    actions[1] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    actions[2] = bytes1(uint8(Actions.CLOSE_CURRENCY));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(tokenId, liquidity, amount0Max, amount1Max, bytes(""));
    params[1] = abi.encode(poolKey.currency0);
    params[2] = abi.encode(poolKey.currency1);

    positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
  }

  /// @notice Collects fees from a position without changing liquidity
  /// @param positionManager The PositionManager contract
  /// @param poolKey The pool key
  /// @param tokenId The NFT tokenId
  function collectFees(IPositionManager positionManager, PoolKey memory poolKey, uint256 tokenId) external {
    _collectFees(positionManager, poolKey, tokenId);
  }

  function _collectFees(IPositionManager positionManager, PoolKey memory poolKey, uint256 tokenId) private {
    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(Actions.DECREASE_LIQUIDITY));
    actions[1] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    actions[2] = bytes1(uint8(Actions.CLOSE_CURRENCY));

    bytes[] memory params = new bytes[](3);
    // Decrease 0 liquidity to collect fees
    params[0] = abi.encode(tokenId, uint256(0), uint128(0), uint128(0), bytes(""));
    params[1] = abi.encode(poolKey.currency0);
    params[2] = abi.encode(poolKey.currency1);

    positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);
  }

  /// @notice Calculates liquidity for a single-sided position
  /// @param sqrtPriceX96 Current sqrt price
  /// @param tickLower Lower tick of range
  /// @param tickUpper Upper tick of range
  /// @param amount Token amount
  /// @param isToken0 Whether the token is token0
  /// @return liquidity The calculated liquidity
  function getLiquidityForSingleSide(
    uint160 sqrtPriceX96,
    int24 tickLower,
    int24 tickUpper,
    uint256 amount,
    bool isToken0
  ) external pure returns (uint128 liquidity) {
    return _getLiquidityForSingleSide(sqrtPriceX96, tickLower, tickUpper, amount, isToken0);
  }

  function _getLiquidityForSingleSide(
    uint160 sqrtPriceX96,
    int24 tickLower,
    int24 tickUpper,
    uint256 amount,
    bool isToken0
  ) private pure returns (uint128 liquidity) {
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);

    if (isToken0) {
      liquidity = LiquidityAmounts.getLiquidityForAmount0(sqrtPriceX96, sqrtUpper, amount);
    } else {
      liquidity = LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtPriceX96, amount);
    }
  }

  /// @notice Calculates liquidity for both tokens in a range
  /// @param sqrtPriceX96 Current sqrt price
  /// @param tickLower Lower tick of range
  /// @param tickUpper Upper tick of range
  /// @param amount0 Amount of token0
  /// @param amount1 Amount of token1
  /// @return liquidity The calculated liquidity
  function getLiquidityForAmounts(
    uint160 sqrtPriceX96,
    int24 tickLower,
    int24 tickUpper,
    uint256 amount0,
    uint256 amount1
  ) internal pure returns (uint128 liquidity) {
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);

    liquidity = LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtLower, sqrtUpper, amount0, amount1);
  }

  /// @notice Gets the amounts for a given liquidity amount
  /// @param sqrtPriceX96 Current sqrt price
  /// @param tickLower Lower tick of range
  /// @param tickUpper Upper tick of range
  /// @param liquidity The liquidity amount
  /// @return amount0 Amount of token0
  /// @return amount1 Amount of token1
  function getAmountsForLiquidity(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
    internal
    pure
    returns (uint256 amount0, uint256 amount1)
  {
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);

    return LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, liquidity);
  }

  /// @notice Aligns a tick to the nearest valid tick for the given spacing
  /// @param tick The tick to align
  /// @param spacing The tick spacing
  /// @param roundUp If true, round towards positive infinity; if false, round towards negative infinity
  /// @return The aligned tick
  function alignTickToSpacing(int24 tick, int24 spacing, bool roundUp) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;

    if (roundUp) {
      // Round towards positive infinity (away from negative)
      if (tick < 0) {
        return tick - remainder;
      } else {
        return tick + (spacing - remainder);
      }
    } else {
      // Round towards negative infinity (away from positive)
      if (tick < 0) {
        return tick - remainder - spacing;
      } else {
        return tick - remainder;
      }
    }
  }

  /// @notice Calculates full range ticks for a given tick spacing
  /// @param tickSpacing The tick spacing
  /// @return minTick The minimum valid tick
  /// @return maxTick The maximum valid tick
  function getFullRangeTicks(int24 tickSpacing) internal pure returns (int24 minTick, int24 maxTick) {
    minTick = alignTickToSpacing(TickMath.MIN_TICK, tickSpacing, true);
    maxTick = alignTickToSpacing(TickMath.MAX_TICK, tickSpacing, false);
  }

  /// @notice Rebalances V2 positions (base + limit)
  /// @param ctx Rebalance context
  /// @param slot Pool slot storage
  /// @param baseLower Base position lower tick
  /// @param baseUpper Base position upper tick
  /// @param agBudget Available AG tokens
  /// @param otherBudget Available other tokens
  /// @return baseLiquidity Liquidity minted in base position
  /// @return limitLiquidity Liquidity minted in limit position
  function rebalanceV2Positions(
    RebalanceContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    uint256 agBudget,
    uint256 otherBudget
  ) internal returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    // Deposit full range via AegisRouterV1 if we have both tokens
    if (agBudget > 0 && otherBudget > 0) {
      Currency currency0 = slot.key.currency0;
      Currency currency1 = slot.key.currency1;

      // FIXME: on rebalances do we really care about which currency is the AG token
      // or can we just deal with currency0 and currency1 and the amounts we have of those currencies?
      bool agIsToken0 = Currency.unwrap(currency0) == ctx.agToken;

      // Calculate full range liquidity
      uint160 sqrtLower = TickMath.getSqrtPriceAtTick(baseLower);
      uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(baseUpper);

      uint256 amount0Desired = agIsToken0 ? agBudget : otherBudget;
      uint256 amount1Desired = agIsToken0 ? otherBudget : agBudget;

      uint128 liquidityDelta = LiquidityAmounts.getLiquidityForAmounts(
        ctx.sqrtPriceX96, sqrtLower, sqrtUpper, amount0Desired, amount1Desired
      );

      if (liquidityDelta > 0) {
        (uint256 agSpent, uint256 otherSpent) = _executeV2Deposit(
          ctx, pid, currency0, currency1, agIsToken0, liquidityDelta, amount0Desired, amount1Desired
        );
        baseLiquidity = liquidityDelta;
        agBudget = agSpent >= agBudget ? 0 : agBudget - agSpent;
        otherBudget = otherSpent >= otherBudget ? 0 : otherBudget - otherSpent;
      }
    }

    // Create tail position with any remaining tokens
    if (agBudget > 0 || otherBudget > 0) {
      if (limitLower == 0 && limitUpper == 0) {
        limitLiquidity = _createAutoTailPosition(ctx, slot, agBudget, otherBudget);
      } else {
        // Custom limit position: calculate liquidity and mint
        uint128 limitLiq = uint128(
          getLiquidityForAmounts(
            ctx.sqrtPriceX96,
            limitLower,
            limitUpper,
            ctx.agIsToken0 ? agBudget : otherBudget,
            ctx.agIsToken0 ? otherBudget : agBudget
          )
        );
        if (limitLiq > 0) {
          (, limitLiquidity) = _mintPositionAndStore(ctx, slot, limitLower, limitUpper, limitLiq, false);
        }
      }
    }

    return (baseLiquidity, limitLiquidity);
  }

  /// @notice Rebalances V1 pool positions with base and optional limit positions
  /// @param ctx Rebalance context
  /// @param slot Pool slot storage
  /// @param baseLower Lower tick for base position
  /// @param baseUpper Upper tick for base position
  /// @param agBudget AG token budget
  /// @param otherBudget Other token budget
  /// @return baseLiquidity Liquidity minted in base position
  /// @return limitLiquidity Liquidity minted in limit position
  function rebalanceV1Positions(
    RebalanceContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    uint256 agBudget,
    uint256 otherBudget
  ) internal returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    int24 tickSpacing = slot.key.tickSpacing;
    (int24 fullRangeLower, int24 fullRangeUpper) = getFullRangeTicks(tickSpacing);
    bool isFullRange = (baseLower == fullRangeLower && baseUpper == fullRangeUpper);

    // Mint base position if full range or no existing base
    if (isFullRange || slot.posBase.tokenId == 0) {
      // FIXME: do we care about ordering AG and other in this way or is currency0 and currency1 sufficient?
      uint128 baseLiq = getLiquidityForAmounts(
        ctx.sqrtPriceX96,
        baseLower,
        baseUpper,
        ctx.agIsToken0 ? agBudget : otherBudget,
        ctx.agIsToken0 ? otherBudget : agBudget
      );

      if (baseLiq > 0) {
        (, baseLiquidity) = _mintPositionAndStore(ctx, slot, baseLower, baseUpper, baseLiq, true);

        // Update budgets
        (uint256 amount0Needed, uint256 amount1Needed) =
          getAmountsForLiquidity(ctx.sqrtPriceX96, baseLower, baseUpper, baseLiq);
        if (ctx.agIsToken0) {
          agBudget = amount0Needed >= agBudget ? 0 : agBudget - amount0Needed;
          otherBudget = amount1Needed >= otherBudget ? 0 : otherBudget - amount1Needed;
        } else {
          agBudget = amount1Needed >= agBudget ? 0 : agBudget - amount1Needed;
          otherBudget = amount0Needed >= otherBudget ? 0 : otherBudget - amount0Needed;
        }
      }
    }

    // Mint limit position with remaining budget
    if (agBudget > 0 || otherBudget > 0) {
      if (limitLower == 0 && limitUpper == 0) {
        // Auto tail mimics engine behaviour
        limitLiquidity = _createAutoTailPosition(ctx, slot, agBudget, otherBudget);
      } else {
        uint128 limitLiq;
        if (agBudget > 0 && otherBudget > 0) {
          limitLiq = uint128(
            getLiquidityForAmounts(
              ctx.sqrtPriceX96,
              limitLower,
              limitUpper,
              ctx.agIsToken0 ? agBudget : otherBudget,
              ctx.agIsToken0 ? otherBudget : agBudget
            )
          );
        } else if (agBudget > 0) {
          limitLiq = _getLiquidityForSingleSide(ctx.sqrtPriceX96, limitLower, limitUpper, agBudget, ctx.agIsToken0);
        } else {
          limitLiq = _getLiquidityForSingleSide(ctx.sqrtPriceX96, limitLower, limitUpper, otherBudget, !ctx.agIsToken0);
        }

        if (limitLiq > 0) {
          (, limitLiquidity) = _mintPositionAndStore(ctx, slot, limitLower, limitUpper, limitLiq, false);
        }
      }
    }

    return (baseLiquidity, limitLiquidity);
  }

  /// @notice Complete rebalancing workflow: pulls positions, calculates budgets, and rebalances
  /// @dev If baseLower == 0 and baseUpper == 0, uses full range. If limitLower == 0 and limitUpper == 0, auto-calculates tail position.
  /// @param poolManager The pool manager
  /// @param positionManager The position manager
  /// @param permit2 Permit2 contract
  /// @param aegisRouter AegisRouter for engine deposits
  /// @param agToken AG token address
  /// @param pid The pool ID
  /// @param baseLower Lower tick for base position (0 for full range)
  /// @param baseUpper Upper tick for base position (0 for full range)
  /// @param limitLower Lower tick for limit position (0 for auto-calculate tail)
  /// @param limitUpper Upper tick for limit position (0 for auto-calculate tail)
  /// @return baseLiquidity Liquidity minted in base position
  /// @return limitLiquidity Liquidity minted in limit position
  function rebalanceVault(
    IPoolManager poolManager,
    IPositionManager positionManager,
    IAllowanceTransfer permit2,
    IAegisRouterV1 aegisRouter,
    address agToken,
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper
  ) external returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    AegisTypes.PoolSlot storage slot = AegisDFFStorage.layout().pools[pid];
    return _rebalanceVault(
      poolManager,
      positionManager,
      permit2,
      aegisRouter,
      agToken,
      slot,
      pid,
      baseLower,
      baseUpper,
      limitLower,
      limitUpper
    );
  }

  function _rebalanceVault(
    IPoolManager poolManager,
    IPositionManager positionManager,
    IAllowanceTransfer permit2,
    IAegisRouterV1 aegisRouter,
    address agToken, // FIXME: please pass as Currency
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper
  ) private returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    // Auto-calculate full range if base ticks are 0
    if (baseLower == 0 && baseUpper == 0) {
      (baseLower, baseUpper) = getFullRangeTicks(slot.key.tickSpacing);
    }

    (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(poolManager, pid);
    if (sqrtPriceX96 == 0) revert IAegisErrors.PoolNotInitialized();

    Currency currency0 = slot.key.currency0;
    Currency currency1 = slot.key.currency1;
    Currency agCurrency = Currency.wrap(agToken);
    bool agIsToken0 = Currency.unwrap(currency0) == agToken;
    Currency otherCurrency = agIsToken0 ? currency1 : currency0;

    // Snapshot balances so we only redeploy tokens liberated from existing positions
    uint256 agBefore = agCurrency.balanceOfSelf();
    uint256 otherBefore = otherCurrency.balanceOfSelf();

    // Pull existing positions first (collects both principal + fees)
    if (slot.posBase.tokenId != 0) {
      _pullPosition(positionManager, slot, slot.posBase.tokenId);
      slot.posBase.tokenId = 0;
    }
    if (slot.posLimit.tokenId != 0) {
      _pullPosition(positionManager, slot, slot.posLimit.tokenId);
      slot.posLimit.tokenId = 0;
    }

    // Calculate budgets after pulling positions (includes principal + fees for redeployment)
    uint256 agBudget = agCurrency.balanceOfSelf() - agBefore;
    uint256 otherBudget = otherCurrency.balanceOfSelf() - otherBefore;

    // Build context
    RebalanceContext memory ctx = RebalanceContext({
      positionManager: positionManager,
      permit2: permit2,
      poolManager: poolManager,
      aegisRouter: aegisRouter,
      agToken: agToken,
      sqrtPriceX96: sqrtPriceX96,
      currentTick: tick,
      agIsToken0: agIsToken0
    });

    // Delegate to internal rebalance logic
    return _rebalanceVaultInternal(ctx, slot, pid, baseLower, baseUpper, limitLower, limitUpper, agBudget, otherBudget);
  }

  /// @notice Internal rebalancing logic that handles both V1 and V2 pools
  /// @param ctx Rebalance context with manager references
  /// @param slot Pool slot storage
  /// @param pid The pool ID
  /// @param baseLower Lower tick for base position
  /// @param baseUpper Upper tick for base position
  /// @param limitLower Lower tick for limit position (0 for auto-calculate tail)
  /// @param limitUpper Upper tick for limit position (0 for auto-calculate tail)
  /// @param agBudget Amount of AG tokens available
  /// @param otherBudget Amount of other tokens available
  /// @return baseLiquidity Liquidity minted in base position
  /// @return limitLiquidity Liquidity minted in limit position
  function _rebalanceVaultInternal(
    RebalanceContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    uint256 agBudget,
    uint256 otherBudget
  ) private returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    (int24 fullRangeLower, int24 fullRangeUpper) = getFullRangeTicks(slot.key.tickSpacing);
    bool isFullRange = (baseLower == fullRangeLower && baseUpper == fullRangeUpper);

    if (slot.variant == AegisTypes.HookVariant.V2 && !isFullRange) revert IAegisErrors.InvalidHookVariant();

    // Note: positions already pulled by caller before calculating budgets

    // Handle V2 pools
    if (slot.variant == AegisTypes.HookVariant.V2) {
      (baseLiquidity, limitLiquidity) =
        rebalanceV2Positions(ctx, slot, pid, baseLower, baseUpper, limitLower, limitUpper, agBudget, otherBudget);
    }
    // Handle V1 pools
    else {
      (baseLiquidity, limitLiquidity) =
        rebalanceV1Positions(ctx, slot, baseLower, baseUpper, limitLower, limitUpper, agBudget, otherBudget);
    }

    return (baseLiquidity, limitLiquidity);
  }

  /// @notice Creates an auto-calculated tail position
  /// @param ctx Rebalance context
  /// @param slot Pool slot storage
  /// @param agBudget Remaining AG budget
  /// @param otherBudget Remaining other budget
  /// @return limitLiquidity Liquidity minted
  function _createAutoTailPosition(
    RebalanceContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    uint256 agBudget,
    uint256 otherBudget
  ) private returns (uint128 limitLiquidity) {
    int24 tickSpacing = slot.key.tickSpacing;
    (int24 fullRangeLower, int24 fullRangeUpper) = getFullRangeTicks(tickSpacing);

    int24 limitLower;
    int24 limitUpper;
    uint128 limitLiq;

    // FIXME: think this function can be significantly simplified if we only passed in currency0Budget and currency1Budget
    // where if we got currency0Budget > 0 then we know that the position will lie above the current tick and else we'd have 1 which would life below the current tick

    if (agBudget > 0) {
      if (ctx.agIsToken0) {
        limitLower = ((ctx.currentTick / tickSpacing) + 1) * tickSpacing;
        limitUpper = fullRangeUpper;
      } else {
        limitLower = fullRangeLower;
        limitUpper = (ctx.currentTick / tickSpacing) * tickSpacing;
      }
      limitLiq = _getLiquidityForSingleSide(ctx.sqrtPriceX96, limitLower, limitUpper, agBudget, ctx.agIsToken0);
    } else {
      if (ctx.agIsToken0) {
        limitLower = fullRangeLower;
        limitUpper = (ctx.currentTick / tickSpacing) * tickSpacing;
      } else {
        limitLower = ((ctx.currentTick / tickSpacing) + 1) * tickSpacing;
        limitUpper = fullRangeUpper;
      }
      limitLiq = _getLiquidityForSingleSide(ctx.sqrtPriceX96, limitLower, limitUpper, otherBudget, !ctx.agIsToken0);
    }

    if (limitLiq > 0) {
      (, limitLiquidity) = _mintPositionAndStore(ctx, slot, limitLower, limitUpper, limitLiq, false);
      return limitLiquidity;
    }

    return 0;
  }

  /// @notice Executes V2 deposit via AegisRouterV1
  /// @param ctx Rebalance context
  /// @param pid Pool ID
  /// @param currency0 Currency 0
  /// @param currency1 Currency 1
  /// @param agIsToken0 Whether AG is token0
  /// @param liquidityDelta Liquidity to deposit
  /// @param amount0Desired Maximum token0 to spend
  /// @param amount1Desired Maximum token1 to spend
  /// @return agSpent Actual AG spent
  /// @return otherSpent Actual other token spent
  function _executeV2Deposit(
    RebalanceContext memory ctx,
    PoolId pid,
    Currency currency0,
    Currency currency1,
    bool agIsToken0,
    uint128 liquidityDelta,
    uint256 amount0Desired,
    uint256 amount1Desired
  ) private returns (uint256 agSpent, uint256 otherSpent) {
    // Note: Permit2 approvals for both tokens are done once in addPool()
    // No need to approve on every engine deposit

    // Build action batch
    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(AegisRouterActions.AE_MODIFY_LIQUIDITY));
    actions[1] = bytes1(uint8(AegisRouterActions.CLOSE_AE));
    actions[2] = bytes1(uint8(AegisRouterActions.CLOSE_AE));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(
      pid,
      int128(int256(uint256(liquidityDelta))),
      address(this),
      uint256(0),
      uint128(amount0Desired),
      uint128(amount1Desired)
    );
    params[1] = abi.encode(currency0);
    params[2] = abi.encode(currency1);

    IAegisRouterV1.ExecutionBatch[] memory batches = new IAegisRouterV1.ExecutionBatch[](1);
    batches[0] = IAegisRouterV1.ExecutionBatch({ requiresV4Unlock: true, actions: actions, params: params });

    // Track balances
    uint256 bal0Before = currency0.balanceOfSelf();
    uint256 bal1Before = currency1.balanceOfSelf();

    ctx.aegisRouter.execute(batches, block.timestamp + 1);

    uint256 spent0 = bal0Before - currency0.balanceOfSelf();
    uint256 spent1 = bal1Before - currency1.balanceOfSelf();

    // FIXME: do we really care about ordering them in this way i.e. agSpent otherSpent, or is currency0 and currency1 sufficient?
    agSpent = agIsToken0 ? spent0 : spent1;
    otherSpent = agIsToken0 ? spent1 : spent0;
  }
}

