// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";

import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { AegisRouterActions } from "@solo-labs/aegis-engine/contracts/libraries/router/AegisRouterActions.sol";
import { AegisStateLibrary } from "@solo-labs/aegis-engine/contracts/libraries/ae/state/AegisStateLibrary.sol";

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IUniversalRouter } from "../interfaces/external/IUniversalRouter.sol";
import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { PoolRegistry } from "./PoolRegistry.sol";
import { AegisDFFPositionLib } from "./AegisDFFPositionLib.sol";

/// @notice Redemption library for withdrawing liquidity and performing proportional redemptions
library AegisDFFRedeemLib {
  using SafeERC20 for IERC20;
  using CurrencyLibrary for Currency;
  using PoolIdLibrary for PoolKey;
  using PoolRegistry for PoolRegistry.State;

  uint256 private constant MAX_BPS = 10_000;
  bytes1 private constant UNIVERSAL_ROUTER_V4_SWAP = bytes1(uint8(0x10));
  uint256 private constant WAD = 1e18;

  struct RedeemContext {
    Currency agToken;
    uint256 supply;
    address receiver;
    address owner;
    uint256 shares;
    IPositionManager positionManager;
    IPoolManager poolManager;
    IAegisRouterV1 aegisRouter;
    IUniversalRouter universalRouter;
    IAllowanceTransfer permit2;
    uint256 netBps;
  }

  struct RedemptionTotals {
    Currency[] tokens;
    uint256[] totals;
    PoolKey[] routes;
    bool[] zeroForOneToAg;
    uint256 tokenCount;
    uint256 agIndex;
  }

  /// @notice Redeems shares by burning proportional liquidity from all positions (2.5% fee retained in vault)
  /// @dev Transfers the post-fee amounts directly to the receiver
  /// @return tokens Array of token addresses returned (post-fee)
  /// @return amounts Array of token amounts returned (post-fee)
  function redeemFromPositions(RedeemContext memory ctx, PoolRegistry.State storage poolRegistry)
    external
    returns (Currency[] memory tokens, uint256[] memory amounts)
  {
    _validateBasic(ctx);
    RedemptionTotals memory redTotals = _prepareRedemptionTotals(ctx, poolRegistry);

    tokens = new Currency[](redTotals.tokenCount);
    amounts = new uint256[](redTotals.tokenCount);

    uint256 count;
    for (uint256 i = 0; i < redTotals.tokenCount; ++i) {
      uint256 payout = redTotals.totals[i];
      if (payout == 0) continue;

      Currency currency = redTotals.tokens[i];
      currency.transfer(ctx.receiver, payout);

      tokens[count] = currency;
      amounts[count] = payout;
      unchecked {
        ++count;
      }
    }
    _shrink(tokens, amounts, count);
  }

  /// @notice Redeems shares and converts everything to the AG asset (no fee)
  /// @dev Performs swaps for non-AG tokens through the Universal Router
  /// @return assets Total AG tokens obtained and remaining in the vault for this redemption
  function redeemToAsset(RedeemContext memory ctx, PoolRegistry.State storage poolRegistry)
    external
    returns (uint256 assets)
  {
    _validateBasic(ctx);
    RedemptionTotals memory redTotals = _prepareRedemptionTotals(ctx, poolRegistry);

    assets = _convertAllToAg(ctx, redTotals, poolRegistry);
  }

  /// @notice Redeems shares, converts to a specified non-AG token, and applies a 5% fee
  /// @param ctx Redemption context
  /// @param targetCurrency Token the redeemer wishes to receive (must be paired with AG)
  /// @return outputAmount Amount of target token transferred to the caller (after 5% fee)
  function redeemToOther(RedeemContext memory ctx, Currency targetCurrency, PoolRegistry.State storage poolRegistry)
    external
    returns (uint256 outputAmount)
  {
    _validateBasic(ctx);
    RedemptionTotals memory redTotals = _prepareRedemptionTotals(ctx, poolRegistry);

    PoolKey memory swapKey;
    bool zeroForOne;
    bool found;
    uint256 directShare = 0;

    for (uint256 i = 0; i < redTotals.tokenCount; ++i) {
      if (redTotals.tokens[i] == targetCurrency) {
        directShare = redTotals.totals[i];
        redTotals.totals[i] = 0;
        swapKey = redTotals.routes[i];
        zeroForOne = !redTotals.zeroForOneToAg[i];
        found = true;
        break;
      }
    }

    uint256 agAmount = _convertAllToAg(ctx, redTotals, poolRegistry);

    uint256 grossOut = directShare;
    if (agAmount > 0) {
      if (!found) {
        (swapKey, zeroForOne) = _findRouteForToken(ctx.agToken, targetCurrency, poolRegistry);
      }

      uint256 targetBalanceBefore = targetCurrency.balanceOfSelf();
      _swapExactIn(ctx, swapKey, zeroForOne, agAmount, 0);
      grossOut += targetCurrency.balanceOfSelf() - targetBalanceBefore;
    }

    if (grossOut == 0) return 0;
    outputAmount = grossOut;
  }

  // -------------------------------------------------------------------------
  // Internal helpers
  // -------------------------------------------------------------------------

  function _validateBasic(RedeemContext memory ctx) private pure {
    if (ctx.receiver == address(0)) revert IAegisErrors.InvalidReceiver();
    if (ctx.shares == 0) revert IAegisErrors.ZeroShares();
    if (ctx.supply == 0) revert IAegisErrors.NoSharesOutstanding();
    if (ctx.shares > ctx.supply) revert IAegisErrors.RedeemExceedsSupply();
    if (address(ctx.universalRouter) == address(0)) revert IAegisErrors.NullAddress();
    if (ctx.netBps == 0 || ctx.netBps > MAX_BPS) revert IAegisErrors.InvalidBasisPoints();
  }

  function _prepareRedemptionTotals(RedeemContext memory ctx, PoolRegistry.State storage poolRegistry)
    private
    returns (RedemptionTotals memory totals)
  {
    uint8 poolCount = poolRegistry.count();

    // FIXME: Why is the maxTokens poolCount * 2 + 1?
    // should it not be poolCount + 1 since every pool contains AG paired with some bluechip?
    uint256 maxTokens = uint256(poolCount) * 2 + 1;

    totals.tokens = new Currency[](maxTokens);
    totals.totals = new uint256[](maxTokens);
    totals.routes = new PoolKey[](maxTokens);
    totals.zeroForOneToAg = new bool[](maxTokens);

    // Track AG token first
    totals.tokens[0] = ctx.agToken;
    totals.agIndex = 0;
    totals.tokenCount = 1;
    uint256[] memory balanceBefore = new uint256[](maxTokens);
    balanceBefore[0] = ctx.agToken.balanceOfSelf();

    // Track pool currencies and initial idle balances
    for (uint8 i = 0; i < poolCount; ++i) {
      PoolId pid = poolRegistry.getPoolId(i);
      AegisTypes.PoolData storage slot = poolRegistry.getData(pid);
      if (!slot.used) continue;

      Currency token0 = slot.key.currency0;
      Currency token1 = slot.key.currency1;
      bool agIsToken0 = token0 == ctx.agToken;

      totals.tokenCount = _trackToken(
        totals,
        balanceBefore,
        token0,
        ctx.agToken,
        slot.key,
        agIsToken0 ? false : true, // token0 -> AG when AG is token1
        totals.tokenCount
      );
      totals.tokenCount = _trackToken(
        totals,
        balanceBefore,
        token1,
        ctx.agToken,
        slot.key,
        agIsToken0 ? false : true, // token1 -> AG: if AG is token0, swap currency1 for currency0 (zeroForOne=false)
        totals.tokenCount
      );
    }

    // Pull proportional liquidity from each pool
    for (uint8 i = 0; i < poolCount; ++i) {
      PoolId pid = poolRegistry.getPoolId(i);
      AegisTypes.PoolData storage slot = poolRegistry.getData(pid);
      if (!slot.used) continue;

      _withdrawFromPool(ctx, slot, pid);
    }

    // Compute minted tokens by comparing balances and add idle share
    for (uint256 i = 0; i < totals.tokenCount; ++i) {
      Currency currency = totals.tokens[i];
      uint256 newBalance = currency.balanceOfSelf();
      uint256 minted = newBalance > balanceBefore[i] ? newBalance - balanceBefore[i] : 0;
      uint256 idleShare = Math.mulDiv(balanceBefore[i], ctx.shares, ctx.supply);
      if (idleShare > 0) {
        idleShare = Math.mulDiv(idleShare, ctx.netBps, MAX_BPS);
      }
      totals.totals[i] = minted + idleShare;
    }

    _shrinkCurrency(totals.tokens, totals.tokenCount);
    _shrink(totals.totals, totals.tokenCount);
    _shrinkKey(totals.routes, totals.tokenCount);
    _shrinkBool(totals.zeroForOneToAg, totals.tokenCount);
  }

  // FIXME: why is zeroForOneToAg necessary? if we want to swap to AG or away from AG then we can easily determine the swap direction
  // i.e. to swap to AG zeroForOne would be !isAgToken0
  // and to swap away from AG zeroForOne would be isAgToken0
  function _trackToken(
    RedemptionTotals memory totals,
    uint256[] memory balanceBefore,
    Currency currency,
    Currency agToken,
    PoolKey memory route,
    bool zeroForOneToAg,
    uint256 tokenCount
  ) private view returns (uint256) {
    for (uint256 i = 0; i < tokenCount; ++i) {
      if (totals.tokens[i] == currency) return tokenCount;
    }

    totals.tokens[tokenCount] = currency;
    balanceBefore[tokenCount] = currency.balanceOfSelf();

    if (currency == agToken) {
      totals.agIndex = tokenCount;
      totals.routes[tokenCount] = route;
      totals.zeroForOneToAg[tokenCount] = false;
    } else {
      totals.routes[tokenCount] = route;
      totals.zeroForOneToAg[tokenCount] = zeroForOneToAg;
    }

    return tokenCount + 1;
  }

  function _withdrawFromPool(RedeemContext memory ctx, AegisTypes.PoolData storage slot, PoolId pid) private {
    // Withdraw NFT-based liquidity proportionally
    if (slot.baseId != 0) {
      _withdrawNftPosition(ctx, slot, slot.baseId);
    }
    if (slot.limitId != 0) {
      _withdrawNftPosition(ctx, slot, slot.limitId);
    }

    // Withdraw engine shares if applicable
    if (slot.variant == AegisTypes.HookVariant.V2) {
      address engineAddr = address(ctx.aegisRouter.AEGIS_ENGINE());

      IAegisEngine engine = IAegisEngine(engineAddr);
      uint256 shareId = uint256(PoolId.unwrap(pid));
      uint256 vaultShares = engine.balanceOf(address(this), shareId);
      if (vaultShares == 0) return;

      // Calculate proportional shares to redeem
      uint256 sharesToRedeem = Math.mulDiv(vaultShares, ctx.shares, ctx.supply);
      sharesToRedeem = Math.mulDiv(sharesToRedeem, ctx.netBps, MAX_BPS);
      if (sharesToRedeem == 0) return;

      // Convert shares to liquidity using the market's formula:
      // sharesDelta = (liquidityDelta * WAD * currentShareSupply) / currentEquityLWad
      // Solving for liquidityDelta:
      // liquidityDelta = (sharesDelta * currentEquityLWad) / (WAD * currentShareSupply)
      uint256 totalShares = AegisStateLibrary.getTotalSupply(engine, shareId);
      if (totalShares == 0) revert IAegisErrors.EngineLiquidityUnavailable();

      uint256 equityLWad = AegisStateLibrary.getMarketEquity(engine, pid);
      if (equityLWad == 0) revert IAegisErrors.EngineLiquidityUnavailable();

      uint256 liquidityToRedeem = FullMath.mulDiv(sharesToRedeem, equityLWad, totalShares * WAD);
      if (liquidityToRedeem == 0) revert IAegisErrors.EngineLiquidityUnavailable();

      uint128 liquidityAmount = SafeCast.toUint128(liquidityToRedeem);
      int128 deltaLiquidity = -SafeCast.toInt128(int256(uint256(liquidityAmount)));

      bytes memory actions = new bytes(3);
      actions[0] = bytes1(uint8(AegisRouterActions.AE_MODIFY_LIQUIDITY));
      actions[1] = bytes1(uint8(AegisRouterActions.CLOSE_AE));
      actions[2] = bytes1(uint8(AegisRouterActions.CLOSE_AE));

      bytes[] memory params = new bytes[](3);
      params[0] = abi.encode(pid, deltaLiquidity, address(this), uint256(0), uint128(0), uint128(0));
      params[1] = abi.encode(slot.key.currency0);
      params[2] = abi.encode(slot.key.currency1);

      IAegisRouterV1.ExecutionBatch[] memory batches = new IAegisRouterV1.ExecutionBatch[](1);
      batches[0] = IAegisRouterV1.ExecutionBatch({ requiresV4Unlock: true, actions: actions, params: params });
      ctx.aegisRouter.execute(batches, block.timestamp + 1);
    }
  }

  function _withdrawNftPosition(RedeemContext memory ctx, AegisTypes.PoolData storage slot, uint256 tokenId) private {
    uint128 liquidity = ctx.positionManager.getPositionLiquidity(tokenId);
    if (liquidity == 0) return;

    uint256 proRata = Math.mulDiv(uint256(liquidity), ctx.shares, ctx.supply);
    proRata = Math.mulDiv(proRata, ctx.netBps, MAX_BPS);
    uint128 liquidityToWithdraw = SafeCast.toUint128(proRata);
    if (liquidityToWithdraw == 0) return;

    AegisDFFPositionLib.decreasePosition(ctx.positionManager, slot.key, tokenId, liquidityToWithdraw, 0, 0, false);
  }

  function _convertAllToAg(
    RedeemContext memory ctx,
    RedemptionTotals memory redTotals,
    PoolRegistry.State storage poolRegistry
  ) private returns (uint256 agAmount) {
    agAmount = redTotals.totals[redTotals.agIndex];

    for (uint256 i = 0; i < redTotals.tokenCount; ++i) {
      if (i == redTotals.agIndex) continue;

      uint256 amount = redTotals.totals[i];
      if (amount == 0) continue;

      PoolKey memory route = redTotals.routes[i];
      if (route.currency0 == Currency.wrap(address(0)) && route.currency1 == Currency.wrap(address(0))) {
        (route, redTotals.zeroForOneToAg[i]) = _findRouteForToken(redTotals.tokens[i], ctx.agToken, poolRegistry);
      }

      uint256 agBalanceBefore = ctx.agToken.balanceOfSelf();
      _swapExactIn(ctx, route, redTotals.zeroForOneToAg[i], amount, 0);
      uint256 received = ctx.agToken.balanceOfSelf() - agBalanceBefore;

      agAmount += received;
    }
  }

  function _findRouteForToken(Currency currency, Currency agToken, PoolRegistry.State storage poolRegistry)
    private
    view
    returns (PoolKey memory poolKey, bool zeroForOneToAg)
  {
    uint8 poolCount = poolRegistry.count();

    for (uint8 i = 0; i < poolCount; ++i) {
      AegisTypes.PoolData storage slot = poolRegistry.getData(poolRegistry.getPoolId(i));
      if (!slot.used) continue;

      Currency token0 = slot.key.currency0;
      Currency token1 = slot.key.currency1;

      if ((token0 == currency && token1 == agToken) || (token1 == currency && token0 == agToken)) {
        poolKey = slot.key;
        zeroForOneToAg = (token0 == currency && token1 == agToken);
        return (poolKey, zeroForOneToAg);
      }
    }

    revert IAegisErrors.RedemptionRouteMissing(currency);
  }

  function _swapExactIn(
    RedeemContext memory ctx,
    PoolKey memory key,
    bool zeroForOne,
    uint256 amountIn,
    uint256 minAmountOut
  ) private returns (uint256 amountOut) {
    if (amountIn == 0) return 0;
    if (amountIn > type(uint128).max) revert IAegisErrors.RedeemAmountTooLarge();

    Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
    Currency outputCurrency = zeroForOne ? key.currency1 : key.currency0;

    bytes memory actions = new bytes(3);
    bytes[] memory params = new bytes[](3);

    actions[0] = bytes1(uint8(Actions.SWAP_EXACT_IN_SINGLE));
    params[0] = abi.encode(
      IV4Router.ExactInputSingleParams({
        poolKey: key,
        zeroForOne: zeroForOne,
        amountIn: SafeCast.toUint128(amountIn),
        amountOutMinimum: SafeCast.toUint128(minAmountOut),
        hookData: bytes("")
      })
    );

    actions[1] = bytes1(uint8(Actions.SETTLE));
    params[1] = abi.encode(inputCurrency, ActionConstants.OPEN_DELTA, true);

    actions[2] = bytes1(uint8(Actions.TAKE));
    params[2] = abi.encode(outputCurrency, ActionConstants.MSG_SENDER, ActionConstants.OPEN_DELTA);

    bytes memory commands = abi.encodePacked(UNIVERSAL_ROUTER_V4_SWAP);
    bytes[] memory inputs = new bytes[](1);
    inputs[0] = abi.encode(actions, params);

    uint256 balanceBefore = outputCurrency.balanceOfSelf();
    ctx.universalRouter.execute(commands, inputs);
    amountOut = outputCurrency.balanceOfSelf() - balanceBefore;
  }

  function _shrink(Currency[] memory tokens, uint256[] memory amounts, uint256 length) private pure {
    assembly ("memory-safe") {
      mstore(tokens, length)
      mstore(amounts, length)
    }
  }

  function _shrink(uint256[] memory amounts, uint256 length) private pure {
    assembly ("memory-safe") {
      mstore(amounts, length)
    }
  }

  function _shrinkCurrency(Currency[] memory currencies, uint256 length) private pure {
    assembly ("memory-safe") {
      mstore(currencies, length)
    }
  }

  function _shrinkKey(PoolKey[] memory routes, uint256 length) private pure {
    assembly ("memory-safe") {
      mstore(routes, length)
    }
  }

  function _shrinkBool(bool[] memory flags, uint256 length) private pure {
    assembly ("memory-safe") {
      mstore(flags, length)
    }
  }
}
