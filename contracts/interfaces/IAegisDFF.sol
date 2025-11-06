// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";

import { IUniversalRouter } from "../interfaces/external/IUniversalRouter.sol";
import { AegisTypes } from "../libraries/AegisTypes.sol";

/// @title IAegisDFF
interface IAegisDFF {
  // -------------------------------------------------------------------------
  // Events
  // -------------------------------------------------------------------------

  /// @notice Emitted when a new pool is added to the vault registry.
  event PoolAdded(PoolId indexed poolId, uint8 indexed idx, PoolKey key);

  /// @notice Emitted when a pool is removed from the vault registry.
  event PoolRemoved(PoolId indexed poolId, uint8 indexed idx);

  /// @notice Emitted when the vault seeds a pool by minting a new position.
  event PoolSeeded(
    PoolId indexed poolId, uint256 agSpent, uint128 liquidity, int24 tickLower, int24 tickUpper, uint256 tokenId);

  /// @notice Emitted when the vault seeds a pool using an existing NFT position.
  event PoolSeededFromNft(
    PoolId indexed poolId,
    uint256 indexed tokenId,
    uint256 agRecovered,
    uint256 otherBalanceAfter,
    uint128 liquidity,
    int24 tickLower,
    int24 tickUpper
  );

  /// @notice Emitted when a pool is rebalanced into new ranges.
  event RangeMinted(
    PoolId indexed poolId,
    bool baseSlot,
    uint256 agSpent,
    uint128 liquidity,
    int24 tickLower,
    int24 tickUpper,
    bytes32 salt
  );

  /// @notice Emitted after a successful pool rebalance operation.
  event Rebalanced(PoolId indexed poolId, uint128 baseLiquidity, uint128 tailLiquidity);

  /// @notice Emitted when a proportional redemption withdraws liquidity from a pool.
  event RedeemFromPool(
    PoolId indexed poolId,
    address indexed owner,
    address indexed receiver,
    uint256 sharesBurned,
    uint256 amountToken0,
    uint256 amountToken1,
    uint256 amountAg
  );

  /// @notice Emitted when shares are redeemed entirely into AG.
  event RedeemedAegis(
    PoolId indexed poolId, address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 amountAg
  );

  /// @notice Emitted when idle AG is redeemed proportionally for a user.
  event RedeemIdleShare(address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 agAmount);

  /// @notice Emitted when fees are collected from positions.
  event FeesCollected(PoolId indexed poolId, uint256 amountToken0, uint256 amountToken1);

  /// @notice Emitted when liquidity is migrated from a V1 pool to a V2 pool.
  event PoolMigrated(
    PoolId indexed v1PoolId,
    PoolId indexed v2PoolId,
    uint128 baseLiquidity,
    uint128 limitLiquidity
  );

  // -------------------------------------------------------------------------
  // Constant & immutable getters
  // -------------------------------------------------------------------------

  /// @notice Canonical Permit2 allowance transfer helper.
  function PERMIT2() external view returns (IAllowanceTransfer);

  /// @notice Underlying Uniswap V4 pool manager the vault interacts with.
  function POOL_MANAGER() external view returns (IPoolManager);

  /// @notice Uniswap V4 position manager used for NFT liquidity accounting.
  function POSITION_MANAGER() external view returns (IPositionManager);

  /// @notice Aegis router used to execute engine operations.
  function AEGIS_ROUTER() external view returns (IAegisRouterV1);

  /// @notice Aegis engine used for V2 pools.
  function AEGIS_ENGINE() external view returns (IAegisEngine);

  /// @notice Universal router used for AG conversions.
  function UNIVERSAL_ROUTER() external view returns (IUniversalRouter);

  /// @notice Timestamp after which rebalances are permitted.
  function REBALANCE_START() external view returns (uint256);

  // -------------------------------------------------------------------------
  // View helpers
  // -------------------------------------------------------------------------

  /// @notice Returns the pool ID at the given index in the active pools array.
  /// @param index Position within the active pool ID array.
  /// @return poolId Pool identifier stored at `index`.
  function poolIds(uint256 index) external view returns (PoolId poolId);

  /// @notice Returns the total number of active pools managed by this vault.
  function poolCount() external view returns (uint8);

