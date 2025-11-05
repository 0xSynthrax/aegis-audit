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
import { IUnlockCallback } from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { IOracleManager } from "@solo-labs/aegis-engine/contracts/interfaces/IOracleManager.sol";
import { TruncGeoOracleMulti } from "aegis-dfm/TruncGeoOracleMulti.sol";
import { ISpot } from "aegis-dfm/interfaces/ISpot.sol";

import { AegisTypes } from "./libraries/AegisTypes.sol";
import { IAegisErrors } from "./interfaces/IAegisErrors.sol";
import { AegisParams } from "./libraries/AegisParams.sol";
import { AegisDFFEngineLib } from "./libraries/AegisDFFEngineLib.sol";
import { AegisDFFStorage } from "./libraries/AegisDFFStorage.sol";
import { AegisDFFLiquidityLib } from "./libraries/AegisDFFLiquidityLib.sol";
import { AegisDFFRedeemLib } from "./libraries/AegisDFFRedeemLib.sol";
import { AegisDFFMigrationLib } from "./libraries/AegisDFFMigrationLib.sol";
import { AegisDFFUnlockExecutor } from "./libraries/AegisDFFUnlockExecutor.sol";
import { AegisUnlockHandler } from "./libraries/AegisUnlockHandler.sol";

/// @title AegisDFF
/// @notice Simplified vault that manages Uniswap v4 positions directly via unlock callbacks
contract AegisDFF is ERC4626, Ownable2Step, IUnlockCallback, IAegisErrors, IERC721Receiver, ReentrancyGuard {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using SafeERC20 for IERC20;

  uint8 public constant MAX_POOLS = 5;
  uint256 public constant MAX_BPS = 10_000;
  address internal constant PERMIT2_CANONICAL = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

  IAllowanceTransfer public immutable PERMIT2;
  uint256 public immutable REBALANCE_START;
  IPositionManager public immutable positionManager;

  // ---------- Events ----------
  event PoolAdded(PoolId indexed poolId, uint8 indexed idx, PoolKey key);
  event PoolRemoved(PoolId indexed poolId, uint8 indexed idx);
  event PoolSeeded(
    PoolId indexed poolId, uint256 agSpent, uint128 liquidity, int24 tickLower, int24 tickUpper, bytes32 salt
  );
  event PoolSeededFromNft(
    PoolId indexed poolId,
    uint256 indexed tokenId,
    uint256 agRecovered,
    uint256 otherBalanceAfter,
    uint128 liquidity,
    int24 tickLower,
    int24 tickUpper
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
  event FeesCollected(PoolId indexed poolId, uint256 amountToken0, uint256 amountToken1);
  error HighVolatility(int24 twapTick, int24 spotTick, uint256 threshold);
  error UnexpectedNftSender(address sender);
  error NftLiquidityZero();
  error NftAgShortfall();

  constructor(
    IERC20Metadata asset_,
    string memory chain_,
    IAllowanceTransfer overridePermit2,
    uint256 rebalanceStart_,
    IPoolManager poolManager_,
    IPositionManager positionManager_
  )
    ERC20(string.concat("Aegis DFF-", chain_), string.concat("AGFF-", chain_))
    ERC4626(IERC20(address(asset_)))
    Ownable(msg.sender)
  {
    if (rebalanceStart_ < block.timestamp) revert InvalidStart();
    if (address(poolManager_) == address(0)) revert PoolManagerNotSet();
    if (address(positionManager_) == address(0)) revert PositionManagerNotSet();
    REBALANCE_START = rebalanceStart_;
    positionManager = positionManager_;

    AegisDFFStorage.Layout storage stor = _layout();
    stor.poolManager = poolManager_;
    stor.twapPeriod = 60;
    stor.twapMaxTicks = 50;
    stor.redeemTwapPeriod = 60;  // 1 minute TWAP
    stor.redeemAuxTwapPeriod = 300; // 5 minute auxiliary TWAP
    stor.redeemTwapMaxTicks = 100; // Default threshold

    address chosen = address(overridePermit2);
    if (chosen == address(0)) {
      chosen = PERMIT2_CANONICAL;
    }
    PERMIT2 = IAllowanceTransfer(chosen);

    IERC20(address(asset_)).approve(chosen, type(uint256).max);
    PERMIT2.approve(address(asset_), address(this), type(uint160).max, type(uint48).max);

    // Mint initial 1 billion shares to deployer
    _mint(msg.sender, 1_000_000_000 * 10 ** decimals());
  }

  // ---------- Getters ----------

  /// @notice Returns the Uniswap V4 PoolManager contract address
  function poolManager() public view returns (IPoolManager) {
    return _layout().poolManager;
  }

  /// @notice Returns the pool ID at the given index in the active pools array
  function poolIds(uint256 index) public view returns (PoolId) {
    return _layout().poolIds[index];
  }

  /// @notice Returns the total number of active pools managed by this vault
  function poolCount() public view returns (uint8) {
    return _layout().poolCount;
  }

  /// @notice Returns the full pool slot data for a given pool ID
  function pools(PoolId pid) public view returns (AegisTypes.PoolSlot memory) {
    return _layout().pools[pid];
  }

  /// @notice Returns the array index for a given pool ID
  function poolIndex(PoolId pid) public view returns (uint8) {
    return _layout().poolIndex[pid];
  }

  /// @notice Returns the TWAP period in seconds used for price validation
  function twapPeriod() public view returns (uint32) {
    return _layout().twapPeriod;
  }

  /// @notice Returns the maximum allowed tick deviation between spot and TWAP prices
  function twapMaxTicks() public view returns (uint256) {
    return _layout().twapMaxTicks;
  }

  /// @notice Returns the primary TWAP period for redeem protection in seconds
  function redeemTwapPeriod() public view returns (uint32) {
    return _layout().redeemTwapPeriod;
  }

  /// @notice Returns the auxiliary TWAP period for redeem protection in seconds
  function redeemAuxTwapPeriod() public view returns (uint32) {
    return _layout().redeemAuxTwapPeriod;
  }

  /// @notice Returns the maximum allowed tick deviation for redeem TWAP protection
  function redeemTwapMaxTicks() public view returns (uint256) {
    return _layout().redeemTwapMaxTicks;
  }

  /// @notice Returns the configuration for a specific hook address
  /// @return allowed Whether the hook is whitelisted
  /// @return variant The hook variant type (DFM or Engine)
  /// @return engine The associated engine address for Engine hooks
  function hookConfigs(address hook)
    public
    view
    returns (bool allowed, AegisTypes.HookVariant variant, address engine)
  {
    AegisDFFStorage.HookConfig storage cfg = _layout().hookConfigs[hook];
    return (cfg.allowed, cfg.variant, cfg.engine);
  }

  /// @notice Returns complete pool information including variant and engine
  /// @param pid The pool ID to query
  function getPoolInfo(PoolId pid)
    external
    view
    returns (
      AegisTypes.HookVariant variant,
      PoolKey memory key,
      address engine,
      int24 alignedTick,
      AegisTypes.PositionInfo memory posBase,
      AegisTypes.PositionInfo memory posLimit
    )
  {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    return (slot.variant, slot.key, slot.engine, slot.alignedTick, slot.posBase, slot.posLimit);
  }

  /// @notice Check if a pool is actively managed by the vault
  /// @param pid The pool ID to check
  /// @return True if pool is active
  function isPoolActive(PoolId pid) external view returns (bool) {
    return _layout().pools[pid].used;
  }

  /// @notice Returns the number of active pools
  /// @return Number of pools currently managed
  function activePoolCount() external view returns (uint8) {
    return _layout().poolCount;
  }

  // ---------- Admin ----------

  /// @notice Configures the TWAP-based price validation guard parameters for rebalancing (owner only)
  /// @param newTwapPeriod Time window in seconds for TWAP calculation (max 1200s)
  /// @param newMaxTicks Maximum allowed tick deviation between spot and TWAP (max 200)
  function setRebalanceTwapGuard(uint32 newTwapPeriod, uint256 newMaxTicks) external onlyOwner {
    if (newTwapPeriod > 1200) revert InvalidTwapPeriod();
    if (newMaxTicks > 200) revert InvalidTickDeviation();
    AegisDFFStorage.Layout storage stor = _layout();
    stor.twapPeriod = newTwapPeriod;
    stor.twapMaxTicks = newMaxTicks;
  }

  /// @notice Approves a token for Permit2 allowance transfers (owner only)
  /// @param token The token address to approve
  /// @param amount The allowance amount
  /// @param expiration The expiration timestamp for the approval
  function approvePermit2Token(address token, uint160 amount, uint48 expiration) external onlyOwner {
    IERC20(token).approve(address(PERMIT2), type(uint256).max);
    PERMIT2.approve(token, address(this), amount, expiration);
  }

  /// @notice Whitelists or removes a Spot hook (owner only)
  /// @param hook The hook address
  /// @param allowed Whether to allow this hook
  function setSpotHook(address hook, bool allowed) external onlyOwner {
    if (hook == address(0)) revert InvalidHook();
    AegisDFFStorage.Layout storage stor = _layout();
    if (allowed) {
      stor.hookConfigs[hook] =
        AegisDFFStorage.HookConfig({ allowed: true, variant: AegisTypes.HookVariant.DFM, engine: address(0) });
    } else {
      delete stor.hookConfigs[hook];
    }
  }

  /// @notice Whitelists or removes an Engine hook with its associated engine (owner only)
  /// @param hook The hook address
  /// @param allowed Whether to allow this hook
  function setEngineHook(address hook, bool allowed) external onlyOwner {
    if (hook == address(0)) revert InvalidHook();
    AegisDFFStorage.Layout storage stor = _layout();
    if (!allowed) {
      delete stor.hookConfigs[hook];
      return;
    }

    address engineAddr = address(IAegisHook(hook).AEGIS_ENGINE());
    if (engineAddr == address(0)) revert EngineMissing();

    stor.hookConfigs[hook] =
      AegisDFFStorage.HookConfig({ allowed: true, variant: AegisTypes.HookVariant.Engine, engine: engineAddr });
  }

  /// @notice Configures the TWAP-based price validation guard parameters for redeem/withdraw (owner only)
  /// @param newTwapPeriod Primary time window in seconds for TWAP calculation (max 1200s)
  /// @param newAuxTwapPeriod Auxiliary time window in seconds for TWAP calculation (max 1200s)
  /// @param newMaxTicks Maximum allowed tick deviation between spot and both TWAPs (max 200)
  function setRedeemTwapGuard(uint32 newTwapPeriod, uint32 newAuxTwapPeriod, uint256 newMaxTicks) external onlyOwner {
    if (newTwapPeriod > 1200) revert InvalidTwapPeriod();
    if (newAuxTwapPeriod > 1200) revert InvalidTwapPeriod();
    if (newMaxTicks > 200) revert InvalidTickDeviation();
    AegisDFFStorage.Layout storage stor = _layout();
    stor.redeemTwapPeriod = newTwapPeriod;
    stor.redeemAuxTwapPeriod = newAuxTwapPeriod;
    stor.redeemTwapMaxTicks = newMaxTicks;
  }

  // ---------- Pool registry ----------

  /// @notice Registers a new Uniswap V4 pool for the vault to manage (owner only)
  /// @param key The PoolKey defining the pool parameters
  /// @return pid The computed pool ID
  /// @return idx The index in the active pools array
  function addPool(PoolKey calldata key) external onlyOwner returns (PoolId pid, uint8 idx) {
    AegisDFFStorage.Layout storage stor = _layout();
    if (stor.poolCount >= MAX_POOLS) revert MaxPoolsExceeded();

    pid = key.toId();
    if (stor.pools[pid].used) revert PoolAlreadyExists();

    address agToken = asset();
    address c0 = Currency.unwrap(key.currency0);
    address c1 = Currency.unwrap(key.currency1);
    if (c0 == c1) revert IdenticalCurrencies();
    if (key.tickSpacing == 0) revert InvalidTickSpacing();
    if (c0 != agToken && c1 != agToken) revert PoolMissingAsset();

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
      posBase: AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) }),
      posLimit: AegisTypes.PositionInfo({ tickLower: 0, tickUpper: 0, liquidity: 0, salt: bytes32(0) }),
      alignedTick: 0,
      engine: config.engine
    });

    emit PoolAdded(pid, idx, key);
  }

  /// @notice Removes a pool from vault management, withdrawing all liquidity (owner only)
  /// @param pid The pool ID to remove
  function removePool(PoolId pid) external onlyOwner {
    uint8 idx = _removePool(_layout(), pid, address(this));
    emit PoolRemoved(pid, idx);
  }

  /// @notice Returns arrays of all active pool IDs and their corresponding PoolKeys
  function listActivePools() external view returns (PoolId[] memory ids, PoolKey[] memory keys) {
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

  /// @notice Returns the base and limit position information for a specific pool
  /// @param pid The pool ID to query
  /// @return base The base position information (typically full range)
  /// @return limit The limit position information (typically tail/concentrated range)
  function getPoolPositions(PoolId pid)
    external
    view
    returns (AegisTypes.PositionInfo memory base, AegisTypes.PositionInfo memory limit)
  {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();
    return (slot.posBase, slot.posLimit);
  }

  // ---------- Liquidity management ----------

  /// @notice Initializes a pool with initial liquidity at a specific price and range (owner only)
  /// @param pid The pool ID to seed
  /// @param sqrtPriceX96IfNeeded The initial sqrt price if the pool needs initialization (0 if already initialized)
  /// @param agAmount The amount of AG tokens to deploy
  /// @param tickLower The lower tick of the initial position
  /// @param tickUpper The upper tick of the initial position
  /// @return liquidity The amount of liquidity minted
  function seedPool(PoolId pid, uint160 sqrtPriceX96IfNeeded, uint256 agAmount, int24 tickLower, int24 tickUpper)
    external
    onlyOwner
    returns (uint128 liquidity)
  {
    liquidity =
      AegisDFFLiquidityLib.seedPool(pid, sqrtPriceX96IfNeeded, agAmount, tickLower, tickUpper, _engineContext());
  }

  /// @notice Seeds a pool using liquidity migrated from an approved Uniswap v4 position NFT (owner only)
  /// @param pid The pool ID to seed
  /// @param tokenId The Uniswap v4 position NFT that holds the bootstrap liquidity
  /// @param tickLower Lower tick of the new vault-controlled seed position
  /// @param tickUpper Upper tick of the new vault-controlled seed position
  /// @return liquidity The amount of liquidity minted for the vault-controlled position
  function seedPoolFromPositionNft(
    PoolId pid,
    uint256 tokenId,
    int24 tickLower,
    int24 tickUpper
  ) external onlyOwner returns (uint128 liquidity) {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();
    if (slot.posBase.liquidity != 0 || slot.posLimit.liquidity != 0) revert ActivePositions();

    IPositionManager pm = positionManager;
    IERC721(address(pm)).safeTransferFrom(msg.sender, address(this), tokenId);

    (PoolKey memory nftKey,) = pm.getPoolAndPositionInfo(tokenId);
    if (PoolId.unwrap(pid) != PoolId.unwrap(nftKey.toId())) revert PoolTokenMismatch();

    uint128 nftLiquidity = pm.getPositionLiquidity(tokenId);
    if (nftLiquidity == 0) revert NftLiquidityZero();

    address agToken = asset();
    address token0 = Currency.unwrap(nftKey.currency0);
    address token1 = Currency.unwrap(nftKey.currency1);
    if (token0 != agToken && token1 != agToken) revert PoolTokenMismatch();
    address otherToken = token0 == agToken ? token1 : token0;

    uint256 agBalanceBefore = IERC20(agToken).balanceOf(address(this));
    _dismantlePosition(pm, tokenId, nftLiquidity, nftKey);

    uint256 agBalanceAfter = IERC20(agToken).balanceOf(address(this));
    if (agBalanceAfter <= agBalanceBefore) revert NftAgShortfall();
    uint256 agRecovered = agBalanceAfter - agBalanceBefore;

    uint256 otherBalanceAfter = IERC20(otherToken).balanceOf(address(this));

    liquidity = AegisDFFLiquidityLib.seedPool(pid, 0, agRecovered, tickLower, tickUpper, _engineContext());

    emit PoolSeededFromNft(pid, tokenId, agRecovered, otherBalanceAfter, liquidity, tickLower, tickUpper);
  }

  /// @notice Mints liquidity in custom base and limit ranges (owner only)
  /// @param pid The pool ID
  /// @param baseLower Lower tick for base position
  /// @param baseUpper Upper tick for base position
  /// @param limitLower Lower tick for limit position
  /// @param limitUpper Upper tick for limit position
  /// @param agBudget Total AG tokens to deploy across both positions
  /// @return baseLiquidity Liquidity minted in base position
  /// @return limitLiquidity Liquidity minted in limit position
  function mintArbitraryRange(
    PoolId pid,
    int24 baseLower,
    int24 baseUpper,
    int24 limitLower,
    int24 limitUpper,
    uint256 agBudget
  ) external onlyOwner returns (uint128 baseLiquidity, uint128 limitLiquidity) {
    (baseLiquidity, limitLiquidity) = AegisDFFLiquidityLib.mintArbitraryRange(
        pid, baseLower, baseUpper, limitLower, limitUpper, agBudget, REBALANCE_START, _engineContext()
      );
  }

  /// @notice Rebalances a pool to full range with optional tail position (owner only)
  /// @dev Closes existing positions, performs swap if needed, and deploys new full range position
  /// @param pid The pool ID to rebalance
  /// @return baseLiquidity Liquidity in the new base position
  /// @return tailLiquidity Liquidity in the new tail position (if any)
  function rebalanceFullRange(PoolId pid) external onlyOwner returns (uint128 baseLiquidity, uint128 tailLiquidity) {
    (baseLiquidity, tailLiquidity) =
      AegisDFFLiquidityLib.rebalanceFullRange(pid, REBALANCE_START, address(this), _engineContext());
  }

  /// @notice Collects accrued fees for the stored base and/or limit positions in a pool (owner only)
  /// @param pid Pool ID to collect from
  /// @return amountToken0 Total token0 fees realized and sent to the vault
  /// @return amountToken1 Total token1 fees realized and sent to the vault
  function collectFees(PoolId pid) external onlyOwner returns (uint256 amountToken0, uint256 amountToken1) {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    bytes memory payload = AegisParams.encodeCollect(
      AegisParams.CollectParams({ pid: pid, recipient: address(this), collectBase: true, collectLimit: true })
    );

    bytes memory response = stor.poolManager.unlock(payload);
    AegisUnlockHandler.CollectResult memory decoded = abi.decode(response, (AegisUnlockHandler.CollectResult));
    emit FeesCollected(pid, decoded.amountToken0, decoded.amountToken1);
    return (decoded.amountToken0, decoded.amountToken1);
  }

  // ---------- Migration ----------

  /// @notice Migrates liquidity from a DFM pool to an Engine pool (owner only)
  /// @dev Closes positions in the DFM pool and deploys them to the Engine pool
  /// @param dfmPid The source DFM pool ID
  /// @param enginePid The destination Engine pool ID
  /// @return baseLiquidity The amount of base liquidity created in engine
  /// @return tailLiquidity The amount of tail liquidity created
  function migratePoolToEngine(PoolId dfmPid, PoolId enginePid)
    external
    onlyOwner
    returns (uint128 baseLiquidity, uint128 tailLiquidity)
  {
    (baseLiquidity, tailLiquidity) = AegisDFFMigrationLib.migratePoolToEngine(
      dfmPid, enginePid, asset(), address(this), _engineContext(), REBALANCE_START
    );
  }

  /// @notice Closes all base, limit, and engine exposure for a pool without redeploying (owner only)
  /// @param pid Pool ID to dismantle
  function dismantlePositions(PoolId pid) external onlyOwner {
    AegisDFFStorage.Layout storage stor = _layout();
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

    bytes memory payload = AegisParams.encodeDismantle(AegisParams.DismantleParams({ pid: pid }));
    stor.poolManager.unlock(payload);
  }

  // ---------- Redemption ----------

  /// @notice Redeems shares by burning proportional liquidity from all positions (CHARGES 2.5% FEE)
  /// @dev Does not convert pool tokens to AG, returns proportional amounts of all tokens
  /// @dev FEE STRUCTURE:
  ///      - 2.5% fee is deducted from all token distributions (idle balances and withdrawn liquidity)
  ///      - Fee compensates remaining vault holders for gas costs and liquidity fragmentation
  ///      - Fee is retained in the vault, increasing value for remaining shareholders
  ///      - Users receive 97.5% of their proportional share (multiplied by 975/1000)
  ///      - To avoid this fee, use standard redeem() which converts all tokens to AG (no fee)
  /// @param shares Number of vault shares to burn
  /// @param receiver Address to receive the tokens (will receive AG + all other pool tokens)
  /// @param owner Address that owns the shares
  /// @return idleAgClaimed Amount of idle AG tokens claimed (after 2.5% fee deduction)
  function redeemFromPositions(uint256 shares, address receiver, address owner)
    external
    nonReentrant
    returns (uint256 idleAgClaimed)
  {
    if (receiver == address(0)) revert InvalidReceiver();
    if (shares == 0) revert ZeroShares();
    if (msg.sender != owner) {
      _spendAllowance(owner, msg.sender, shares);
    }

    uint256 supply = totalSupply();
    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContext(receiver, owner, shares, supply);
    idleAgClaimed = AegisDFFRedeemLib.redeemFromPositions(ctx);
    _burn(ctx.owner, ctx.shares);

    if (idleAgClaimed > 0) {
      IERC20(ctx.agToken).safeTransfer(ctx.receiver, idleAgClaimed);
    }
  }

  /// @notice Standard ERC4626 deposit - DISABLED
  /// @dev This function is permanently disabled
  /// @param assets Amount of assets to deposit
  /// @param receiver Address to receive the vault shares
  /// @return shares Number of vault shares minted
  function deposit(uint256 assets, address receiver) public override returns (uint256 shares) {
    revert FunctionDisabled();
  }

  /// @notice Standard ERC4626 mint - DISABLED
  /// @dev This function is permanently disabled
  /// @param shares Number of shares to mint
  /// @param receiver Address to receive the vault shares
  /// @return assets Amount of assets deposited
  function mint(uint256 shares, address receiver) public override returns (uint256 assets) {
    revert FunctionDisabled();
  }

  /// @notice Standard ERC4626 redeem - burns shares and returns AG tokens (NO FEE)
  /// @dev Converts all withdrawn tokens to AG before returning
  /// @dev NO FEE: Unlike redeemFromPositions(), this method does NOT charge a 2.5% fee
  ///      - All withdrawn non-AG tokens are swapped to AG at current pool prices
  ///      - User receives 100% of their proportional share in AG tokens
  ///      - Recommended for most users to avoid the 2.5% fee on redeemFromPositions()
  /// @param shares Number of vault shares to burn
  /// @param receiver Address to receive the AG tokens
  /// @param owner Address that owns the shares
  /// @return assets Amount of AG tokens returned (no fee deduction)
  function redeem(uint256 shares, address receiver, address owner)
    public
    override(ERC4626)
    nonReentrant
    returns (uint256 assets)
  {
    // Enforce TWAP guard to prevent price manipulation
    _enforceRedeemTwapGuard();
    
    assets = _redeemToAg(shares, receiver, owner);
  }

  /// @notice Redeem with minimum output guarantee - NO TWAP protection
  /// @dev Overloaded function that uses minAmountOut instead of TWAP guard
  /// @param shares Number of vault shares to burn
  /// @param receiver Address to receive the AG tokens
  /// @param owner Address that owns the shares
  /// @param minAmountOut Minimum amount of AG tokens that must be received
  /// @return assets Amount of AG tokens returned
  function redeem(uint256 shares, address receiver, address owner, uint256 minAmountOut)
    external
    nonReentrant
    returns (uint256 assets)
  {
    assets = _redeemToAg(shares, receiver, owner);
    if (assets < minAmountOut) revert InsufficientOutput();
  }

  /// @notice Calculates the total value of vault assets in AG token terms
  /// @dev Includes idle AG balance plus the AG-denominated value of all pool positions
  /// @return Total assets in AG tokens
  function totalAssets() public view override returns (uint256) {
    return _computeTotalAssets(asset());
  }

  /// @notice Standard ERC4626 withdraw - burns shares for a specific AG amount
  /// @dev Withdrawals are capped at 1% of vault per transaction for better accuracy and gas efficiency
  /// @param assets Amount of AG tokens to withdraw
  /// @param receiver Address to receive the AG tokens
  /// @param owner Address that owns the shares
  /// @return shares Total number of vault shares burned
  function withdraw(uint256 assets, address receiver, address owner)
    public
    override(ERC4626)
    nonReentrant
    returns (uint256 shares)
  {
    if (assets == 0) revert ZeroAssets();

    // Enforce TWAP guard to prevent price manipulation
    _enforceRedeemTwapGuard();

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

  // ---------- Unlock callback ----------

  /// @notice Uniswap V4 unlock callback - handles all pool interactions within the unlock context
  /// @dev Validates the caller, enforces TWAP guard for rebalances, and delegates to unlock handler
  /// @param data Encoded action and parameters for the unlock operation
  /// @return Encoded result from the unlock handler
  function unlockCallback(bytes calldata data) external override returns (bytes memory) {
    if (msg.sender != address(poolManager())) revert OnlyPoolManager();
    return AegisDFFUnlockExecutor.execute(data, asset(), PERMIT2);
  }

  // ---------- Internal helpers ----------

  /// @dev Internal redemption logic that converts all withdrawn tokens to AG before returning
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

    AegisDFFRedeemLib.RedeemContext memory ctx = _buildRedeemContext(receiver, owner, shares, supply);

    uint256 agBalanceBefore = IERC20(agToken).balanceOf(address(this));
    // Pull idle non-AG into AG first so the later pool settle only needs to track deltas.
    uint256 agFromIdle = AegisDFFRedeemLib.convertIdleNonAgToAg(ctx);
    uint256 agFromPools = agFromIdle + AegisDFFRedeemLib.redeemToAsset(ctx);
    uint256 idleAgShare = Math.mulDiv(agBalanceBefore, shares, supply);

    assets = agFromPools + idleAgShare;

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
    if (msg.sender != address(positionManager)) revert UnexpectedNftSender(msg.sender);
    return IERC721Receiver.onERC721Received.selector;
  }

  /// @dev Constructs a redemption context with all necessary parameters for the redeem libraries
  function _buildRedeemContext(address receiver, address owner, uint256 shares, uint256 supply)
    internal
    view
    returns (AegisDFFRedeemLib.RedeemContext memory ctx)
  {
    ctx.agToken = asset();
    ctx.supply = supply;
    ctx.receiver = receiver;
    ctx.owner = owner;
    ctx.shares = shares;
    ctx.engineCtx = _engineContext();
  }

  /// @dev Extracts the pool ID from encoded unlock callback data based on the action type
  /// @dev Constructs an engine context with current vault state for engine operations
  function _engineContext() private view returns (AegisDFFEngineLib.EngineContext memory ctx) {
    ctx.poolManager = poolManager();
    ctx.asset = asset();
    ctx.vault = address(this);
  }

  function _removePool(AegisDFFStorage.Layout storage stor, PoolId pid, address vault)
    private
    returns (uint8 idx)
  {
    // Lookup and guard against unknown pool IDs
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) revert UnknownPool();

      // Reject if either the base or limit range still holds liquidity.
      if (slot.posBase.liquidity != 0 || slot.posLimit.liquidity != 0) revert ActivePositions();
      // Engine variants also need to verify that the vault no longer owns engine shares.
      if (slot.variant == AegisTypes.HookVariant.Engine) {
        (uint256 shareBalance,) = AegisDFFEngineLib.shareInfo(slot, pid, vault);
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

  struct AssetCalcContext {
    address agToken;
    address[] countedTokens;
    uint256[] numerators;
    uint256[] denominators;
    uint8 counted;
    uint256 agTotal;
  }

  function _computeTotalAssets(address agToken) private view returns (uint256) {
    AegisDFFStorage.Layout storage stor = _layout();
    uint8 n = stor.poolCount;
    IPoolManager manager = stor.poolManager;

    uint256 agTotal = IERC20(agToken).balanceOf(address(this));
    if (n == 0 || address(manager) == address(0)) {
      return agTotal;
    }

    AssetCalcContext memory ctx = AssetCalcContext({
      agToken: agToken,
      countedTokens: new address[](n),
      numerators: new uint256[](n),
      denominators: new uint256[](n),
      counted: 0,
      agTotal: 0
    });

    AegisDFFEngineLib.EngineContext memory engineCtx = _engineContext();
    for (uint8 i = 0; i < n; ++i) {
      _processPoolAssets(stor, manager, i, ctx, engineCtx);
    }

    ctx.agTotal += _calculateIdleTokenValues(ctx.countedTokens, ctx.numerators, ctx.denominators, ctx.counted);
    return agTotal + ctx.agTotal;
  }

  function _processPoolAssets(
    AegisDFFStorage.Layout storage stor,
    IPoolManager manager,
    uint8 index,
    AssetCalcContext memory ctx,
    AegisDFFEngineLib.EngineContext memory engineCtx
  ) private view {
    PoolId pid = stor.poolIds[index];
    AegisTypes.PoolSlot storage slot = stor.pools[pid];
    if (!slot.used) return;

    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(manager, pid);
    if (sqrtPriceX96 == 0) return;

    uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
    bool agIsToken0 = Currency.unwrap(slot.key.currency0) == ctx.agToken;

    ctx.agTotal += _positionAgValue(slot.posBase, sqrtPriceX96, priceX192, agIsToken0);
    ctx.agTotal += _positionAgValue(slot.posLimit, sqrtPriceX96, priceX192, agIsToken0);

    if (slot.variant == AegisTypes.HookVariant.Engine) {
      ctx.agTotal += AegisDFFEngineLib.assetValue(slot, pid, engineCtx, sqrtPriceX96, priceX192, agIsToken0);
    }

    _recordTokenPricing(slot, ctx, agIsToken0, priceX192);
  }

  function _recordTokenPricing(
    AegisTypes.PoolSlot storage slot,
    AssetCalcContext memory ctx,
    bool agIsToken0,
    uint256 priceX192
  ) private view {
    address nonAgToken = agIsToken0 ? Currency.unwrap(slot.key.currency1) : Currency.unwrap(slot.key.currency0);
    if (priceX192 == 0 || _tokenSeen(ctx.countedTokens, ctx.counted, nonAgToken)) {
      return;
    }

    ctx.countedTokens[ctx.counted] = nonAgToken;
    if (agIsToken0) {
      ctx.numerators[ctx.counted] = uint256(1) << 192;
      ctx.denominators[ctx.counted] = priceX192;
    } else {
      ctx.numerators[ctx.counted] = priceX192;
      ctx.denominators[ctx.counted] = uint256(1) << 192;
    }
    ctx.counted++;
  }

  function _calculateIdleTokenValues(
    address[] memory countedTokens,
    uint256[] memory numerators,
    uint256[] memory denominators,
    uint8 counted
  ) private view returns (uint256 agTotal) {
    for (uint8 j = 0; j < counted; ++j) {
      uint256 balance = IERC20(countedTokens[j]).balanceOf(address(this));
      if (balance == 0) continue;
      agTotal += FullMath.mulDiv(balance, numerators[j], denominators[j]);
    }
  }

  function _positionAgValue(
    AegisTypes.PositionInfo memory pos,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0
  ) private pure returns (uint256) {
    if (pos.liquidity == 0) return 0;
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(pos.tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(pos.tickUpper);
    (uint256 amount0, uint256 amount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, pos.liquidity);
    return _tokenPairToAg(amount0, amount1, priceX192, agIsToken0);
  }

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

  function _tokenSeen(address[] memory tokens, uint256 length, address token) private pure returns (bool) {
    for (uint256 i = 0; i < length; ++i) {
      if (tokens[i] == token) return true;
    }
    return false;
  }

  /// @dev Returns the storage layout pointer for accessing vault state
  function _layout() private pure returns (AegisDFFStorage.Layout storage stor) {
    return AegisDFFStorage.layout();
  }

  /// @dev Enforces TWAP guard for redeem/withdraw by checking all active pools
  /// @dev Compares current tick against two TWAP timeframes to prevent manipulation
  function _enforceRedeemTwapGuard() private view {
    AegisDFFStorage.Layout storage stor = _layout();
    
    // Skip if guard is disabled (any parameter is zero)
    if (stor.redeemTwapPeriod == 0 || stor.redeemAuxTwapPeriod == 0 || stor.redeemTwapMaxTicks == 0) {
      return;
    }

    uint8 n = stor.poolCount;
    for (uint8 i = 0; i < n; ++i) {
      PoolId pid = stor.poolIds[i];
      AegisTypes.PoolSlot storage slot = stor.pools[pid];
      if (!slot.used) continue;

      _checkPoolTwap(stor, pid, slot);
    }
  }

  /// @dev Checks a single pool against both TWAP timeframes
  function _checkPoolTwap(AegisDFFStorage.Layout storage stor, PoolId pid, AegisTypes.PoolSlot storage slot)
    private
    view
  {
    // Get TWAPs based on pool variant
    (int24 redeemTwap, int24 auxTwap, bool success) = _getPoolTwaps(stor, slot);
    if (!success) revert OracleUnavailable(); // Fail if oracle not available

    // Get current spot tick
    (, int24 spotTick,,) = StateLibrary.getSlot0(stor.poolManager, pid);

    // Validate both TWAPs against current tick
    _validateTwapDeviation(redeemTwap, spotTick, stor.redeemTwapMaxTicks);
    _validateTwapDeviation(auxTwap, spotTick, stor.redeemTwapMaxTicks);
  }

  /// @dev Retrieves TWAP ticks from the appropriate oracle for the pool
  function _getPoolTwaps(AegisDFFStorage.Layout storage stor, AegisTypes.PoolSlot storage slot)
    private
    view
    returns (int24 redeemTwap, int24 auxTwap, bool success)
  {
    if (slot.variant == AegisTypes.HookVariant.DFM) {
      TruncGeoOracleMulti oracle = ISpot(address(slot.key.hooks)).truncGeoOracle();
      if (address(oracle) == address(0)) return (0, 0, false);
      
      (redeemTwap,) = oracle.consult(slot.key, stor.redeemTwapPeriod);
      (auxTwap,) = oracle.consult(slot.key, stor.redeemAuxTwapPeriod);
      return (redeemTwap, auxTwap, true);
    }
    
    if (slot.variant == AegisTypes.HookVariant.Engine) {
      IOracleManager oracleManager = IAegisHook(address(slot.key.hooks)).ORACLE_MANAGER();
      if (address(oracleManager) == address(0)) return (0, 0, false);
      
      (redeemTwap,) = oracleManager.consult(slot.key, stor.redeemTwapPeriod);
      (auxTwap,) = oracleManager.consult(slot.key, stor.redeemAuxTwapPeriod);
      return (redeemTwap, auxTwap, true);
    }
    
    return (0, 0, false); // Unknown variant
  }

  /// @dev Validates that the spot tick doesn't deviate from TWAP by more than threshold
  function _validateTwapDeviation(int24 twapTick, int24 spotTick, uint256 maxTicks) private pure {
    int256 diff = int256(spotTick) - int256(twapTick);
    if (diff < 0) diff = -diff;
    uint256 deviation = uint256(diff);
    
    if (deviation > maxTicks) {
      revert HighVolatility(twapTick, spotTick, maxTicks);
    }
  }
}
