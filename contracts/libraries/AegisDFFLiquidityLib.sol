// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IAegisErrors } from "../interfaces/IAegisErrors.sol";
import { AegisTypes } from "./AegisTypes.sol";
import { AegisDFFStorage } from "./AegisDFFStorage.sol";
import { AegisDFFEngineLib } from "./AegisDFFEngineLib.sol";
import { AegisParams } from "./AegisParams.sol";
import { AegisUnlockHandler } from "./AegisUnlockHandler.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @notice Library for managing liquidity operations across both Spot/DFM and Engine pools
/// @dev Handles seeding, minting, and rebalancing operations
library AegisDFFLiquidityLib {
  using CurrencyLibrary for Currency;

  /// @notice Configuration for minting liquidity in Engine pools with custom ranges
  /// @param baseLower Lower tick for base position
  /// @param baseUpper Upper tick for base position
  /// @param limitLower Lower tick for limit position
  /// @param limitUpper Upper tick for limit position
  /// @param agBudget Total AG budget to deploy
  struct EngineRangeConfig {
    int24 baseLower;
    int24 baseUpper;
    int24 limitLower;
    int24 limitUpper;
    uint256 agBudget;
  }

  /// @notice Seeds a pool with initial liquidity at a specific price and range
  /// @param pid The pool ID to seed
  /// @param sqrtPriceX96IfNeeded Initial sqrt price if pool needs initialization
  /// @param agAmount Amount of AG tokens to deploy
  /// @param tickLower Lower tick of the initial position
  /// @param tickUpper Upper tick of the initial position
  /// @param engineCtx Engine context for Engine pools
  /// @return liquidity Amount of liquidity minted
  function seedPool(
    PoolId pid,
    uint160 sqrtPriceX96IfNeeded,
    uint256 agAmount,
    int24 tickLower,
    int24 tickUpper,
    AegisDFFEngineLib.EngineContext memory engineCtx
  ) external returns (uint128 liquidity) {
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    IPoolManager manager = stor.poolManager;
    if (address(manager) == address(0)) revert IAegisErrors.PoolManagerNotSet();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert IAegisErrors.UnknownPool();
    engineCtx; // silence unused parameter warning until engine-specific handling is reintroduced
    if (slot.posBase.liquidity != 0) revert IAegisErrors.BasePositionOccupied();

    bytes memory payload = AegisParams.encodeSeed(
      AegisParams.SeedParams({
        pid: pid,
        sqrtPriceX96IfNeeded: sqrtPriceX96IfNeeded,
        amountAg: agAmount,
        tickLower: tickLower,
        tickUpper: tickUpper,
        salt: bytes32(0)
      })
    );

    bytes memory result = manager.unlock(payload);
    AegisUnlockHandler.SeedResult memory decoded = abi.decode(result, (AegisUnlockHandler.SeedResult));

    address vault = engineCtx.vault;
    if (vault == address(0)) revert IAegisErrors.PoolManagerNotSet();
    address token0 = Currency.unwrap(slot.key.currency0);
    address token1 = Currency.unwrap(slot.key.currency1);
    slot.baseline0 = IERC20(token0).balanceOf(vault);
    slot.baseline1 = IERC20(token1).balanceOf(vault);
    slot.baselineInitialized = true;

    emit PoolSeeded(pid, decoded.agSpent, decoded.liquidity, decoded.tickLower, decoded.tickUpper, decoded.salt);
    return decoded.liquidity;
  }

  /// @notice Mints liquidity in custom base and limit ranges
  /// @param pid The pool ID
  /// @param baseLower Lower tick for base position
  /// @param baseUpper Upper tick for base position
  /// @param limitLower Lower tick for limit position
  /// @param limitUpper Upper tick for limit position
  /// @param agBudget Total AG tokens to deploy across both positions
  /// @param rebalanceStart Earliest timestamp rebalancing is allowed
  /// @param engineCtx Engine context for Engine pools
  /// @return baseLiquidity Liquidity minted in base position
  /// @return limitLiquidity Liquidity minted in limit position
  function mintArbitraryRange(
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    uint256 agBudget,
    uint256 rebalanceStart,
    AegisDFFEngineLib.EngineContext memory engineCtx
  ) external returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    IPoolManager manager = stor.poolManager;
    if (block.timestamp < rebalanceStart) revert IAegisErrors.RebalanceNotStarted();
    if (address(manager) == address(0)) revert IAegisErrors.PoolManagerNotSet();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert IAegisErrors.UnknownPool();
    if (slot.variant == AegisTypes.HookVariant.Engine) {
      EngineRangeConfig memory config = EngineRangeConfig({
        baseLower: baseLower,
        baseUpper: baseUpper,
        limitLower: limitLower,
        limitUpper: limitUpper,
        agBudget: agBudget
      });
      return _mintEngineRange(slot, pid, config, engineCtx, manager);
    }

    bytes memory payload = AegisParams.encodeMint(
      AegisParams.MintParams({
        pid: pid,
        agBudget: agBudget,
        base: AegisParams.RangeParams({
          enabled: baseLower < baseUpper, tickLower: baseLower, tickUpper: baseUpper, salt: bytes32(0)
        }),
        limit: AegisParams.RangeParams({
          enabled: limitLower < limitUpper, tickLower: limitLower, tickUpper: limitUpper, salt: bytes32(0)
        })
      })
    );

    bytes memory result = manager.unlock(payload);
    AegisUnlockHandler.MintResult memory decoded = abi.decode(result, (AegisUnlockHandler.MintResult));

    if (decoded.baseLiquidity > 0) {
      emit RangeMinted(pid, true, decoded.agSpent, decoded.baseLiquidity, baseLower, baseUpper, bytes32(0));
    }
    if (decoded.limitLiquidity > 0) {
      emit RangeMinted(pid, false, decoded.agSpent, decoded.limitLiquidity, limitLower, limitUpper, bytes32(0));
    }

    return (decoded.baseLiquidity, decoded.limitLiquidity);
  }

  /// @notice Rebalances a pool to full range with optional tail position
  /// @dev Closes existing positions, performs swap if needed, and deploys new full range
  /// @param pid The pool ID to rebalance
  /// @param baseAgBudget AG budget for the base full range position
  /// @param rebalanceStart Earliest timestamp rebalancing is allowed
  /// @param vault The vault address
  /// @param engineCtx Engine context for Engine pools
  /// @return baseLiquidity Liquidity in the new base position
  /// @return tailLiquidity Liquidity in the new tail position (if any)
  function rebalanceFullRange(
    PoolId pid,
    uint256 baseAgBudget,
    uint256 rebalanceStart,
    address vault,
    AegisDFFEngineLib.EngineContext memory engineCtx
  ) external returns (uint128 baseLiquidity, uint128 tailLiquidity) {
    AegisDFFStorage.Layout storage stor = AegisDFFStorage.layout();
    IPoolManager manager = stor.poolManager;
    if (block.timestamp < rebalanceStart) revert IAegisErrors.RebalanceNotStarted();
    if (address(manager) == address(0)) revert IAegisErrors.PoolManagerNotSet();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert IAegisErrors.UnknownPool();
    // Engine pools hold the full-range base inside the engine; pull it back out unless the caller opted to keep it.
    if (slot.variant == AegisTypes.HookVariant.Engine && baseAgBudget != type(uint256).max) {
      uint128 engineLiquidity = AegisDFFEngineLib.ownedLiquidity(slot, pid, engineCtx);
      if (engineLiquidity > 0) {
        AegisDFFEngineLib.withdrawTo(slot, pid, engineCtx, engineLiquidity, vault);
      }
    }

    bytes memory payload = AegisParams.encodeRebalance(
      AegisParams.RebalanceParams({
        pid: pid,
        baseAgBudget: baseAgBudget,
        swapAmount: 0,
        zeroForOne: false,
        base: AegisParams.RangeParams({ enabled: true, tickLower: 0, tickUpper: 0, salt: bytes32(0) }),
        limit: AegisParams.RangeParams({ enabled: true, tickLower: 0, tickUpper: 0, salt: bytes32(0) })
      })
    );

    bytes memory response = manager.unlock(payload);
    AegisUnlockHandler.MintResult memory decoded = abi.decode(response, (AegisUnlockHandler.MintResult));

    baseLiquidity = decoded.baseLiquidity;
    tailLiquidity = decoded.limitLiquidity;

    emit Rebalanced(pid, baseLiquidity, tailLiquidity);
  }

  /// @dev Mints liquidity in Engine pools with custom range configuration
  function _mintEngineRange(
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    EngineRangeConfig memory config,
    AegisDFFEngineLib.EngineContext memory engineCtx,
    IPoolManager manager
  ) private returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    bool baseEnabled = config.baseLower < config.baseUpper;
    bool limitEnabled = config.limitLower < config.limitUpper;
    uint256 remainingBudget = config.agBudget;

    if (baseEnabled) {
      // Engine base must be full range; anything else means the caller supplied mismatched ticks.
      if (config.baseLower != TickMath.MIN_TICK || config.baseUpper != TickMath.MAX_TICK) {
        revert IAegisErrors.InvalidHookVariant();
      }
      (uint128 mintedLiquidity, uint256 agSpent) =
        AegisDFFEngineLib.depositFullRange(slot, pid, engineCtx, remainingBudget, type(uint256).max);
      if (mintedLiquidity == 0) revert IAegisErrors.EngineLiquidityUnavailable();
      baseLiquidity = mintedLiquidity;
      emit RangeMinted(pid, true, agSpent, mintedLiquidity, TickMath.MIN_TICK, TickMath.MAX_TICK, bytes32(0));
      remainingBudget = remainingBudget > agSpent ? remainingBudget - agSpent : 0;
    }

    if (limitEnabled) {
      // The tail consumes whatever AG is left after topping up the base leg.
      (limitLiquidity,) =
        _mintEngineTail(manager, slot, pid, config.limitLower, config.limitUpper, remainingBudget);
    }

    return (baseLiquidity, limitLiquidity);
  }

  /// @dev Mints a tail position for Engine pools using remaining budget
  function _mintEngineTail(
    IPoolManager manager,
    AegisTypes.PoolSlot storage slot,
    PoolId pid,
    int24 limitLower,
    int24 limitUpper,
    uint256 agBudget
  ) private returns (uint128 tailLiquidity, uint256 agSpent) {
    bytes memory limitPayload = AegisParams.encodeMint(
      AegisParams.MintParams({
        pid: pid,
        agBudget: agBudget,
        base: AegisParams.RangeParams({ enabled: false, tickLower: 0, tickUpper: 0, salt: bytes32(0) }),
        limit: AegisParams.RangeParams({
          enabled: true, tickLower: limitLower, tickUpper: limitUpper, salt: bytes32(0)
        })
      })
    );

    bytes memory limitResult = manager.unlock(limitPayload);
    AegisUnlockHandler.MintResult memory decoded = abi.decode(limitResult, (AegisUnlockHandler.MintResult));
    tailLiquidity = decoded.limitLiquidity;
    agSpent = decoded.agSpent;
    if (tailLiquidity > 0) {
      emit RangeMinted(pid, false, agSpent, tailLiquidity, limitLower, limitUpper, bytes32(0));
    }
  }

  event PoolSeeded(
    PoolId indexed poolId, uint256 agSpent, uint128 liquidity, int24 tickLower, int24 tickUpper, bytes32 salt
  );
  event RangeMinted(
    PoolId indexed poolId,
    bool baseSlot,
    uint256 agSpent,
    uint128 liquidity,
    int24 tickLower,
    int24 tickUpper,
    bytes32 salt
  );
  event Rebalanced(PoolId indexed poolId, uint128 baseLiquidity, uint128 tailLiquidity);
}
