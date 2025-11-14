// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { HookMiner } from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { PositionInfo, PositionInfoLibrary } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { console2 } from "forge-std/console2.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";

import { AegisEngine } from "@solo-labs/aegis-engine/contracts/AegisEngine.sol";
import { VaultRegistry } from "@solo-labs/aegis-engine/contracts/VaultRegistry.sol";
import { OracleManager } from "@solo-labs/aegis-engine/contracts/OracleManager.sol";
import { DynamicFeeManager } from "@solo-labs/aegis-engine/contracts/DynamicFeeManager.sol";
import { LimitOrderManager } from "@solo-labs/aegis-engine/contracts/LimitOrderManager.sol";
import { VariableInterestRate } from "@solo-labs/aegis-engine/contracts/VariableInterestRate.sol";
import { AegisHook } from "@solo-labs/aegis-engine/contracts/AegisHook.sol";
import { AegisRouterV1 } from "@solo-labs/aegis-engine/contracts/AegisRouterV1.sol";
import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";
import { AegisRouterActions } from "@solo-labs/aegis-engine/contracts/libraries/router/AegisRouterActions.sol";
import { UniversalRouter } from "@uniswap/universal-router/contracts/UniversalRouter.sol";
import { RouterParameters } from "@uniswap/universal-router/contracts/types/RouterParameters.sol";
import { IUniversalRouter } from "../../../contracts/interfaces/external/IUniversalRouter.sol";

