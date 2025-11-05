// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

interface IAegisErrors {
  error InvalidStart();
  error PoolManagerNotSet();
  error PositionManagerNotSet();
  error AegisRouterNotSet();
  error InvalidBasisPoints();
  error InvalidHook();
  error MaxPoolsExceeded();
  error PoolAlreadyExists();
  error IdenticalCurrencies();
  error InvalidTickSpacing();
  error PoolMissingAsset();
  error HookNotAllowed();
  error UnknownPool();
  error ActivePositions();
  error BasePositionOccupied();
  error RebalanceNotStarted();
  error InvalidReceiver();
  error ZeroShares();
  error NoSharesOutstanding();
  error RedeemExceedsSupply();
  error ZeroAssets();
  error NoAssetsSent();
  error OnlyPoolManager();
  error OracleMissing();
  error UnsupportedAction();
  error UnsupportedCurrency();
  error EngineMissing();
  error EngineNotConfigured();
  error EngineLiquidityUnavailable();
  error PoolTokenMismatch();
  error InvalidHookVariant();
  error DepositsDisabled();
  error WithdrawConvergenceFailed();
  error InsufficientWithdrawOutput();
  error InvalidTwapPeriod();
  error InvalidTickDeviation();
  error FunctionDisabled();
  error InsufficientOutput();
  error OracleUnavailable();
  error PoolNotInitialized();
  error InvalidMigration();
}
