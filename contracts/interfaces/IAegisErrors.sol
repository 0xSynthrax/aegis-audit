// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";

interface IAegisErrors {
  error InvalidStart();
  error NullAddress();
  error InvalidBasisPoints();
  error InvalidHook();
  error MaxPoolsExceeded();
  error PoolAlreadyExists();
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
  error EngineMismatch();
  error EngineMissing();
  error EngineNotConfigured();
  error EngineLiquidityUnavailable();
  error PoolTokenMismatch();
  error InvalidHookVariant();
  error InvalidToken();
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
  error RedemptionRouteMissing(Currency token);
  error RedeemAmountTooLarge();
  error InsufficientLiquidity();
  error TransferFailed();
  error OnlyEmergencyOwner();
  error UnseededPool();
}
