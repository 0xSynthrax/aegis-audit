# AEGIS DFF

[![License: MIT][license-badge]][license] [![Foundry][foundry-badge]][foundry]

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFFBF0.svg
[license]: https://opensource.org/licenses/MIT
[license-badge]: https://img.shields.io/badge/License-MIT-blue.svg

An ERC4626 vault that manages Uniswap V4 liquidity positions for the AG governance token, paired with bluechip assets, using Aegis dynamic fee hooks.

## 📋 Overview

**AEGIS DFF** is a sophisticated vault system designed to custody AG token liquidity across multiple Uniswap V4 pools with Aegis hooks. The system consists of two main contracts:

- **AegisDFF**: ERC4626-compliant vault managing Uniswap V4 LP positions as NFTs
- **AegisShares**: Time-vested distribution mechanism for vault shares to Aegis LPs

### Key Features

- ✅ **ERC4626 Vault**: Standard-compliant vault with custom redemption mechanisms
- 🔒 **Position Management**: Custody and management of Uniswap V4 PositionManager NFTs
- 🔄 **Dynamic Rebalancing**: Full-range and custom-range position rebalancing
- 🛡️ **TWAP Protection**: Dual TWAP oracle guards against price manipulation
- 🎯 **Flexible Redemption**: Redeem to AG token, other paired tokens, or proportional mix
- 🔀 **V1→V2 Migration**: Seamless migration from Aegis V1 to V2 hooks(including Aegis Engine)
- ⏰ **Time-vested Distribution**: Gradual unlock mechanism with forfeiture penalties

## 🏗️ Architecture

### Core Contracts

```
contracts/
├── AegisDFF.sol              # Main ERC4626 vault contract
├── AegisShares.sol           # Vesting distribution contract
├── AegisToken.sol            # AG governance token
└── libraries/
    ├── AegisDFFAssetLib.sol     # Asset valuation logic
    ├── AegisDFFPositionLib.sol  # Position management & rebalancing
    ├── AegisDFFRedeemLib.sol    # Redemption calculations
    ├── AegisDFFTwapGuard.sol    # TWAP oracle protection
    ├── PoolRegistry.sol         # Pool tracking registry
    ├── AegisTypes.sol           # Shared type definitions
    └── Constants.sol            # System constants
```

### Dependencies

- **Uniswap V4**: Core pool manager and position manager (NFT-based LP)
- **Aegis Hooks V1/V2**: Dynamic fee hooks for optimal fee adjustment
- **Permit2**: Gasless approvals for improved UX
- **OpenZeppelin**: Standard implementations (ERC20, ERC4626, Ownable2Step)

## 🚀 Getting Started

### Prerequisites