/// @title Comprehensive DFF System Fuzz Test
/// @notice Tests the complete DFF lifecycle with randomized operations
contract AegisDFFComprehensiveFuzzTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using PositionInfoLibrary for PositionInfo;

  // Core contracts
  AegisDFF internal vault;
  AegisEngine internal engine;
  VaultRegistry internal registry;
  OracleManager internal engineOracle;
  DynamicFeeManager internal engineDfm;
  LimitOrderManager internal limitManager;
  VariableInterestRate internal rateModel;
  AegisHook internal engineHook;
  AegisRouterV1 internal router;

  // Tokens
  address internal agToken;
  MockERC20 internal wbtcToken;
  MockERC20 internal usdcToken;
  MockERC20 internal linkToken;
  MockERC20 internal uniToken;
  address[] internal redeemTokens;
  uint256 internal nextRedeemType;

  // V1 Pool Keys and IDs
  PoolKey internal ethPoolKey; // AG/ETH
  PoolKey internal wbtcPoolKey; // AG/WBTC
  PoolKey internal usdcPoolKey; // AG/USDC
  PoolKey internal linkPoolKey; // AG/LINK
  PoolKey internal uniPoolKey; // AG/UNI

  PoolId internal ethPoolId;
  PoolId internal wbtcPoolId;
  PoolId internal usdcPoolId;
  PoolId internal linkPoolId;
  PoolId internal uniPoolId;

  // V2 Engine Pool Keys and IDs
  PoolKey internal ethEngineKey;
  PoolKey internal wbtcEngineKey;
  PoolKey internal usdcEngineKey;
  PoolKey internal linkEngineKey;
  PoolKey internal uniEngineKey;

  PoolId internal ethEnginePid;
  PoolId internal wbtcEnginePid;
  PoolId internal usdcEnginePid;
  PoolId internal linkEnginePid;
  PoolId internal uniEnginePid;

  // Test constants
  uint256 internal constant SEED_AMOUNT = 1e21; // align with migration test scale
  uint256 internal constant INITIAL_NATIVE_SUPPLY = 5e24; // ample ETH liquidity for swaps
  uint256 internal constant INITIAL_BLUECHIP_SUPPLY = 5e24; // ample liquidity for swaps
  uint256 internal constant BASE_SWAP_AMOUNT = 5e17; // 0.5 token baseline
  uint256 internal constant PRIME_SWAP_AMOUNT_NATIVE = 2e18; // 2 ETH for initial priming
  uint256 internal constant PRIME_SWAP_AMOUNT_TOKEN = SEED_AMOUNT / 500; // 0.2% of seed for ERC20 pairs

  function _swapIntoNativePosition(PoolKey memory key, uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params =
      SwapParams({ zeroForOne: true, amountSpecified: -int256(amount), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1 });
    vm.deal(user1, amount);
    vm.prank(user1);
    swapRouter.swap{ value: amount }(key, params, settings, bytes(""));
  }

  // Random seed for reproducibility
  uint256 internal constant RANDOM_SEED = 12345;

  function setUp() public virtual override {
    super.setUp();

    agToken = Currency.unwrap(currency0);

    console2.log("\n=== Phase 0: Deploy Mock Bluechip Tokens ===");
    wbtcToken = new MockERC20("Wrapped Bitcoin", "WBTC", 18);
    usdcToken = new MockERC20("USD Coin", "USDC", 18);
    linkToken = new MockERC20("Chainlink", "LINK", 18);
    uniToken = new MockERC20("Uniswap", "UNI", 18);

    // Mint bluechips to users
    vm.deal(user1, INITIAL_NATIVE_SUPPLY);
    wbtcToken.mint(user1, INITIAL_BLUECHIP_SUPPLY);
    usdcToken.mint(user1, INITIAL_BLUECHIP_SUPPLY);
    linkToken.mint(user1, INITIAL_BLUECHIP_SUPPLY);
    uniToken.mint(user1, INITIAL_BLUECHIP_SUPPLY);

    console2.log("ETH (native):", address(0));
    console2.log("WBTC:", address(wbtcToken));
    console2.log("USDC:", address(usdcToken));
    console2.log("LINK:", address(linkToken));
    console2.log("UNI:", address(uniToken));

    redeemTokens = new address[](5);
    redeemTokens[0] = address(0);
    redeemTokens[1] = address(wbtcToken);
    redeemTokens[2] = address(usdcToken);
    redeemTokens[3] = address(linkToken);
    redeemTokens[4] = address(uniToken);

    console2.log("\n=== Phase 3: Deploy V2 Engine Stack ===");
    _deployEngineStack();

    console2.log("\n=== Phase 1: Create Vault and V1 Pools ===");
    _createVaultAndV1Pools();

    console2.log("\n=== Phase 1b: Bootstrap Engine Pools ===");
    _bootstrapEnginePools();
  }

  function _deployEngineStack() internal {
    limitManager = new LimitOrderManager(manager, permit2, _WETH9, owner);

    bytes memory rateParams = abi.encode(
      "TEST",
      uint256(60_000),
      uint256(90_000),
      uint256(6e17),
      uint256(9e17),
      uint256(30_000),
      uint256(80_000),
      uint256(5e14),
      uint256(1e16),
      uint256(4e16),
      uint256(1 days)
    );
    rateModel = new VariableInterestRate(rateParams);

    engineOracle = new OracleManager(manager, owner);
    engineDfm = new DynamicFeeManager(owner, engineOracle);

    uint256 nonceBefore = vm.getNonce(address(this));
    address predictedEngine = computeCreateAddress(address(this), nonceBefore + 1);
    registry = new VaultRegistry(predictedEngine);
    engine = new AegisEngine(
      registry,
      PoolManager(address(manager)),
      IPositionManager(address(lpm)),
      limitManager,
      engineOracle,
      rateModel,
      1e16,
      owner
    );

    Hooks.Permissions memory enginePermissions = Hooks.Permissions({
      beforeInitialize: false,
      afterInitialize: true,
      beforeAddLiquidity: true,
      afterAddLiquidity: false,
      beforeRemoveLiquidity: true,
      afterRemoveLiquidity: false,
      beforeSwap: true,
      afterSwap: true,
      beforeDonate: false,
      afterDonate: false,
      beforeSwapReturnDelta: true,
      afterSwapReturnDelta: true,
      afterAddLiquidityReturnDelta: false,
      afterRemoveLiquidityReturnDelta: false
    });

    uint160 engineFlags = permissionsToFlags(enginePermissions);
    (address hookAddress, bytes32 hookSalt) = HookMiner.find(
      owner,
      engineFlags,
      type(AegisHook).creationCode,
      abi.encode(manager, engine, engineOracle, engineDfm, limitManager)
    );

    vm.startPrank(owner);
    engineHook = new AegisHook{ salt: hookSalt }(manager, engine, engineOracle, engineDfm, limitManager);
    vm.stopPrank();
    require(address(engineHook) == hookAddress, "engine hook mismatch");

    vm.prank(owner);
    engineDfm.authorizeHook(address(engineHook));
    vm.prank(owner);
    engineOracle.authorizeHook(address(engineHook));
    vm.prank(owner);
    engine.authorizeHook(address(engineHook));
    vm.prank(owner);
    limitManager.authorizeHook(address(engineHook));

    router = new AegisRouterV1(manager, engine, IPositionManager(address(lpm)), limitManager, registry, permit2, _WETH9);
    RouterParameters memory routerParams = RouterParameters({
      permit2: address(permit2),
      weth9: address(_WETH9),
      v2Factory: address(0),
      v3Factory: address(0),
      pairInitCodeHash: bytes32(0),
      poolInitCodeHash: bytes32(0),
      v4PoolManager: address(manager),
      v3NFTPositionManager: address(0),
      v4PositionManager: address(lpm)
    });
    UniversalRouter universalRouter = new UniversalRouter(routerParams);

    vault = new AegisDFF(
      IERC20Metadata(agToken),
      "ComprehensiveFuzz",
      permit2,
      block.timestamp + 1,
      manager,
      IPositionManager(address(lpm)),
      IUniversalRouter(address(universalRouter))
    );
    vault.transferOwnership(owner);
    vm.prank(owner);
    vault.acceptOwnership();

    deal(agToken, address(vault), 5e24); // ample AG liquidity for operations

    vm.prank(owner);
    vault.setAegisRouter(router);
    vm.prank(owner);
    vault.setV1Hook(IHooks(address(spot)), true);
    vm.prank(owner);
    vault.setV2Hook(IHooks(address(engineHook)), true);
    vm.prank(owner);
    vault.setTwapPeriods(0, 0);
    vm.prank(owner);
    vault.setRebalanceTwapMaxTicks(0);

    vm.prank(owner);
    vault.approveToken(agToken);

    console2.log("Engine deployed:", address(engine));
    console2.log("Engine Hook deployed:", address(engineHook));
    console2.log("Router deployed:", address(router));
    console2.log("Vault deployed:", address(vault));
  }

  function _createVaultAndV1Pools() internal {
    // Prepare owner balances for engine bootstrapping
    deal(agToken, owner, 1e24);
    wbtcToken.mint(owner, 1e24);
    usdcToken.mint(owner, 1e24);
    linkToken.mint(owner, 1e24);
    uniToken.mint(owner, 1e24);
    vm.deal(owner, 1e24);

    vm.startPrank(owner);
    IERC20(agToken).approve(address(permit2), type(uint256).max);
    wbtcToken.approve(address(permit2), type(uint256).max);
    usdcToken.approve(address(permit2), type(uint256).max);
    linkToken.approve(address(permit2), type(uint256).max);
    uniToken.approve(address(permit2), type(uint256).max);

    permit2.approve(agToken, address(router), type(uint160).max, type(uint48).max);
    permit2.approve(address(wbtcToken), address(router), type(uint160).max, type(uint48).max);
    permit2.approve(address(usdcToken), address(router), type(uint160).max, type(uint48).max);
    permit2.approve(address(linkToken), address(router), type(uint160).max, type(uint48).max);
    permit2.approve(address(uniToken), address(router), type(uint160).max, type(uint48).max);

    permit2.approve(agToken, address(lpm), type(uint160).max, type(uint48).max);
    permit2.approve(address(wbtcToken), address(lpm), type(uint160).max, type(uint48).max);
    permit2.approve(address(usdcToken), address(lpm), type(uint160).max, type(uint48).max);
    permit2.approve(address(linkToken), address(lpm), type(uint160).max, type(uint48).max);
    permit2.approve(address(uniToken), address(lpm), type(uint160).max, type(uint48).max);
    vm.stopPrank();

    // Create V1 pools
    ethPoolKey = _createV1Pool(Currency.wrap(address(0)), "ETH");
    wbtcPoolKey = _createV1Pool(Currency.wrap(address(wbtcToken)), "WBTC");
    usdcPoolKey = _createV1Pool(Currency.wrap(address(usdcToken)), "USDC");
    linkPoolKey = _createV1Pool(Currency.wrap(address(linkToken)), "LINK");
    uniPoolKey = _createV1Pool(Currency.wrap(address(uniToken)), "UNI");

    ethPoolId = ethPoolKey.toId();
    wbtcPoolId = wbtcPoolKey.toId();
    usdcPoolId = usdcPoolKey.toId();
    linkPoolId = linkPoolKey.toId();
    uniPoolId = uniPoolKey.toId();

    // Add pools to vault
    vm.prank(owner);
    vault.addPool(ethPoolKey);
    vm.prank(owner);
    vault.addPool(wbtcPoolKey);
    vm.prank(owner);
    vault.addPool(usdcPoolKey);
    vm.prank(owner);
    vault.addPool(linkPoolKey);
    vm.prank(owner);
    vault.addPool(uniPoolKey);

    // Approve tokens for vault
    vm.prank(owner);
    vault.approveToken(address(wbtcToken));
    vm.prank(owner);
    vault.approveToken(address(usdcToken));
    vm.prank(owner);
    vault.approveToken(address(linkToken));
    vm.prank(owner);
    vault.approveToken(address(uniToken));

    // Approve tokens for swapRouter
    vm.startPrank(user1);
    wbtcToken.approve(address(swapRouter), type(uint256).max);
    usdcToken.approve(address(swapRouter), type(uint256).max);
    linkToken.approve(address(swapRouter), type(uint256).max);
    uniToken.approve(address(swapRouter), type(uint256).max);
    vm.stopPrank();

    console2.log("V1 pools created and added to vault");
  }

  function _createV1Pool(Currency bluechip, string memory name) internal returns (PoolKey memory key) {
    Currency ag = Currency.wrap(agToken);
    (Currency currency0Local, Currency currency1Local) =
      Currency.unwrap(ag) < Currency.unwrap(bluechip) ? (ag, bluechip) : (bluechip, ag);

    key = PoolKey({
      currency0: currency0Local,
      currency1: currency1Local,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 60,
      hooks: IHooks(address(spot))
    });

    manager.initialize(key, SQRT_PRICE_1_1);
    console2.log("V1 Pool initialized:", name);
  }

  function _bootstrapEnginePools() internal {
    // Create V2 engine pools
    ethEngineKey = _createEnginePool(Currency.wrap(address(0)), "ETH");
    wbtcEngineKey = _createEnginePool(Currency.wrap(address(wbtcToken)), "WBTC");
    usdcEngineKey = _createEnginePool(Currency.wrap(address(usdcToken)), "USDC");
    linkEngineKey = _createEnginePool(Currency.wrap(address(linkToken)), "LINK");
    uniEngineKey = _createEnginePool(Currency.wrap(address(uniToken)), "UNI");

    ethEnginePid = ethEngineKey.toId();
    wbtcEnginePid = wbtcEngineKey.toId();
    usdcEnginePid = usdcEngineKey.toId();
    linkEnginePid = linkEngineKey.toId();
    uniEnginePid = uniEngineKey.toId();

    // Bootstrap with minimal liquidity
    _bootstrapEngineMarket(ethEnginePid, ethEngineKey);
    _bootstrapEngineMarket(wbtcEnginePid, wbtcEngineKey);
    _bootstrapEngineMarket(usdcEnginePid, usdcEngineKey);
    _bootstrapEngineMarket(linkEnginePid, linkEngineKey);
    _bootstrapEngineMarket(uniEnginePid, uniEngineKey);

    console2.log("Engine pools bootstrapped");
  }

  function _createEnginePool(Currency bluechip, string memory name) internal returns (PoolKey memory key) {
    Currency ag = Currency.wrap(agToken);
    (Currency currency0Local, Currency currency1Local) =
      Currency.unwrap(ag) < Currency.unwrap(bluechip) ? (ag, bluechip) : (bluechip, ag);

    key = PoolKey({
      currency0: currency0Local,
      currency1: currency1Local,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 1,
      hooks: IHooks(address(engineHook))
    });

    manager.initialize(key, SQRT_PRICE_1_1);
    console2.log("Engine Pool initialized:", name);
  }

  function _bootstrapEngineMarket(PoolId pid, PoolKey memory key) internal {
    if (Currency.unwrap(key.currency0) == address(0) || Currency.unwrap(key.currency1) == address(0)) {
      return;
    }

    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(key.tickSpacing);
    uint160 sqrtCurrent = TickMath.getSqrtPriceAtTick(0);
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(fullLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(fullUpper);

    uint256 amount0Desired = 1e12;
    uint256 amount1Desired = 1e12;
    uint128 liquidityDelta =
      LiquidityAmounts.getLiquidityForAmounts(sqrtCurrent, sqrtLower, sqrtUpper, amount0Desired, amount1Desired);
    require(liquidityDelta > 0, "bootstrap liquidity zero");

    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(AegisRouterActions.SETTLE_AE));
    actions[1] = bytes1(uint8(AegisRouterActions.SETTLE_AE));
    actions[2] = bytes1(uint8(AegisRouterActions.AE_MODIFY_LIQUIDITY));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(key.currency0, amount0Desired, true);
    params[1] = abi.encode(key.currency1, amount1Desired, true);
    params[2] = abi.encode(
      pid, int128(int256(uint256(liquidityDelta))), owner, uint256(0), uint128(amount0Desired), uint128(amount1Desired)
    );

    IAegisRouterV1.ExecutionBatch[] memory batches = new IAegisRouterV1.ExecutionBatch[](1);
    batches[0] = IAegisRouterV1.ExecutionBatch({ requiresV4Unlock: true, actions: actions, params: params });

    vm.prank(owner);
    router.execute(batches, block.timestamp + 1);
  }

  function _fullRangeTicks(int24 spacing) internal pure returns (int24 minTick, int24 maxTick) {
    minTick = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (minTick < TickMath.MIN_TICK) {
      minTick += spacing;
    }
    maxTick = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (maxTick > TickMath.MAX_TICK) {
      maxTick -= spacing;
    }
  }

  function _alignTickDown(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    return tick - remainder;
  }

  function _alignTickUp(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    int24 positiveSpacing = spacing > 0 ? spacing : -spacing;
    return tick + (positiveSpacing - remainder);
  }

  // ============================================
  // HELPER FUNCTIONS
  // ============================================

  /// @notice Generate pseudo-random number for reproducibility
  function _random(uint256 iteration, uint256 salt) internal view returns (uint256) {
    return uint256(keccak256(abi.encodePacked(RANDOM_SEED, iteration, salt, block.timestamp, block.number)));
  }

  function _tokenBalance(address token, address account) internal view returns (uint256) {
    if (token == address(0)) {
      return account.balance;
    }
    return IERC20(token).balanceOf(account);
  }

  /// @notice Get bounded random value between min and max
  function _randomBounded(uint256 iteration, uint256 salt, uint256 min, uint256 max) internal view returns (uint256) {
    require(max > min, "max must be greater than min");
    uint256 rand = _random(iteration, salt);
    return min + (rand % (max - min));
  }

  /// @notice Select random pool key by index
  function _getPoolKeyByIndex(uint256 index) internal view returns (PoolKey memory, PoolId, string memory) {
    uint256 poolIndex = index % 5;
    if (poolIndex == 0) return (ethPoolKey, ethPoolId, "ETH");
    if (poolIndex == 1) return (wbtcPoolKey, wbtcPoolId, "WBTC");
    if (poolIndex == 2) return (usdcPoolKey, usdcPoolId, "USDC");
    if (poolIndex == 3) return (linkPoolKey, linkPoolId, "LINK");
    return (uniPoolKey, uniPoolId, "UNI");
  }

  /// @notice Select random engine pool key by index
  function _getEngineKeyByIndex(uint256 index) internal view returns (PoolKey memory, PoolId, string memory) {
    uint256 poolIndex = index % 5;
    if (poolIndex == 0) return (ethEngineKey, ethEnginePid, "ETH");
    if (poolIndex == 1) return (wbtcEngineKey, wbtcEnginePid, "WBTC");
    if (poolIndex == 2) return (usdcEngineKey, usdcEnginePid, "USDC");
    if (poolIndex == 3) return (linkEngineKey, linkEnginePid, "LINK");
    return (uniEngineKey, uniEnginePid, "UNI");
  }

  /// @notice Execute a swap in the specified pool
  /// @param sellBlueForAg true to sell bluechip for AG, false to sell AG for bluechip
  function _executeSwap(PoolKey memory key, bool sellBlueForAg, uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    bool agIsCurrency0 = Currency.unwrap(key.currency0) == agToken;
    bool zeroForOne = sellBlueForAg ? (agIsCurrency0 ? false : true) : (agIsCurrency0 ? true : false);
    uint160 sqrtPriceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;

    int256 amountSpecified = zeroForOne ? int256(amount) : -int256(amount);
    SwapParams memory params =
      SwapParams({ zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: sqrtPriceLimit });

    Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
    bool inputIsNative = Currency.unwrap(inputCurrency) == address(0);
    uint256 callValue = inputIsNative ? amount : 0;
    if (inputIsNative) {
      vm.deal(user1, INITIAL_NATIVE_SUPPLY);
    }

    vm.prank(user1);
    try swapRouter.swap{ value: callValue }(key, params, settings, bytes("")) { }
    catch {
      // Swaps can revert in extreme conditions; skip and continue fuzz run
    }
  }

  /// @notice Get current tick for a pool
  function _getCurrentTick(PoolId pid) internal view returns (int24) {
    (, int24 tick,,) = StateLibrary.getSlot0(manager, pid);
    return tick;
  }

  /// @notice Seed all V1 pools
  function _seedAllV1Pools() internal {
    vm.warp(vault.REBALANCE_START() + 10);

    console2.log("\n=== Phase 1: Seeding V1 Pools ===");
    vm.prank(owner);
    uint256 ethLimitId = vault.seedPool(ethPoolId, SEED_AMOUNT);
    _swapIntoNativePosition(ethPoolKey, PRIME_SWAP_AMOUNT_NATIVE);
    console2.log("Seeded ETH pool");
    _validateSeedPosition(ethPoolId, ethLimitId, "ETH");

    vm.prank(owner);
    uint256 wbtcLimitId = vault.seedPool(wbtcPoolId, SEED_AMOUNT);
    console2.log("Seeded WBTC pool");
    _validateSeedPosition(wbtcPoolId, wbtcLimitId, "WBTC");

    vm.prank(owner);
    uint256 usdcLimitId = vault.seedPool(usdcPoolId, SEED_AMOUNT);
    console2.log("Seeded USDC pool");
    _validateSeedPosition(usdcPoolId, usdcLimitId, "USDC");

    vm.prank(owner);
    uint256 linkLimitId = vault.seedPool(linkPoolId, SEED_AMOUNT);
    console2.log("Seeded LINK pool");
    _validateSeedPosition(linkPoolId, linkLimitId, "LINK");

    vm.prank(owner);
    uint256 uniLimitId = vault.seedPool(uniPoolId, SEED_AMOUNT);
    console2.log("Seeded UNI pool");
    _validateSeedPosition(uniPoolId, uniLimitId, "UNI");
  }

  /// @notice Execute upward trending swaps across all pools
  function _executeUpwardTrendingSwaps() internal {
    console2.log("\n=== Phase 2: Upward Trending Swaps ===");

    for (uint256 i = 0; i < 10; i++) {
      uint256 poolIdx = _randomBounded(i, 100, 0, 5);
      (PoolKey memory key, PoolId pid, string memory name) = _getPoolKeyByIndex(poolIdx);

      // Calculate swap amount with some variance (0.5x to 2x base)
      uint256 swapAmount = _randomBounded(i, 200, BASE_SWAP_AMOUNT / 10, BASE_SWAP_AMOUNT / 2);

      bool sellBlueForAg = (i % 5 != 4); // periodically sell AG back
      _executeSwap(key, sellBlueForAg, swapAmount);
      uint256 unwind = swapAmount / 3;
      if (unwind > 0) {
        _executeSwap(key, !sellBlueForAg, unwind);
      }

      if (i % 5 == 0) {
        vm.warp(block.timestamp + 5);
        vm.roll(block.number + 1);
      }

      if (i % 4 == 0) {
        console2.log("Swap", i);
        console2.log("Pool:", name);
        console2.log("Amount:", swapAmount);
      }
    }

    console2.log("Completed 20 upward trending swaps");
  }

  function _primeV1Pools() internal {
    console2.log("\n=== Phase 1b: Priming Seeded Pools ===");

    _executeSwap(ethPoolKey, true, PRIME_SWAP_AMOUNT_NATIVE);
    _executeSwap(wbtcPoolKey, true, PRIME_SWAP_AMOUNT_TOKEN);
    _executeSwap(usdcPoolKey, true, PRIME_SWAP_AMOUNT_TOKEN);
    _executeSwap(linkPoolKey, true, PRIME_SWAP_AMOUNT_TOKEN);
    _executeSwap(uniPoolKey, true, PRIME_SWAP_AMOUNT_TOKEN);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    _rebalanceAllV1Pools();
  }

  function _validateSeedPosition(PoolId pid, uint256 expectedLimitId, string memory label) internal view {
    (uint256 baseId, uint256 limitId) = vault.getPoolPositions(pid);
    require(baseId == 0, string.concat(label, " base should be empty after seed"));
    require(limitId == expectedLimitId && limitId != 0, string.concat(label, " limit position missing"));
    uint128 liquidity = lpm.getPositionLiquidity(limitId);
    require(liquidity > 0, string.concat(label, " limit liquidity zero after seed"));
  }

  /// @notice Rebalance all V1 pools
  function _rebalanceAllV1Pools() internal {
    console2.log("\n=== Phase 2b: Rebalancing V1 Pools ===");

    vm.warp(block.timestamp + 10);
    vm.roll(block.number + 1);

    vm.deal(address(vault), address(vault).balance + SEED_AMOUNT);
    vm.prank(owner);
    (uint128 ethBase, uint128 ethLimit) = vault.rebalanceFullRange(ethPoolId, false);
    console2.log("ETH pool rebalanced - base:", ethBase, "limit:", ethLimit);

    vm.prank(owner);
    (uint128 wbtcBase, uint128 wbtcLimit) = vault.rebalanceFullRange(wbtcPoolId, false);
    console2.log("WBTC pool rebalanced - base:", wbtcBase, "limit:", wbtcLimit);

    vm.prank(owner);
    (uint128 usdcBase, uint128 usdcLimit) = vault.rebalanceFullRange(usdcPoolId, false);
    console2.log("USDC pool rebalanced - base:", usdcBase, "limit:", usdcLimit);

    vm.prank(owner);
    (uint128 linkBase, uint128 linkLimit) = vault.rebalanceFullRange(linkPoolId, false);
    console2.log("LINK pool rebalanced - base:", linkBase, "limit:", linkLimit);

    vm.prank(owner);
    (uint128 uniBase, uint128 uniLimit) = vault.rebalanceFullRange(uniPoolId, false);
    console2.log("UNI pool rebalanced - base:", uniBase, "limit:", uniLimit);

    assertGt(ethLimit, 0, "ETH limit liquidity missing");
    assertGt(wbtcBase, 0, "WBTC base liquidity missing");
    assertGt(usdcBase, 0, "USDC base liquidity missing");
    assertGt(linkBase, 0, "LINK base liquidity missing");
    assertGt(uniBase, 0, "UNI base liquidity missing");
  }

  /// @notice Migrate all pools from V1 to V2
  function _migrateAllPoolsToV2() internal {
    console2.log("\n=== Phase 4: Migrating All Pools to V2 ===");

    vm.warp(block.timestamp + 10);
    vm.roll(block.number + 1);

    // Remove engine pools first (if they were added)
    vm.prank(owner);
    try vault.removePool(ethEnginePid) { } catch { }
    vm.prank(owner);
    try vault.removePool(wbtcEnginePid) { } catch { }
    vm.prank(owner);
    try vault.removePool(usdcEnginePid) { } catch { }
    vm.prank(owner);
    try vault.removePool(linkEnginePid) { } catch { }
    vm.prank(owner);
    try vault.removePool(uniEnginePid) { } catch { }

    // Migrate ETH pool
    vm.prank(owner);
    (uint128 ethBase, uint128 ethLimit) = vault.migratePoolFromV1ToV2(ethPoolId, ethEngineKey, 0, 0);
    console2.log("ETH pool migrated - shares:", ethBase, "limit:", ethLimit);
    assertGt(ethBase, 0, "ETH migration failed");

    // Migrate WBTC pool
    vm.prank(owner);
    (uint128 wbtcBase, uint128 wbtcLimit) = vault.migratePoolFromV1ToV2(wbtcPoolId, wbtcEngineKey, 0, 0);
    console2.log("WBTC pool migrated - shares:", wbtcBase, "limit:", wbtcLimit);
    assertGt(wbtcBase, 0, "WBTC migration failed");

    // Migrate USDC pool
    vm.prank(owner);
    (uint128 usdcBase, uint128 usdcLimit) = vault.migratePoolFromV1ToV2(usdcPoolId, usdcEngineKey, 0, 0);
    console2.log("USDC pool migrated - shares:", usdcBase, "limit:", usdcLimit);
    assertGt(usdcBase, 0, "USDC migration failed");

    // Migrate LINK pool
    vm.prank(owner);
    (uint128 linkBase, uint128 linkLimit) = vault.migratePoolFromV1ToV2(linkPoolId, linkEngineKey, 0, 0);
    console2.log("LINK pool migrated - shares:", linkBase, "limit:", linkLimit);
    assertGt(linkBase, 0, "LINK migration failed");

    // Migrate UNI pool
    vm.prank(owner);
    (uint128 uniBase, uint128 uniLimit) = vault.migratePoolFromV1ToV2(uniPoolId, uniEngineKey, 0, 0);
    console2.log("UNI pool migrated - shares:", uniBase, "limit:", uniLimit);
    assertGt(uniBase, 0, "UNI migration failed");

    console2.log("All pools successfully migrated to V2");
  }

  /// @notice Execute swaps in V2 engine pools
  function _executeV2Swaps(uint256 swapCount) internal {
    console2.log("\n=== Phase 5: Post-Migration Swaps in V2 Pools ===");

    for (uint256 i = 0; i < swapCount; i++) {
      uint256 poolIdx = _randomBounded(i, 300, 0, 5);
      (PoolKey memory key, PoolId pid, string memory name) = _getEngineKeyByIndex(poolIdx);

      bool sellBlueForAg = _random(i, 400) % 2 == 0;
      uint256 swapAmount = _randomBounded(i, 500, BASE_SWAP_AMOUNT / 10, BASE_SWAP_AMOUNT / 2);

      _executeSwap(key, sellBlueForAg, swapAmount);
      uint256 unwind = swapAmount / 3;
      if (unwind > 0) {
        _executeSwap(key, !sellBlueForAg, unwind);
      }

      // Periodically rebalance
      if (i % 10 == 9) {
        vm.warp(block.timestamp + 5);
        vm.roll(block.number + 1);

        vm.prank(owner);
        (uint128 baseLiq,) = vault.rebalanceFullRange(pid, false);
        if (i % 20 == 19) {
          console2.log("Swap", i);
          console2.log("Pool:", name);
          console2.log("Rebalanced, new shares:", baseLiq);
        }
      }
    }

    console2.log("Completed", swapCount, "V2 swaps");
  }

  /// @notice Execute multi-iteration loop with swaps and rebalances
  function _executeMultiIterationLoop(uint256 rounds) internal {
    console2.log("\n=== Phase 6: Multi-Iteration Loop (", rounds, "rounds per pool) ===");

    for (uint256 poolIdx = 0; poolIdx < 5; poolIdx++) {
      (PoolKey memory key, PoolId pid, string memory name) = _getEngineKeyByIndex(poolIdx);

      uint256 engineShareId = uint256(PoolId.unwrap(pid));
      uint256 sharesBefore = engine.balanceOf(address(vault), engineShareId);

      for (uint256 round = 0; round < rounds; round++) {
        uint256 swapCount = _randomBounded(round, 600 + poolIdx * 100, 1, 3);

        for (uint256 s = 0; s < swapCount; s++) {
          bool sellBlueForAg = _random(round, 700 + s) % 2 == 0;
          uint256 swapAmount = _randomBounded(round, 800 + s, BASE_SWAP_AMOUNT / 2, BASE_SWAP_AMOUNT);
          _executeSwap(key, sellBlueForAg, swapAmount);
          uint256 unwind = swapAmount / 3;
          if (unwind > 0) {
            _executeSwap(key, !sellBlueForAg, unwind);
          }
        }

        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);

        vm.prank(owner);
        vault.rebalanceFullRange(pid, false);
      }

      uint256 sharesAfter = engine.balanceOf(address(vault), engineShareId);
      console2.log("Pool:", name);
      console2.log("Shares before:", sharesBefore);
      console2.log("Shares after:", sharesAfter);
      assertGe(sharesAfter, sharesBefore, "Shares should not decrease");
    }

    console2.log("Completed multi-iteration loop");
  }

  /// @notice Execute random chaos operations
  function _executeRandomChaos(uint256 operationCount) internal {
    console2.log("\n=== Phase 7: Random Chaos Testing (", operationCount, "operations) ===");

    uint256 successfulRedeems = 0;

    for (uint256 i = 0; i < operationCount; i++) {
      uint256 opRoll = _random(i, 1000) % 100;

      if (opRoll < 40) {
        // Random swap (~40% probability)
        uint256 poolIdx = _randomBounded(i, 1100, 0, 5);
        (PoolKey memory key,, string memory name) = _getEngineKeyByIndex(poolIdx);
        bool sellBlueForAg = _random(i, 1200) % 2 == 0;
        uint256 swapAmount = _randomBounded(i, 1300, BASE_SWAP_AMOUNT / 2, BASE_SWAP_AMOUNT * 2);
        _executeSwap(key, sellBlueForAg, swapAmount);
        uint256 unwind = swapAmount / 3;
        if (unwind > 0) {
          _executeSwap(key, !sellBlueForAg, unwind);
        }

        if (i % 20 == 0) {
          console2.log("Op", i, "- Swap");
          console2.log("Pool:", name);
        }
      } else if (opRoll < 60) {
        // Random rebalance (~20% probability)
        uint256 poolIdx = _randomBounded(i, 1400, 0, 5);
        (, PoolId pid, string memory name) = _getEngineKeyByIndex(poolIdx);

        vm.warp(block.timestamp + 2);
        vm.roll(block.number + 1);

        vm.prank(owner);
        try vault.rebalanceFullRange(pid, false) returns (uint128 base, uint128) {
          if (i % 20 == 0) {
            console2.log("Op", i, "- Rebalance");
            console2.log("Pool:", name);
            console2.log("Shares:", base);
          }
        } catch {
          // Rebalance might fail if no idle funds, that's ok
        }
      } else {
        // Random redeem (~40% probability)
        uint256 totalShares = vault.balanceOf(address(this));
        if (totalShares == 0) {
          // Mint some shares first
          deal(agToken, address(this), 5e22);
          IERC20(agToken).approve(address(vault), type(uint256).max);
          vault.mint(1e23, address(this));
          totalShares = vault.balanceOf(address(this));
        }

        uint256 maxRedeem = vault.maxRedeem(address(this));
        if (maxRedeem > 10) {
          uint256 redeemAmount = maxRedeem / 20;
          if (redeemAmount == 0) redeemAmount = maxRedeem;
          if (redeemAmount > 1e21) redeemAmount = 1e21;

          uint256 redeemType = nextRedeemType;
          nextRedeemType = (nextRedeemType + 1) % 3;

          if (redeemType == 0) {
            (Currency[] memory outTokens, uint256[] memory outAmounts) =
              vault.redeemFromPositions(redeemAmount, address(this), address(this), new uint256[](0));
            require(outTokens.length == outAmounts.length, "redeemFromPositions length mismatch");

            bool agReceived = false;
            bool[] memory bluechipReceived = new bool[](redeemTokens.length);

            for (uint256 j = 0; j < outAmounts.length; j++) {
              require(outAmounts[j] > 0, "redeemFromPositions zero amount");

              address tokenAddress = Currency.unwrap(outTokens[j]);
              if (tokenAddress == agToken) {
                agReceived = true;
                continue;
              }

              for (uint256 k = 0; k < redeemTokens.length; k++) {
                if (tokenAddress == redeemTokens[k]) {
                  bluechipReceived[k] = true;
                  break;
                }
              }
            }

            require(agReceived, "redeemFromPositions missing AG");
            for (uint256 k = 0; k < redeemTokens.length; k++) {
              require(bluechipReceived[k], "redeemFromPositions missing bluechip");
            }

            successfulRedeems++;
            console2.log("RedeemFromPositions - shares", redeemAmount);
            console2.log("Token count:", outTokens.length);
            for (uint256 j = 0; j < outTokens.length; j++) {
              address tokenAddr = Currency.unwrap(outTokens[j]);
              console2.log("  token", tokenAddr);
              console2.log("    amount", outAmounts[j]);
            }
          } else if (redeemType == 1) {
            uint256 agBefore = _tokenBalance(agToken, address(this));
            vault.redeem(redeemAmount, address(this), address(this));
            uint256 agAfter = _tokenBalance(agToken, address(this));
            require(agAfter > agBefore, "redeem to AG produced no assets");
            successfulRedeems++;
            console2.log("RedeemToAg - shares", redeemAmount);
            console2.log("AG received:", agAfter - agBefore);
          } else {
            uint256 tokenIdx = _random(i, 1700) % redeemTokens.length;
            address targetToken = redeemTokens[tokenIdx];
            uint256 balanceBefore = _tokenBalance(targetToken, address(this));
            Currency coin = Currency.wrap(targetToken);
            vault.redeemToOther(redeemAmount, address(this), address(this), coin, 0);
            uint256 afterBalance = _tokenBalance(targetToken, address(this));
            require(afterBalance > balanceBefore, "redeemToOther returned nothing");
            successfulRedeems++;
            console2.log("RedeemToOther - shares", redeemAmount);
            console2.log("Token:", targetToken);
            console2.log("Received:", afterBalance - balanceBefore);
          }
        }
      }

      if (i % 25 == 0) {
        vm.warp(block.timestamp + 1);
      }
    }

    console2.log("Completed", operationCount, "random operations");
    console2.log("Successful redeems:", successfulRedeems);

    // ---------------------------------------------------------------
  }

  // ============================================
  // MAIN TEST FUNCTION
  // ============================================

  function test_comprehensiveSystemValidation() public {
    console2.log("\n=== COMPREHENSIVE DFF SYSTEM VALIDATION TEST ===");

    // Phase 1 & 2: Seed pools and execute initial swaps
    _seedAllV1Pools();
    _primeV1Pools();
    _executeUpwardTrendingSwaps();
    _rebalanceAllV1Pools();

    // Phase 4: Migrate all pools to V2
    _migrateAllPoolsToV2();

    // Phase 5: Post-migration swaps
    _executeV2Swaps(12);

    // Phase 6: Multi-iteration loop
    _executeMultiIterationLoop(3);

    // Phase 7: Random chaos testing
    _executeRandomChaos(3);

    // Deterministic small redemptions for clearer logging
    _verifySmallRedemptions();

    console2.log("\n=== TEST COMPLETE - ALL PHASES PASSED ===");

    // Final assertions
    uint256 ethShares = engine.balanceOf(address(vault), uint256(PoolId.unwrap(ethEnginePid)));
    uint256 wbtcShares = engine.balanceOf(address(vault), uint256(PoolId.unwrap(wbtcEnginePid)));
    uint256 usdcShares = engine.balanceOf(address(vault), uint256(PoolId.unwrap(usdcEnginePid)));
    uint256 linkShares = engine.balanceOf(address(vault), uint256(PoolId.unwrap(linkEnginePid)));
    uint256 uniShares = engine.balanceOf(address(vault), uint256(PoolId.unwrap(uniEnginePid)));

    console2.log("\n=== Final Engine Shares ===");
    console2.log("ETH shares:", ethShares);
    console2.log("WBTC shares:", wbtcShares);
    console2.log("USDC shares:", usdcShares);
    console2.log("LINK shares:", linkShares);
    console2.log("UNI shares:", uniShares);

    assertGt(ethShares, 0, "ETH shares should be positive");
    assertGt(wbtcShares, 0, "WBTC shares should be positive");
    assertGt(usdcShares, 0, "USDC shares should be positive");
    assertGt(linkShares, 0, "LINK shares should be positive");
    assertGt(uniShares, 0, "UNI shares should be positive");
  }

  function _verifySmallRedemptions() internal {
    uint256 maxRedeemAmount = vault.maxRedeem(address(this));
    require(maxRedeemAmount > 0, "no shares to redeem");

    uint256 testShares = maxRedeemAmount / 1000;
    if (testShares == 0) testShares = maxRedeemAmount;
    if (testShares > 1e21) testShares = 1e21;

    // RedeemFromPositions
    uint256 snapshot = vm.snapshot();
    (Currency[] memory tokens, uint256[] memory amounts) =
      vault.redeemFromPositions(testShares, address(this), address(this), new uint256[](0));
    console2.log("== Focused RedeemFromPositions ==");
    console2.log("Shares:", testShares);
    console2.log("Token count:", tokens.length);
    for (uint256 i = 0; i < tokens.length; i++) {
      console2.log("  token", Currency.unwrap(tokens[i]));
      console2.log("    amount", amounts[i]);
    }
    vm.revertTo(snapshot);

    // Redeem to AG
    snapshot = vm.snapshot();
    vm.warp(block.timestamp + 5 minutes);
    vm.roll(block.number + 1);
    uint256 agBefore = _tokenBalance(agToken, address(this));
    vault.redeem(testShares, address(this), address(this));
    uint256 agAfter = _tokenBalance(agToken, address(this));
    console2.log("== Focused Redeem ==");
    console2.log("Shares:", testShares);
    console2.log("AG received:", agAfter - agBefore);
    vm.revertTo(snapshot);

    // Redeem to other (first token in list)
    address targetToken = redeemTokens[0];
    snapshot = vm.snapshot();
    uint256 tokenBefore = _tokenBalance(targetToken, address(this));
    vault.redeemToOther(testShares, address(this), address(this), Currency.wrap(targetToken), 0);
    uint256 tokenAfter = _tokenBalance(targetToken, address(this));
    console2.log("== Focused RedeemToOther ==");
    console2.log("Shares:", testShares);
    console2.log("Token:", targetToken);
    console2.log("Received:", tokenAfter - tokenBefore);
    vm.revertTo(snapshot);

    // Redeem to native currency
    snapshot = vm.snapshot();
    uint256 nativeBefore = _tokenBalance(address(0), address(this));
    vault.redeemToOther(testShares, address(this), address(this), Currency.wrap(address(0)), 0);
    uint256 nativeAfter = _tokenBalance(address(0), address(this));
    console2.log("== Focused RedeemToNative ==");
    console2.log("Shares:", testShares);
    console2.log("Received:", nativeAfter - nativeBefore);
    vm.revertTo(snapshot);
  }
}
