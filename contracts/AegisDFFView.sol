// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { PositionInfo } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";

import { IAegisDFF } from "./interfaces/IAegisDFF.sol";
import { IAegisDFFDependencies } from "./interfaces/IAegisDFFDependencies.sol";
import { AegisTypes } from "./libraries/AegisTypes.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { AegisStateLibrary } from "@solo-labs/aegis-engine/contracts/libraries/ae/state/AegisStateLibrary.sol";

/// @title AegisDFFView
/// @notice Periphery contract for easily querying DFF pool information
/// @dev Provides comprehensive pool data including positions, tick boundaries, token amounts, and engine shares
contract AegisDFFView {
  error DepsNotInitialized();

  /// @notice Position information structure
  struct PositionData {
    bool exists;
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 amount0;
    uint256 amount1;
  }

  /// @notice Complete pool information structure
  struct PoolInfo {
    PoolKey key;
    uint160 sqrtPriceX96;
    int24 currentTick;
    PositionData basePosition;
    PositionData limitPosition;
    uint256 engineShares;
    uint256 totalEngineShares;
  }

  /// @notice The AegisDFF vault this view is configured for
  IAegisDFF public immutable aegisDff;

  /// @notice Constructor
  /// @param deps_ The AegisDFFDependencies contract for configuration
  /// @param dff_ The AegisDFF contract address
  constructor(IAegisDFFDependencies deps_, IAegisDFF dff_) {
    if (!deps_.initialized()) revert DepsNotInitialized();
    aegisDff = dff_;
  }

  /// @notice Gets comprehensive information about a DFF pool
  /// @param pid The pool ID to query
  /// @return info Complete pool information including positions and engine shares
  function getPoolInfo(PoolId pid) external view returns (PoolInfo memory info) {
    // Get basic pool info from DFF
    (AegisTypes.HookVariant variant, PoolKey memory key, address engine, uint256 baseId, uint256 limitId) =
      aegisDff.getPoolInfo(pid);

    info.key = key;

    // Get current pool price
    IPoolManager poolManager = aegisDff.POOL_MANAGER();
    (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(poolManager, pid);
    info.sqrtPriceX96 = sqrtPriceX96;
    info.currentTick = tick;

    // Get position manager
    IPositionManager positionManager = aegisDff.POSITION_MANAGER();

    // Get base position info
    if (baseId != 0) {
      info.basePosition = _getPositionInfo(positionManager, baseId, sqrtPriceX96);
    }

    // Get limit position info
    if (limitId != 0) {
      info.limitPosition = _getPositionInfo(positionManager, limitId, sqrtPriceX96);
    }

    // Get engine shares for V2 pools
    if (variant == AegisTypes.HookVariant.V2 && engine != address(0)) {
      IAegisEngine engineContract = IAegisEngine(engine);
      uint256 shareId = uint256(PoolId.unwrap(pid));
      info.engineShares = engineContract.balanceOf(address(aegisDff), shareId);
      info.totalEngineShares = AegisStateLibrary.getTotalSupply(engineContract, shareId);
    }
  }

  /// @notice Internal helper to get position information
  /// @param positionManager The PositionManager contract
  /// @param tokenId The NFT token ID
  /// @param sqrtPriceX96 Current sqrt price of the pool
  /// @return posInfo Position information including ticks, liquidity, and token amounts
  function _getPositionInfo(IPositionManager positionManager, uint256 tokenId, uint160 sqrtPriceX96)
    internal
    view
    returns (PositionData memory posInfo)
  {
    uint128 liquidity = positionManager.getPositionLiquidity(tokenId);
    if (liquidity == 0) {
      return posInfo; // Returns default (exists = false)
    }

    posInfo.exists = true;
    posInfo.liquidity = liquidity;

    // Get tick boundaries
    (, PositionInfo posInfoData) = positionManager.getPoolAndPositionInfo(tokenId);
    posInfo.tickLower = posInfoData.tickLower();
    posInfo.tickUpper = posInfoData.tickUpper();

    // Calculate token amounts
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(posInfo.tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(posInfo.tickUpper);
    (posInfo.amount0, posInfo.amount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, liquidity);
  }
}

