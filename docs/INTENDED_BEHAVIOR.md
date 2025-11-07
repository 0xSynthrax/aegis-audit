# Statement of Intended Behavior

This document summarizes the expected behavior of the Dynamic Full Float (DFF) vault implementation contained in this repository. It is meant to guide code review and audit efforts toward the contracts and libraries that enforce the system's guarantees.

## Vault Responsibilities (`contracts/AegisDFF.sol`)

- Implements an `ERC4626` share token per chain that holds the chain's AG asset, with deposits disabled and the initial supply minted to the deployer for distribution.
- Registers up to five Uniswap v4 pools at a time, ensuring the AG asset is present in every pool, and persists hook metadata (DFM vs Engine) via `AegisDFFStorage`.
- Seeds pools either by minting new Uniswap v4 NFT positions or by receiving existing PositionManager NFTs, then stores their token IDs for later management.
- Rebalances base and limit ranges, collects fees, and migrates DFM pools into Engine hooks, enforcing TWAP guards before any sensitive action.
- Provides three redemption paths (proportional bundle, all-AG, AG-to-target token) that burn shares after honoring exit fees, TWAP guards, allowance spending, and optional slippage constraints.
- Interacts only with the Uniswap PoolManager, PositionManager NFTs, Aegis Router, Permit2, and the vault contract itself—no liquidity should ever be custodied elsewhere.

## Supporting Libraries and Storage

- `contracts/libraries/AegisDFFStorage.sol` defines the storage slot, pool index bookkeeping, hook configuration records, and TWAP parameters that every vault action must read/write consistently.
- `contracts/libraries/AegisDFFAssetLib.sol` computes vault net asset value by summing idle AG, non-AG balances converted via price ratios, NFT liquidity, and proportional Engine shares; inaccuracies here would mis-price shares and redemptions.
- `contracts/libraries/AegisDFFPositionLib.sol` owns all logic for minting, decreasing, burning, and rebalancing Uniswap v4 NFT positions; it must respect Permit2 approvals and avoid leaving tokens stranded.
- `contracts/libraries/AegisDFFRedeemLib.sol` centralizes redemption fee accounting, token collection, Permit2 approval checks, Universal Router swaps, and per-token slippage validation for every exit path.
- `contracts/libraries/AegisDFFTwapGuard.sol` enforces volatility checks using either DFM or Engine oracle sources before allowing rebalances, migrations, or redemptions that could be manipulated by spot price spikes.

## Interfaces and Events

- `contracts/interfaces/IAegisDFF.sol`, `IAegisErrors.sol`, and `interfaces/external/IUniversalRouter.sol` define the surface area, custom error set, and event expectations. Every revert condition and emitted event documented there should occur exactly as specified.

## Tooling and Tests

- Hardhat + TypeScript tasks, along with Foundry tests under `test/foundry/new/`, must cover pool lifecycle flows (add → seed → rebalance/migrate → compound → redeem) to prove the intended behavior works with the included Uniswap and Aegis Engine dependencies.

Auditors and maintainers should concentrate on the solidity files above—especially pool registration/migration logic, TWAP guard enforcement, redemption pathways, Permit2 approvals, and ERC4626 share math—because they encode the guarantee that Aegis vault participants only ever receive cash-flow-backed shares while liquidity remains on-chain inside Uniswap v4.
