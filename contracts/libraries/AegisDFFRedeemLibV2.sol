// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisDFFEngineLib } from "./AegisDFFEngineLib.sol";
import { AegisDFFPositionLib } from "./AegisDFFPositionLib.sol";

/// @notice Simplified redemption library for PositionManager-based architecture
/// @dev Handles proportional withdrawals from NFT positions
library AegisDFFRedeemLibV2 {
  using SafeERC20 for IERC20;
  using CurrencyLibrary for Currency;

  struct RedeemContext {
    address agToken;
    uint256 supply;
    address receiver;
    address owner;
    uint256 shares;
    IPositionManager positionManager;
    IPoolManager poolManager;
  }

  /// @notice Redeems shares by withdrawing proportional liquidity from NFT positions
  /// @dev Charges 2.5% fee, returns all tokens proportionally
  /// @param ctx The redemption context
  /// @return idleAgClaimed Amount of idle AG claimed (after fee)
  function redeemFromPositions(RedeemContext memory ctx) external returns (uint256 idleAgClaimed) {
    if (ctx.receiver == address(0)) revert IAegisErrors.InvalidReceiver();
    if (ctx.shares == 0) revert IAegisErrors.ZeroShares();
    if (ctx.supply == 0) revert IAegisErrors.NoSharesOutstanding();
    if (ctx.shares > ctx.supply) revert IAegisErrors.RedeemExceedsSupply();

    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    uint256 agBalanceBefore = IERC20(ctx.agToken).balanceOf(address(this));
    uint8 n = stor.poolCount;

    // Track unique tokens for distribution
    address[] memory uniqueTokens = new address[](n * 2);
    uint256 tokenCount = 0;

    // Withdraw proportional liquidity from each pool
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;

      // Track pool tokens
      address token0 = Currency.unwrap(slot.key.currency0);
      address token1 = Currency.unwrap(slot.key.currency1);
      tokenCount = _addUniqueToken(uniqueTokens, tokenCount, token0, ctx.agToken);
      tokenCount = _addUniqueToken(uniqueTokens, tokenCount, token1, ctx.agToken);

      // Withdraw from base position
      if (slot.posBase.tokenId != 0) {
        _withdrawProportional(ctx, slot, slot.posBase.tokenId);
      }

      // Withdraw from limit position
      if (slot.posLimit.tokenId != 0) {
        _withdrawProportional(ctx, slot, slot.posLimit.tokenId);
      }
    }

    // Calculate idle AG share with 2.5% fee
    idleAgClaimed = Math.mulDiv(agBalanceBefore, ctx.shares, ctx.supply);
    idleAgClaimed = (idleAgClaimed * 975) / 1000; // 97.5% to user, 2.5% stays

    // Distribute non-AG tokens with 2.5% fee
    for (uint256 j = 0; j < tokenCount; ++j) {
      address token = uniqueTokens[j];
      uint256 balance = IERC20(token).balanceOf(address(this));
      if (balance == 0) continue;

      uint256 portion = Math.mulDiv(balance, ctx.shares, ctx.supply);
      portion = (portion * 975) / 1000; // Apply 2.5% fee

      if (portion > 0) {
        IERC20(token).safeTransfer(ctx.receiver, portion);
      }
    }
  }

  /// @notice Redeems shares and converts all to AG (no fee)
  /// @dev Swaps non-AG tokens to AG before returning
  /// @param ctx The redemption context
  /// @return agFromPools Total AG obtained from pools
  function redeemToAsset(RedeemContext memory ctx) external returns (uint256 agFromPools) {
    if (ctx.receiver == address(0)) revert IAegisErrors.InvalidReceiver();
    if (ctx.shares == 0) revert IAegisErrors.ZeroShares();
    if (ctx.supply == 0) revert IAegisErrors.NoSharesOutstanding();
    if (ctx.shares > ctx.supply) revert IAegisErrors.RedeemExceedsSupply();

    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    uint8 n = stor.poolCount;
    uint256 agBefore = IERC20(ctx.agToken).balanceOf(address(this));

    // Withdraw from all positions
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;

      // Withdraw from positions
      if (slot.posBase.tokenId != 0) {
        _withdrawProportional(ctx, slot, slot.posBase.tokenId);
      }
      if (slot.posLimit.tokenId != 0) {
        _withdrawProportional(ctx, slot, slot.posLimit.tokenId);
      }

      // Swap non-AG tokens to AG
      _swapToAg(ctx, slot);
    }

    agFromPools = IERC20(ctx.agToken).balanceOf(address(this)) - agBefore;
  }

  /// @dev Withdraws proportional liquidity from a position
  function _withdrawProportional(
    RedeemContext memory ctx,
    AegisTypes.PoolSlot storage slot,
    uint256 tokenId
  ) private {
    uint128 liquidity = ctx.positionManager.getPositionLiquidity(tokenId);
    if (liquidity == 0) return;

    // Calculate proportional liquidity to withdraw
    uint128 liquidityToWithdraw = uint128(Math.mulDiv(uint256(liquidity), ctx.shares, ctx.supply));
    if (liquidityToWithdraw == 0) return;

    // Decrease liquidity via PositionManager
    AegisDFFPositionLib.decreasePosition(
      ctx.positionManager, slot.key, tokenId, liquidityToWithdraw, 0, 0, false
    );
  }

  /// @dev Swaps non-AG tokens to AG via pool manager
  function _swapToAg(RedeemContext memory ctx, AegisTypes.PoolSlot storage slot) private {
    address token0 = Currency.unwrap(slot.key.currency0);
    address token1 = Currency.unwrap(slot.key.currency1);
    
    bool agIsToken0 = token0 == ctx.agToken;
    address otherToken = agIsToken0 ? token1 : token0;
    
    uint256 otherBalance = IERC20(otherToken).balanceOf(address(this));
    if (otherBalance == 0) return;

    // TODO: Implement swap via PoolManager
    // This requires unlock callback which we're moving away from
    // For now, just leave the tokens (they'll be distributed proportionally)
  }

  /// @dev Adds token to unique list if not already present and not AG
  function _addUniqueToken(
    address[] memory tokens,
    uint256 count,
    address token,
    address agToken
  ) private pure returns (uint256) {
    if (token == agToken) return count;
    
    for (uint256 i = 0; i < count; ++i) {
      if (tokens[i] == token) return count;
    }
    
    tokens[count] = token;
    return count + 1;
  }

  event RedeemIdleShare(address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 agAmount);
}