  /// @notice Returns the full pool slot data for a given pool ID.
  /// @param pid Pool identifier to query.
  /// @return slot Stored slot metadata and position info.
  function pools(PoolId pid) external view returns (AegisTypes.PoolSlot memory slot);

  /// @notice Returns the array index for a given pool ID.
  /// @param pid Pool identifier to resolve.
  /// @return index Index into the active pool array.
  function poolIndex(PoolId pid) external view returns (uint8 index);

  /// @notice Returns the stored configuration for a hook address.
  /// @param hook Hook contract to inspect.
  /// @return variant Hook variant (None if not allowed, V1/V2 if allowed).
  /// @return engine Associated engine address for engine hooks.
  function hookConfigs(address hook)
    external
    view
    returns (AegisTypes.HookVariant variant, address engine);

  /// @notice Returns complete pool information including variant, engine, and current NFT positions.
  /// @param pid Pool identifier to inspect.
  /// @return variant Hook variant used by the pool.
  /// @return key Underlying `PoolKey` for the pool.
  /// @return engine Associated engine address for engine pools.
  /// @return posBase Stored base position info.
  /// @return posLimit Stored limit position info.
  function getPoolInfo(PoolId pid)
    external
    view
    returns (
      AegisTypes.HookVariant variant,
      PoolKey memory key,
      address engine,
      AegisTypes.PositionInfo memory posBase,
      AegisTypes.PositionInfo memory posLimit
    );

  /// @notice Returns the base and limit position information for a specific pool.
  /// @param pid Pool identifier to inspect.
  /// @return base Stored base position information.
  /// @return limit Stored limit position information.
  function getPoolPositions(PoolId pid)
    external
    view
    returns (AegisTypes.PositionInfo memory base, AegisTypes.PositionInfo memory limit);

  /// @notice Checks if a pool is actively managed by the vault.
  /// @param pid Pool identifier to check.
  /// @return isActive True if the pool slot is marked as used.
  function isPoolActive(PoolId pid) external view returns (bool isActive);

  /// @notice Returns the number of active pools currently managed by the vault.
  function activePoolCount() external view returns (uint8);

  /// @notice Returns arrays containing all active pool IDs and their corresponding `PoolKey`s.
  function listActivePools() external view returns (PoolId[] memory ids, PoolKey[] memory keys);

  // -------------------------------------------------------------------------
  // Administration
  // -------------------------------------------------------------------------

  /// @notice Configures the TWAP-based price validation guard for rebalancing (owner only).
  /// @param newTwapPeriod Time window in seconds for the rebalancing TWAP (max 1200s).
  /// @param newMaxTicks Maximum allowed tick deviation between spot and TWAP (max 200).
  function setRebalanceTwapGuard(uint32 newTwapPeriod, uint256 newMaxTicks) external;

  /// @notice Grants comprehensive approvals for a token through Permit2 (owner only).
  /// @dev Approves the token to Permit2 (ERC20 approval), then approves PositionManager,
  ///      AegisRouter, and UniversalRouter to spend the token via Permit2.
  /// @param token The ERC20 token to approve.
  function approveToken(address token) external;

  /// @notice Sets the Aegis Router address (owner only).
  /// @dev Must be set before V2 hooks can be added. Can be set after deployment.
  ///      Automatically initializes engine operator permissions if engine is available.
  /// @param aegisRouter_ The Aegis Router contract address.
  function setAegisRouter(IAegisRouterV1 aegisRouter_) external;

  /// @notice Whitelists or removes a V1 hook (owner only).
  /// @param hook Hook contract address.
  /// @param allowed Whether the hook should be whitelisted.
  function setV1Hook(address hook, bool allowed) external;

  /// @notice Whitelists or removes a V2 hook along with its engine (owner only).
  /// @param hook Hook contract address.
  /// @param allowed Whether the hook should be whitelisted.
  function setV2Hook(address hook, bool allowed) external;

  /// @notice Configures the TWAP-based price validation guard for redeem and withdraw actions (owner only).
  /// @param newTwapPeriod Primary TWAP window in seconds (max 1200s).
  /// @param newAuxTwapPeriod Auxiliary TWAP window in seconds (max 1200s).
  /// @param newMaxTicks Maximum allowed tick deviation for redemption (max 200).
  function setRedeemTwapGuard(uint32 newTwapPeriod, uint32 newAuxTwapPeriod, uint256 newMaxTicks) external;

