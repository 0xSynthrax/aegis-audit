// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";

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
    PoolId indexed poolId, uint256 agSpent, uint128 liquidity, int24 tickLower, int24 tickUpper, uint256 tokenId
  );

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

  /// @notice Emitted when shares are redeemed.
  event Redeemed(address indexed owner, address indexed receiver, uint256 sharesBurned, Currency asset, uint256 amount);

  /// @notice Emitted when unrelated tokens are withdrawn from the vault.
  event EmergencyWithdrawal(Currency indexed token, uint256 amount, address indexed to);

  /// @notice Emitted when a token becomes claimable due to a pool removal.
  event RecentlyDeletedTokenAdded(Currency indexed token);

  /// @notice Emitted when a previously stranded token is cleared from the claimable list.
  event RecentlyDeletedTokenRemoved(Currency indexed token);

  /// @notice Emitted when fees are collected from positions.
  event FeesCollected(PoolId indexed poolId, uint256 amountToken0, uint256 amountToken1);

  /// @notice Emitted when liquidity is migrated from a V1 pool to a V2 pool.
  event PoolMigrated(PoolId indexed v1PoolId, PoolId indexed v2PoolId, uint128 baseLiquidity, uint128 limitLiquidity);

  /// @notice Emitted when TWAP periods are updated.
  event TwapPeriodsSet(uint32 twapPeriod, uint32 auxTwapPeriod);

  /// @notice Emitted when rebalance TWAP max ticks are updated.
  event RebalanceTwapMaxTicksSet(uint24 maxTicks);

  /// @notice Emitted when redeem TWAP max ticks are updated.
  event RedeemTwapMaxTicksSet(uint24 maxTicks);

  /// @notice Emitted when a withdraw completes.
  event Withdrawn(address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 assetsOut);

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
  function aegisRouter() external view returns (IAegisRouterV1);

  /// @notice Aegis engine used for V2 pools.
  function aegisEngine() external view returns (IAegisEngine);

  /// @notice Dedicated address authorized for emergency withdrawals.
  function EMERGENCY_OWNER() external view returns (address);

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
  function poolIds(uint8 index) external view returns (PoolId poolId);

  /// @notice Returns the total number of active pools managed by this vault.
  function poolCount() external view returns (uint8);

  /// @notice Returns the full pool slot data for a given pool ID.
  /// @param pid Pool identifier to query.
  /// @return slot Stored slot metadata and position info.
  function pools(PoolId pid) external view returns (AegisTypes.PoolData memory slot);

  /// @notice Returns the array index for a given pool ID.
  /// @param pid Pool identifier to resolve.
  /// @return index Index into the active pool array.
  function poolIndex(PoolId pid) external view returns (uint8 index);

  /// @notice Returns the stored configuration for a hook address.
  /// @param hook Hook contract to inspect.
  /// @return variant Hook variant (None if not allowed, V1/V2 if allowed).
  /// @return engine Associated engine address for engine hooks.
  function hookConfigs(IHooks hook) external view returns (AegisTypes.HookVariant variant, address engine);

  /// @notice Returns complete pool information including variant, engine, and current NFT positions.
  /// @param pid Pool identifier to inspect.
  /// @return variant Hook variant used by the pool.
  /// @return key Underlying `PoolKey` for the pool.
  /// @return engine Associated engine address for engine pools.
  /// @return baseId Stored base position token ID.
  /// @return limitId Stored limit position token ID.
  function getPoolInfo(PoolId pid)
    external
    view
    returns (AegisTypes.HookVariant variant, PoolKey memory key, address engine, uint256 baseId, uint256 limitId);

  /// @notice Returns the base and limit position information for a specific pool.
  /// @param pid Pool identifier to inspect.
  /// @return base Stored base position token ID.
  /// @return limit Stored limit position token ID.
  function getPoolPositions(PoolId pid) external view returns (uint256 base, uint256 limit);

  /// @notice Checks if a pool is actively managed by the vault.
  /// @param pid Pool identifier to check.
  /// @return isActive True if the pool slot is marked as used.
  function isPoolActive(PoolId pid) external view returns (bool isActive);

  /// @notice Returns the number of active pools currently managed by the vault.
  function activePoolCount() external view returns (uint8);

  /// @notice Returns arrays containing all active pool IDs and their corresponding `PoolKey`s.
  function listActivePools() external view returns (PoolId[] memory ids, PoolKey[] memory keys);

  /// @notice Returns the list of stranded tokens from recently removed pools.
  function recentlyDeletedTokens() external view returns (Currency[] memory tokens);

  /// @notice Checks whether a token is currently marked as stranded from a recently removed pool.
  function isRecentlyDeleted(Currency token) external view returns (bool);

  /// @notice Returns the primary TWAP period used for both rebalancing and redemption operations.
  function twapPeriod() external view returns (uint32);

  /// @notice Returns the auxiliary TWAP period used for both rebalancing and redemption operations.
  function auxTwapPeriod() external view returns (uint32);

  /// @notice Returns the maximum tick deviation allowed for rebalancing operations.
  function rebalanceTwapMaxTicks() external view returns (uint24);

  /// @notice Returns the maximum tick deviation allowed for redemption operations.
  function redeemTwapMaxTicks() external view returns (uint24);

  // -------------------------------------------------------------------------
  // Administration
  // -------------------------------------------------------------------------

  /// @notice Configures the unified TWAP periods used for both rebalancing and redemption operations (owner only).
  /// @param newTwapPeriod Primary time window in seconds for TWAP calculations (max 1200s).
  /// @param newAuxTwapPeriod Auxiliary time window in seconds for TWAP calculations (max 1200s).
  function setTwapPeriods(uint32 newTwapPeriod, uint32 newAuxTwapPeriod) external;

  /// @notice Configures the maximum tick deviation allowed for rebalancing operations (owner only).
  /// @param newMaxTicks Maximum allowed tick deviation between spot and TWAP (max 200).
  function setRebalanceTwapMaxTicks(uint24 newMaxTicks) external;

  /// @notice Configures the maximum tick deviation allowed for redemption operations (owner only).
  /// @param newMaxTicks Maximum allowed tick deviation between spot and TWAP (max 200).
  function setRedeemTwapMaxTicks(uint24 newMaxTicks) external;

  /// @notice Grants comprehensive approvals for a token through Permit2 (owner only).
  /// @dev Approves the token to Permit2 (ERC20 approval), then approves PositionManager,
  ///      AegisRouter, and UniversalRouter to spend the token via Permit2.
  /// @param token The ERC20 token to approve.
  function approveToken(address token) external;

  /// @notice Revokes both ERC20 and Permit2 allowances for a token (owner only).
  /// @param token The ERC20 token whose approvals should be cleared.
  /// @param spender Address whose allowance should be revoked.
  function revokeApproval(address token, address spender) external;

  /// @notice Sets the Aegis Router address (owner only).
  /// @dev Must be set before V2 hooks can be added. Can be set after deployment.
  ///      Automatically initializes engine operator permissions if engine is available.
  /// @param aegisRouter_ The Aegis Router contract address.
  function setAegisRouter(IAegisRouterV1 aegisRouter_) external;

  /// @notice Whitelists or removes a V1 hook (owner only).
  /// @param hook Hook contract address.
  /// @param allowed Whether the hook should be whitelisted.
  function setV1Hook(IHooks hook, bool allowed) external;

  /// @notice Whitelists or removes a V2 hook along with its engine (owner only).
  /// @param hook Hook contract address.
  /// @param allowed Whether the hook should be whitelisted.
  function setV2Hook(IHooks hook, bool allowed) external;

  /// @notice Registers a new Uniswap V4 pool for the vault to manage (owner only).
  /// @param key Fully specified `PoolKey` for the pool to add.
  /// @return pid Newly registered pool identifier.
  /// @return idx Index assigned within the active pool array.
  function addPool(PoolKey calldata key) external returns (PoolId pid, uint8 idx);

  /// @notice Removes a pool from vault management (owner only).
  /// @param pid Pool identifier to remove.
  function removePool(PoolId pid) external;

  /// @notice Clears a stranded token from the recently deleted list (owner only).
  /// @param token Token to clear so it can be withdrawn or re-used.
  function removeRecentlyDeletedToken(Currency token) external;

  /// @notice Rescues non-operational ERC20 tokens that are not referenced by any registered pool (owner only).
  /// @param token ERC20 token to withdraw.
  /// @param amount Amount of the token to transfer.
  /// @param to Recipient address for the withdrawn tokens.
  function emergencyWithdraw(Currency token, uint256 amount, address to) external;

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
  /// @param consumeAllAg If true, uses entire AG balance; if false, only uses tokens from pulled positions.
  /// @return baseLiquidity Liquidity deployed into the full-range position.
  /// @return limitLiquidity Liquidity deployed into the tail position.
  function rebalanceFullRange(PoolId pid, bool consumeAllAg)
    external
    returns (uint128 baseLiquidity, uint128 limitLiquidity);

  /// @notice Rebalances a pool to an arbitrary range with optional tail position (owner only).
  /// @param pid Pool identifier to rebalance.
  /// @param baseLower Lower tick for the new base position.
  /// @param baseUpper Upper tick for the new base position.
  /// @param limitLower Lower tick for the limit/tail position (0 => auto).
  /// @param limitUpper Upper tick for the limit/tail position (0 => auto).
  /// @param consumeAllAg If true, uses entire AG balance; if false, only uses tokens from pulled positions.
  /// @return baseLiquidity Liquidity deployed into the new base position.
  /// @return limitLiquidity Liquidity deployed into the tail position, if any.
  function rebalanceArbitraryRange(
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    bool consumeAllAg
  ) external returns (uint128 baseLiquidity, uint128 limitLiquidity);

  /// @notice Collects accrued fees for the stored base and limit positions in a pool (owner only).
  /// @dev When collecting fees from multiple pools, AG tokens from all pools are pooled together in the vault.
  ///      During subsequent rebalancing, these pooled AG tokens may be allocated to any pool as needed,
  ///      effectively transferring AG liquidity between pools. This allows for efficient capital reallocation
  ///      but means that AG fees collected from one pool may be deployed into a different pool.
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

  /// @notice Burns shares proportionally with minimum output guarantees (2.5% fee).
  /// @dev Returns proportional mix of tokens with slippage protection on total value. If any
  ///      `recentlyDeletedTokens` exist, the caller also receives their proportional balances of those tokens.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the token mix.
  /// @param owner Address whose shares are burned.
  /// @param minAmountsOut Minimum amounts expected for each token (parallel to returned tokens array).
  /// @return tokens Array of token addresses returned.
  /// @return amounts Array of token amounts returned.
  function redeemFromPositions(uint256 shares, address receiver, address owner, uint256[] calldata minAmountsOut)
    external
    returns (Currency[] memory tokens, uint256[] memory amounts);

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

  /// @notice ERC4626 maxMint override (permanently disabled; always reverts).
  /// @param receiver Address that would receive vault shares.
  /// @return maxShares No return; always reverts.
  function maxMint(address receiver) external view returns (uint256 maxShares);

  /// @notice ERC4626 maxDeposit override (permanently disabled; always reverts).
  /// @param receiver Address that would receive vault shares.
  /// @return maxAssets No return; always reverts.
  function maxDeposit(address receiver) external view returns (uint256 maxAssets);
  
  /// @notice ERC4626 previewDeposit override (permanently disabled; always reverts).
  /// @param assets Amount of assets to preview deposit for.
  /// @return shares No return; always reverts.
  function previewDeposit(uint256 assets) external view returns (uint256 shares);

  /// @notice ERC4626 previewMint override (permanently disabled; always reverts).
  /// @param shares Amount of shares to preview mint for.
  /// @return assets No return; always reverts.
  function previewMint(uint256 shares) external view returns (uint256 assets);

  /// @notice Burns shares and returns AG tokens (no fee, TWAP protected).
  /// @dev Converts all withdrawn tokens to AG before transferring to the receiver. If any `recentlyDeletedTokens`
  ///      exist, the caller also receives proportional balances of those tokens.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the redeemed AG.
  /// @param owner Address whose shares are burned.
  /// @return assets Amount of AG returned to `receiver`.
  function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);

  /// @notice Burns shares with a minimum output guarantee (no TWAP guard).
  /// @dev Caller provides a minimum AG amount to guard against slippage; TWAP checks are skipped. If any
  ///      `recentlyDeletedTokens` exist, the caller also receives proportional balances of those tokens.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the redeemed AG.
  /// @param owner Address whose shares are burned.
  /// @param minAmountOut Minimum AG the caller expects to receive.
  /// @return assets Amount of AG returned to `receiver`.
  function redeem(uint256 shares, address receiver, address owner, uint256 minAmountOut)
    external
    returns (uint256 assets);

  /// @notice Redeems shares and converts to a specific non-AG token with slippage protection (5% fee).
  /// @dev Converts all intermediate tokens to AG and swaps through the configured router. If any
  ///      `recentlyDeletedTokens` exist, the caller also receives proportional balances of those tokens.
  /// @param shares Vault shares to burn.
  /// @param receiver Address receiving the target token.
  /// @param owner Address whose shares are burned.
  /// @param currency Token to receive instead of AG.
  /// @param minAmountOut Minimum amount of currency expected.
  /// @return outputAmount Amount of `currency` transferred to `receiver` after fees.
  function redeemToOther(uint256 shares, address receiver, address owner, Currency currency, uint256 minAmountOut)
    external
    returns (uint256 outputAmount);

  /// @notice Returns the total value of vault assets in AG token terms.
  function totalAssets() external view returns (uint256);

  /// @notice Standard ERC4626 withdraw (capped by idle liquidity) – burns shares for a specific AG amount.
  /// @dev Runs the AG redemption path; if any `recentlyDeletedTokens` exist, the caller also receives proportional
  ///      balances of those tokens.
  /// @param assets Desired amount of AG to withdraw.
  /// @param receiver Address receiving the AG.
  /// @param owner Address whose shares are burned.
  /// @return shares Number of shares burned to satisfy the withdrawal.
  function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
}
