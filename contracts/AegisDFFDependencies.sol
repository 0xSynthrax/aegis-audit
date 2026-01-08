// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IUniversalRouter } from "./interfaces/external/IUniversalRouter.sol";
import { IAegisDFFDependencies } from "./interfaces/IAegisDFFDependencies.sol";

/// @title AegisDFFDependencies
/// @notice Stores ALL chain-specific configuration for deterministic cross-chain deployment of AEGIS DFF contracts
/// @dev Deploy via CREATE2 (e.g., Nick's factory) for identical address across chains.
///      Anyone can deploy this contract - the deployer EOA does not need any special privileges.
///      All AEGIS DFF contracts use AEGIS_INITIALIZER as their owner, which can be an EOA or a
///      GnosisSafe deployed at the same deterministic address across chains.
///      The contract has an empty constructor to ensure identical bytecode. Chain-specific
///      addresses are set via the one-time initialize() function called by AEGIS_INITIALIZER.
contract AegisDFFDependencies is IAegisDFFDependencies {
  // -------------------------------------------------------------------------
  // Constants
  // -------------------------------------------------------------------------

  /// @inheritdoc IAegisDFFDependencies
  address public constant override AEGIS_INITIALIZER = 0x275447615B41340ED053C4Aea286F55928025aF7;

  // -------------------------------------------------------------------------
  // State Variables
  // -------------------------------------------------------------------------

  /// @inheritdoc IAegisDFFDependencies
  bool public override initialized;

  // External protocol addresses
  address public override agToken;
  IPoolManager public override poolManager;
  IPositionManager public override positionManager;
  IAllowanceTransfer public override permit2;
  IUniversalRouter public override universalRouter;
  IHooks public override aegisV1Hook;

  // Admin addresses
  address public override emergencyOwner;
  address public override protocolOwner;

  // String configuration
  string public override chainName;
  string public override dffName;
  string public override dffSymbol;
  string public override sharesName;
  string public override sharesSymbol;

  // Numeric configuration
  uint256 public override rebalanceDelaySeconds;
  uint32 public override twapPeriod;
  uint32 public override twapAuxPeriod;
  uint24 public override rebalanceTwapMaxTicks;
  uint24 public override redeemTwapMaxTicks;

  // Vesting configuration
  uint256 public override vestingDurationDays;
  uint256 public override vestingCommencementDelay;

  // -------------------------------------------------------------------------
  // Constructor
  // -------------------------------------------------------------------------

  /// @notice Empty constructor for deterministic CREATE2 deployment
  /// @dev No initialization here - use initialize() after deployment
  constructor() { }

  // -------------------------------------------------------------------------
  // Initialization
  // -------------------------------------------------------------------------

  /// @inheritdoc IAegisDFFDependencies
  function initialize(InitParams calldata params) external override {
    if (msg.sender != AEGIS_INITIALIZER) revert UnauthorizedInitializer();
    if (initialized) revert AlreadyInitialized();

    // Validate required addresses
    if (params.agToken == address(0)) revert ZeroAddress();
    if (params.poolManager == address(0)) revert ZeroAddress();
    if (params.positionManager == address(0)) revert ZeroAddress();
    if (params.permit2 == address(0)) revert ZeroAddress();
    if (params.universalRouter == address(0)) revert ZeroAddress();
    if (params.aegisV1Hook == address(0)) revert ZeroAddress();
    if (params.emergencyOwner == address(0)) revert ZeroAddress();
    if (params.protocolOwner == address(0)) revert ZeroAddress();

    // Set external protocol addresses
    agToken = params.agToken;
    poolManager = IPoolManager(params.poolManager);
    positionManager = IPositionManager(params.positionManager);
    permit2 = IAllowanceTransfer(params.permit2);
    universalRouter = IUniversalRouter(params.universalRouter);
    aegisV1Hook = IHooks(params.aegisV1Hook);

    // Set admin addresses
    emergencyOwner = params.emergencyOwner;
    protocolOwner = params.protocolOwner;

    // Set string configuration - derive names from chainName
    chainName = params.chainName;
    dffName = string.concat("Aegis DFF-", params.chainName);
    dffSymbol = string.concat("AGFF-", params.chainName);
    sharesName = string.concat("Aegis Shares-", params.chainName);
    sharesSymbol = "AGS";

    // Set numeric configuration
    rebalanceDelaySeconds = params.rebalanceDelaySeconds;
    twapPeriod = params.twapPeriod;
    twapAuxPeriod = params.twapAuxPeriod;
    rebalanceTwapMaxTicks = params.rebalanceTwapMaxTicks;
    redeemTwapMaxTicks = params.redeemTwapMaxTicks;

    // Set vesting configuration
    vestingDurationDays = params.vestingDurationDays;
    vestingCommencementDelay = params.vestingCommencementDelay;

    // Mark as initialized
    initialized = true;

    emit Initialized(block.chainid, params.chainName);
  }
}
