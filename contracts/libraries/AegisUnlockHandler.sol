// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { ModifyLiquidityParams, SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint96 } from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import { Position } from "@uniswap/v4-core/src/libraries/Position.sol";
import { Pool } from "@uniswap/v4-core/src/libraries/Pool.sol";

import { AegisTypes } from "./AegisTypes.sol";
import { AegisParams } from "./AegisParams.sol";
import { AegisDFFUnlockExecutor } from "./AegisDFFUnlockExecutor.sol";
import { AegisDFFEngineLib } from "./AegisDFFEngineLib.sol";

/// @notice Library implementing the permit2-backed unlock flows for the vault
library AegisUnlockHandler {
  using CurrencyLibrary for Currency;
  using BalanceDeltaLibrary for BalanceDelta;
  using AegisDFFUnlockExecutor for AegisDFFUnlockExecutor.CallbackContext;

  struct SeedResult {
    uint256 agSpent;
    uint128 liquidity;
    int24 tickLower;
    int24 tickUpper;
    bytes32 salt;
  }

  error UnsupportedAction(AegisParams.Action action);
  error PoolNotInitialized();
  error ZeroLiquidity();
  error ZeroShares();
  error SharesExceedSupply();
  error InvalidRecipient();
  error TickOrder();
  error InvalidRange();
  error UnsupportedCurrency();
  error InsufficientLiquidityBuilt();

  /// @notice Entry point invoked by the vault during unlock; routes to the appropriate flow.
  function handle(
    bytes calldata data,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PoolSlot storage slot
  )
    internal
    returns (bytes memory)
  {
    AegisParams.Action action = AegisParams.peekAction(data);
    if (action == AegisParams.Action.SeedBase) {
      return abi.encode(_handleSeed(slot, ctx, data));
    } else if (action == AegisParams.Action.MintRanges) {
      return abi.encode(_handleMint(slot, ctx, data));
    } else if (action == AegisParams.Action.Collect) {
      return abi.encode(_handleCollect(slot, ctx, data));
    } else if (action == AegisParams.Action.WithdrawToAsset || action == AegisParams.Action.WithdrawEqual) {
      return abi.encode(_handleWithdraw(slot, ctx, data));
    } else if (action == AegisParams.Action.Rebalance) {
      return abi.encode(_handleRebalance(slot, ctx, data));
    } else if (action == AegisParams.Action.Swap) {
      AegisParams.SwapParams memory params = AegisParams.decodeSwap(data);
      return abi.encode(_handleSwap(slot, ctx, params));
    } else if (action == AegisParams.Action.EngineDepositFullRange) {
      (uint128 liquidityMinted, uint256 agSpent) = _handleEngineDeposit(slot, ctx, data);
      return abi.encode(liquidityMinted, agSpent);
    } else if (action == AegisParams.Action.EngineWithdrawFullRange) {
      (uint256 amount0, uint256 amount1) = _handleEngineWithdraw(slot, ctx, data);
      return abi.encode(amount0, amount1);
    } else if (action == AegisParams.Action.DismantlePositions) {
      _handleDismantle(slot, ctx, data);
      return bytes("");
    }
    revert UnsupportedAction(action);
  }

  // ---------- Seed ----------

  /// @dev Seeds a pool with an initial single-sided range and updates the stored position.
  /// @notice This is the first operation when adding liquidity to a new pool
  /// @param slot The pool's storage slot where position info will be stored
  /// @param ctx Callback context with pool manager, vault address, and token info
  /// @param data Encoded seed parameters (amount, tick range, price)
  /// @return result Contains liquidity minted, AG spent, and tick range used
  function _handleSeed(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (SeedResult memory result) {
    // Step 1: Decode the seed parameters from the callback data
    // Contains: amountAg (AG tokens to spend), tickLower/tickUpper (price range), sqrtPriceX96 (initial price if pool uninitialized)
    AegisParams.SeedParams memory params = AegisParams.decodeSeed(data);
    
    // Step 2: Validate that tick range is valid (lower must be less than upper)
    if (params.tickLower >= params.tickUpper) revert TickOrder();

    // Step 3: Initialize the pool if it hasn't been initialized yet
    // If pool is already initialized (sqrtPriceX96 != 0), this does nothing
    // If uninitialized, this calls poolManager.initialize() with the provided price
    _ensurePoolInitialized(slot, ctx, params);

    // Step 4: Calculate how much liquidity can be minted with the AG amount
    // First attempt: Try single-sided liquidity (only AG tokens, no paired token)
    // This works when the price range is entirely above or below current price
    uint128 liquidity = _computeLiquidityForSingleSide(ctx, params.tickLower, params.tickUpper, params.amountAg);
    
    // If single-sided fails (returns 0), try dual-sided approach
    // This uses both AG and any available paired tokens the vault holds
    if (liquidity == 0) {
      liquidity = _computeDualSidedSeedLiquidity(ctx, params);
    }
    
    // If still no liquidity can be minted, the seed operation fails
    if (liquidity == 0) revert ZeroLiquidity();

    // Step 5: Actually mint the liquidity position on Uniswap
    // This calls poolManager.modifyLiquidity() and settles the token transfers
    // Returns the actual amount of AG tokens spent (may be less than params.amountAg)
    uint256 agSpent = _supplySeedLiquidity(ctx, params, liquidity);

    // Step 6: Read back the actual liquidity from the blockchain
    // We do this to ensure our storage matches the on-chain state exactly
    // The liquidity value might differ slightly due to rounding in Uniswap math
    uint128 storedLiquidity =
      _currentLiquidity(ctx.poolManager, ctx.poolId, ctx.vault, params.tickLower, params.tickUpper, params.salt);
    
    // Step 7: Update the pool's base position in storage
    // posBase = the main position for this pool (as opposed to posLimit which is the tail)
    // This mirrors the on-chain Uniswap position in our vault's accounting
    slot.posBase = AegisTypes.PositionInfo({
      tickLower: params.tickLower, 
      tickUpper: params.tickUpper, 
      liquidity: storedLiquidity,  // Use actual on-chain liquidity, not calculated
      salt: params.salt
    });

    // Step 8: Return the results
    result = SeedResult({
      agSpent: agSpent,              // How much AG was actually spent
      liquidity: storedLiquidity,    // How much liquidity was minted
      tickLower: params.tickLower,   // Lower bound of price range
      tickUpper: params.tickUpper,   // Upper bound of price range
      salt: params.salt              // Salt for position identification
    });
  }

  /// @dev Deposits liquidity to an Engine pool (delegates to external AegisEngine contract)
  /// @notice Engine pools use share-based accounting - vault receives ERC-6909 shares, not direct positions
  /// @return liquidityMinted Amount of liquidity minted in the engine's full-range position
  /// @return agSpent Actual amount of AG tokens spent for the deposit
  function _handleEngineDeposit(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (uint128 liquidityMinted, uint256 agSpent) {
    // Decode deposit parameters (AG budget, other token budget)
    AegisParams.EngineDepositParams memory params = AegisParams.decodeEngineDeposit(data);
    
    // Build engine context with pool manager, AG token, and vault address
    AegisDFFEngineLib.EngineContext memory engineCtx = AegisDFFEngineLib.EngineContext({
      poolManager: ctx.poolManager,
      asset: ctx.agToken,
      vault: ctx.vault
    });
    return AegisDFFEngineLib.depositFullRangeUnlocked(
      slot, params.pid, engineCtx, params.agBudget, params.otherBudget
    );
  }

  function _handleEngineWithdraw(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (uint256 amount0, uint256 amount1) {
    AegisParams.EngineWithdrawParams memory params = AegisParams.decodeEngineWithdraw(data);
    AegisDFFEngineLib.EngineContext memory engineCtx = AegisDFFEngineLib.EngineContext({
      poolManager: ctx.poolManager,
      asset: ctx.agToken,
      vault: ctx.vault
    });
    return AegisDFFEngineLib.withdrawToUnlocked(slot, params.pid, engineCtx, params.liquidity, params.recipient);
  }

  /// @dev Completely removes all liquidity from a pool (called before pool removal)
  /// @notice Closes all Uniswap positions and withdraws engine shares if applicable
  function _handleDismantle(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private {
    AegisParams.DismantleParams memory params = AegisParams.decodeDismantle(data);
    
    // Sanity check: ensure we're dismantling the correct pool
    if (PoolId.unwrap(params.pid) != PoolId.unwrap(ctx.poolId)) {
      revert UnsupportedAction(AegisParams.Action.DismantlePositions);
    }

    // Close direct Uniswap positions (DFM/Spot pools, or tail positions for Engine)
    _closePosition(ctx, slot.posBase);
    _closePosition(ctx, slot.posLimit);

    // For engine pools, also withdraw all engine shares back to vault
    if (slot.variant == AegisTypes.HookVariant.Engine) {
      AegisDFFEngineLib.EngineContext memory engineCtx = AegisDFFEngineLib.EngineContext({
        poolManager: ctx.poolManager,
        asset: ctx.agToken,
        vault: ctx.vault
      });
      uint128 engineLiquidity = AegisDFFEngineLib.ownedLiquidity(slot, ctx.poolId, engineCtx);
      if (engineLiquidity > 0) {
        AegisDFFEngineLib.withdrawToUnlocked(slot, ctx.poolId, engineCtx, engineLiquidity, ctx.vault);
      }
    }

    // Reset baseline tracking (used for engine budget calculations)
    slot.baseline0 = 0;
    slot.baseline1 = 0;
    slot.baselineInitialized = false;
  }

  // ---------- Mint (Base + Limit) ----------

  struct MintResult {
    uint256 agSpent;
    uint128 baseLiquidity;
    uint128 limitLiquidity;
  }

  /// @dev Mints liquidity in custom base and/or limit ranges with a total AG budget
  /// @notice Allows arbitrary tick ranges for both positions (unlike seedPool which uses single range)
  /// @return result Contains base liquidity, limit liquidity, and total AG spent
  function _handleMint(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (MintResult memory result) {
    AegisParams.MintParams memory params = AegisParams.decodeMint(data);
    uint256 remainingBudget = params.agBudget;

    // Step 1: Mint base position if enabled and range is valid
    // Base position is typically the main/full-range position
    if (params.base.enabled && params.base.tickLower < params.base.tickUpper) {
      // _mintRange: burns old position (if exists), mints new position with AG budget
      uint256 spent = _mintRange(
        ctx, slot.posBase, params.base.tickLower, params.base.tickUpper, params.base.salt, remainingBudget
      );
      remainingBudget -= spent;
      
      // Update storage with new position info, reading actual liquidity from blockchain
      slot.posBase = AegisTypes.PositionInfo({
        tickLower: params.base.tickLower,
        tickUpper: params.base.tickUpper,
        liquidity: _currentLiquidity(
          ctx.poolManager, ctx.poolId, ctx.vault, params.base.tickLower, params.base.tickUpper, params.base.salt
        ),
        salt: params.base.salt
      });
      result.baseLiquidity = slot.posBase.liquidity;
      result.agSpent += spent;
    }

    // Step 2: Mint limit position with remaining budget (if any)
    // Limit position is typically a directional tail or concentrated range
    if (params.limit.enabled && params.limit.tickLower < params.limit.tickUpper && remainingBudget > 0) {
      uint256 spent = _mintRange(
        ctx, slot.posLimit, params.limit.tickLower, params.limit.tickUpper, params.limit.salt, remainingBudget
      );
      remainingBudget -= spent;
      
      // Update storage with new limit position
      slot.posLimit = AegisTypes.PositionInfo({
        tickLower: params.limit.tickLower,
        tickUpper: params.limit.tickUpper,
        liquidity: _currentLiquidity(
          ctx.poolManager, ctx.poolId, ctx.vault, params.limit.tickLower, params.limit.tickUpper, params.limit.salt
        ),
        salt: params.limit.salt
      });
      result.limitLiquidity = slot.posLimit.liquidity;
      result.agSpent += spent;
    }
  }

  /// @dev Ensures the Uniswap V4 pool is initialized before attempting to add liquidity
  /// @notice Uniswap pools must be initialized with a starting price before any liquidity can be added
  /// @param slot The pool's storage slot where we'll store the aligned tick
  /// @param ctx Callback context containing the pool manager and pool ID
  /// @param params Seed parameters which may contain an initial price (sqrtPriceX96IfNeeded)
  function _ensurePoolInitialized(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisParams.SeedParams memory params
  ) private {
    // Step 1: Check if the pool is already initialized
    // getSlot0 returns the pool's current state including:
    // - sqrtPriceX96: The current price in sqrt(price) * 2^96 format
    // - tick: The current tick corresponding to the price
    // If sqrtPriceX96 is 0, the pool has never been initialized
    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(ctx.poolManager, ctx.poolId);
    
    // Step 2: If pool is already initialized (has a price), nothing to do
    // Early return - pool is ready to accept liquidity
    if (sqrtPriceX96 != 0) return;

    // Step 3: Pool is uninitialized - we need to initialize it
    // Check if caller provided an initial price (sqrtPriceX96IfNeeded parameter)
    // If they didn't provide one (value is 0), we can't initialize - revert
    if (params.sqrtPriceX96IfNeeded == 0) revert PoolNotInitialized();
    
    // Step 4: Initialize the pool with the provided starting price
    // poolManager.initialize() sets the pool's initial price and returns the aligned tick
    // The aligned tick is adjusted to match the pool's tickSpacing
    // Example: If tickSpacing = 60 and price corresponds to tick 123, aligned might be 120
    int24 aligned = ctx.poolManager.initialize(ctx.poolKey, params.sqrtPriceX96IfNeeded);
    
    // Step 5: Store the aligned tick in our pool slot for future reference
    // This can be useful for understanding the exact tick the pool was initialized at
    slot.alignedTick = aligned;
  }

  function _supplySeedLiquidity(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisParams.SeedParams memory params,
    uint128 liquidity
  ) private returns (uint256 agSpent) {
    ModifyLiquidityParams memory modify = ModifyLiquidityParams({
      tickLower: params.tickLower,
      tickUpper: params.tickUpper,
      liquidityDelta: int256(uint256(liquidity)),
      salt: params.salt
    });

    (BalanceDelta delta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, modify, "");
    (uint256 paid0, uint256 paid1,,) = _settleDeltas(ctx, delta, ctx.vault, address(0));
    agSpent = ctx.agIsToken0 ? paid0 : paid1;
  }

  /// @dev Updates a position range: burns old position (if exists) and mints new one with AG budget
  /// @notice This is the workhorse function for updating both base and limit positions
  /// @param current The current position info (used to burn old position)
  /// @param tickLower New position's lower tick bound
  /// @param tickUpper New position's upper tick bound
  /// @param salt Position salt for identification
  /// @param agBudget Maximum AG tokens to spend
  /// @return agSpent Actual amount of AG tokens spent
  function _mintRange(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PositionInfo memory current,
    int24 tickLower,
    int24 tickUpper,
    bytes32 salt,
    uint256 agBudget
  ) private returns (uint256 agSpent) {
    // Early return if no budget provided
    if (agBudget == 0) return 0;

    // Step 1: Burn the old position if it has liquidity
    // This withdraws tokens back to the vault before minting new position
    if (current.liquidity > 0) {
      ModifyLiquidityParams memory burn = ModifyLiquidityParams({
        tickLower: current.tickLower,
        tickUpper: current.tickUpper,
        liquidityDelta: -int256(uint256(current.liquidity)), // Negative = burn
        salt: current.salt
      });
      (BalanceDelta burnDelta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, burn, "");
      // Settle: tokens from pool → vault
      _settleDeltas(ctx, burnDelta, ctx.vault, ctx.vault);
    }

    // Step 2: Calculate how much liquidity can be minted with the AG budget
    // Uses single-sided liquidity calculation (AG only)
    uint128 liquidity = _computeLiquidityForSingleSide(ctx, tickLower, tickUpper, agBudget);
    if (liquidity == 0) return 0;

    // Step 3: Mint the new position with calculated liquidity
    ModifyLiquidityParams memory add = ModifyLiquidityParams({
      tickLower: tickLower, 
      tickUpper: tickUpper, 
      liquidityDelta: int256(uint256(liquidity)), // Positive = mint
      salt: salt
    });
    (BalanceDelta delta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, add, "");
    
    // Step 4: Settle the mint - transfer tokens from vault to pool
    // positiveRecipient = address(0) means we're paying (negative delta)
    (uint256 paid0, uint256 paid1,,) = _settleDeltas(ctx, delta, ctx.vault, address(0));
    
    // Return the AG amount spent (which token is AG depends on pool ordering)
    agSpent = ctx.agIsToken0 ? paid0 : paid1;
  }

  // ---------- Collect ----------

  struct CollectResult {
    uint256 amountToken0;
    uint256 amountToken1;
  }

  /// @dev Collects fees for enabled ranges while leaving principal deployed.
  function _handleCollect(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (CollectResult memory result) {
    AegisParams.CollectParams memory params = AegisParams.decodeCollect(data);
    if (params.collectBase && slot.posBase.liquidity > 0) {
      (uint256 base0, uint256 base1) = _collectPosition(ctx, slot.posBase);
      result.amountToken0 += base0;
      result.amountToken1 += base1;
    }
    if (params.collectLimit && slot.posLimit.liquidity > 0) {
      (uint256 limit0, uint256 limit1) = _collectPosition(ctx, slot.posLimit);
      result.amountToken0 += limit0;
      result.amountToken1 += limit1;
    }
    params.recipient; // silence warning; distribution handled via withdraw flows
  }

  /// @dev Issues a zero-liquidity modification to collect fees for a position.
  function _collectPosition(AegisDFFUnlockExecutor.CallbackContext memory ctx, AegisTypes.PositionInfo memory pos)
    private
    returns (uint256 amountToken0, uint256 amountToken1)
  {
    ModifyLiquidityParams memory mods = ModifyLiquidityParams({
      tickLower: pos.tickLower, tickUpper: pos.tickUpper, liquidityDelta: 0, salt: pos.salt
    });
    (BalanceDelta delta, BalanceDelta fees) = ctx.poolManager.modifyLiquidity(ctx.poolKey, mods, "");
    (,, uint256 received0, uint256 received1) = _settleDeltas(ctx, delta + fees, ctx.vault, ctx.vault);
    amountToken0 = received0;
    amountToken1 = received1;
  }

  // ---------- Withdraw ----------

  struct WithdrawResult {
    uint256 amountAg;
    uint256 amountToken0;
    uint256 amountToken1;
  }

  struct Settlement {
    uint256 paid0;
    uint256 paid1;
    uint256 received0;
    uint256 received1;
  }

  struct DeltaAmounts {
    int128 amount0;
    int128 amount1;
  }

  struct RebalanceLocals {
    address token0; // cached token0 address for the active pool
    address token1; // cached token1 address for the active pool
    uint256 available0; // current vault balance of token0
    uint256 available1; // current vault balance of token1
    bool engineVariant; // true when the pool is backed by the engine hook
    bool keepBase; // true when we intend to keep the existing full-range position
    uint256 baseline0; // engine baseline for token0 (inventory regarded as committed)
    uint256 baseline1; // engine baseline for token1
    uint256 budget0; // spendable token0 that can be deployed during this rebalance
    uint256 budget1; // spendable token1 that can be deployed during this rebalance
    int24 spacing; // pool tick spacing
    int24 fullLower; // cached lower tick of the full-range position
    int24 fullUpper; // cached upper tick of the full-range position
    uint160 sqrtPriceX96; // current sqrt price from slot0
    uint160 sqrtLower; // sqrt price at fullLower
    uint160 sqrtUpper; // sqrt price at fullUpper
    int24 currentTick; // current tick from slot0
    uint128 existingBaseLiquidity; // liquidity currently deployed in full range
    bytes32 baseSalt; // salt used when minting/reusing the base position
    bool tailIsToken0; // whether the tail will deploy token0 (true) or token1 (false)
    uint256 tailAmount; // amount earmarked for the tail deployment
    int24 tailLower; // lower tick chosen for the tail
    int24 tailUpper; // upper tick chosen for the tail
    bool hasTail; // true once a tail range has been selected
  }

  /// @dev Burns the caller's proportional liquidity and either returns tokens in-kind or converts to AG.
  function _handleWithdraw(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (WithdrawResult memory result) {
    (AegisParams.WithdrawParams memory params, bool convertToAsset) = AegisParams.decodeWithdraw(data);
    if (params.shares == 0) return result;
    if (params.recipient == address(0)) revert InvalidRecipient();

    uint256 totalShares = IERC20(ctx.vault).totalSupply();
    if (totalShares == 0) revert ZeroShares();
    if (params.shares > totalShares) revert SharesExceedSupply();

    BalanceDelta totalDelta = BalanceDeltaLibrary.ZERO_DELTA;

    uint128 baseLiquidityToBurn =
      _proportionalLiquidity(slot.posBase.liquidity, params.shares, totalShares, convertToAsset);
    if (baseLiquidityToBurn > 0) {
      totalDelta = totalDelta + _burnPositionLiquidity(ctx, slot.posBase, baseLiquidityToBurn);
    }

    uint128 limitLiquidityToBurn =
      _proportionalLiquidity(slot.posLimit.liquidity, params.shares, totalShares, convertToAsset);
    if (limitLiquidityToBurn > 0) {
      totalDelta = totalDelta + _burnPositionLiquidity(ctx, slot.posLimit, limitLiquidityToBurn);
    }

    if (totalDelta == BalanceDeltaLibrary.ZERO_DELTA) {
      return result;
    }

    return _finalizeWithdraw(ctx, params, convertToAsset, totalDelta);
  }

  /// @dev Implements the full-range rebalance flow, redeploying base and optional tail positions.
  function _handleRebalance(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    bytes calldata data
  ) private returns (MintResult memory result) {
    AegisParams.RebalanceParams memory params = AegisParams.decodeRebalance(data);
    RebalanceLocals memory vars = _initRebalanceLocals(slot, ctx);

    if (params.base.enabled && slot.variant == AegisTypes.HookVariant.Engine
      && params.baseAgBudget == type(uint256).max
    ) {
      AegisDFFEngineLib.EngineContext memory engineCtxCheck = AegisDFFEngineLib.EngineContext({
        poolManager: ctx.poolManager,
        asset: ctx.agToken,
        vault: ctx.vault
      });
      uint128 engineBase = AegisDFFEngineLib.ownedLiquidity(slot, ctx.poolId, engineCtxCheck);
      if (engineBase > 0) {
        vars.keepBase = true;
        vars.existingBaseLiquidity = engineBase;
      }
    }

    if (!vars.keepBase) {
      _closePosition(ctx, slot.posBase);
      vars.existingBaseLiquidity = 0;
      if (!vars.engineVariant) {
        vars.baseSalt = params.base.salt;
      }
    }
    _closePosition(ctx, slot.posLimit);

    vars = _refreshAvailableAndBudgets(vars, ctx.vault);
    if (params.base.enabled) {
      (uint256 baseSpent, uint128 baseLiquidityMinted) = _mintBaseRange(ctx, slot, params, vars);
      result.agSpent += baseSpent;
      result.baseLiquidity = baseLiquidityMinted;
      vars = _refreshAvailableAndBudgets(vars, ctx.vault);
    } else {
      slot.posBase = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      result.baseLiquidity = 0;
    }

    if (params.limit.enabled) {
      (result.limitLiquidity, result.agSpent) = _mintTailIfNeeded(ctx, slot, params, vars, result.agSpent);
      vars = _refreshAvailableAndBudgets(vars, ctx.vault);
    } else {
      slot.posLimit = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      result.limitLiquidity = 0;
    }

    if (vars.engineVariant) {
      slot.baseline0 = vars.available0;
      slot.baseline1 = vars.available1;
      slot.baselineInitialized = true;
    }
  }

  function _mintBaseRange(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    AegisParams.RebalanceParams memory params,
    RebalanceLocals memory vars
  ) private returns (uint256 baseAgSpent, uint128 baseLiquidityMinted) {
    if (slot.variant == AegisTypes.HookVariant.Engine) {
      (uint256 agBudget, uint256 otherBudget) =
        _engineBaseBudgets(ctx, vars, params.baseAgBudget, vars.sqrtPriceX96);
      return _rebalanceEngineBase(ctx, slot, vars, agBudget, otherBudget);
    }
    return _rebalanceDfmBase(ctx, slot, params, vars);
  }

  function _rebalanceEngineBase(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    RebalanceLocals memory vars,
    uint256 agBudget,
    uint256 otherBudget
  ) private returns (uint256 agSpent, uint128 baseLiquidity) {
    AegisDFFEngineLib.EngineContext memory engineCtx = AegisDFFEngineLib.EngineContext({
      poolManager: ctx.poolManager,
      asset: ctx.agToken,
      vault: ctx.vault
    });

    if (vars.keepBase) {
      baseLiquidity = vars.existingBaseLiquidity;
      if (agBudget > 0 && otherBudget > 0) {
        (uint128 minted, uint256 spent) =
          AegisDFFEngineLib.depositFullRangeUnlocked(slot, ctx.poolId, engineCtx, agBudget, otherBudget);
        agSpent = spent;
        baseLiquidity += minted;
      }
      return (agSpent, baseLiquidity);
    }

    if (agBudget == 0 || otherBudget == 0) {
      slot.posBase = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      return (0, 0);
    }

    (uint128 mintedLiquidity, uint256 spent) =
      AegisDFFEngineLib.depositFullRangeUnlocked(slot, ctx.poolId, engineCtx, agBudget, otherBudget);
    agSpent = spent;
    baseLiquidity = mintedLiquidity;
    slot.posBase = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
    return (agSpent, baseLiquidity);
  }

  function _rebalanceDfmBase(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    AegisParams.RebalanceParams memory params,
    RebalanceLocals memory vars
  ) private returns (uint256 agSpent, uint128 baseLiquidity) {
    uint256 agAvailable = ctx.agIsToken0 ? vars.budget0 : vars.budget1;
    if (params.baseAgBudget > 0 && agAvailable > params.baseAgBudget) {
      agAvailable = params.baseAgBudget;
    }
    uint256 otherAvailable = ctx.agIsToken0 ? vars.budget1 : vars.budget0;
    (agAvailable, otherAvailable) =
      _scaleAgAndOtherBudgets(agAvailable, otherAvailable, vars.sqrtPriceX96, ctx.agIsToken0);

    bytes32 salt = vars.baseSalt;
    if (salt == bytes32(0)) {
      salt = params.base.salt;
    }

    if (vars.keepBase) {
      baseLiquidity = vars.existingBaseLiquidity;
      if (baseLiquidity == 0) {
        slot.posBase = AegisTypes.PositionInfo({ tickLower: vars.fullLower, tickUpper: vars.fullUpper, liquidity: 0, salt: salt });
        return (0, 0);
      }
      if (agAvailable > 0 && otherAvailable > 0) {
        uint256 amount0 = ctx.agIsToken0 ? agAvailable : otherAvailable;
        uint256 amount1 = ctx.agIsToken0 ? otherAvailable : agAvailable;
        uint128 additionalLiquidity =
          LiquidityAmounts.getLiquidityForAmounts(vars.sqrtPriceX96, vars.sqrtLower, vars.sqrtUpper, amount0, amount1);
        if (additionalLiquidity > 0) {
          uint256 spent = _supplyFullRangeLiquidity(ctx, additionalLiquidity, vars.fullLower, vars.fullUpper, salt);
          agSpent += spent;
          baseLiquidity += additionalLiquidity;
        }
      }
      slot.posBase = AegisTypes.PositionInfo({
        tickLower: vars.fullLower,
        tickUpper: vars.fullUpper,
        liquidity: baseLiquidity,
        salt: salt
      });
      return (agSpent, baseLiquidity);
    }

    if (agAvailable == 0 || otherAvailable == 0) {
      slot.posBase = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      return (0, 0);
    }

    uint256 amount0New = ctx.agIsToken0 ? agAvailable : otherAvailable;
    uint256 amount1New = ctx.agIsToken0 ? otherAvailable : agAvailable;
    uint128 liquidity =
      LiquidityAmounts.getLiquidityForAmounts(vars.sqrtPriceX96, vars.sqrtLower, vars.sqrtUpper, amount0New, amount1New);
    if (liquidity == 0) {
      slot.posBase = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      return (0, 0);
    }

    agSpent = _supplyFullRangeLiquidity(ctx, liquidity, vars.fullLower, vars.fullUpper, salt);
    slot.posBase = AegisTypes.PositionInfo({
      tickLower: vars.fullLower,
      tickUpper: vars.fullUpper,
      liquidity: liquidity,
      salt: salt
    });
    baseLiquidity = liquidity;
    return (agSpent, baseLiquidity);
  }

  function _mintTailIfNeeded(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    AegisParams.RebalanceParams memory params,
    RebalanceLocals memory vars,
    uint256 currentAgSpent
  ) private returns (uint128 limitLiquidity, uint256 totalAgSpent) {
    vars = _determineTail(ctx, vars);
    totalAgSpent = currentAgSpent;

    if (vars.hasTail && vars.tailAmount > 0) {
      uint256 tailSpent;
      (limitLiquidity, tailSpent) = _deployTailLiquidity(ctx, slot, params, vars);
      totalAgSpent += tailSpent;
    } else {
      slot.posLimit = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
    }
  }

  /// @dev Executes a straight swap via the PoolManager on behalf of the vault.
  function _handleSwap(
    AegisTypes.PoolSlot storage slot,
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisParams.SwapParams memory params
  ) private returns (BalanceDelta) {
    slot; // silence warning
    SwapParams memory swapParams = SwapParams({
      zeroForOne: params.zeroForOne,
      amountSpecified: int256(params.amountSpecified),
      sqrtPriceLimitX96: params.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
    });
    BalanceDelta delta = ctx.poolManager.swap(ctx.poolKey, swapParams, "");
    _settleDeltas(ctx, delta, params.payer, ctx.vault);
    return delta;
  }

  // ---------- Internal helpers ----------

  /// @dev Calculates liquidity using both AG and paired token balances (dual-sided)
  /// @notice Fallback when single-sided seeding returns 0 (price is in range)
  function _computeDualSidedSeedLiquidity(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisParams.SeedParams memory params
  ) private view returns (uint128) {
    address token0 = Currency.unwrap(ctx.currency0);
    address token1 = Currency.unwrap(ctx.currency1);

    // Check vault balances for both tokens
    uint256 agBalance = IERC20(ctx.agToken).balanceOf(ctx.vault);
    address otherToken = ctx.agIsToken0 ? token1 : token0;
    uint256 otherBalance = IERC20(otherToken).balanceOf(ctx.vault);
    if (agBalance == 0 || otherBalance == 0) return 0;

    // Cap AG usage to requested amount
    uint256 usableAg = _min(params.amountAg, agBalance);
    if (usableAg == 0) return 0;

    // Get current price (or use provided price if uninitialized)
    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(ctx.poolManager, ctx.poolId);
    if (sqrtPriceX96 == 0) {
      sqrtPriceX96 = params.sqrtPriceX96IfNeeded;
      if (sqrtPriceX96 == 0) return 0;
    }

    // Convert tick bounds to sqrt prices
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(params.tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(params.tickUpper);

    // Arrange budgets by token order (token0, token1)
    uint256 budget0 = ctx.agIsToken0 ? usableAg : otherBalance;
    uint256 budget1 = ctx.agIsToken0 ? otherBalance : usableAg;
    if (budget0 == 0 || budget1 == 0) return 0;

    // Calculate max liquidity given both token budgets and price range
    return LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtLower, sqrtUpper, budget0, budget1);
  }

  /// @dev Computes the liquidity minted when the vault contributes only the AG side of a price range.
  function _computeLiquidityForSingleSide(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    int24 tickLower,
    int24 tickUpper,
    uint256 amountAg
  ) private pure returns (uint128) {
    if (tickLower >= tickUpper) revert InvalidRange();
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
    if (ctx.agIsToken0) {
      return LiquidityAmounts.getLiquidityForAmount0(sqrtLower, sqrtUpper, amountAg);
    } else {
      return LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, amountAg);
    }
  }

  /// @dev Helper that wraps Uniswap math when contributing a single token to a range.
  function _liquidityForSingleToken(bool isToken0, int24 tickLower, int24 tickUpper, uint256 amount)
    private
    pure
    returns (uint128)
  {
    if (tickLower >= tickUpper) revert InvalidRange();
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
    return isToken0
      ? LiquidityAmounts.getLiquidityForAmount0(sqrtLower, sqrtUpper, amount)
      : LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, amount);
  }

  function _amount0ForLiquidity(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96, uint128 liquidity)
    private
    pure
    returns (uint256 amount0)
  {
    if (sqrtPriceAX96 > sqrtPriceBX96) (sqrtPriceAX96, sqrtPriceBX96) = (sqrtPriceBX96, sqrtPriceAX96);
    amount0 = FullMath.mulDiv(uint256(liquidity) << FixedPoint96.RESOLUTION, sqrtPriceBX96 - sqrtPriceAX96, sqrtPriceBX96);
    amount0 = amount0 / sqrtPriceAX96;
  }

  function _amount1ForLiquidity(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96, uint128 liquidity)
    private
    pure
    returns (uint256 amount1)
  {
    if (sqrtPriceAX96 > sqrtPriceBX96) (sqrtPriceAX96, sqrtPriceBX96) = (sqrtPriceBX96, sqrtPriceAX96);
    amount1 = FullMath.mulDiv(liquidity, sqrtPriceBX96 - sqrtPriceAX96, FixedPoint96.Q96);
  }

  /// @dev Burns an entire position and realises tokens back to the vault.
  function _closePosition(AegisDFFUnlockExecutor.CallbackContext memory ctx, AegisTypes.PositionInfo storage pos)
    private
    returns (uint256 amount0, uint256 amount1)
  {
    if (pos.liquidity == 0) return (0, 0);

    ModifyLiquidityParams memory burn = ModifyLiquidityParams({
      tickLower: pos.tickLower,
      tickUpper: pos.tickUpper,
      liquidityDelta: -int256(uint256(pos.liquidity)),
      salt: pos.salt
    });
    (BalanceDelta delta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, burn, "");
    (,, amount0, amount1) = _settleDeltas(ctx, delta, ctx.vault, ctx.vault);

    pos.tickLower = 0;
    pos.tickUpper = 0;
    pos.liquidity = 0;
    pos.salt = bytes32(0);
  }

  /// @dev Returns the min/max ticks that correspond to a full-range position aligned to spacing.
  function _fullRangeTicks(int24 spacing) private pure returns (int24 minTick, int24 maxTick) {
    minTick = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (minTick < TickMath.MIN_TICK) {
      minTick += spacing;
    }
    maxTick = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (maxTick > TickMath.MAX_TICK) {
      maxTick -= spacing;
    }
  }

  /// @dev Aligns a tick down to the nearest multiple of the pool spacing.
  function _alignTickDown(int24 tick, int24 spacing) private pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    if (tick >= 0) return tick - remainder;
    return tick - (remainder + spacing);
  }

  /// @dev Aligns a tick up to the nearest multiple of the pool spacing.
  function _alignTickUp(int24 tick, int24 spacing) private pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    if (tick >= 0) return tick + (spacing - remainder);
    return tick - remainder;
  }

  /// @dev Finds the first valid tick strictly above the provided tick.
  function _nextTickAbove(int24 tick, int24 spacing) private pure returns (int24) {
    int24 aligned = _alignTickUp(tick, spacing);
    if (aligned <= tick) aligned += spacing;
    if (aligned > TickMath.MAX_TICK) aligned = TickMath.MAX_TICK;
    return aligned;
  }

  /// @dev Finds the first valid tick strictly below the provided tick.
  function _nextTickBelow(int24 tick, int24 spacing) private pure returns (int24) {
    int24 aligned = _alignTickDown(tick, spacing);
    if (aligned >= tick) aligned -= spacing;
    if (aligned < TickMath.MIN_TICK) aligned = TickMath.MIN_TICK;
    return aligned;
  }

  /// @dev Small helper returning the min of two uint256 values.
  function _min(uint256 a, uint256 b) private pure returns (uint256) {
    return a < b ? a : b;
  }

  /// @dev Burns `liquidityToBurn` from a stored position and returns the resulting balance delta.
  function _burnPositionLiquidity(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PositionInfo storage pos,
    uint128 liquidityToBurn
  ) private returns (BalanceDelta totalDelta) {
    if (liquidityToBurn > pos.liquidity) {
      liquidityToBurn = pos.liquidity;
    }
    ModifyLiquidityParams memory burn = ModifyLiquidityParams({
      tickLower: pos.tickLower,
      tickUpper: pos.tickUpper,
      liquidityDelta: -int256(uint256(liquidityToBurn)),
      salt: pos.salt
    });
    (BalanceDelta delta, BalanceDelta fees) = ctx.poolManager.modifyLiquidity(ctx.poolKey, burn, "");
    totalDelta = delta + fees;
    unchecked {
      pos.liquidity -= liquidityToBurn;
    }
    if (pos.liquidity == 0) {
      pos.tickLower = 0;
      pos.tickUpper = 0;
      pos.salt = bytes32(0);
    }
  }

  /// @dev Calculates the proportional liquidity to withdraw given a share amount, rounding up if requested.
  function _proportionalLiquidity(uint128 liquidity, uint256 shares, uint256 totalShares, bool roundUp)
    private
    pure
    returns (uint128)
  {
    if (liquidity == 0 || shares == 0) return 0;
    Math.Rounding direction = roundUp ? Math.Rounding.Ceil : Math.Rounding.Floor;
    uint256 computed = Math.mulDiv(uint256(liquidity), shares, totalShares, direction);
    if (computed > liquidity) {
      computed = liquidity;
    }
    return uint128(computed);
  }

  /// @dev Swaps non-AG tokens for AG via the pool, returning the amount of AG received.
  function _swapNonAgForAg(AegisDFFUnlockExecutor.CallbackContext memory ctx, uint256 amountIn)
    private
    returns (uint256 agReceived)
  {
    if (amountIn == 0) return 0;
    bool zeroForOne = !ctx.agIsToken0;
    SwapParams memory swapParams = SwapParams({
      zeroForOne: zeroForOne,
      amountSpecified: -int256(amountIn),
      sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
    });
    BalanceDelta swapDelta = ctx.poolManager.swap(ctx.poolKey, swapParams, "");
    (,, uint256 received0, uint256 received1) = _settleDeltas(ctx, swapDelta, ctx.vault, ctx.vault);
    agReceived = ctx.agIsToken0 ? received0 : received1;
  }

  /// @dev Applies a BalanceDelta by either paying tokens to the pool or pulling them out to a recipient.
  function _settleDeltas(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    BalanceDelta delta,
    address payer,
    address positiveRecipient
  ) private returns (uint256 paid0, uint256 paid1, uint256 received0, uint256 received1) {
    DeltaAmounts memory amounts = DeltaAmounts({
      amount0: delta.amount0(),
      amount1: delta.amount1()
    });

    (paid0, received0) = _settleCurrency(ctx, ctx.currency0, amounts.amount0, payer, positiveRecipient, true);
    (paid1, received1) = _settleCurrency(ctx, ctx.currency1, amounts.amount1, payer, positiveRecipient, false);
  }

  /// @dev Helper to settle a single currency
  function _settleCurrency(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    Currency currency,
    int128 amount,
    address payer,
    address positiveRecipient,
    bool isToken0
  ) private returns (uint256 paid, uint256 received) {
    if (amount < 0) {
      paid = uint256(uint128(-amount));
      _pay(ctx, currency, payer, paid);
    } else if (amount > 0) {
      received = uint256(uint128(amount));
      if (positiveRecipient == address(0)) {
        ctx.poolManager.mint(ctx.vault, currency.toId(), received);
      } else {
        ctx.poolManager.take(currency, positiveRecipient, received);
      }
    }
  }

  /// @dev Moves tokens from `payer` into the PoolManager using permit2 and finalises settlement.
  function _pay(AegisDFFUnlockExecutor.CallbackContext memory ctx, Currency currency, address payer, uint256 amount)
    private
  {
    if (amount == 0) return;
    ctx.poolManager.sync(currency);
    if (currency.isAddressZero()) revert UnsupportedCurrency();
    if (amount > type(uint160).max) revert();
    ctx.permit2.transferFrom(payer, address(ctx.poolManager), uint160(amount), Currency.unwrap(currency));
    ctx.poolManager.settle();
  }

  /// @dev Reads the current on-chain liquidity for a position owned by the vault.
  function _currentLiquidity(
    IPoolManager poolManager,
    PoolId pid,
    address owner,
    int24 tickLower,
    int24 tickUpper,
    bytes32 salt
  ) private view returns (uint128) {
    bytes32 key = Position.calculatePositionKey(owner, tickLower, tickUpper, salt);
    return StateLibrary.getPositionLiquidity(poolManager, pid, key);
  }

  function _finalizeWithdraw(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisParams.WithdrawParams memory params,
    bool convertToAsset,
    BalanceDelta totalDelta
  ) private returns (WithdrawResult memory result) {
    address positiveRecipient = convertToAsset ? ctx.vault : params.recipient;
    Settlement memory settlement = _settleWithdraw(ctx, totalDelta, positiveRecipient);

    if (settlement.paid0 > 0 || settlement.paid1 > 0) revert InsufficientLiquidityBuilt();

    if (!convertToAsset) {
      return _buildInKindResult(ctx, settlement);
    }

    return _buildConvertedResult(ctx, settlement);
  }

  function _buildInKindResult(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    Settlement memory settlement
  ) private pure returns (WithdrawResult memory result) {
    result.amountToken0 = settlement.received0;
    result.amountToken1 = settlement.received1;
    result.amountAg = ctx.agIsToken0 ? settlement.received0 : settlement.received1;
  }

  function _buildConvertedResult(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    Settlement memory settlement
  ) private returns (WithdrawResult memory result) {
    uint256 agRealized = ctx.agIsToken0 ? settlement.received0 : settlement.received1;
    uint256 nonAgRealized = ctx.agIsToken0 ? settlement.received1 : settlement.received0;
    if (nonAgRealized > 0) {
      agRealized += _swapNonAgForAg(ctx, nonAgRealized);
    }
    result.amountAg = agRealized;
  }

  function _settleWithdraw(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    BalanceDelta totalDelta,
    address positiveRecipient
  ) private returns (Settlement memory settlement) {
    (settlement.paid0, settlement.paid1, settlement.received0, settlement.received1) =
      _settleDeltas(ctx, totalDelta, ctx.vault, positiveRecipient);
  }

  function _initRebalanceLocals(AegisTypes.PoolSlot storage slot, AegisDFFUnlockExecutor.CallbackContext memory ctx)
    private
    view
    returns (RebalanceLocals memory vars)
  {
    vars.token0 = Currency.unwrap(ctx.currency0); // cache token addresses for repeated access
    vars.token1 = Currency.unwrap(ctx.currency1);
    vars.available0 = IERC20(vars.token0).balanceOf(ctx.vault); // on-vault balances form the initial budgets
    vars.available1 = IERC20(vars.token1).balanceOf(ctx.vault);
    vars.engineVariant = slot.variant == AegisTypes.HookVariant.Engine;
    if (vars.engineVariant) {
      if (slot.baselineInitialized) {
        vars.baseline0 = slot.baseline0;
        vars.baseline1 = slot.baseline1;
      } else {
        vars.baseline0 = 0;
        vars.baseline1 = 0;
      }
      // For engine pools we treat everything resident in the vault as budget; later refreshes will
      // subtract the stored baseline before deploying new liquidity.
      vars.budget0 = vars.available0;
      vars.budget1 = vars.available1;
    } else {
      vars.baseline0 = 0;
      vars.baseline1 = 0;
      vars.budget0 = vars.available0;
      vars.budget1 = vars.available1;
    }
    vars.spacing = slot.key.tickSpacing;
    (vars.fullLower, vars.fullUpper) = _fullRangeTicks(vars.spacing);
    (vars.sqrtPriceX96, vars.currentTick,,) = StateLibrary.getSlot0(ctx.poolManager, ctx.poolId); // slot0 snapshot
    vars.sqrtLower = TickMath.getSqrtPriceAtTick(vars.fullLower); // precompute sqrt prices for range math
    vars.sqrtUpper = TickMath.getSqrtPriceAtTick(vars.fullUpper);
  }

  function _refreshAvailableAndBudgets(RebalanceLocals memory vars, address vault)
    private
    view
    returns (RebalanceLocals memory)
  {
    vars.available0 = IERC20(vars.token0).balanceOf(vault);
    vars.available1 = IERC20(vars.token1).balanceOf(vault);
    if (vars.engineVariant) {
      if (vars.keepBase) {
        vars.budget0 = _excess(vars.available0, vars.baseline0);
        vars.budget1 = _excess(vars.available1, vars.baseline1);
      } else {
        vars.budget0 = vars.available0;
        vars.budget1 = vars.available1;
      }
    } else {
      vars.budget0 = vars.available0;
      vars.budget1 = vars.available1;
    }
    return vars;
  }

  function _excess(uint256 value, uint256 baseline) private pure returns (uint256) {
    return value > baseline ? value - baseline : 0;
  }

  function _engineBaseBudgets(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    RebalanceLocals memory vars,
    uint256 baseAgBudget,
    uint160 sqrtPriceX96
  ) private pure returns (uint256 agBudget, uint256 otherBudget) {
    uint256 agAvailable = ctx.agIsToken0 ? vars.budget0 : vars.budget1;
    if (baseAgBudget > 0 && baseAgBudget != type(uint256).max && agAvailable > baseAgBudget) {
      agAvailable = baseAgBudget;
    }
    uint256 otherAvailable = ctx.agIsToken0 ? vars.budget1 : vars.budget0;
    (agBudget, otherBudget) = _scaleAgAndOtherBudgets(agAvailable, otherAvailable, sqrtPriceX96, ctx.agIsToken0);
  }

  function _scaleAgAndOtherBudgets(
    uint256 agBudget,
    uint256 otherAvailable,
    uint160 sqrtPriceX96,
    bool agIsToken0
  ) private pure returns (uint256 scaledAg, uint256 scaledOther) {
    if (agBudget == 0 || otherAvailable == 0) {
      return (0, 0);
    }
    uint256 priceX192 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), 1);
    uint256 q192 = uint256(1) << 192;
    if (priceX192 == 0) {
      scaledAg = agBudget <= otherAvailable ? agBudget : otherAvailable;
      scaledOther = scaledAg;
      return (scaledAg, scaledOther);
    }
    uint256 otherNeeded =
      agIsToken0 ? FullMath.mulDiv(agBudget, priceX192, q192) : FullMath.mulDiv(agBudget, q192, priceX192);
    if (otherNeeded == 0 && agBudget > 0) {
      otherNeeded = 1;
    }
    if (otherNeeded > otherAvailable) {
      scaledOther = otherAvailable;
      scaledAg = agIsToken0 ? FullMath.mulDiv(scaledOther, q192, priceX192) : FullMath.mulDiv(scaledOther, priceX192, q192);
      if (scaledAg == 0 && scaledOther > 0) {
        scaledAg = 1;
      }
      if (scaledAg > agBudget) {
        scaledAg = agBudget;
      }
      uint256 recomputedOther =
        agIsToken0 ? FullMath.mulDiv(scaledAg, priceX192, q192) : FullMath.mulDiv(scaledAg, q192, priceX192);
      if (recomputedOther > scaledOther) {
        scaledOther = recomputedOther;
      }
      if (scaledOther > otherAvailable) {
        scaledOther = otherAvailable;
      }
    } else {
      scaledAg = agBudget;
      scaledOther = otherNeeded;
    }
    return (scaledAg, scaledOther);
  }

  function _determineTail(AegisDFFUnlockExecutor.CallbackContext memory ctx, RebalanceLocals memory vars)
    private
    pure
    returns (RebalanceLocals memory)
  {
    if (vars.engineVariant) {
      uint256 agBudget = ctx.agIsToken0 ? vars.budget0 : vars.budget1;
      uint256 otherBudget = ctx.agIsToken0 ? vars.budget1 : vars.budget0;

      if (agBudget == 0 && otherBudget == 0) {
        vars.tailAmount = 0;
        vars.tailLower = 0;
        vars.tailUpper = 0;
        vars.hasTail = false;
        return vars;
      }

      if (agBudget >= otherBudget && agBudget > 0) {
        vars.tailIsToken0 = ctx.agIsToken0;
        vars.tailAmount = ctx.agIsToken0 ? vars.budget0 : vars.budget1;
        if (vars.tailIsToken0) {
          vars.tailLower = _nextTickAbove(vars.currentTick, vars.spacing);
          vars.tailUpper = vars.fullUpper;
        } else {
          vars.tailLower = vars.fullLower;
          vars.tailUpper = _nextTickBelow(vars.currentTick, vars.spacing);
        }
      } else if (otherBudget > 0) {
        vars.tailIsToken0 = !ctx.agIsToken0;
        vars.tailAmount = ctx.agIsToken0 ? vars.budget1 : vars.budget0;
        if (vars.tailIsToken0) {
          vars.tailLower = _nextTickAbove(vars.currentTick, vars.spacing);
          vars.tailUpper = vars.fullUpper;
        } else {
          vars.tailLower = vars.fullLower;
          vars.tailUpper = _nextTickBelow(vars.currentTick, vars.spacing);
        }
      } else {
        vars.tailAmount = 0;
        vars.tailLower = 0;
        vars.tailUpper = 0;
        vars.hasTail = false;
        return vars;
      }

      vars.hasTail = vars.tailAmount > 0 && vars.tailLower < vars.tailUpper;
      return vars;
    }

    if (vars.budget0 == 0 && vars.budget1 == 0) {
      vars.tailAmount = 0;
      vars.tailLower = 0;
      vars.tailUpper = 0;
      vars.hasTail = false;
      return vars;
    }

    if (ctx.agIsToken0) {
      if (vars.budget0 > 0) {
        vars.tailIsToken0 = true;
        vars.tailAmount = vars.budget0;
        vars.tailLower = _nextTickAbove(vars.currentTick, vars.spacing);
        vars.tailUpper = vars.fullUpper;
        vars.hasTail = vars.tailLower < vars.tailUpper;
      } else if (vars.budget1 > 0) {
        vars.tailIsToken0 = false;
        vars.tailAmount = vars.budget1;
        vars.tailLower = vars.fullLower;
        vars.tailUpper = _nextTickBelow(vars.currentTick, vars.spacing);
        vars.hasTail = vars.tailLower < vars.tailUpper;
      }
    } else {
      if (vars.budget1 > 0) {
        vars.tailIsToken0 = false;
        vars.tailAmount = vars.budget1;
        vars.tailLower = vars.fullLower;
        vars.tailUpper = _nextTickBelow(vars.currentTick, vars.spacing);
        vars.hasTail = vars.tailLower < vars.tailUpper;
      } else if (vars.budget0 > 0) {
        vars.tailIsToken0 = true;
        vars.tailAmount = vars.budget0;
        vars.tailLower = _nextTickAbove(vars.currentTick, vars.spacing);
        vars.tailUpper = vars.fullUpper;
        vars.hasTail = vars.tailLower < vars.tailUpper;
      }
    }

    return vars;
  }

  function _deployTailLiquidity(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    AegisParams.RebalanceParams memory params,
    RebalanceLocals memory vars
  ) private returns (uint128 tailLiquidity, uint256 agSpent) {
    tailLiquidity = _liquidityForSingleToken(vars.tailIsToken0, vars.tailLower, vars.tailUpper, vars.tailAmount);
    if (tailLiquidity == 0) {
      slot.posLimit = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      return (0, 0);
    }

    (uint128 liquidityGrossLower,) = StateLibrary.getTickLiquidity(ctx.poolManager, ctx.poolId, vars.tailLower);
    (uint128 liquidityGrossUpper,) = StateLibrary.getTickLiquidity(ctx.poolManager, ctx.poolId, vars.tailUpper);
    uint128 maxPerTick = Pool.tickSpacingToMaxLiquidityPerTick(vars.spacing);
    uint128 maxAddLower = liquidityGrossLower >= maxPerTick ? 0 : maxPerTick - liquidityGrossLower;
    uint128 maxAddUpper = liquidityGrossUpper >= maxPerTick ? 0 : maxPerTick - liquidityGrossUpper;
    uint128 maxAdd = maxAddLower < maxAddUpper ? maxAddLower : maxAddUpper;
    if (maxAdd == 0) {
      slot.posLimit = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
      return (0, 0);
    }
    if (tailLiquidity > maxAdd) {
      tailLiquidity = maxAdd;
      if (tailLiquidity == 0) {
        slot.posLimit = AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) });
        return (0, 0);
      }
    }

    ModifyLiquidityParams memory tailParams = ModifyLiquidityParams({
      tickLower: vars.tailLower,
      tickUpper: vars.tailUpper,
      liquidityDelta: int256(uint256(tailLiquidity)),
      salt: params.limit.salt
    });
    (BalanceDelta tailDelta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, tailParams, "");
    (uint256 paid0Tail, uint256 paid1Tail,,) = _settleDeltas(ctx, tailDelta, ctx.vault, address(0));
    agSpent = ctx.agIsToken0 ? paid0Tail : paid1Tail;
    slot.posLimit = AegisTypes.PositionInfo({
      tickLower: vars.tailLower, tickUpper: vars.tailUpper, liquidity: tailLiquidity, salt: params.limit.salt
    });
  }

  function _supplyFullRangeLiquidity(
    AegisDFFUnlockExecutor.CallbackContext memory ctx,
    uint128 liquidity,
    int24 tickLower,
    int24 tickUpper,
    bytes32 salt
  ) private returns (uint256 agSpent) {
    ModifyLiquidityParams memory baseParams = ModifyLiquidityParams({
      tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: int256(uint256(liquidity)), salt: salt
    });
    (BalanceDelta baseDelta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, baseParams, "");
    (uint256 paid0, uint256 paid1,,) = _settleDeltas(ctx, baseDelta, ctx.vault, address(0));
    agSpent = ctx.agIsToken0 ? paid0 : paid1;
  }
}
