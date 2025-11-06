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
import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { IERC721Receiver } from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { PositionInfoLibrary, PositionInfo } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";

import { AegisTypes } from "./libraries/AegisTypes.sol";
import { IAegisErrors } from "./interfaces/IAegisErrors.sol";
import { IAegisDFF } from "./interfaces/IAegisDFF.sol";
import { AegisDFFStorage } from "./libraries/AegisDFFStorage.sol";
import { AegisDFFRedeemLib } from "./libraries/AegisDFFRedeemLib.sol";
import { AegisDFFPositionLib } from "./libraries/AegisDFFPositionLib.sol";
import { AegisDFFAssetLib } from "./libraries/AegisDFFAssetLib.sol";
import { AegisDFFTwapGuard } from "./libraries/AegisDFFTwapGuard.sol";
import { IUniversalRouter } from "./interfaces/external/IUniversalRouter.sol";

import { MAX_POOLS, MAX_BPS, POSITIONS_FEE_BPS, OTHER_FEE_BPS } from "./libraries/Constants.sol";

/// @title AegisDFF
/// @notice Vault that manages Uniswap v4 positions via PositionManager NFTs
contract AegisDFF is ERC4626, Ownable2Step, ReentrancyGuard, IERC721Receiver, IAegisErrors, IAegisDFF {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using SafeERC20 for IERC20;
  using PositionInfoLibrary for PositionInfo;

  IAllowanceTransfer public immutable override PERMIT2;
  IPoolManager public immutable override POOL_MANAGER;
  IPositionManager public immutable override POSITION_MANAGER;
  IAegisRouterV1 public immutable override AEGIS_ROUTER;
  IUniversalRouter public immutable override UNIVERSAL_ROUTER;
  uint256 public immutable override REBALANCE_START;

  error HighVolatility(int24 twapTick, int24 spotTick, uint256 threshold);
  error UnexpectedNftSender(address sender);
  error NftLiquidityZero();
  error NftAgShortfall();
  error ZeroLiquidity();

  constructor(
    IERC20Metadata asset_,
    string memory chain_,
    IAllowanceTransfer permit2_,
    uint256 rebalanceStart_,
    IPoolManager poolManager_,
    IPositionManager positionManager_,
    IAegisRouterV1 aegisRouter_, // FIXME: will the AegisRouterV1 be ready and deployed prior to DFF or will it have to be initialized later?
    IUniversalRouter universalRouter_
  )
    ERC20(string.concat("Aegis DFF-", chain_), string.concat("AGFF-", chain_))
    ERC4626(IERC20(address(asset_)))
    Ownable(msg.sender)
  {
    if (rebalanceStart_ < block.timestamp) revert InvalidStart();

    PERMIT2 = permit2_;
    POOL_MANAGER = poolManager_;
    POSITION_MANAGER = positionManager_;
    AEGIS_ROUTER = aegisRouter_;
    UNIVERSAL_ROUTER = universalRouter_;
    REBALANCE_START = rebalanceStart_;

    AegisDFFStorage.Layout storage stor = _layout();
    stor.twapPeriod = 60;
    stor.twapMaxTicks = 50;
    stor.redeemTwapPeriod = 60; // 1 minute TWAP
    stor.redeemAuxTwapPeriod = 300; // 5 minute auxiliary TWAP
    stor.redeemTwapMaxTicks = 100; // Default threshold

    // Mint initial 1 billion shares to deployer
    _mint(msg.sender, 1_000_000_000 * 10 ** decimals());
  }

  // ---------- Getters ----------

  /// @inheritdoc IAegisDFF
  function poolIds(uint256 index) public view override returns (PoolId) {
    return _layout().poolIds[index];
  }

  /// @inheritdoc IAegisDFF
  function poolCount() public view override returns (uint8) {
    return _layout().poolCount;
  }

  /// @inheritdoc IAegisDFF
  function pools(PoolId pid) public view override returns (AegisTypes.PoolSlot memory) {
    return _layout().pools[pid];
  }

  /// @inheritdoc IAegisDFF
  function poolIndex(PoolId pid) public view override returns (uint8) {
    return _layout().poolIndex[pid];
  }

  /// @inheritdoc IAegisDFF
  function hookConfigs(address hook)
    public
    view
    override
    returns (bool allowed, AegisTypes.HookVariant variant, address engine)
  {
    AegisDFFStorage.HookConfig storage cfg = _layout().hookConfigs[hook];
    return (cfg.allowed, cfg.variant, cfg.engine);
  }

  /// @inheritdoc IAegisDFF
  function getPoolInfo(PoolId pid)
    external
    view
    override
    returns (
      AegisTypes.HookVariant variant,
      PoolKey memory key,
      address engine,
      AegisTypes.PositionInfo memory posBase,
      AegisTypes.PositionInfo memory posLimit
    )
  {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    return (slot.variant, slot.key, slot.engine, slot.posBase, slot.posLimit);
  }

  /// @inheritdoc IAegisDFF
  function isPoolActive(PoolId pid) external view override returns (bool) {
    return _layout().pools[pid].used;
  }

  /// @inheritdoc IAegisDFF
  function activePoolCount() external view override returns (uint8) {
    return _layout().poolCount;
  }

  // ---------- Admin ----------

  /// @inheritdoc IAegisDFF
  function approveToken(address token) external onlyOwner {
    // ERC20 approval to Permit2
    IERC20(token).approve(address(PERMIT2), type(uint256).max);

    // Permit2 approvals to all trusted contracts
    PERMIT2.approve(token, address(POSITION_MANAGER), type(uint160).max, type(uint48).max);
    PERMIT2.approve(token, address(AEGIS_ROUTER), type(uint160).max, type(uint48).max);
    PERMIT2.approve(token, address(UNIVERSAL_ROUTER), type(uint160).max, type(uint48).max);
  }

  /// @inheritdoc IAegisDFF
  function setV1Hook(address hook, bool allowed) external override onlyOwner {
    if (hook == address(0)) revert InvalidHook();
    AegisDFFStorage.Layout storage stor = _layout();
    if (allowed) {
      // FIXME: is the "allowed" field redundant as if it exists in the config then is it not allowed?
      stor.hookConfigs[hook] =
        AegisDFFStorage.HookConfig({ allowed: true, variant: AegisTypes.HookVariant.V1, engine: address(0) });
    } else {
      delete stor.hookConfigs[hook];
    }
  }

  /// @inheritdoc IAegisDFF
  function setRebalanceTwapGuard(uint32 newTwapPeriod, uint256 newMaxTicks) external override onlyOwner {
    // FIXME: please don't inline magic numbers, instead declare them as constants
    if (newTwapPeriod > 1200) revert InvalidTwapPeriod();
    if (newMaxTicks > 200) revert InvalidTickDeviation();
    AegisDFFStorage.Layout storage stor = _layout();
    stor.twapPeriod = newTwapPeriod;
    stor.twapMaxTicks = newMaxTicks;
  }

  /// @inheritdoc IAegisDFF
  function setV2Hook(address hook, bool allowed) external override onlyOwner {
    if (hook == address(0)) revert InvalidHook();
    AegisDFFStorage.Layout storage stor = _layout();
    if (!allowed) {
      delete stor.hookConfigs[hook];
      return;
    }

    // FIXME: since we only initialize a single AegisRouterV1 contract which points to only a single AegisEngine
    // we'll want to use that AegisEngine and so there's no need to have "engine" as part of HookConfig
    address engineAddr = address(IAegisHook(hook).AEGIS_ENGINE());
    if (engineAddr == address(0)) revert EngineMissing();

    stor.hookConfigs[hook] =
      AegisDFFStorage.HookConfig({ allowed: true, variant: AegisTypes.HookVariant.V2, engine: engineAddr });

    // FIXME: this can be done in the same one time function that initializes the AegisRouter and AegisEngine contracts
    // The vault must allow the router to burn its engine shares during redemptions
    IAegisEngine(engineAddr).setOperator(address(AEGIS_ROUTER), true);
  }

  /// @inheritdoc IAegisDFF
  function setRedeemTwapGuard(uint32 newTwapPeriod, uint32 newAuxTwapPeriod, uint256 newMaxTicks)
    external
    override
    onlyOwner
  {
    // FIXME: no inline magic numbers please
    if (newTwapPeriod > 1200) revert InvalidTwapPeriod();
    if (newAuxTwapPeriod > 1200) revert InvalidTwapPeriod();
    if (newMaxTicks > 200) revert InvalidTickDeviation();
    AegisDFFStorage.Layout storage stor = _layout();
    stor.redeemTwapPeriod = newTwapPeriod;
    stor.redeemAuxTwapPeriod = newAuxTwapPeriod;
    stor.redeemTwapMaxTicks = newMaxTicks;
  }

  // ---------- Pool registry ----------

  /// @inheritdoc IAegisDFF
  function addPool(PoolKey calldata key) external override onlyOwner returns (PoolId pid, uint8 idx) {
    AegisDFFStorage.Layout storage stor = _layout();
    if (stor.poolCount >= MAX_POOLS) revert MaxPoolsExceeded();

    pid = key.toId();
    if (stor.pools[pid].used) revert PoolAlreadyExists();

    Currency assetCurrency = Currency.wrap(asset());
    Currency currency0 = key.currency0;
    Currency currency1 = key.currency1;

    // FIXME: IdenticalCurrencies and InvalidTickSpacing are unnecessary if you just validate that the pool is initialized in the V4 PoolManager
    // Validate currencies using Currency comparisons
    if (currency0 == currency1) revert IdenticalCurrencies();
    if (key.tickSpacing == 0) revert InvalidTickSpacing();
    if (!(currency0 == assetCurrency) && !(currency1 == assetCurrency)) revert PoolMissingAsset();

    AegisDFFStorage.HookConfig memory config = stor.hookConfigs[address(key.hooks)];
    if (!config.allowed) revert HookNotAllowed();

    idx = stor.poolCount;
    stor.poolIds[idx] = pid;
    stor.poolIndex[pid] = idx;
    stor.poolCount = idx + 1;

    stor.pools[pid] = AegisTypes.PoolSlot({
      used: true,
      variant: config.variant,
      key: key,
      posBase: AegisTypes.PositionInfo({ tokenId: 0 }), // FIXME: a PositionInfo struct seems unnecessary here, if you want more type safety then you should create a NftId user defined type
      posLimit: AegisTypes.PositionInfo({ tokenId: 0 }),
      engine: config.engine // FIXME: no need to store the engine, since there's(or will be) only 1 AegisEngine, and a V2 hook pool will point to that single AegisEngine
    });

    emit PoolAdded(pid, idx, key);
  }

  /// @inheritdoc IAegisDFF
  function removePool(PoolId pid) external override onlyOwner {
    // FIXME: "address(this)" below is unnecessary
    uint8 idx = _removePool(_layout(), pid, address(this));
    emit PoolRemoved(pid, idx);
  }

  /// @inheritdoc IAegisDFF
  function listActivePools() external view override returns (PoolId[] memory ids, PoolKey[] memory keys) {
    AegisDFFStorage.Layout storage stor = _layout();
    uint8 n = stor.poolCount;
    ids = new PoolId[](n);
    keys = new PoolKey[](n);
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      ids[i] = pid;
      keys[i] = stor.pools[pid].key;
    }
  }

  /// @inheritdoc IAegisDFF
  function getPoolPositions(PoolId pid)
    external
    view
    override
    returns (AegisTypes.PositionInfo memory base, AegisTypes.PositionInfo memory limit)
  {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();
    return (slot.posBase, slot.posLimit);
  }

  // ---------- Liquidity management ----------

  /// @inheritdoc IAegisDFF
  function seedPool(PoolId pid, uint256 agAmount) external override onlyOwner returns (uint256 tokenId) {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    // Check pool is registered and has no existing positions
    if (slot.posBase.tokenId != 0 || slot.posLimit.tokenId != 0) revert ActivePositions();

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
    int24 alignedTick = (tick / tickSpacing) * tickSpacing;

    // FIXME: there is a AegisDFFPositionLib alignTickToSpacing function that could be used here
    if (agIsToken0) {
      // AG is token0, position should be above current price
      // Start from 1 spacing above aligned tick
      tickLower = alignedTick + tickSpacing;
      tickUpper = TickMath.MAX_TICK - (TickMath.MAX_TICK % tickSpacing);
    } else {
      // AG is token1, position should be below current price
      // End at 1 spacing below aligned tick
      tickLower = TickMath.MIN_TICK - (TickMath.MIN_TICK % tickSpacing);
      tickUpper = alignedTick - tickSpacing;
    }

    // Calculate liquidity for one-sided position
    uint128 liquidity =
      AegisDFFPositionLib.getLiquidityForSingleSide(sqrtPriceX96, tickLower, tickUpper, agAmount, agIsToken0);
    if (liquidity == 0) revert ZeroLiquidity();

    // Mint position via PositionManager
    tokenId = AegisDFFPositionLib.mintPosition(
      POSITION_MANAGER,
      slot.key,
      tickLower,
      tickUpper,
      uint256(liquidity),
      agIsToken0 ? uint128(agAmount) : 0, // FIXME: instead of having to do this cast, maybe have the seedPool function accept a uint256
      agIsToken0 ? 0 : uint128(agAmount),
      address(this) // FIXME: you should never have to pass address(this) to library function as address(this) can be access within the library
    );

    // Store tokenId in limit position
    slot.posLimit.tokenId = tokenId;

    // FIXME: why are you casting tokenId to bytes32
    emit PoolSeeded(pid, agAmount, liquidity, tickLower, tickUpper, bytes32(tokenId));
  }

  /// @inheritdoc IAegisDFF
  function seedPoolFromPosition(PoolId pid, uint256 tokenId) external override onlyOwner {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    // FIXME: don't we just need to ensure that there is no existing limit position as we don't want to overwrite it at the end of this function?
    // Check pool has no existing positions
    if (slot.posBase.tokenId != 0 || slot.posLimit.tokenId != 0) revert ActivePositions();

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
    slot.posLimit.tokenId = tokenId;

    emit PoolSeededFromNft(pid, tokenId, 0, 0, liquidity, 0, 0);
  }

  /// @inheritdoc IAegisDFF
  function rebalanceFullRange(PoolId pid)
    external
    override
    onlyOwner
    returns (uint128 baseLiquidity, uint128 limitLiquidity)
  {
    // FIXME: this check is repeated quite a few times, please follow DRY(Don't Repeat Yourself) coding practices) and add a common internal validation function
    if (block.timestamp < REBALANCE_START) revert RebalanceNotStarted();

    // FIXME: why are you not doing a enforceRebalanceTwapGuard like in rebalanceArbitraryRange

    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool(); // FIXME: this check is repeated quite a few times please be DRY

    // Rebalance via library (0, 0 for both means full range base with auto-tail limit)
    (baseLiquidity, limitLiquidity) = AegisDFFPositionLib.rebalanceVault(
      POOL_MANAGER,
      POSITION_MANAGER,
      PERMIT2,
      AEGIS_ROUTER,
      asset(),
      pid,
      0, // baseLower (0 = full range)
      0, // baseUpper (0 = full range)
      0, // limitLower (0 = auto-calculate tail)
      0 // limitUpper (0 = auto-calculate tail)
    );

    emit Rebalanced(pid, baseLiquidity, limitLiquidity);
  }

  /// @inheritdoc IAegisDFF
  function rebalanceArbitraryRange(PoolId pid, int24 baseLower, int24 baseUpper, int24 limitLower, int24 limitUpper)
    external
    override
    onlyOwner
    returns (uint128 baseLiquidity, uint128 limitLiquidity)
  {
    if (block.timestamp < REBALANCE_START) revert RebalanceNotStarted();

    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    // Enforce TWAP guard before rebalancing
    AegisDFFTwapGuard.enforceRebalanceTwapGuard(POOL_MANAGER, stor, pid, slot);

    // Rebalance via library with custom range (0, 0 for limit = auto-calculate tail)
    (baseLiquidity, limitLiquidity) = AegisDFFPositionLib.rebalanceVault(
      POOL_MANAGER, POSITION_MANAGER, PERMIT2, AEGIS_ROUTER, asset(), pid, baseLower, baseUpper, limitLower, limitUpper
    );

    emit Rebalanced(pid, baseLiquidity, limitLiquidity);
  }

  /// @inheritdoc IAegisDFF
  function collectFees(PoolId pid) external override onlyOwner returns (uint256 amountToken0, uint256 amountToken1) {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    Currency currency0 = slot.key.currency0;
    Currency currency1 = slot.key.currency1;

    uint256 balance0Before = currency0.balanceOfSelf();
    uint256 balance1Before = currency1.balanceOfSelf();

    // Collect from base position if exists
    if (slot.posBase.tokenId != 0) {
      AegisDFFPositionLib.collectFees(POSITION_MANAGER, slot.key, slot.posBase.tokenId);
    }

    // Collect from limit position if exists
    if (slot.posLimit.tokenId != 0) {
      AegisDFFPositionLib.collectFees(POSITION_MANAGER, slot.key, slot.posLimit.tokenId);
    }

    // FIXME: do we need to keep track of the fees somewhere? or do we just have them permanently in idle for users to claim? i.e. no reinvesting?
    amountToken0 = currency0.balanceOfSelf() - balance0Before;
    amountToken1 = currency1.balanceOfSelf() - balance1Before;

    emit FeesCollected(pid, amountToken0, amountToken1);
  }

  // ---------- Migration ----------

  /// @inheritdoc IAegisDFF
  // FIXME: why not pass in the v1PoolKey?
  function migratePoolFromV1ToV2(
    PoolId v1PoolId,
    PoolKey calldata v2PoolKey,
    uint128 minBaseLiquidity,
    uint128 minLimitLiquidity
  ) external override onlyOwner returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    // ========== VALIDATION PHASE ==========

    if (block.timestamp < REBALANCE_START) revert RebalanceNotStarted();

    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage v1Slot = stor.pools[v1PoolId];

    // Validate V1 pool exists and is V1 variant
    if (!v1Slot.used) revert UnknownPool();
    if (v1Slot.variant != AegisTypes.HookVariant.V1) revert InvalidHookVariant();

    // Validate V2 pool key is for a V2 hook
    AegisDFFStorage.HookConfig memory v2Config = stor.hookConfigs[address(v2PoolKey.hooks)];
    if (!v2Config.allowed) revert HookNotAllowed();
    if (v2Config.variant != AegisTypes.HookVariant.V2) revert InvalidHookVariant();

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

    // FIXME: do we care about distinguishing between AG and other in this way or will currency0 and currency1 suffice?
    // Determine which currency is the asset and which is the other
    bool agIsToken0 = v1Currency0 == assetCurrency;
    Currency otherCurrency = agIsToken0 ? v1Currency1 : v1Currency0;

    // Enforce TWAP guard on source pool before migration
    AegisDFFTwapGuard.enforceRebalanceTwapGuard(POOL_MANAGER, stor, v1PoolId, v1Slot);

    // ========== SNAPSHOT PHASE ==========

    // Snapshot current balances before liquidation
    uint256 agBefore = assetCurrency.balanceOfSelf();
    uint256 otherBefore = otherCurrency.balanceOfSelf();

    // ========== LIQUIDATION PHASE ==========

    // Pull and burn existing V1 positions to recover liquidity + fees
    uint256 baseTokenId = v1Slot.posBase.tokenId;
    uint256 limitTokenId = v1Slot.posLimit.tokenId;

    if (baseTokenId != 0) {
      AegisDFFPositionLib.pullPosition(POSITION_MANAGER, v1PoolId, baseTokenId);
      v1Slot.posBase.tokenId = 0;
    }

    if (limitTokenId != 0) {
      AegisDFFPositionLib.pullPosition(POSITION_MANAGER, v1PoolId, limitTokenId);
      v1Slot.posLimit.tokenId = 0;
    }

    // ========== REGISTRY UPDATE PHASE ==========

    // Remove V1 pool from vault registry
    uint8 v1Idx = _removePool(stor, v1PoolId, address(this));

    // Add V2 pool to vault registry (with empty positions initially)
    PoolId v2PoolId = v2PoolKey.toId();

    // FIXME: should this validation not occur earlier in this function
    if (stor.pools[v2PoolId].used) revert PoolAlreadyExists();
    if (stor.poolCount >= MAX_POOLS) revert MaxPoolsExceeded();

    uint8 v2Idx = stor.poolCount;
    stor.poolIds[v2Idx] = v2PoolId;
    stor.poolIndex[v2PoolId] = v2Idx;
    stor.poolCount = v2Idx + 1;

    stor.pools[v2PoolId] = AegisTypes.PoolSlot({
      used: true,
      variant: AegisTypes.HookVariant.V2,
      key: v2PoolKey,
      posBase: AegisTypes.PositionInfo({ tokenId: 0 }), // New positions
      posLimit: AegisTypes.PositionInfo({ tokenId: 0 }), // created below
      engine: v2Config.engine
    });

    AegisTypes.PoolSlot storage v2Slot = stor.pools[v2PoolId];

    // ========== RECOVERY CALCULATION PHASE ==========

    // Calculate recovered token amounts from V1 liquidation
    uint256 agRecovered = assetCurrency.balanceOfSelf() - agBefore;
    uint256 otherRecovered = otherCurrency.balanceOfSelf() - otherBefore;

    // ========== REDEPLOYMENT PHASE ==========

    // FIXME: do we not generally want to do all of these checks at the start of the function?
    // Enforce TWAP guard on destination pool before redeployment
    AegisDFFTwapGuard.enforceRebalanceTwapGuard(POOL_MANAGER, stor, v2PoolId, v2Slot);

    // Deploy recovered tokens to V2 pool (full range base + auto tail limit)
    (baseLiquidity, limitLiquidity) = AegisDFFPositionLib.rebalanceVault(
      POOL_MANAGER,
      POSITION_MANAGER,
      PERMIT2,
      AEGIS_ROUTER,
      Currency.unwrap(assetCurrency),
      v2PoolId,
      0, // baseLower (0 = full range)
      0, // baseUpper (0 = full range)
      0, // limitLower (0 = auto-calculate tail)
      0 // limitUpper (0 = auto-calculate tail)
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
    emit PoolMigrated(v1PoolId, v2PoolId, agRecovered, otherRecovered, baseLiquidity, limitLiquidity);
  }

  /// @inheritdoc IAegisDFF
  function dismantlePositions(PoolId pid) external override onlyOwner {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    // FIXME: are we dismantling the position into DFF idle that can never be reinvested again?

    // Pull base position if exists
    if (slot.posBase.tokenId != 0) {
      AegisDFFPositionLib.pullPosition(POSITION_MANAGER, pid, slot.posBase.tokenId);
      slot.posBase.tokenId = 0;
    }

    // Pull limit position if exists
    if (slot.posLimit.tokenId != 0) {
      AegisDFFPositionLib.pullPosition(POSITION_MANAGER, pid, slot.posLimit.tokenId);
      slot.posLimit.tokenId = 0;
    }
  }

  // ---------- Redemption ----------

  /// @inheritdoc IAegisDFF
  function redeemFromPositions(uint256 shares, address receiver, address owner)
    external
    override
    nonReentrant
    returns (address[] memory tokens, uint256[] memory amounts)
  {
    // Enforce TWAP guard to prevent price manipulation
    AegisDFFTwapGuard.enforceRedeemTwapGuard(POOL_MANAGER, _layout());

    if (receiver == address(0)) revert InvalidReceiver(); // FIXME: if bytecode savings are needed then you can add a simple _checkNonZeroAddress function that you call whenever you need to enforce that check
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    uint256 supply = totalSupply();
    uint256 netBps = MAX_BPS - POSITIONS_FEE_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);
    (tokens, amounts) = AegisDFFRedeemLib.redeemFromPositions(ctx);
    _burn(ctx.owner, ctx.shares);
  }

  /// @inheritdoc IAegisDFF
  function redeemFromPositions(uint256 shares, address receiver, address owner, uint256[] calldata minAmountsOut)
    external
    override
    nonReentrant
    returns (address[] memory tokens, uint256[] memory amounts)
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
    (tokens, amounts) = AegisDFFRedeemLib.redeemFromPositions(ctx);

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
  function redeem(uint256 shares, address receiver, address owner)
    public
    override(ERC4626, IAegisDFF)
    nonReentrant
    returns (uint256 assets)
  {
    // Enforce TWAP guard to prevent price manipulation
    AegisDFFTwapGuard.enforceRedeemTwapGuard(POOL_MANAGER, _layout());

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
  function redeemToOther(uint256 shares, address receiver, address owner, address targetToken)
    external
    override
    nonReentrant
    returns (uint256 outputAmount)
  {
    // Enforce TWAP guard to prevent price manipulation
    AegisDFFTwapGuard.enforceRedeemTwapGuard(POOL_MANAGER, _layout());

    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    uint256 supply = totalSupply();
    uint256 netBps = MAX_BPS - OTHER_FEE_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);
    outputAmount = AegisDFFRedeemLib.redeemToOther(ctx, targetToken);
    _burn(ctx.owner, ctx.shares);

    if (outputAmount > 0) {
      IERC20(targetToken).safeTransfer(ctx.receiver, outputAmount);
    }
  }

  /// @inheritdoc IAegisDFF
  function redeemToOther(uint256 shares, address receiver, address owner, address targetToken, uint256 minAmountOut)
    external
    override
    nonReentrant
    returns (uint256 outputAmount)
  {
    // No TWAP guard - user provides own slippage protection via minAmountOut
    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    uint256 supply = totalSupply();
    uint256 netBps = MAX_BPS - OTHER_FEE_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);
    outputAmount = AegisDFFRedeemLib.redeemToOther(ctx, targetToken);

    // Verify slippage protection
    if (outputAmount < minAmountOut) {
      revert InsufficientOutput();
    }

    _burn(ctx.owner, ctx.shares);

    if (outputAmount > 0) {
      IERC20(targetToken).safeTransfer(ctx.receiver, outputAmount);
    }
  }

  /// @inheritdoc IAegisDFF
  function totalAssets() public view override(ERC4626, IAegisDFF) returns (uint256) {
    return AegisDFFAssetLib.computeTotalAssets(asset(), POOL_MANAGER, POSITION_MANAGER);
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
    AegisDFFTwapGuard.enforceRedeemTwapGuard(POOL_MANAGER, _layout());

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

    return shares;
  }

  // ---------- Internal helpers ----------

  function _redeemToAg(uint256 shares, address receiver, address owner) internal returns (uint256 assets) {
    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    address agToken = asset();
    uint256 supply = totalSupply();
    if (supply == 0) revert NoSharesOutstanding();
    if (shares > supply) revert RedeemExceedsSupply();

    uint256 netBps = MAX_BPS;
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContextV2(receiver, owner, shares, supply, netBps);

    uint256 agFromPools = AegisDFFRedeemLib.redeemToAsset(ctx);
    assets = agFromPools;

    _burn(owner, shares);

    if (assets == 0) {
      return 0;
    }

    IERC20(agToken).safeTransfer(receiver, assets);
    return assets;
  }

  function _dismantlePosition(IPositionManager pm, uint256 tokenId, uint128 liquidity, PoolKey memory key) private {
    bytes memory empty;
    bytes memory actions = new bytes(4);
    bytes[] memory params = new bytes[](4);

    actions[0] = bytes1(uint8(Actions.DECREASE_LIQUIDITY));
    params[0] = abi.encode(tokenId, uint256(liquidity), uint128(0), uint128(0), empty);

    actions[1] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    params[1] = abi.encode(key.currency0);

    actions[2] = bytes1(uint8(Actions.CLOSE_CURRENCY));
    params[2] = abi.encode(key.currency1);

    actions[3] = bytes1(uint8(Actions.BURN_POSITION));
    params[3] = abi.encode(tokenId, uint128(0), uint128(0), empty);

    pm.modifyLiquidities(abi.encode(actions, params), block.timestamp);
  }

  function onERC721Received(address, address, uint256, bytes calldata) external view override returns (bytes4) {
    if (msg.sender != address(POSITION_MANAGER)) revert UnexpectedNftSender(msg.sender);
    return IERC721Receiver.onERC721Received.selector;
  }

  function _buildRedeemContextV2(address receiver, address owner, uint256 shares, uint256 supply, uint256 netBps)
    internal
    view
    returns (AegisDFFRedeemLib.RedeemContext memory ctx)
  {
    ctx.agToken = asset();
    ctx.supply = supply;
    ctx.receiver = receiver;
    ctx.owner = owner;
    ctx.shares = shares;
    ctx.positionManager = POSITION_MANAGER;
    ctx.poolManager = POOL_MANAGER;
    ctx.aegisRouter = AEGIS_ROUTER;
    ctx.universalRouter = UNIVERSAL_ROUTER;
    ctx.permit2 = PERMIT2;
    ctx.netBps = netBps;
  }

  function _removePool(AegisDFFStorage.Layout storage stor, PoolId pid, address vault) private returns (uint8 idx) {
    // Lookup and guard against unknown pool IDs
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    // Reject if either the base or limit position still exists
    if (slot.posBase.tokenId != 0 || slot.posLimit.tokenId != 0) revert ActivePositions();

    // V2 variants also need to verify that the vault no longer owns engine shares.
    if (slot.variant == AegisTypes.HookVariant.V2) {
      // FIXME: you're passing "address(this)" for vault, which is unnecessary, you can simply use address(this) directly in the v2ShareInfo function
      (uint256 shareBalance,) = AegisDFFAssetLib.v2ShareInfo(slot, pid, vault);
      if (shareBalance != 0) revert ActivePositions();
    }

    // Remove the pool ID from the packed array using swap-and-pop.
    idx = stor.poolIndex[pid];
    uint8 last = stor.poolCount - 1;
    if (idx != last) {
      PoolId tail = stor.poolIds[last];
      stor.poolIds[idx] = tail;
      stor.poolIndex[tail] = idx;
    }
    stor.poolIds[last] = PoolId.wrap(bytes32(0));
    stor.poolCount = last;

    // Clear index and slot storage to release gas refunds and mark the pool unused.
    delete stor.poolIndex[pid];
    delete stor.pools[pid];
  }

  function _layout() private pure returns (AegisDFFStorage.Layout storage stor) {
    return AegisDFFStorage.layout();
  }
}