  /// @notice Registers a new Uniswap V4 pool for the vault to manage (owner only).
  /// @param key Fully specified `PoolKey` for the pool to add.
  /// @return pid Newly registered pool identifier.
  /// @return idx Index assigned within the active pool array.
  function addPool(PoolKey calldata key) external returns (PoolId pid, uint8 idx);

  /// @notice Removes a pool from vault management (owner only).
  /// @param pid Pool identifier to remove.
  function removePool(PoolId pid) external;

  /// @notice Seeds a pool by minting a limit position from idle AG (owner only).
  /// @param pid Pool identifier to seed.
  /// @param agAmount Amount of AG to deploy into the limit position.
  /// @return tokenId Newly minted position NFT identifier.
  function seedPool(PoolId pid, uint256 agAmount) external returns (uint256 tokenId);

  /// @notice Seeds a pool by transferring an existing position NFT into the vault (owner only).
  /// @param pid Pool identifier to seed.
  /// @param tokenId Existing position NFT to transfer into the vault.
  function seedPoolFromPosition(PoolId pid, uint256 tokenId) external;

  /// @notice Rebalances a pool to full range with optional tail position (owner only).
  /// @param pid Pool identifier to rebalance.
  /// @return baseLiquidity Liquidity deployed into the full-range position.
  /// @return limitLiquidity Liquidity deployed into the tail position.
  function rebalanceFullRange(PoolId pid) external returns (uint128 baseLiquidity, uint128 limitLiquidity);

  /// @notice Rebalances a pool to an arbitrary range with optional tail position (owner only).
  /// @param pid Pool identifier to rebalance.
  /// @param baseLower Lower tick for the new base position.
  /// @param baseUpper Upper tick for the new base position.
  /// @param limitLower Lower tick for the limit/tail position (0 => auto).
  /// @param limitUpper Upper tick for the limit/tail position (0 => auto).
  /// @return baseLiquidity Liquidity deployed into the new base position.
  /// @return limitLiquidity Liquidity deployed into the tail position, if any.
  function rebalanceArbitraryRange(PoolId pid, int24 baseLower, int24 baseUpper, int24 limitLower, int24 limitUpper)
    external
    returns (uint128 baseLiquidity, uint128 limitLiquidity);

  /// @notice Collects accrued fees for the stored base and limit positions in a pool (owner only).
  /// @param pid Pool identifier from which to collect fees.
  /// @return amountToken0 Fees collected in token0.
  /// @return amountToken1 Fees collected in token1.
  function collectFees(PoolId pid) external returns (uint256 amountToken0, uint256 amountToken1);

  /// @notice Migrates liquidity from a V1 pool to a V2 pool (owner only).
  /// @dev Liquidates V1 positions, removes V1 pool, adds V2 pool, creates new V2 positions.
  ///      Slippage protection: set minBaseLiquidity=0 and minLimitLiquidity=0 to accept any result.
  /// @param v1PoolId Pool identifier of the source V1 pool to migrate from.
  /// @param v2PoolKey PoolKey of the destination V2 pool to migrate to.
  /// @param minBaseLiquidity Minimum acceptable base liquidity after migration (0 = no minimum).
  /// @param minLimitLiquidity Minimum acceptable limit liquidity after migration (0 = no minimum).
  /// @return baseLiquidity Actual V2 base liquidity minted during migration.
  /// @return limitLiquidity Actual V2 tail liquidity minted during migration.
  function migratePoolFromV1ToV2(
    PoolId v1PoolId,
    PoolKey calldata v2PoolKey,
    uint128 minBaseLiquidity,
    uint128 minLimitLiquidity
  ) external returns (uint128 baseLiquidity, uint128 limitLiquidity);

  /// @notice Closes all base and limit positions for a pool without redeploying (owner only).
  /// @param pid Pool identifier whose positions should be withdrawn.
  function dismantlePositions(PoolId pid) external;

  // -------------------------------------------------------------------------
  // Redemption
  // -------------------------------------------------------------------------