- [Foundry](https://getfoundry.sh/) - Install with: `curl -L https://foundry.paradigm.xyz | bash && foundryup`
- [Bun](https://bun.sh/) or Node.js 18+ (optional, for Hardhat tooling)

### Installation

```bash
# Clone the repository
git clone <your-repo-url>
cd AEGIS_DFF

# Install dependencies
forge install

# Install npm packages (optional, for additional tooling)
bun install
```

### Configuration

The project uses Soldeer for dependency management. Dependencies are configured in `foundry.toml`:

```toml
[dependencies]
forge-std = "1.10.0"
"@openzeppelin-contracts" = "5.3.0"
v4-core = { version = "main", git = "https://github.com/Uniswap/v4-core.git" }
v4-periphery = { version = "main", git = "https://github.com/Uniswap/v4-periphery.git" }
# ... additional dependencies
```

## 🧪 Testing

### Run All Tests

```bash
# Run all tests
forge test

# Run with gas reporting
forge test --gas-report
```

## 🔨 Building

### Compile Contracts

```bash
# Standard compilation
forge build

# Build with optimization (production profile)
forge build --profile production

# Clean and rebuild
forge clean && forge build
```

## 📖 Documentation

### Generate Documentation

```bash
# Generate documentation from NatSpec comments
forge doc

# Serve documentation locally
forge doc --serve --port 3000
```

### View Documentation

Documentation will be generated in the `docs/` directory and can be viewed at `http://localhost:3000`.

## 🎯 Key Functions

### AegisDFF Vault

#### Owner Functions (Timelock + Multisig)

```solidity
// Pool Management
function addPool(PoolKey calldata key, HookVariant variant) external onlyOwner
function removePool(PoolId pid) external onlyOwner

// Position Seeding
function seedPool(PoolId pid, uint256 agAmount) external onlyOwner returns (uint256 tokenId)
function seedPoolFromPosition(PoolId pid, uint256 tokenId) external onlyOwner

// Rebalancing
function rebalanceFullRange(PoolId pid, bool dismantle) external onlyOwner returns (uint128 baseLiq, uint128 limitLiq)
function rebalanceArbitraryRange(PoolId pid, int24 baseLower, int24 baseUpper, ...) external onlyOwner

// Migration
function migratePoolFromV1ToV2(PoolId v1PoolId, PoolKey calldata v2PoolKey, ...) external onlyOwner

// Configuration
function setTwapConfig(uint32 period, uint32 auxPeriod, ...) external onlyOwner
function setFeeConfig(uint16 positionsFee, uint16 otherFee) external onlyOwner
```

#### User Functions

```solidity
// Redemption (deposit/mint disabled)
function redeem(uint256 shares, address receiver, address owner, uint256 minAmountOut) external returns (uint256 assets)
function redeemToOther(uint256 shares, address receiver, address owner, Currency otherCurrency, uint256 minAmountOut) external returns (uint256 otherAmount)
function redeemProportional(uint256 shares, address receiver, address owner, ...) external returns (ProportionalOutput memory)

// View Functions
function totalAssets() external view returns (uint256)
function previewRedeem(uint256 shares) external view returns (uint256 assets)
function getPoolPositions(PoolId pid) external view returns (uint256 baseId, uint256 limitId)
```

### AegisShares Distribution

```solidity
// User Functions
function claimAegisDff(uint256 amountShares, address to) external returns (uint256 amountAegisDff)

// View Functions
function aegisDffForShares(uint256 amountAegisShares) external view returns (uint256 amountAegisDff)
function redeemablePercent() external view returns (uint256 p18) // 1e18 = 100%
function userBalances(address user) external view returns (uint256 sharesBalance, uint256 claimable, uint256 uponCompletion)
function complete() external view returns (bool)

// Owner Functions (Emergency only)
function emergencyWithdraw(IERC20 token, uint256 amount, address to) external onlyOwner
```

## 🔐 Security Features

### Access Control
- **Ownable2Step**: Two-step ownership transfer prevents accidental transfers
- **Timelock**: All owner functions go through timelock for transparency
- **Multisig**: High-threshold Safe multisig controls timelock

### Protection Mechanisms
- **Reentrancy Guards**: `nonReentrant` modifier on state-changing functions
- **TWAP Oracle Protection**: Dual-period TWAP guards prevent price manipulation
- **Slippage Protection**: `minAmountOut` parameters on all redemptions
- **Position Validation**: Strict checks on NFT transfers and liquidity bounds

### Emergency Features
- **Emergency Withdraw** (AegisShares): Owner can recover non-DFF tokens immediately, DFF after vesting + 6 months
- **Pause Mechanism**: Owner can disable rebalancing via `REBALANCE_START` timestamp

## ⚙️ Configuration

### Compile-time Constants

```solidity
// Fee configuration (in basis points, 10000 = 100%)
uint16 POSITIONS_FEE_BPS = 50;    // 0.5% fee on redeem-to-AG
uint16 OTHER_FEE_BPS = 100;       // 1.0% fee on redeem-to-other

// TWAP limits
uint32 MAX_TWAP_PERIOD = 600;     // Max 10 minutes
uint24 MAX_TICK_DEVIATION = 1000; // Max tick deviation allowed
```

### Runtime Configuration (Owner-settable)

```solidity
// TWAP Guard
_twapPeriod = 60;                  // Primary TWAP: 1 minute
_auxTwapPeriod = 300;              // Auxiliary TWAP: 5 minutes
_rebalanceTwapMaxTicks = 10;       // Rebalance strict: ±10 ticks
_redeemTwapMaxTicks = 100;         // Redeem lenient: ±100 ticks
```

## 🧩 Integration Example

### For LPs Claiming AegisShares

```solidity
// 1. Check your claimable amount
(uint256 balance, uint256 claimable, uint256 fullAmount) = aegisShares.userBalances(msg.sender);

// 2. Claim your DFF shares (early claim = forfeit unvested)
uint256 dffAmount = aegisShares.claimAegisDff(balance, msg.sender);

// 3. Redeem DFF for AG tokens
uint256 agReceived = aegisDFF.redeem(dffAmount, msg.sender, msg.sender, minAmountOut);
```

### For Integrators Reading Vault State

```solidity
// Get total vault value
uint256 totalValue = aegisDFF.totalAssets();

// Preview redemption amount
uint256 expectedAG = aegisDFF.previewRedeem(shareAmount);

// Get pool positions
(uint256 baseId, uint256 limitId) = aegisDFF.getPoolPositions(poolId);
```

### Using `redeemFromPositions`

`redeemFromPositions` pulls proportional liquidity and the returned `tokens`/`amounts` arrays can change (zero balances dropped). `minAmountsOut` must match the returned arrays. Easiest path: use the vault UI, which simulates first and shows the exact outputs before you sign; integrators should similarly `staticcall` to discover the order/length and then submit with aligned `minAmountsOut`. If any `recentlyDeletedTokens` exist, you’ll also receive proportional balances of those tokens alongside the main outputs (fees apply where noted). Default `redeem`/`withdraw` also deliver your pro-rata share of `recentlyDeletedTokens`. 

## 📝 Development Scripts

### Format Code

```bash
# Format all Solidity files
forge fmt

# Check formatting without modifying
forge fmt --check
```

### Linting

```bash
# Lint Solidity (if solhint configured)
bun run lint:sol

# Lint TypeScript
bun run lint:ts
```

### Clean Build Artifacts

```bash
# Clean all build artifacts
forge clean

# Clean specific directories
rm -rf out cache_forge
```

## 🌐 Deployment

Deployment scripts should be created in `script/` directory (currently not present). Example structure:

```bash
# Create deployment script
mkdir -p script

# Deploy to testnet
forge script script/Deploy.s.sol:DeployAegisDFF \
  --rpc-url sepolia \
  --private-key $PRIVATE_KEY \
  --broadcast \
  --verify

# Deploy to mainnet (use hardware wallet)
forge script script/Deploy.s.sol:DeployAegisDFF \
  --rpc-url mainnet \
  --ledger \
  --sender $DEPLOYER_ADDRESS \
  --broadcast \
  --verify
```

## 📄 License

This project is licensed under MIT - see the [LICENSE](LICENSE) file for details.
