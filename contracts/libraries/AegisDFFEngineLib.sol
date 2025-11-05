// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { AegisStateLibrary } from "@solo-labs/aegis-engine/contracts/libraries/ae/state/AegisStateLibrary.sol";
import { AegisTypes } from "./AegisTypes.sol";
// import { AegisParams } from "./AegisParams.sol";
import { IAegisErrors } from "../interfaces/IAegisErrors.sol";

/// @notice Library for interacting with Aegis Engine hook contracts
/// @dev Handles full-range liquidity deposits, withdrawals, and asset valuation for Engine pools
library AegisDFFEngineLib {
  using SafeERC20 for IERC20;
  using BalanceDeltaLibrary for BalanceDelta;
  using CurrencyLibrary for Currency;
  using PoolIdLibrary for PoolId;

  uint256 private constant MAX_ENGINE_SWAP_CHUNK = 1e22;

  /// @notice Context data needed for engine operations
  /// @param poolManager The Uniswap V4 PoolManager
  /// @param asset The AG token address
  /// @param vault The vault contract address
  struct EngineContext {
    IPoolManager poolManager;
    address asset;
    address vault;
  }

  /// @notice Local variables for deposit calculations
  /// @param engine The engine contract address
  /// @param token0 Pool token0 address
  /// @param token1 Pool token1 address
  /// @param agIsToken0 Whether AG is token0 in the pool
  /// @param agLimit Capped AG budget for deposit
  /// @param otherLimit Capped other token budget for deposit
  /// @param sqrtLower Sqrt price at minimum tick
  /// @param sqrtUpper Sqrt price at maximum tick
  struct DepositLocals {
    address engine;
    address token0;
    address token1;
    bool agIsToken0;
    uint256 agLimit;
    uint256 otherLimit;
    uint160 sqrtLower;
    uint160 sqrtUpper;
  }

  /// @notice Returns the vault's share balance and total shares for an engine pool
  /// @param slot The pool's storage slot
  /// @param pid The pool ID (used as share ID in engine)
  /// @param owner The share owner address
  /// @return shareBalance Number of shares owned
  /// @return totalShares Total supply of shares
  function shareInfo(AegisTypes.PoolSlot storage slot, PoolId pid, address owner)
    internal
    view
    returns (uint256 shareBalance, uint256 totalShares)
  {
    address engineAddr = slot.engine;
    if (engineAddr == address(0)) revert IAegisErrors.EngineNotConfigured();
    IAegisEngine engine = IAegisEngine(engineAddr);
    uint256 shareId = uint256(PoolId.unwrap(pid));
    shareBalance = engine.balanceOf(owner, shareId);
    totalShares = AegisStateLibrary.getTotalSupply(IAegisEngine(engineAddr), shareId);
  }

  /// @notice Returns the total liquidity in the engine's full-range position
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The engine context
  /// @return liquidity Total liquidity in the engine position
  function totalLiquidity(AegisTypes.PoolSlot storage slot, PoolId pid, EngineContext memory ctx)
    internal
    view
    returns (uint128 liquidity)
  {
    address engineAddr = slot.engine;
    if (engineAddr == address(0)) return 0;
    (liquidity,,) =
      StateLibrary.getPositionInfo(ctx.poolManager, pid, engineAddr, TickMath.MIN_TICK, TickMath.MAX_TICK, bytes32(0));
  }

  /// @notice Returns the vault's proportional share of the engine's total liquidity
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The engine context
  /// @return Liquidity amount owned by the vault based on share proportion
  function ownedLiquidity(AegisTypes.PoolSlot storage slot, PoolId pid, EngineContext memory ctx)
    internal
    view
    returns (uint128)
  {
    (uint256 shareBalance, uint256 totalShares) = shareInfo(slot, pid, ctx.vault);
    if (shareBalance == 0 || totalShares == 0) return 0;
    uint128 liquidity = totalLiquidity(slot, pid, ctx);
    if (liquidity == 0) return 0;
    return uint128(FullMath.mulDiv(liquidity, shareBalance, totalShares));
  }

  // TODO: Remove AegisParams dependency
  // /// @notice Deposits tokens to the engine's full-range position via unlock callback
  // /// @param slot The pool's storage slot
  // /// @param pid The pool ID
  // /// @param ctx The engine context
  // /// @param agBudget Maximum AG tokens to spend
  // /// @param otherBudget Maximum other token to spend
  // /// @return liquidityMinted Amount of liquidity minted
  // /// @return agSpent Amount of AG tokens spent
  // function depositFullRange(
  //   AegisTypes.PoolSlot storage slot,
  //   PoolId pid,
  //   EngineContext memory ctx,
  //   uint256 agBudget,
  //   uint256 otherBudget
  // ) internal returns (uint128 liquidityMinted, uint256 agSpent) {
  //   bytes memory payload = AegisParams.encodeEngineDeposit(
  //     AegisParams.EngineDepositParams({ pid: pid, agBudget: agBudget, otherBudget: otherBudget })
  //   );
  //   bytes memory response = ctx.poolManager.unlock(payload);
  //   (liquidityMinted, agSpent) = abi.decode(response, (uint128, uint256));
  //   return (liquidityMinted, agSpent);
  // }

  /// @notice Deposits tokens to the engine's full-range position within an unlock context
  /// @dev Called from within unlock callback, handles actual deposit logic
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The engine context
  /// @param agBudget Maximum AG tokens to spend
  /// @param otherBudget Maximum other token to spend
  /// @return liquidityMinted Amount of liquidity minted
  /// @return agSpent Amount of AG tokens spent
  function depositFullRangeUnlocked(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineContext memory ctx,
    uint256 agBudget,
    uint256 otherBudget
  ) internal returns (uint128 liquidityMinted, uint256 agSpent) {
    DepositLocals memory vars;
    (vars, liquidityMinted) = _prepareDeposit(slot, pid, ctx, agBudget, otherBudget);
    // If pricing or budgets make the deposit a no-op we exit early but keep the hook state untouched.
    if (liquidityMinted == 0) return (0, 0);

    (uint256 spent0, uint256 spent1) = _applyEngineDeposit(slot, pid, ctx, liquidityMinted, vars.engine);

    _validateSpend(vars, spent0, spent1);
    _settlePostDeposit(ctx.poolManager, slot.key, vars.engine, spent0, spent1);

    agSpent = vars.agIsToken0 ? spent0 : spent1;
  }

  // TODO: Remove AegisParams dependency
  // /// @notice Withdraws liquidity from the engine and transfers tokens to recipient
  // /// @param slot The pool's storage slot
  // /// @param pid The pool ID
  // /// @param ctx The engine context
  // /// @param liquidity Amount of liquidity to withdraw
  // /// @param recipient Address to receive the withdrawn tokens
  // /// @return amount0 Amount of token0 withdrawn
  // /// @return amount1 Amount of token1 withdrawn
  // function withdrawTo(
  //   AegisTypes.PoolSlot storage slot,
  //   PoolId pid,
  //   EngineContext memory ctx,
  //   uint128 liquidity,
  //   address recipient
  // ) internal returns (uint256 amount0, uint256 amount1) {
  //   bytes memory payload = AegisParams.encodeEngineWithdraw(
  //     AegisParams.EngineWithdrawParams({ pid: pid, liquidity: liquidity, recipient: recipient })
  //   );
  //   bytes memory response = ctx.poolManager.unlock(payload);
  //   return abi.decode(response, (uint256, uint256));
  // }

  // TODO: Remove AegisParams dependency
  // /// @notice Swaps non-AG tokens for AG tokens in the pool
  // /// @param slot The pool's storage slot
  // /// @param pid The pool ID
  // /// @param ctx The engine context
  // /// @param amountIn Amount of non-AG tokens to swap
  // /// @return agReceived Amount of AG tokens received from the swap
  // function swapNonAgForAg(AegisTypes.PoolSlot storage slot, PoolId pid, EngineContext memory ctx, uint256 amountIn)
  //   internal
  //   returns (uint256 agReceived)
  // {
  //   if (amountIn == 0) return 0;
  //   uint256 remaining = amountIn;
  //   bool agIsToken0 = Currency.unwrap(slot.key.currency0) == ctx.asset;
  //   bool zeroForOne = !agIsToken0;
  //   while (remaining > 0) {
  //     uint256 chunk = remaining > MAX_ENGINE_SWAP_CHUNK ? MAX_ENGINE_SWAP_CHUNK : remaining;
  //     int256 signedAmount = -int256(int256(chunk));
  //     bytes memory payload = AegisParams.encodeSwap(
  //       AegisParams.SwapParams({
  //         pid: pid,
  //         zeroForOne: zeroForOne,
  //         amountSpecified: uint256(signedAmount),
  //         amountOutMinimum: 0,
  //         payer: ctx.vault
  //       })
  //     );
  //     bytes memory response = ctx.poolManager.unlock(payload);
  //     BalanceDelta delta = abi.decode(response, (BalanceDelta));
  //     int128 amt0 = delta.amount0();
  //     int128 amt1 = delta.amount1();
  //     if (agIsToken0) {
  //       agReceived += amt0 > 0 ? uint256(uint128(amt0)) : 0;
  //       uint256 spent = amt1 < 0 ? uint256(uint128(-amt1)) : 0;
  //       remaining = spent >= remaining ? 0 : remaining - spent;
  //     } else {
  //       agReceived += amt1 > 0 ? uint256(uint128(amt1)) : 0;
  //       uint256 spent = amt0 < 0 ? uint256(uint128(-amt0)) : 0;
  //       remaining = spent >= remaining ? 0 : remaining - spent;
  //     }
  //   }
  // }

  /// @notice Calculates the AG-denominated value of the vault's position in an engine pool
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The engine context
  /// @param sqrtPriceX96 Current sqrt price
  /// @param priceX192 Current price in Q192 format
  /// @param agIsToken0 Whether AG is token0 in the pool
  /// @return Total AG value of liquidity plus idle tokens in engine
  function assetValue(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineContext memory ctx,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0
  ) internal view returns (uint256) {
    (uint256 shareBalance, uint256 totalShares) = shareInfo(slot, pid, ctx.vault);
    if (shareBalance == 0 || totalShares == 0) return 0;

    uint256 liquidityValue =
      _liquidityValue(slot, pid, ctx, sqrtPriceX96, priceX192, agIsToken0, shareBalance, totalShares);
    uint256 idleValue = _idleValue(slot, priceX192, agIsToken0, shareBalance, totalShares);
    return liquidityValue + idleValue;
  }

  /// @dev Calculates the AG value of the vault's proportional liquidity in the engine
  function _liquidityValue(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineContext memory ctx,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0,
    uint256 shareBalance,
    uint256 totalShares
  ) private view returns (uint256 agValue) {
    uint128 totalLiq = totalLiquidity(slot, pid, ctx);
    if (totalLiq == 0) return 0;

    uint256 ownedLiq = FullMath.mulDiv(totalLiq, shareBalance, totalShares);
    if (ownedLiq == 0) return 0;

    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(TickMath.MIN_TICK);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(TickMath.MAX_TICK);
    (uint256 amount0, uint256 amount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, uint128(ownedLiq));
    return _tokenPairToAg(amount0, amount1, priceX192, agIsToken0);
  }

  /// @dev Calculates the AG value of the vault's proportional share of idle tokens in the engine
  function _idleValue(
    AegisTypes.PoolSlot storage slot,
    uint256 priceX192,
    bool agIsToken0,
    uint256 shareBalance,
    uint256 totalShares
  ) private view returns (uint256 agValue) {
    address token0 = Currency.unwrap(slot.key.currency0);
    uint256 idle0 = IERC20(token0).balanceOf(slot.engine);
    if (idle0 != 0) {
      idle0 = FullMath.mulDiv(idle0, shareBalance, totalShares);
    }

    address token1 = Currency.unwrap(slot.key.currency1);
    uint256 idle1 = IERC20(token1).balanceOf(slot.engine);
    if (idle1 != 0) {
      idle1 = FullMath.mulDiv(idle1, shareBalance, totalShares);
    }

    if (idle0 == 0 && idle1 == 0) return 0;
    return _tokenPairToAg(idle0, idle1, priceX192, agIsToken0);
  }

  /// @dev Converts negative balance delta to positive spent amount
  function _spent(int128 value) private pure returns (uint256) {
    return value < 0 ? uint256(uint128(uint128(-value))) : 0;
  }

  /// @dev Caps budget to available balance, treating max uint256 as unlimited
  function _capBudget(uint256 budget, uint256 balance) private pure returns (uint256) {
    if (budget == type(uint256).max) return balance;
    return budget < balance ? budget : balance;
  }

  /// @dev Prepares deposit parameters and calculates liquidity to mint based on available budgets
  function _prepareDeposit(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineContext memory ctx,
    uint256 agBudget,
    uint256 otherBudget
  ) private view returns (DepositLocals memory vars, uint128 liquidityMinted) {
    vars.engine = slot.engine;
    if (vars.engine == address(0)) revert IAegisErrors.EngineNotConfigured();

    vars.token0 = Currency.unwrap(slot.key.currency0);
    vars.token1 = Currency.unwrap(slot.key.currency1);
    vars.agIsToken0 = vars.token0 == ctx.asset;
    address otherToken = vars.agIsToken0 ? vars.token1 : vars.token0;

    vars.agLimit = _capBudget(agBudget, IERC20(ctx.asset).balanceOf(ctx.vault));
    vars.otherLimit = _capBudget(otherBudget, IERC20(otherToken).balanceOf(ctx.vault));
    if (vars.agLimit == 0 || vars.otherLimit == 0) return (vars, 0);

    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(ctx.poolManager, pid);
    if (sqrtPriceX96 == 0) revert IAegisErrors.EngineLiquidityUnavailable();

    vars.sqrtLower = TickMath.getSqrtPriceAtTick(TickMath.MIN_TICK);
    vars.sqrtUpper = TickMath.getSqrtPriceAtTick(TickMath.MAX_TICK);

    // Apply the Uniswap u128 liquidity bound to each token budget.
    uint128 agBudgetUint = _capToUint128(vars.agLimit);
    uint128 otherBudgetUint = _capToUint128(vars.otherLimit);
    // Liquidity is constrained by the scarcer side; start with the smaller capped budget.
    uint128 candidate = agBudgetUint < otherBudgetUint ? agBudgetUint : otherBudgetUint;
    if (candidate == 0) {
      return (vars, 0);
    }

    // Uniswap v4 stores liquidity on tick boundaries as uint128s. Prevent overflow by capping the mint.
    (uint128 liquidityGrossLower,) = StateLibrary.getTickLiquidity(ctx.poolManager, pid, TickMath.MIN_TICK);
    (uint128 liquidityGrossUpper,) = StateLibrary.getTickLiquidity(ctx.poolManager, pid, TickMath.MAX_TICK);
    uint128 maxAddLower = type(uint128).max - liquidityGrossLower;
    uint128 maxAddUpper = type(uint128).max - liquidityGrossUpper;
    // Clamp to whichever side hits the uint128 ceiling first.
    uint128 maxAdd = maxAddLower < maxAddUpper ? maxAddLower : maxAddUpper;
    if (maxAdd == 0) {
      return (vars, 0);
    }
    if (candidate > maxAdd) {
      candidate = maxAdd;
    }
    liquidityMinted = candidate;
  }

  /// @dev Calls the engine to deposit liquidity and returns token amounts spent
  function withdrawToUnlocked(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineContext memory ctx,
    uint128 liquidity,
    address recipient
  ) internal returns (uint256 amount0, uint256 amount1) {
    if (liquidity == 0) return (0, 0);
    if (slot.engine == address(0)) revert IAegisErrors.EngineNotConfigured();

    IAegisEngine engine = IAegisEngine(slot.engine);
    BalanceDelta delta;
    (, delta) = engine.modifyLiquidity(pid, -int128(int256(uint256(liquidity))), ctx.vault);
    int128 delta0 = delta.amount0();
    int128 delta1 = delta.amount1();
    if (delta0 < 0 || delta1 < 0) revert IAegisErrors.EngineLiquidityUnavailable();

    if (delta0 > 0) {
      amount0 = engine.flushPositiveDelta(slot.key.currency0, recipient);
    }
    if (delta1 > 0) {
      amount1 = engine.flushPositiveDelta(slot.key.currency1, recipient);
    }
  }

  function _applyEngineDeposit(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineContext memory ctx,
    uint128 liquidityMinted,
    address engineAddr
  ) private returns (uint256 spent0, uint256 spent1) {
    IAegisEngine engine = IAegisEngine(engineAddr);
    BalanceDelta delta;
    (, delta) = engine.modifyLiquidity(pid, int128(int256(uint256(liquidityMinted))), ctx.vault);

    spent0 = _spent(delta.amount0());
    spent1 = _spent(delta.amount1());
  }

  /// @dev Validates that token amounts spent do not exceed budgets
  function _validateSpend(DepositLocals memory vars, uint256 spent0, uint256 spent1) private view {
    uint256 tolerance0 = _tokenUnit(vars.token0);
    uint256 tolerance1 = _tokenUnit(vars.token1);

    if (vars.agIsToken0) {
      if (spent0 > vars.agLimit + tolerance0 || spent1 > vars.otherLimit + tolerance1) {
        revert IAegisErrors.EngineLiquidityUnavailable();
      }
    } else {
      if (spent1 > vars.agLimit + tolerance1 || spent0 > vars.otherLimit + tolerance0) {
        revert IAegisErrors.EngineLiquidityUnavailable();
      }
    }
  }

  /// @dev Settles token debts with the PoolManager after engine deposit
  function _settlePostDeposit(
    IPoolManager poolManager,
    PoolKey memory key,
    address engineAddr,
    uint256 spent0,
    uint256 spent1
  ) private {
    if (spent0 > 0) _settleEngineDelta(poolManager, key.currency0, spent0, engineAddr);
    if (spent1 > 0) _settleEngineDelta(poolManager, key.currency1, spent1, engineAddr);
  }

  /// @dev Settles a single currency delta by transferring tokens to PoolManager
  function _settleEngineDelta(IPoolManager poolManager, Currency currency, uint256 amount, address engineAddr) private {
    if (amount == 0) return;
    address token = Currency.unwrap(currency);
    poolManager.sync(currency);
    if (token == address(0)) revert IAegisErrors.UnsupportedCurrency();
    IERC20(token).safeTransfer(address(poolManager), amount);
    poolManager.settleFor(engineAddr);
  }

  function _tokenUnit(address token) private view returns (uint256) {
    if (token == address(0)) {
      return 1e18;
    }

    try IERC20Metadata(token).decimals() returns (uint8 decimals) {
      unchecked {
        if (decimals >= 77) {
          return type(uint256).max;
        }
        return 10 ** uint256(decimals);
      }
    } catch {
      return 1e18;
    }
  }

  /// @dev Caps a uint256 value to uint128 max
  function _capToUint128(uint256 value) private pure returns (uint128) {
    return value > type(uint128).max ? type(uint128).max : uint128(value);
  }

  /// @dev Converts a token pair balance to AG value using the pool price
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
}