  /// @notice Redeems shares by burning proportional liquidity from all positions (charges 2.5% fee).
  /// @dev FEE STRUCTURE:
  ///      - 2.5% fee is deducted from all token distributions (idle balances and withdrawn liquidity).
  ///      - Fee compensates remaining vault holders for gas costs and liquidity fragmentation.
  ///      - Fee is retained in the vault, increasing value for remaining shareholders.
  ///      - Users receive 97.5% of their proportional share (multiplied by 975/1000).
  ///      - To avoid this fee, call `redeem` to convert everything to AG (no fee).
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving proportional token payouts.
  /// @param owner Address whose shares are burned.
  /// @return tokens Array of token addresses returned after fees.
  /// @return amounts Array of token amounts returned after fees.
  function redeemFromPositions(uint256 shares, address receiver, address owner)
    external
    returns (address[] memory tokens, uint256[] memory amounts);

  /// @notice Burns shares proportionally with minimum output guarantees (2.5% fee).
  /// @dev Returns proportional mix of tokens with slippage protection on total value.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the token mix.
  /// @param owner Address whose shares are burned.
  /// @param minAmountsOut Minimum amounts expected for each token (parallel to returned tokens array).
  /// @return tokens Array of token addresses returned.
  /// @return amounts Array of token amounts returned.
  function redeemFromPositions(uint256 shares, address receiver, address owner, uint256[] calldata minAmountsOut)
    external
    returns (address[] memory tokens, uint256[] memory amounts);

  /// @notice Standard ERC4626 deposit (permanently disabled in the implementation).
  /// @param assets Amount of assets attempting to deposit (reverts since disabled).
  /// @param receiver Address that would receive vault shares.
  /// @return shares Number of shares that would be minted (always reverts).
  function deposit(uint256 assets, address receiver) external returns (uint256 shares);

  /// @notice Standard ERC4626 mint (permanently disabled in the implementation).
  /// @param shares Number of shares attempting to mint (reverts since disabled).
  /// @param receiver Address that would receive vault shares.
  /// @return assets Amount of assets that would be required (always reverts).
  function mint(uint256 shares, address receiver) external returns (uint256 assets);

  /// @notice Burns shares and returns AG tokens (no fee, TWAP protected).
  /// @dev Converts all withdrawn tokens to AG before transferring to the receiver.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the redeemed AG.
  /// @param owner Address whose shares are burned.
  /// @return assets Amount of AG returned to `receiver`.
  function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);

  /// @notice Burns shares with a minimum output guarantee (no TWAP guard).
  /// @dev Caller provides a minimum AG amount to guard against slippage; TWAP checks are skipped.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the redeemed AG.
  /// @param owner Address whose shares are burned.
  /// @param minAmountOut Minimum AG the caller expects to receive.
  /// @return assets Amount of AG returned to `receiver`.
  function redeem(uint256 shares, address receiver, address owner, uint256 minAmountOut)
    external
    returns (uint256 assets);

  /// @notice Redeems shares and converts to a specific non-AG token (5% fee).
  /// @dev Converts all intermediate tokens to AG and swaps through the configured router.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the target token.
  /// @param owner Address whose shares are burned.
  /// @param targetToken Token to receive instead of AG.
  /// @return outputAmount Amount of `targetToken` transferred to `receiver` after fees.
  function redeemToOther(uint256 shares, address receiver, address owner, address targetToken)
    external
    returns (uint256 outputAmount);

  /// @notice Redeems shares and converts to a specific non-AG token with slippage protection (5% fee).
  /// @dev Converts all intermediate tokens to AG and swaps through the configured router.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the target token.
  /// @param owner Address whose shares are burned.
  /// @param targetToken Token to receive instead of AG.
  /// @param minAmountOut Minimum amount of targetToken expected.
  /// @return outputAmount Amount of `targetToken` transferred to `receiver` after fees.
  function redeemToOther(uint256 shares, address receiver, address owner, address targetToken, uint256 minAmountOut)
    external
    returns (uint256 outputAmount);

  /// @notice Returns the total value of vault assets in AG token terms.
  function totalAssets() external view returns (uint256);

  /// @notice Standard ERC4626 withdraw (capped by idle liquidity) – burns shares for a specific AG amount.
  /// @param assets Desired amount of AG to withdraw.
  /// @param receiver Address receiving the AG.
  /// @param owner Address whose shares are burned.
  /// @return shares Number of shares burned to satisfy the withdrawal.
  function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
}

