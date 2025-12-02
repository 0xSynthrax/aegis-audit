// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC4626 } from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { IERC721Receiver } from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { PositionInfoLibrary, PositionInfo } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";

import { AegisTypes } from "./libraries/AegisTypes.sol";
import { IAegisErrors } from "./interfaces/IAegisErrors.sol";
import { IAegisDFF } from "./interfaces/IAegisDFF.sol";
import { PoolRegistry } from "./libraries/PoolRegistry.sol";
import { AegisDFFRedeemLib } from "./libraries/AegisDFFRedeemLib.sol";
import { AegisDFFPositionLib } from "./libraries/AegisDFFPositionLib.sol";
import { AegisDFFAssetLib } from "./libraries/AegisDFFAssetLib.sol";
import { AegisDFFTwapGuard } from "./libraries/AegisDFFTwapGuard.sol";
import { IUniversalRouter } from "./interfaces/external/IUniversalRouter.sol";

import {
  MAX_BPS, POSITIONS_FEE_BPS, OTHER_FEE_BPS, MAX_TWAP_PERIOD, MAX_TICK_DEVIATION
} from "./libraries/Constants.sol";

/// @title AegisDFF
/// @notice Vault that manages Uniswap v4 positions via PositionManager NFTs
contract AegisDFF is ERC4626, Ownable, ReentrancyGuard, IERC721Receiver, IAegisErrors, IAegisDFF {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using SafeERC20 for IERC20;
  using PositionInfoLibrary for PositionInfo;
  using PoolRegistry for PoolRegistry.State;

  IAllowanceTransfer public immutable override PERMIT2;
  IPoolManager public immutable override POOL_MANAGER;
  IPositionManager public immutable override POSITION_MANAGER;
  IAegisRouterV1 public override aegisRouter;
  IAegisEngine public override aegisEngine;
  IUniversalRouter public immutable override UNIVERSAL_ROUTER;
  uint256 public immutable override REBALANCE_START;
  address public immutable override EMERGENCY_OWNER;

  // ========== STATE VARIABLES ==========

  // Pool registry
  PoolRegistry.State private _poolRegistry;

  // Hook configuration
  mapping(IHooks => AegisTypes.HookVariant) private _hookVariants;

  // Unified TWAP guard configuration (shared between rebalance and redeem)
  uint32 private _twapPeriod;
  uint32 private _auxTwapPeriod;

  // Operation-specific tick deviation thresholds
  uint24 private _rebalanceTwapMaxTicks;
  uint24 private _redeemTwapMaxTicks;

  // Recently deleted tokens tracked for proportional redemptions
  Currency[] private _recentlyDeletedTokens;

  // ========== ERRORS ==========

  error HighVolatility(int24 twapTick, int24 spotTick, uint256 threshold);
  error UnexpectedNftSender(address sender);
  error NftLiquidityZero();
  error NftAgShortfall();
  error ZeroLiquidity();
  error TokenInUse();
  error TokenNotRecentlyDeleted();

  constructor(
    IERC20Metadata asset_,
    string memory chain_,
    IAllowanceTransfer permit2_,
    uint256 rebalanceStart_,
    IPoolManager poolManager_,
    IPositionManager positionManager_,
    IUniversalRouter universalRouter_,
    address emergencyOwner_
  )
    ERC20(string.concat("Aegis DFF-", chain_), string.concat("AGFF-", chain_))
    ERC4626(IERC20(address(asset_)))
    Ownable(msg.sender)
  {
    if (rebalanceStart_ < block.timestamp) revert InvalidStart();
    if (emergencyOwner_ == address(0)) revert NullAddress();

    PERMIT2 = permit2_;
    POOL_MANAGER = poolManager_;
    POSITION_MANAGER = positionManager_;
    UNIVERSAL_ROUTER = universalRouter_;
    REBALANCE_START = rebalanceStart_;
    EMERGENCY_OWNER = emergencyOwner_;

    // Unified TWAP periods for both rebalance and redeem operations
    _twapPeriod = 60; // 1 minute TWAP
    _auxTwapPeriod = 300; // 5 minute auxiliary TWAP

    // Different tick deviation thresholds: rebalance is stricter, redeem is more lenient
    _rebalanceTwapMaxTicks = 10;
    _redeemTwapMaxTicks = 100;

    // Mint initial 1 billion shares to deployer
    _mint(msg.sender, 1_000_000_000 * 10 ** decimals());
  }

  // ---------- Modifiers ----------

  modifier rebalanceCheck(PoolId pid) {
    if (block.timestamp < REBALANCE_START) revert RebalanceNotStarted();

    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();

    // Use dual TWAP protection to prevent price manipulation attacks
    AegisDFFTwapGuard.enforceRebalanceTwapGuard(
      POOL_MANAGER, _twapPeriod, _auxTwapPeriod, _rebalanceTwapMaxTicks, pid, slot
    );
    _;
  }

  modifier onlyEmergencyOwner() {
    if (msg.sender != EMERGENCY_OWNER) revert OnlyEmergencyOwner();
    _;
  }

  // ---------- Getters ----------

  /// @inheritdoc IAegisDFF
  function poolIds(uint8 index) public view override returns (PoolId) {
    return _poolRegistry.getPoolId(index);
  }

  /// @inheritdoc IAegisDFF
  function poolCount() public view override returns (uint8) {
    return _poolRegistry.count();
  }

  /// @inheritdoc IAegisDFF
  function pools(PoolId pid) public view override returns (AegisTypes.PoolData memory) {
    return _poolRegistry.getData(pid);
  }

  /// @inheritdoc IAegisDFF
  function poolIndex(PoolId pid) public view override returns (uint8) {
    return _poolRegistry.getIndex(pid);
  }

  /// @inheritdoc IAegisDFF
  function hookConfigs(IHooks hook) public view override returns (AegisTypes.HookVariant variant, address engine) {
    variant = _hookVariants[hook];
    // For V2 hooks, return the stored engine
    if (variant == AegisTypes.HookVariant.V2) {
      engine = address(aegisEngine);
    }
    return (variant, engine);
  }

  /// @inheritdoc IAegisDFF
  function getPoolInfo(PoolId pid)
    external
    view
    override
    returns (AegisTypes.HookVariant variant, PoolKey memory key, address engine, uint256 baseId, uint256 limitId)
  {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();

    // For V2 pools, return the stored engine address
    if (slot.variant == AegisTypes.HookVariant.V2) {
      engine = address(aegisEngine);
    }

    return (slot.variant, slot.key, engine, slot.baseId, slot.limitId);
  }

  /// @inheritdoc IAegisDFF
  function isPoolActive(PoolId pid) external view override returns (bool) {
    return _poolRegistry.isActive(pid);
  }

  /// @inheritdoc IAegisDFF
  function activePoolCount() external view override returns (uint8) {
    return _poolRegistry.count();
  }

  /// @inheritdoc IAegisDFF
  function twapPeriod() external view override returns (uint32) {
    return _twapPeriod;
  }

  /// @inheritdoc IAegisDFF
  function auxTwapPeriod() external view override returns (uint32) {
    return _auxTwapPeriod;
  }

  /// @inheritdoc IAegisDFF
  function rebalanceTwapMaxTicks() external view override returns (uint24) {
    return _rebalanceTwapMaxTicks;
  }

  /// @inheritdoc IAegisDFF
  function redeemTwapMaxTicks() external view override returns (uint24) {
    return _redeemTwapMaxTicks;
  }

  // ---------- Admin ----------

  /// @inheritdoc IAegisDFF
  function approveToken(address token) external override onlyOwner {
    // ERC20 approval to Permit2
    IERC20(token).approve(address(PERMIT2), type(uint256).max);

    // Permit2 approvals to all trusted contracts
    PERMIT2.approve(token, address(POSITION_MANAGER), type(uint160).max, type(uint48).max);
    if (address(aegisRouter) != address(0)) {
      PERMIT2.approve(token, address(aegisRouter), type(uint160).max, type(uint48).max);
    }
    PERMIT2.approve(token, address(UNIVERSAL_ROUTER), type(uint160).max, type(uint48).max);
  }

  /// @inheritdoc IAegisDFF
  function revokeApproval(address token, address spender) external override onlyOwner {
    if (spender == address(0)) revert NullAddress();

    IERC20(token).approve(spender, 0);
    PERMIT2.approve(token, spender, 0, 0);
  }

  /// @inheritdoc IAegisDFF
  function setAegisRouter(IAegisRouterV1 aegisRouter_) external override onlyOwner {
    if (address(aegisRouter_) == address(0)) revert NullAddress();
    aegisRouter = aegisRouter_;

    // Get and store the engine address
    IAegisEngine engine = aegisRouter_.AEGIS_ENGINE();
    if (address(engine) != address(0)) {
      aegisEngine = engine;
      engine.setOperator(address(aegisRouter_), true);
    }
  }

  /// @inheritdoc IAegisDFF
  function setV1Hook(IHooks hook, bool allowed) external override onlyOwner {
    if (address(hook) == address(0)) revert InvalidHook();
    if (allowed) {
      _hookVariants[hook] = AegisTypes.HookVariant.V1;
    } else {
      delete _hookVariants[hook];
    }

  }

  /// @inheritdoc IAegisDFF
  function setTwapPeriods(uint32 newTwapPeriod, uint32 newAuxTwapPeriod) external override onlyOwner {
    if (newTwapPeriod > MAX_TWAP_PERIOD) revert InvalidTwapPeriod();
    if (newAuxTwapPeriod > MAX_TWAP_PERIOD) revert InvalidTwapPeriod();
    _twapPeriod = newTwapPeriod;
    _auxTwapPeriod = newAuxTwapPeriod;

    emit TwapPeriodsSet(newTwapPeriod, newAuxTwapPeriod);
  }

  /// @inheritdoc IAegisDFF
  function setRebalanceTwapMaxTicks(uint24 newMaxTicks) external override onlyOwner {
    if (newMaxTicks > MAX_TICK_DEVIATION) revert InvalidTickDeviation();
    _rebalanceTwapMaxTicks = newMaxTicks;

    emit RebalanceTwapMaxTicksSet(newMaxTicks);
  }

  /// @inheritdoc IAegisDFF
  function setV2Hook(IHooks hook, bool allowed) external override onlyOwner {
    if (address(hook) == address(0)) revert InvalidHook();
    if (!allowed) {
      delete _hookVariants[hook];
      return;
    }

    // Require router to be set before allowing V2 hooks
    if (address(aegisRouter) == address(0)) revert EngineMissing();

    // Verify the hook has the same engine as our stored engine
    if (address(aegisEngine) != address(IAegisHook(address(hook)).AEGIS_ENGINE())) revert EngineMismatch();

    _hookVariants[hook] = AegisTypes.HookVariant.V2;

  }

  /// @inheritdoc IAegisDFF
  function setRedeemTwapMaxTicks(uint24 newMaxTicks) external override onlyOwner {
    if (newMaxTicks > MAX_TICK_DEVIATION) revert InvalidTickDeviation();
    _redeemTwapMaxTicks = newMaxTicks;

    emit RedeemTwapMaxTicksSet(newMaxTicks);
  }

  // ---------- Pool registry ----------

  /// @inheritdoc IAegisDFF
  function addPool(PoolKey calldata key) external override onlyOwner returns (PoolId pid, uint8 idx) {
    pid = key.toId();

    Currency assetCurrency = Currency.wrap(asset());
    Currency currency0 = key.currency0;
    Currency currency1 = key.currency1;
    if (!(currency0 == assetCurrency) && !(currency1 == assetCurrency)) revert PoolMissingAsset();

    // Ensure the non-AG token is not already used in another pool
    if (!(currency0 == assetCurrency) && _tokenUsedInPools(currency0)) revert TokenInUse();
    if (!(currency1 == assetCurrency) && _tokenUsedInPools(currency1)) revert TokenInUse();

    AegisTypes.HookVariant variant = _hookVariants[key.hooks];
    if (variant == AegisTypes.HookVariant.None) revert HookNotAllowed();

    // Validate pool is initialized (which implicitly validates non-identical currencies and valid tick spacing)
    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, pid);
    if (sqrtPriceX96 == 0) revert PoolNotInitialized();

    if (!(currency0 == assetCurrency)) {
      _clearRecentlyDeletedToken(currency0, true);
    }
    if (!(currency1 == assetCurrency)) {
      _clearRecentlyDeletedToken(currency1, true);
    }

    bytes32 registrySlot = _poolRegistrySlot();
    (pid, idx) = PoolRegistry.add(registrySlot, key, variant);

    emit PoolAdded(pid, idx, key);
  }

  /// @inheritdoc IAegisDFF
  function removePool(PoolId pid) external override onlyOwner {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();

    PoolKey memory key = slot.key;

    uint8 idx = _removePool(pid);

    Currency assetCurrency = Currency.wrap(asset());
    Currency token0 = key.currency0;
    Currency token1 = key.currency1;

    if (!(token0 == assetCurrency) && !_tokenUsedInPools(token0)) {
      _addRecentlyDeletedToken(token0);
    }
    if (!(token1 == assetCurrency) && !_tokenUsedInPools(token1)) {
      _addRecentlyDeletedToken(token1);
    }

    emit PoolRemoved(pid, idx);
  }

  /// @inheritdoc IAegisDFF
  function removeRecentlyDeletedToken(Currency token) external override onlyOwner {
    if (!_clearRecentlyDeletedToken(token, true)) {
      revert TokenNotRecentlyDeleted();
    }
  }

  /// @inheritdoc IAegisDFF
  function emergencyWithdraw(Currency token, uint256 amount, address to) 
  external override onlyEmergencyOwner nonReentrant {
    if (to == address(0)) revert NullAddress();

    Currency assetCurrency = Currency.wrap(asset());

    if (token == assetCurrency || _tokenUsedInPools(token) || _isRecentlyDeletedToken(token)) {
      revert TokenInUse();
    }

    token.transfer(to, amount);
    emit EmergencyWithdrawal(token, amount, to);
  }

  /// @inheritdoc IAegisDFF
  function listActivePools() external view override returns (PoolId[] memory ids, PoolKey[] memory keys) {
    return _poolRegistry.listAll();
  }

  /// @inheritdoc IAegisDFF
  function recentlyDeletedTokens() external view override returns (Currency[] memory tokens) {
    uint256 length = _recentlyDeletedTokens.length;
    tokens = new Currency[](length);
    for (uint256 i = 0; i < length; ++i) {
      tokens[i] = _recentlyDeletedTokens[i];
    }
  }

  /// @inheritdoc IAegisDFF
  function isRecentlyDeleted(Currency token) public view override returns (bool) {
    return _isRecentlyDeletedToken(token);
  }

  /// @inheritdoc IAegisDFF
  function getPoolPositions(PoolId pid) external view override returns (uint256 base, uint256 limit) {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();
    return (slot.baseId, slot.limitId);
  }

  // ---------- Liquidity management ----------

  /// @inheritdoc IAegisDFF
  function seedPool(PoolId pid, uint256 agAmount) external override onlyOwner nonReentrant returns (uint256 tokenId) {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();

    // Check pool is registered and has no existing positions
    if (slot.baseId != 0 || slot.limitId != 0) revert ActivePositions();

    // Enforce TWAP guard to prevent seeding at manipulated prices
    AegisDFFTwapGuard.enforceRebalanceTwapGuard(
      POOL_MANAGER, _twapPeriod, _auxTwapPeriod, _rebalanceTwapMaxTicks, pid, slot
    );

    // Get current pool state
    (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(POOL_MANAGER, pid);
    if (sqrtPriceX96 == 0) revert PoolNotInitialized();

    // Determine if AG is token0
    Currency assetCurrency = Currency.wrap(asset());
    Currency currency0 = slot.key.currency0;
    bool agIsToken0 = currency0 == assetCurrency;

    // Calculate range: from closest tick on AG side to infinity
    // Must be at least 1 full tick spacing away from current tick
    int24 tickSpacing = slot.key.tickSpacing;
    int24 tickLower;
    int24 tickUpper;
    (int24 fullRangeLower, int24 fullRangeUpper) = AegisDFFPositionLib.getFullRangeTicks(tickSpacing);

    if (agIsToken0) {
      // AG is token0, position should be above current price
      // Start from 1 spacing above aligned tick
      tickLower = AegisDFFPositionLib.alignTickToSpacing(tick, tickSpacing, true) + tickSpacing;
      tickUpper = fullRangeUpper;
    } else {
      // AG is token1, position should be below current price
      // End at aligned current tick
      tickLower = fullRangeLower;
      tickUpper = AegisDFFPositionLib.alignTickToSpacing(tick, tickSpacing, false);
    }

    // Calculate liquidity for one-sided position
    uint128 liquidity = AegisDFFPositionLib.getLiquidityForSingleSide(tickLower, tickUpper, agAmount, agIsToken0);
    if (liquidity == 0) revert ZeroLiquidity();

    // Mint position via PositionManager
    tokenId = AegisDFFPositionLib.mintPosition(
      POSITION_MANAGER,
      slot.key,
      tickLower,
      tickUpper,
      uint256(liquidity),
      agIsToken0 ? agAmount : 0,
      agIsToken0 ? 0 : agAmount
    );

    // Store tokenId in limit position
    slot.limitId = tokenId;

    emit PoolSeeded(pid, agAmount, liquidity, tickLower, tickUpper, tokenId);
  }

  /// @inheritdoc IAegisDFF
  function seedPoolFromPosition(PoolId pid, uint256 tokenId) external override onlyOwner nonReentrant {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();
    // Check pool has no existing positions
    if (slot.baseId != 0 || slot.limitId != 0) revert ActivePositions();

    // Get current pool state
    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, pid);
    if (sqrtPriceX96 == 0) revert PoolNotInitialized();

    // Transfer NFT from user to vault
    IERC721(address(POSITION_MANAGER)).safeTransferFrom(msg.sender, address(this), tokenId);

    // Verify position matches the pool
    (PoolKey memory nftKey,) = POSITION_MANAGER.getPoolAndPositionInfo(tokenId);
    if (PoolId.unwrap(pid) != PoolId.unwrap(nftKey.toId())) revert PoolTokenMismatch();

    // Verify position has liquidity
    uint128 liquidity = POSITION_MANAGER.getPositionLiquidity(tokenId);
    if (liquidity == 0) revert NftLiquidityZero();

    // Store tokenId in limit position (seeding always goes to limit)
    slot.limitId = tokenId;

    emit PoolSeededFromNft(pid, tokenId, 0, 0, liquidity, 0, 0);
  }

  /// @inheritdoc IAegisDFF
  function rebalanceFullRange(PoolId pid, bool consumeAllAg)
    external
    override
    onlyOwner
    rebalanceCheck(pid)
    returns (uint128 baseLiquidity, uint128 limitLiquidity)
  {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    _ensureSeeded(slot, pid);

    // Rebalance via library (0, 0 for both means full range base with auto-tail limit)
    (baseLiquidity, limitLiquidity) = AegisDFFPositionLib.rebalanceVault(
      POOL_MANAGER,
      POSITION_MANAGER,
      PERMIT2,
      aegisRouter,
      Currency.wrap(asset()),
      pid,
      slot,
      0, // baseLower (0 = full range)
      0, // baseUpper (0 = full range)
      0, // limitLower (0 = auto-calculate tail)
      0, // limitUpper (0 = auto-calculate tail)
      consumeAllAg
    );

    emit Rebalanced(pid, baseLiquidity, limitLiquidity);
  }

  /// @inheritdoc IAegisDFF
  function rebalanceArbitraryRange(
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    bool consumeAllAg
  ) external override onlyOwner rebalanceCheck(pid) returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    _ensureSeeded(slot, pid);

    // Rebalance via library with custom range (0, 0 for limit = auto-calculate tail)
    (baseLiquidity, limitLiquidity) = AegisDFFPositionLib.rebalanceVault(
      POOL_MANAGER,
      POSITION_MANAGER,
      PERMIT2,
      aegisRouter,
      Currency.wrap(asset()),
      pid,
      slot,
      baseLower,
      baseUpper,
      limitLower,
      limitUpper,
      consumeAllAg
    );

    emit Rebalanced(pid, baseLiquidity, limitLiquidity);
  }

  /// @inheritdoc IAegisDFF
  function collectFees(PoolId pid) external override onlyOwner returns (uint256 amountToken0, uint256 amountToken1) {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();

    Currency currency0 = slot.key.currency0;
    Currency currency1 = slot.key.currency1;

    uint256 balance0Before = currency0.balanceOfSelf();
    uint256 balance1Before = currency1.balanceOfSelf();

    // Collect from base position if exists
    if (slot.baseId != 0) {
      AegisDFFPositionLib.collectFees(POSITION_MANAGER, slot.key, slot.baseId);
    }

    // Collect from limit position if exists
    if (slot.limitId != 0) {
      AegisDFFPositionLib.collectFees(POSITION_MANAGER, slot.key, slot.limitId);
    }

    amountToken0 = currency0.balanceOfSelf() - balance0Before;
    amountToken1 = currency1.balanceOfSelf() - balance1Before;

    emit FeesCollected(pid, amountToken0, amountToken1);
  }

  // ---------- Migration ----------

  /// @inheritdoc IAegisDFF
  function migratePoolFromV1ToV2(
    PoolId v1PoolId,
    PoolKey calldata v2PoolKey,
    uint128 minBaseLiquidity,
    uint128 minLimitLiquidity
  ) external override onlyOwner rebalanceCheck(v1PoolId) returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    // ========== VALIDATION PHASE ==========

    AegisTypes.PoolData storage v1Slot = _poolRegistry.getData(v1PoolId);
    PoolId v2PoolId = v2PoolKey.toId();

    // Validate V1 pool variant
    if (v1Slot.variant != AegisTypes.HookVariant.V1) revert InvalidHookVariant();

    // Validate V2 pool key is for a V2 hook and isnt stored already
    if (_poolRegistry.isActive(v2PoolId)) revert PoolAlreadyExists();
    AegisTypes.HookVariant v2Variant = _hookVariants[v2PoolKey.hooks];
    if (v2Variant == AegisTypes.HookVariant.None) revert HookNotAllowed();
    if (v2Variant != AegisTypes.HookVariant.V2) revert InvalidHookVariant();

    // Ensure destination pool is initialized before proceeding
    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, v2PoolId);
    if (sqrtPriceX96 == 0) revert PoolNotInitialized();

    // Ensure both pools use the same currency pair
    Currency assetCurrency = Currency.wrap(asset());
    Currency v1Currency0 = v1Slot.key.currency0;
    Currency v1Currency1 = v1Slot.key.currency1;
    Currency v2Currency0 = v2PoolKey.currency0;
    Currency v2Currency1 = v2PoolKey.currency1;

    // Validate currency pairs match
    if (!(v1Currency0 == v2Currency0) || !(v1Currency1 == v2Currency1)) {
      revert InvalidMigration();
    }

    // ========== POSITION TRANSFER PHASE ==========

    // Transfer V1 position tokenIds (will be pulled by rebalanceVault)
    uint256 baseTokenId = v1Slot.baseId;
    uint256 limitTokenId = v1Slot.limitId;

    // Clear V1 slot positions before removing pool
    v1Slot.baseId = 0;
    v1Slot.limitId = 0;

    // ========== REGISTRY UPDATE PHASE ==========

    // Remove V1 pool from vault registry
    uint8 v1Idx = _removePool(v1PoolId);

    // Add V2 pool to vault registry
    uint8 v2Idx;
    (v2PoolId, v2Idx) = PoolRegistry.add(_poolRegistrySlot(), v2PoolKey, AegisTypes.HookVariant.V2);

    // Get the newly added pool slot and update positions
    AegisTypes.PoolData storage v2Slot = _poolRegistry.getData(v2PoolId);
    v2Slot.baseId = baseTokenId; // Transferred from V1
    v2Slot.limitId = limitTokenId; // Transferred from V1

    // ========== REDEPLOYMENT PHASE ==========

    // Enforce TWAP guard on destination pool before redeployment
    AegisDFFTwapGuard.enforceRebalanceTwapGuard(
      POOL_MANAGER, _twapPeriod, _auxTwapPeriod, _rebalanceTwapMaxTicks, v2PoolId, v2Slot
    );

    // Rebalance V2 pool: pulls transferred V1 positions and redeploys to V2
    (baseLiquidity, limitLiquidity) = AegisDFFPositionLib.rebalanceVault(
      POOL_MANAGER,
      POSITION_MANAGER,
      PERMIT2,
      aegisRouter,
      assetCurrency,
      v2PoolId,
      v2Slot,
      0, // baseLower (0 = full range)
      0, // baseUpper (0 = full range)
      0, // limitLower (0 = auto-calculate tail)
      0, // limitUpper (0 = auto-calculate tail)
      false
    );

    // ========== VALIDATION & EVENTS PHASE ==========

    // Validate minimum liquidity requirements (0 means no minimum)
    if (baseLiquidity < minBaseLiquidity) {
      revert InsufficientLiquidity();
    }
    if (limitLiquidity < minLimitLiquidity) {
      revert InsufficientLiquidity();
    }

    emit PoolRemoved(v1PoolId, v1Idx);
    emit PoolAdded(v2PoolId, v2Idx, v2PoolKey);
    emit PoolMigrated(v1PoolId, v2PoolId, baseLiquidity, limitLiquidity);
  }

  /// @inheritdoc IAegisDFF
  function dismantlePositions(PoolId pid) external override onlyOwner {
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (!slot.used) revert UnknownPool();

    uint256 baseId = slot.baseId;
    uint256 limitId = slot.limitId;

    // Pull base position if exists
    if (baseId != 0) {
      AegisDFFPositionLib.pullPosition(POSITION_MANAGER, slot, baseId);
      slot.baseId = 0;
    }

    // Pull limit position if exists
    if (limitId != 0) {
      AegisDFFPositionLib.pullPosition(POSITION_MANAGER, slot, limitId);
      slot.limitId = 0;
    }

    // Withdraw all engine shares if V2 pool
    if (slot.variant == AegisTypes.HookVariant.V2) {
      AegisDFFPositionLib.withdrawAllEngineShares(aegisRouter, aegisEngine, slot.key, pid);
    }
  }

  // ---------- Redemption ----------

  /// @inheritdoc IAegisDFF
  function redeemFromPositions(uint256 shares, address receiver, address owner, uint256[] calldata minAmountsOut)
    external
    override
    nonReentrant
    returns (Currency[] memory tokens, uint256[] memory amounts)
  {
    // No TWAP guard - user provides own slippage protection via minAmountsOut
    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    uint256 supply = totalSupply();
    uint256 netBps = MAX_BPS - POSITIONS_FEE_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);
    (tokens, amounts) = AegisDFFRedeemLib.redeemFromPositions(ctx, _poolRegistry);

    // Verify slippage protection
    if (minAmountsOut.length > 0 && tokens.length != minAmountsOut.length) {
      revert InsufficientOutput();
    }
    for (uint256 i = 0; i < minAmountsOut.length; i++) {
      if (amounts[i] < minAmountsOut[i]) {
        revert InsufficientOutput();
      }
    }

    _burn(ctx.owner, ctx.shares);

    // Transfer recently deleted tokens proportionally with fee
    _transferRecentlyDeletedTokens(receiver, shares, supply, netBps);

    emit Redeemed(owner, receiver, shares, Currency.wrap(address(0)), 0);
  }

  /// @inheritdoc IAegisDFF
  function deposit(uint256 assets, address receiver) public override(ERC4626, IAegisDFF) returns (uint256 shares) {
    revert FunctionDisabled();
  }


  /// @inheritdoc IAegisDFF
  function mint(uint256 shares, address receiver) public override(ERC4626, IAegisDFF) returns (uint256 assets) {
    revert FunctionDisabled();
  }

  /// @inheritdoc IAegisDFF
  function maxMint(address) public pure override(ERC4626, IAegisDFF) returns (uint256) {
    revert FunctionDisabled();
  }

  /// @inheritdoc IAegisDFF
  function maxDeposit(address) public pure override(ERC4626, IAegisDFF) returns (uint256) {
    revert FunctionDisabled();
  }
  
  /// @inheritdoc IAegisDFF
  function previewMint(uint256) public pure override(ERC4626, IAegisDFF) returns (uint256) {
    revert FunctionDisabled();
  }

  /// @inheritdoc IAegisDFF
  function previewDeposit(uint256) public pure override(ERC4626, IAegisDFF) returns (uint256) {
    revert FunctionDisabled();
  }

  /// @inheritdoc IAegisDFF
  function redeem(uint256 shares, address receiver, address owner)
    public
    override(ERC4626, IAegisDFF)
    nonReentrant
    returns (uint256 assets)
  {
    // Enforce TWAP guard to prevent price manipulation
    AegisDFFTwapGuard.enforceRedeemTwapGuard(
      POOL_MANAGER, _poolRegistry, _twapPeriod, _auxTwapPeriod, _redeemTwapMaxTicks
    );

    assets = _redeemToAg(shares, receiver, owner);
  }

  /// @inheritdoc IAegisDFF
  function redeem(uint256 shares, address receiver, address owner, uint256 minAmountOut)
    external
    override
    nonReentrant
    returns (uint256 assets)
  {
    // No TWAP guard - user provides own slippage protection via minAmountOut
    assets = _redeemToAg(shares, receiver, owner);
    if (assets < minAmountOut) revert InsufficientOutput();
  }

  /// @inheritdoc IAegisDFF
  function redeemToOther(uint256 shares, address receiver, address owner, Currency currency, uint256 minAmountOut)
    external
    override
    nonReentrant
    returns (uint256 outputAmount)
  {
    // No TWAP guard - user provides own slippage protection via minAmountOut
    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (currency == Currency.wrap(asset())) revert InvalidToken();
    if (!_tokenUsedInPools(currency)) revert RedemptionRouteMissing(currency);
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    uint256 supply = totalSupply();
    uint256 netBps = MAX_BPS - OTHER_FEE_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);
    outputAmount = AegisDFFRedeemLib.redeemToOther(ctx, currency, _poolRegistry);

    // Verify slippage protection
    if (outputAmount < minAmountOut) {
      revert InsufficientOutput();
    }

    _burn(ctx.owner, ctx.shares);

    if (outputAmount > 0) {
      currency.transfer(ctx.receiver, outputAmount);
    }

    // Transfer recently deleted tokens proportionally with 5% fee
    _transferRecentlyDeletedTokens(receiver, shares, supply, netBps);

    emit Redeemed(owner, receiver, shares, currency, outputAmount);
  }

  /// @inheritdoc IAegisDFF
  function totalAssets() public view override(ERC4626, IAegisDFF) returns (uint256) {
    return AegisDFFAssetLib.computeTotalAssets(
      Currency.wrap(asset()), POOL_MANAGER, POSITION_MANAGER, aegisEngine, _poolRegistry
    );
  }

  /// @inheritdoc IAegisDFF
  function withdraw(uint256 assets, address receiver, address owner)
    public
    override(ERC4626, IAegisDFF)
    nonReentrant
    returns (uint256 shares)
  {
    if (assets == 0) revert ZeroAssets();

    // Enforce TWAP guard to prevent price manipulation
    AegisDFFTwapGuard.enforceRedeemTwapGuard(
      POOL_MANAGER, _poolRegistry, _twapPeriod, _auxTwapPeriod, _redeemTwapMaxTicks
    );

    // Calculate shares proportionally to total assets
    uint256 supply = totalSupply();
    uint256 totalAssets_ = totalAssets();
    if (supply == 0 || totalAssets_ == 0) revert ZeroShares();

    shares = Math.mulDiv(assets, supply, totalAssets_);
    if (shares == 0) revert ZeroShares();

    // Cap at available balance
    uint256 ownerBalance = balanceOf(owner);
    if (shares > ownerBalance) {
      shares = ownerBalance;
    }

    uint256 assetsOut = _redeemToAg(shares, receiver, owner);
    if (assetsOut == 0) revert NoAssetsSent();

    emit Withdrawn(owner, receiver, shares, assetsOut);
    return shares;
  }

  // ---------- Internal helpers ----------

  function _redeemToAg(uint256 shares, address receiver, address owner) internal returns (uint256 assets) {
    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    Currency agToken = Currency.wrap(asset());
    uint256 supply = totalSupply();
    if (supply == 0) revert NoSharesOutstanding();
    if (shares > supply) revert RedeemExceedsSupply();

    uint256 netBps = MAX_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);

    uint256 agFromPools = AegisDFFRedeemLib.redeemToAsset(ctx, _poolRegistry);
    assets = agFromPools;

    _burn(owner, shares);

    if (assets == 0) {
      return 0;
    }

    agToken.transfer(receiver, assets);

    // Transfer recently deleted tokens proportionally (no fee for redeem to AG)
    _transferRecentlyDeletedTokens(receiver, shares, supply, netBps);

    emit Redeemed(owner, receiver, shares, Currency.wrap(asset()), assets);

    return assets;
  }

  function onERC721Received(address, address, uint256 tokenId, bytes calldata) external override returns (bytes4) {
    if (msg.sender != address(POSITION_MANAGER)) revert UnexpectedNftSender(msg.sender);

    // Validate the NFT is for a registered pool
    (PoolKey memory nftKey,) = POSITION_MANAGER.getPoolAndPositionInfo(tokenId);
    PoolId pid = nftKey.toId();
    if (!_poolRegistry.isActive(pid)) revert UnknownPool();

    return IERC721Receiver.onERC721Received.selector;
  }

  receive() external payable { }

  function _buildRedeemContextV2(address receiver, address owner, uint256 shares, uint256 supply, uint256 netBps)
    internal
    view
    returns (AegisDFFRedeemLib.RedeemContext memory ctx)
  {
    ctx.agToken = Currency.wrap(asset());
    ctx.supply = supply;
    ctx.receiver = receiver;
    ctx.owner = owner;
    ctx.shares = shares;
    ctx.positionManager = POSITION_MANAGER;
    ctx.poolManager = POOL_MANAGER;
    ctx.aegisRouter = aegisRouter;
    ctx.universalRouter = UNIVERSAL_ROUTER;
    ctx.permit2 = PERMIT2;
    ctx.netBps = netBps;
  }

  function _tokenUsedInPools(Currency currency) private view returns (bool) {
    uint8 count = _poolRegistry.count();
    for (uint8 i = 0; i < count; ++i) {
      PoolId pid = _poolRegistry.getPoolId(i);
      AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
      if (!slot.used) continue;
      if (slot.key.currency0 == currency || slot.key.currency1 == currency) {
        return true;
      }
    }
    return false;
  }

  function _addRecentlyDeletedToken(Currency token) private {
    if (token.isAddressZero() || _isRecentlyDeletedToken(token)) {
      return;
    }

    _recentlyDeletedTokens.push(token);
    emit RecentlyDeletedTokenAdded(token);
  }

  function _clearRecentlyDeletedToken(Currency token, bool emitEvent) private returns (bool removed) {
    // Locate the token in the array; returns false if it is not currently marked as recently deleted.
    (uint256 index, bool found) = _findRecentlyDeletedTokenIndex(token);
    if (!found) {
      return false;
    }

    uint256 lastIndex = _recentlyDeletedTokens.length - 1;

    // If the token is not already the last element, move the last token into its slot
    // order does not matter for this list.
    if (index != lastIndex) {
      Currency lastToken = _recentlyDeletedTokens[lastIndex];
      _recentlyDeletedTokens[index] = lastToken;
    }

    // Remove the duplicated tail entry.
    _recentlyDeletedTokens.pop();

    // Emit the removal event only when requested (e.g., by owner actions).
    if (emitEvent) {
      emit RecentlyDeletedTokenRemoved(token);
    }

    return true;
  }

  function _isRecentlyDeletedToken(Currency token) private view returns (bool) {
    (, bool found) = _findRecentlyDeletedTokenIndex(token);
    return found;
  }

  function _findRecentlyDeletedTokenIndex(Currency token) private view returns (uint256 index, bool found) {
    uint256 length = _recentlyDeletedTokens.length;
    for (uint256 i = 0; i < length; ++i) {
      if (_recentlyDeletedTokens[i] == token) {
        return (i, true);
      }
    }
    return (0, false);
  }

  function _ensureSeeded(AegisTypes.PoolData storage slot, PoolId pid) private view {
    if (slot.baseId != 0 || slot.limitId != 0) {
      return;
    }

    if (slot.variant == AegisTypes.HookVariant.V2) {
      (uint256 shareBalance,) = AegisDFFAssetLib.v2ShareInfo(pid, aegisEngine);
      if (shareBalance != 0) {
        return;
      }
    }

    revert UnseededPool();
  }

  function _poolRegistrySlot() private view returns (bytes32 slot) {
    PoolRegistry.State storage registry = _poolRegistry;
    assembly {
      slot := registry.slot
    }
  }

  function _removePool(PoolId pid) private returns (uint8 idx) {
    // V2 variants need to verify that the vault no longer owns engine shares
    AegisTypes.PoolData storage slot = _poolRegistry.getData(pid);
    if (slot.variant == AegisTypes.HookVariant.V2) {
      (uint256 shareBalance,) = AegisDFFAssetLib.v2ShareInfo(pid, aegisEngine);
      if (shareBalance != 0) revert ActivePositions();
    }

    // Remove via registry library
    idx = PoolRegistry.remove(_poolRegistrySlot(), pid);
  }

  function _transferRecentlyDeletedTokens(address receiver, uint256 shares, uint256 supply, uint256 netBps) private {
    uint256 deletedCount = _recentlyDeletedTokens.length;
    if (deletedCount == 0) return;

    for (uint256 i = 0; i < deletedCount; ++i) {
      Currency token = _recentlyDeletedTokens[i];
      uint256 balance = token.balanceOfSelf();
      if (balance == 0) continue;

      uint256 proportionalAmount = Math.mulDiv(balance, shares, supply);
      uint256 amountAfterFee = Math.mulDiv(proportionalAmount, netBps, MAX_BPS);

      if (amountAfterFee > 0) {
        token.transfer(receiver, amountAfterFee);
      }
    }
  }
}
