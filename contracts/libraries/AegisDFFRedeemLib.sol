// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisDFFEngineLib } from "./AegisDFFEngineLib.sol";
import { AegisParams } from "./AegisParams.sol";
import { AegisUnlockHandler } from "./AegisUnlockHandler.sol";

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @notice Library for handling vault share redemption operations
/// @dev Supports both equal token distribution and conversion to AG asset
library AegisDFFRedeemLib {
  using SafeERC20 for IERC20;
  using CurrencyLibrary for Currency;

  /// @notice Context data needed for redemption operations
  /// @param agToken The address of the AG token (vault's underlying asset)
  /// @param supply Total supply of vault shares at redemption time
  /// @param receiver Address that receives the redeemed tokens
  /// @param owner Address that owns the shares being redeemed
  /// @param shares Number of shares being redeemed
  /// @param engineCtx Context for interacting with Engine hooks
  struct RedeemContext {
    address agToken;
    uint256 supply;
    address receiver;
    address owner;
    uint256 shares;
    AegisDFFEngineLib.EngineContext engineCtx;
  }

  /// @notice Redeems shares by withdrawing proportional liquidity and distributing tokens in-kind
  /// @dev Returns idle AG balance only, distributes other tokens directly to receiver
  /// @param ctx The redemption context with all necessary parameters
  /// @return idleAgClaimed Amount of idle AG tokens claimed from the vault balance (after 2.5% fee)
  function redeemFromPositions(RedeemContext memory ctx) external returns (uint256 idleAgClaimed) {
    if (ctx.receiver == address(0)) revert IAegisErrors.InvalidReceiver();
    if (ctx.shares == 0) revert IAegisErrors.ZeroShares();
    if (ctx.supply == 0) revert IAegisErrors.NoSharesOutstanding();
    if (ctx.shares > ctx.supply) revert IAegisErrors.RedeemExceedsSupply();

    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    IPoolManager manager = stor.poolManager;
    uint256 agBalanceBefore = IERC20(ctx.agToken).balanceOf(address(this));
    uint8 n = stor.poolCount;
    address[] memory idleTokens = new address[](n * 2);
    uint256 idleTokenCount;

    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;

      if (slot.variant == AegisTypes.HookVariant.Engine) {
        idleTokenCount = _redeemEngineEqual(slot, pid, ctx, idleTokens, idleTokenCount);
        continue;
      }

      idleTokenCount = _redeemSpotEqual(manager, slot, pid, ctx, idleTokens, idleTokenCount);
    }

    idleAgClaimed = Math.mulDiv(agBalanceBefore, ctx.shares, ctx.supply);
    // Apply 2.5% fee for redeemFromPositions: User receives 97.5% (975/1000), 2.5% stays in vault
    idleAgClaimed = (idleAgClaimed * 975) / 1000;

    address[] memory distributionsTokens = new address[](idleTokenCount);
    uint256[] memory distributions = new uint256[](idleTokenCount);
    for (uint256 j = 0; j < idleTokenCount; ++j) {
      address token = idleTokens[j];
      distributionsTokens[j] = token;
      uint256 balance = IERC20(token).balanceOf(address(this));
      if (balance == 0) continue;
      distributions[j] = Math.mulDiv(balance, ctx.shares, ctx.supply);
      // Apply 2.5% fee for redeemFromPositions: User receives 97.5% (975/1000), 2.5% stays in vault
      distributions[j] = (distributions[j] * 975) / 1000;
    }

    for (uint256 j = 0; j < idleTokenCount; ++j) {
      uint256 portion = distributions[j];
      if (portion == 0) continue;
      IERC20(distributionsTokens[j]).safeTransfer(ctx.receiver, portion);
    }

    emit RedeemIdleShare(ctx.owner, ctx.receiver, ctx.shares, idleAgClaimed);
  }

  /// @notice Redeems shares by withdrawing proportional liquidity and converting all tokens to AG
  /// @dev Swaps non-AG tokens for AG before returning to the vault for distribution
  /// @param ctx The redemption context with all necessary parameters
  /// @return agFromPools Total amount of AG tokens obtained from pool withdrawals and swaps (no fee)
  function redeemToAsset(RedeemContext memory ctx) external returns (uint256 agFromPools) {
    if (ctx.receiver == address(0)) revert IAegisErrors.InvalidReceiver();
    if (ctx.shares == 0) revert IAegisErrors.ZeroShares();
    if (ctx.supply == 0) revert IAegisErrors.NoSharesOutstanding();
    if (ctx.shares > ctx.supply) revert IAegisErrors.RedeemExceedsSupply();

    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    IPoolManager manager = stor.poolManager;
    uint8 n = stor.poolCount;
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;

      if (slot.variant == AegisTypes.HookVariant.Engine) {
        agFromPools += _redeemEngineToAsset(slot, pid, ctx);
        continue;
      }

      agFromPools += _redeemSpotToAsset(manager, slot, pid, ctx);
    }
  }

  /// @dev Redeems from a Spot/DFM pool by withdrawing tokens proportionally (equal distribution)
  /// @param manager The Uniswap V4 PoolManager
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The redemption context
  /// @param idleTokens Array tracking non-AG tokens for idle balance distribution
  /// @param idleTokenCount Current count of tracked idle tokens
  /// @return Updated idle token count after recording this pool's tokens
  function _redeemSpotEqual(
    IPoolManager manager,
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    RedeemContext memory ctx,
    address[] memory idleTokens,
    uint256 idleTokenCount
  ) private returns (uint256) {
    address token0 = Currency.unwrap(slot.key.currency0);
    address token1 = Currency.unwrap(slot.key.currency1);
    idleTokenCount = _recordIdleToken(token0, ctx.agToken, idleTokens, idleTokenCount);
    idleTokenCount = _recordIdleToken(token1, ctx.agToken, idleTokens, idleTokenCount);

    uint256 discountedShares = (ctx.shares * 95) / 100;

    bytes memory payload = AegisParams.encodeWithdrawEqual(
      AegisParams.WithdrawParams({ pid: pid, owner: ctx.owner, recipient: ctx.receiver, shares: discountedShares })
    );

    bytes memory response = manager.unlock(payload);
    AegisUnlockHandler.WithdrawResult memory decoded = abi.decode(response, (AegisUnlockHandler.WithdrawResult));

    emit RedeemFromPool(
      pid, ctx.owner, ctx.receiver, discountedShares, decoded.amountToken0, decoded.amountToken1, decoded.amountAg
    );
    return idleTokenCount;
  }

  /// @dev Redeems from a Spot/DFM pool by withdrawing and converting all tokens to AG
  /// @param manager The Uniswap V4 PoolManager
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The redemption context
  /// @return Amount of AG tokens obtained from this pool
  function _redeemSpotToAsset(
    IPoolManager manager,
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    RedeemContext memory ctx
  ) private returns (uint256) {
    bytes memory payload = AegisParams.encodeWithdrawToAsset(
      AegisParams.WithdrawParams({ pid: pid, owner: ctx.owner, recipient: address(this), shares: ctx.shares })
    );

    bytes memory response = manager.unlock(payload);
    AegisUnlockHandler.WithdrawResult memory decoded = abi.decode(response, (AegisUnlockHandler.WithdrawResult));

    emit RedeemedAegis(pid, ctx.owner, ctx.receiver, ctx.shares, decoded.amountAg);
    return decoded.amountAg;
  }

  /// @dev Redeems from an Engine pool by withdrawing tokens proportionally (equal distribution)
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The redemption context
  /// @param idleTokens Array tracking non-AG tokens for idle balance distribution
  /// @param idleTokenCount Current count of tracked idle tokens
  /// @return Updated idle token count after recording this pool's tokens
  function _redeemEngineEqual(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    RedeemContext memory ctx,
    address[] memory idleTokens,
    uint256 idleTokenCount
  ) private returns (uint256) {
    uint128 engineLiquidity = AegisDFFEngineLib.ownedLiquidity(slot, pid, ctx.engineCtx);
    if (engineLiquidity == 0) return idleTokenCount;
    uint128 liquidityToBurn = _scaleLiquidity(engineLiquidity, ctx.shares, ctx.supply, false);
    // Apply 2.5% fee for redeemFromPositions: User receives 97.5% (975/1000), 2.5% stays in vault
    if (liquidityToBurn > 0) {
      liquidityToBurn = uint128((uint256(liquidityToBurn) * 975) / 1000);
    }
    if (liquidityToBurn == 0) return idleTokenCount;

    (uint256 amount0, uint256 amount1) =
      AegisDFFEngineLib.withdrawTo(slot, pid, ctx.engineCtx, liquidityToBurn, ctx.receiver);

    address token0 = Currency.unwrap(slot.key.currency0);
    address token1 = Currency.unwrap(slot.key.currency1);
    bool agIsToken0 = token0 == ctx.agToken;
    uint256 agAmount = agIsToken0 ? amount0 : amount1;

    emit RedeemFromPool(pid, ctx.owner, ctx.receiver, ctx.shares, amount0, amount1, agAmount);

    idleTokenCount = _recordIdleToken(token0, ctx.agToken, idleTokens, idleTokenCount);
    idleTokenCount = _recordIdleToken(token1, ctx.agToken, idleTokens, idleTokenCount);
    return idleTokenCount;
  }

  /// @dev Redeems from an Engine pool by withdrawing and converting all tokens to AG
  /// @param slot The pool's storage slot
  /// @param pid The pool ID
  /// @param ctx The redemption context
  /// @return agCollected Total AG tokens obtained after withdrawing and swapping
  function _redeemEngineToAsset(AegisTypes.PoolSlot storage slot, PoolId pid, RedeemContext memory ctx)
    private
    returns (uint256 agCollected)
  {
    uint128 engineLiquidity = AegisDFFEngineLib.ownedLiquidity(slot, pid, ctx.engineCtx);
    if (engineLiquidity == 0) return 0;
    uint128 liquidityToBurn = _scaleLiquidity(engineLiquidity, ctx.shares, ctx.supply, false);
    if (liquidityToBurn == 0) return 0;

    (uint256 amount0, uint256 amount1) =
      AegisDFFEngineLib.withdrawTo(slot, pid, ctx.engineCtx, liquidityToBurn, address(this));

    bool agIsToken0 = Currency.unwrap(slot.key.currency0) == ctx.agToken;
    uint256 agPortion = agIsToken0 ? amount0 : amount1;
    uint256 nonAgPortion = agIsToken0 ? amount1 : amount0;
    agCollected = agPortion;
    if (nonAgPortion > 0) {
      agCollected += AegisDFFEngineLib.swapNonAgForAg(slot, pid, ctx.engineCtx, nonAgPortion);
    }

    emit RedeemedAegis(pid, ctx.owner, ctx.receiver, ctx.shares, agCollected);
    return agCollected;
  }

  /// @dev Records a non-AG token in the idle tokens array if not already seen
  /// @param token The token address to record
  /// @param agToken The AG token address (to skip recording)
  /// @param idleTokens Array of tracked idle token addresses
  /// @param idleTokenCount Current count of idle tokens
  /// @return Updated idle token count
  function _recordIdleToken(address token, address agToken, address[] memory idleTokens, uint256 idleTokenCount)
    private
    pure
    returns (uint256)
  {
    if (token == agToken) return idleTokenCount;
    if (_tokenSeen(idleTokens, idleTokenCount, token)) return idleTokenCount;
    idleTokens[idleTokenCount] = token;
    return idleTokenCount + 1;
  }

  /// @dev Checks if a token has already been recorded in the idle tokens array
  /// @param tokens Array of token addresses
  /// @param length Current length of valid entries in the array
  /// @param token The token address to check
  /// @return True if the token is already in the array, false otherwise
  function _tokenSeen(address[] memory tokens, uint256 length, address token) private pure returns (bool) {
    for (uint256 i = 0; i < length; ++i) {
      if (tokens[i] == token) return true;
    }
    return false;
  }

  /// @dev Calculates proportional liquidity amount based on share ratio
  /// @param liquidity Total liquidity available
  /// @param shares Number of shares being redeemed
  /// @param totalShares Total supply of shares
  /// @param roundUp Whether to round up (for asset conversion) or down (for equal distribution)
  /// @return Proportional liquidity amount, capped at available liquidity
  function _scaleLiquidity(uint128 liquidity, uint256 shares, uint256 totalShares, bool roundUp)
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

  event RedeemFromPool(
    PoolId indexed poolId,
    address indexed owner,
    address indexed receiver,
    uint256 sharesBurned,
    uint256 amountToken0,
    uint256 amountToken1,
    uint256 amountAg
  );
  event RedeemedAegis(
    PoolId indexed poolId, address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 amountAg
  );
  event RedeemIdleShare(address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 agAmount);

  function convertIdleNonAgToAg(RedeemContext memory ctx) external returns (uint256 agConverted) {
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    uint8 n = stor.poolCount;
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;
      if (slot.variant != AegisTypes.HookVariant.Engine) continue;

      bool agIsToken0 = Currency.unwrap(slot.key.currency0) == ctx.agToken;
      address otherToken = agIsToken0 ? Currency.unwrap(slot.key.currency1) : Currency.unwrap(slot.key.currency0);
      uint256 idleBalance = IERC20(otherToken).balanceOf(address(this));
      if (idleBalance == 0) continue;

      uint256 portion = Math.mulDiv(idleBalance, ctx.shares, ctx.supply);
      if (portion == 0) continue;

      agConverted += AegisDFFEngineLib.swapNonAgForAg(slot, pid, ctx.engineCtx, portion);
    }
  }
}

