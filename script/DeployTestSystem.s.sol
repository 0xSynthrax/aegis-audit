// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { AegisDFF } from "../contracts/AegisDFF.sol";
import { AegisShares } from "../contracts/AegisShares.sol";
import { AegisWithdrawal } from "../contracts/AegisWithdrawal.sol";
import { IUniversalRouter } from "../contracts/interfaces/external/IUniversalRouter.sol";

/// @notice Mock Aegis Token for deployment
contract AegisToken is ERC20 {
  constructor(uint256 initialSupply) ERC20("Aegis", "AG") {
    _mint(msg.sender, initialSupply);
  }

  function decimals() public pure override returns (uint8) {
    return 18;
  }
}

/// @notice Mock Bluechip Token
contract MockBluechip is ERC20 {
  constructor(string memory name, string memory symbol, uint256 initialSupply) ERC20(name, symbol) {
    _mint(msg.sender, initialSupply);
  }

  function decimals() public pure override returns (uint8) {
    return 18;
  }
}

/// @title DeployFullSystem
/// @notice Deploys and configures the complete Aegis ecosystem
contract DeployFullSystem is Script {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  // Unichain addresses
  address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3; // Canonical Permit2
  address constant POOL_MANAGER = 0x1F98400000000000000000000000000000000004; // Unichain v4 PoolManager
  address constant POSITION_MANAGER = 0x4529A01c7A0410167c5740C487A8DE60232617bf; // Unichain v4 PositionManager
  address constant UNIVERSAL_ROUTER = 0xEf740bf23aCaE26f6492B10de645D6B98dC8Eaf3; // Unichain UniversalRouter
  address constant MOCK_HOOK_V1 = 0x88C9fF9FC0B22cCa42265d3f1D1C2C39E41cDACC; // Valid V1 Hook

  // Configuration
  uint256 constant AEGIS_INITIAL_SUPPLY = 1_000_000_000 * 1e18; // 1 billion AG
  uint256 constant BLUECHIP_INITIAL_SUPPLY = 10_000_000 * 1e18; // 10 million each
  uint256 constant SEED_AMOUNT = 100_000_000 * 1e18; // 100 million AG per pool
  uint256 constant SWAP_AMOUNT = 1_000_000 * 1e18; // 1 million per swap

  uint24 constant POOL_FEE = 0x800000; // Dynamic fee sentinel for hooks
  int24 constant TICK_SPACING = 60;

  // Beneficiary address - All AegisShares will be sent here
  address constant BENEFICIARY = 0x8a5C4Fa037A583B057bE7A46e7E94EC496702F25;

  struct DeploymentAddresses {
    AegisToken aegisToken;
    AegisDFF aegisDFF;
    AegisShares aegisShares;
    AegisWithdrawal withdrawHelper;
    MockBluechip weth;
    MockBluechip wbtc;
    MockBluechip usdc;
    PoolId wethPoolId;
    PoolId wbtcPoolId;
    PoolId usdcPoolId;
  }

  function run() external {
    uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(deployerPrivateKey);

    console2.log("Deployer:", deployer);
    console2.log("Starting full system deployment...");

    vm.startBroadcast(deployerPrivateKey);

    DeploymentAddresses memory addrs = _deployFullSystem(deployer);

    vm.stopBroadcast();

    console2.log("\n=== DEPLOYMENT COMPLETE ===");
    console2.log("Aegis Token:", address(addrs.aegisToken));
    console2.log("AegisDFF:", address(addrs.aegisDFF));
    console2.log("AegisShares:", address(addrs.aegisShares));
    console2.log("WETH:", address(addrs.weth));
    console2.log("WBTC:", address(addrs.wbtc));
    console2.log("USDC:", address(addrs.usdc));
    console2.log("\nWETH Pool ID:", vm.toString(PoolId.unwrap(addrs.wethPoolId)));
    console2.log("WBTC Pool ID:", vm.toString(PoolId.unwrap(addrs.wbtcPoolId)));
    console2.log("USDC Pool ID:", vm.toString(PoolId.unwrap(addrs.usdcPoolId)));
  }

  function _deployFullSystem(address deployer) internal returns (DeploymentAddresses memory addrs) {
    console2.log("\n=== STEP 1: Deploy Aegis Token ===");
    addrs.aegisToken = new AegisToken(AEGIS_INITIAL_SUPPLY);
    console2.log("Aegis Token deployed:", address(addrs.aegisToken));
    console2.log("Initial supply:", AEGIS_INITIAL_SUPPLY / 1e18, "AG");

    console2.log("\n=== STEP 2: Deploy AegisDFF ===");
    // Set rebalanceStart to 30 seconds from now to ensure it passes the constructor check on mainnet
    // (accounts for block mining time between script execution and actual deployment)
    uint256 rebalanceStart = block.timestamp + 30;
    addrs.aegisDFF = new AegisDFF(
      IERC20Metadata(address(addrs.aegisToken)),
      "Unichain",
      IAllowanceTransfer(PERMIT2),
      rebalanceStart,
      IPoolManager(POOL_MANAGER),
      IPositionManager(POSITION_MANAGER),
      IUniversalRouter(UNIVERSAL_ROUTER)
    );
    console2.log("AegisDFF deployed:", address(addrs.aegisDFF));

    console2.log("\n=== STEP 2b: Disable TWAP guard for initial seeding ===");
    addrs.aegisDFF.setTwapPeriods(0, 0);
    addrs.aegisDFF.setRebalanceTwapMaxTicks(0);
    console2.log("TWAP guard disabled");

    console2.log("\n=== STEP 3: Transfer all Aegis tokens to DFF ===");
    addrs.aegisToken.transfer(address(addrs.aegisDFF), AEGIS_INITIAL_SUPPLY);
    console2.log("Transferred", AEGIS_INITIAL_SUPPLY / 1e18, "AG to DFF");

    console2.log("\n=== STEP 4: Deploy Mock Bluechip Tokens ===");
    addrs.weth = new MockBluechip("Wrapped Ether", "WETH", BLUECHIP_INITIAL_SUPPLY);
    addrs.wbtc = new MockBluechip("Wrapped Bitcoin", "WBTC", BLUECHIP_INITIAL_SUPPLY);
    addrs.usdc = new MockBluechip("USD Coin", "USDC", BLUECHIP_INITIAL_SUPPLY);
    console2.log("WETH deployed:", address(addrs.weth));
    console2.log("WBTC deployed:", address(addrs.wbtc));
    console2.log("USDC deployed:", address(addrs.usdc));

    console2.log("\n=== STEP 5: Approve tokens for DFF ===");
    addrs.aegisToken.approve(address(addrs.aegisDFF), type(uint256).max);
    addrs.aegisDFF.approveToken(address(addrs.aegisToken));
    addrs.aegisDFF.approveToken(address(addrs.weth));
    addrs.aegisDFF.approveToken(address(addrs.wbtc));
    addrs.aegisDFF.approveToken(address(addrs.usdc));
    console2.log("Token approvals configured");

    console2.log("\n=== STEP 6: Register mock V1 hook ===");
    addrs.aegisDFF.setV1Hook(IHooks(MOCK_HOOK_V1), true);
    console2.log("Mock V1 hook registered:", MOCK_HOOK_V1);

    console2.log("\n=== STEP 7: Initialize pools via PoolManager ===");
    (addrs.wethPoolId,) = _initializeAndAddPool(addrs.aegisDFF, addrs.aegisToken, addrs.weth, "WETH");
    (addrs.wbtcPoolId,) = _initializeAndAddPool(addrs.aegisDFF, addrs.aegisToken, addrs.wbtc, "WBTC");
    (addrs.usdcPoolId,) = _initializeAndAddPool(addrs.aegisDFF, addrs.aegisToken, addrs.usdc, "USDC");

    console2.log("\n=== STEP 8: Seed pools ===");
    _seedPool(addrs.aegisDFF, addrs.wethPoolId, "WETH");
    _seedPool(addrs.aegisDFF, addrs.wbtcPoolId, "WBTC");
    _seedPool(addrs.aegisDFF, addrs.usdcPoolId, "USDC");

    console2.log("\n=== STEP 9: Transfer bluechips to DFF vault ===");
    _transferBluechipToDFF(addrs.aegisDFF, addrs.weth, "WETH");
    _transferBluechipToDFF(addrs.aegisDFF, addrs.wbtc, "WBTC");
    _transferBluechipToDFF(addrs.aegisDFF, addrs.usdc, "USDC");

    // Note: Rebalancing is skipped during deployment
    // After deployment completes, wait for rebalanceStart time to pass,
    // then manually call: aegisDFF.rebalanceFullRange(poolId, false) for each pool
    console2.log("\n=== STEP 10: Rebalancing (manual step required) ===");
    console2.log("Current time:", block.timestamp);
    console2.log("Rebalance start:", rebalanceStart);
    console2.log("Bluechips transferred to DFF - ready for rebalancing");
    console2.log("IMPORTANT: After deployment, call rebalanceFullRange() after time:", rebalanceStart);

    console2.log("\n=== STEP 12: Re-enable TWAP guard ===");
    addrs.aegisDFF.setTwapPeriods(60, 300); // 1 min and 5 min TWAPs
    addrs.aegisDFF.setRebalanceTwapMaxTicks(10); // 10 tick deviation max
    console2.log("TWAP guard re-enabled (60s, 300s, 10 ticks)");

    console2.log("\n=== STEP 12: Deploy AegisShares ===");
    uint256 commencement = block.timestamp + 1 hours; // Start in 1 hour
    uint256 durationDays = 30; // 1 month vesting
    addrs.aegisShares = new AegisShares(
      IERC20(address(addrs.aegisDFF)),
      commencement,
      durationDays,
      "Unichain"
    );
    console2.log("AegisShares deployed:", address(addrs.aegisShares));
    console2.log("Vesting start:", commencement);
    console2.log("Vesting duration:", durationDays, "days");

    console2.log("\n=== STEP 13: Transfer DFF to AegisShares ===");
    uint256 dffBalance = addrs.aegisDFF.balanceOf(deployer);
    addrs.aegisDFF.transfer(address(addrs.aegisShares), dffBalance);
    console2.log("Transferred", dffBalance / 1e18, "AGFF to AegisShares");

    console2.log("\n=== STEP 14: Transfer AegisShares tokens to beneficiary ===");
    uint256 agsBalance = addrs.aegisShares.balanceOf(deployer);
    addrs.aegisShares.transfer(BENEFICIARY, agsBalance);
    console2.log("Transferred", agsBalance / 1e18, "AGS tokens to beneficiary");
    console2.log("Beneficiary address:", BENEFICIARY);
    console2.log("Beneficiary can redeem vested DFF starting at commencement");

    console2.log("\n=== STEP 15: Deploy withdraw helper ===");
    addrs.withdrawHelper = new AegisWithdrawal(addrs.aegisShares, addrs.aegisDFF);
    console2.log("AegisWithdrawal deployed:", address(addrs.withdrawHelper));
    console2.log("Each AegisShares holder must call approve(address(helper), shareAmount) before using the helper.");
    console2.log("Helper forwards calls to the vault, so no additional permissions are required once approvals are set.");

    return addrs;
  }

  function _initializeAndAddPool(AegisDFF dff, AegisToken aegis, MockBluechip bluechip, string memory name)
    internal
    returns (PoolId poolId, uint8 idx)
  {
    console2.log("\nInitializing and adding", name, "pool...");

    // Sort tokens (currency0 < currency1)
    Currency aegisCurrency = Currency.wrap(address(aegis));
    Currency bluechipCurrency = Currency.wrap(address(bluechip));
    (Currency currency0, Currency currency1) =
      address(aegis) < address(bluechip) ? (aegisCurrency, bluechipCurrency) : (bluechipCurrency, aegisCurrency);

    PoolKey memory key = PoolKey({
      currency0: currency0,
      currency1: currency1,
      fee: POOL_FEE,
      tickSpacing: TICK_SPACING,
      hooks: IHooks(MOCK_HOOK_V1)
    });

    poolId = key.toId();

    // Initialize pool with 1:1 price (sqrtPriceX96 = sqrt(1) * 2^96)
    uint160 sqrtPriceX96 = 79228162514264337593543950336; // sqrt(1) * 2^96
    
    try IPoolManager(POOL_MANAGER).initialize(key, sqrtPriceX96) {
      console2.log(name, "pool initialized at 1:1 price");
    } catch {
      console2.log("WARNING:", name, "pool may already be initialized");
    }

    // Add pool to DFF
    (poolId, idx) = dff.addPool(key);
    console2.log(name, "pool added to DFF at index", idx);
    console2.log("Pool ID:", vm.toString(PoolId.unwrap(poolId)));

    return (poolId, idx);
  }

  function _seedPool(AegisDFF dff, PoolId poolId, string memory name) internal {
    console2.log("\nSeeding pool:", name);
    console2.log("Amount:", SEED_AMOUNT / 1e18, "AG");
    
    try dff.seedPool(poolId, SEED_AMOUNT) returns (uint256 tokenId) {
      console2.log("Pool seeded successfully");
      console2.log("NFT ID:", tokenId);
    } catch {
      console2.log("WARNING: Pool seeding failed");
      console2.log("Pool may need initialization first");
    }
  }

  function _transferBluechipToDFF(AegisDFF dff, MockBluechip bluechip, string memory name) internal {
    console2.log("\nTransferring", name, "to DFF vault...");
    console2.log("Amount:", SWAP_AMOUNT / 1e18, name);
    
    // Simply transfer bluechip tokens directly to the DFF vault
    // The next rebalance will automatically deploy these as liquidity
    bluechip.transfer(address(dff), SWAP_AMOUNT);
    
    console2.log("Transfer successful -", name, "now in DFF vault");
  }

  function _rebalancePool(AegisDFF dff, PoolId poolId, string memory name) internal {
    console2.log("\nRebalancing pool:", name);
    console2.log("Strategy: Full range");
    
    try dff.rebalanceFullRange(poolId, false) returns (uint128 baseLiq, uint128 limitLiq) {
      console2.log("Pool rebalanced successfully");
      console2.log("Base liquidity:", baseLiq);
      console2.log("Limit liquidity:", limitLiq);
    } catch {
      console2.log("WARNING: Pool rebalance failed");
    }
  }

}
