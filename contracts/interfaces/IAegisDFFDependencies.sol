// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { IUniversalRouter } from "./external/IUniversalRouter.sol";

/// @title IAegisDFFDependencies
/// @notice Interface for chain-specific configuration used by AEGIS DFF contracts
/// @dev Deployed via CREATE2 for identical address across chains.
///      Anyone can deploy this contract - the deployer EOA does not need any special privileges.
///      All AEGIS DFF contracts use AEGIS_INITIALIZER as their owner, which can be an EOA or a
///      GnosisSafe deployed at the same deterministic address across chains.
///      The contract has an empty constructor to ensure identical bytecode. Chain-specific
///      addresses are set via the one-time initialize() function called by AEGIS_INITIALIZER.
interface IAegisDFFDependencies {
  // -------------------------------------------------------------------------
  // Errors
  // -------------------------------------------------------------------------

  /// @notice Thrown when caller is not the authorized initializer
  error UnauthorizedInitializer();

  /// @notice Thrown when contract is already initialized
  error AlreadyInitialized();

  /// @notice Thrown when a zero address is provided for a required field
  error ZeroAddress();

  // -------------------------------------------------------------------------
  // Events
  // -------------------------------------------------------------------------

  /// @notice Emitted when dependencies are initialized
  /// @param chainId The chain ID where initialization occurred
  /// @param chainName The human-readable chain name
  event Initialized(uint256 indexed chainId, string chainName);

  // -------------------------------------------------------------------------
  // Initialization Parameters
  // -------------------------------------------------------------------------

  /// @notice Parameters for initializing chain-specific dependencies
  struct InitParams {
    // External protocol addresses
    address agToken;
    address poolManager;
    address positionManager;
    address permit2;
    address universalRouter;
    address aegisV1Hook;
    // Admin addresses
    address emergencyOwner;
    address protocolOwner;
    // Chain identification
    string chainName;
    // Numeric configuration
    uint256 rebalanceDelaySeconds;
    uint32 twapPeriod;
    uint32 twapAuxPeriod;
    uint24 rebalanceTwapMaxTicks;
    uint24 redeemTwapMaxTicks;
    // Vesting configuration
    uint256 vestingDurationDays;
    uint256 vestingCommencementDelay;
  }

  // -------------------------------------------------------------------------
  // Constants
  // -------------------------------------------------------------------------

  /// @notice Returns the privileged address that can call initialize() and owns all AEGIS DFF contracts
  /// @dev Can be an EOA or a GnosisSafe deployed at the same address across chains.
  ///      This address is hardcoded to enable deterministic CREATE2 deployment by anyone.
  // solhint-disable-next-line func-name-mixedcase
  function AEGIS_INITIALIZER() external pure returns (address);

  // -------------------------------------------------------------------------
  // State Queries
  // -------------------------------------------------------------------------

  /// @notice Returns whether the contract has been initialized
  function initialized() external view returns (bool);

  // -------------------------------------------------------------------------
  // External Protocol Addresses
  // -------------------------------------------------------------------------

  /// @notice Returns the AG token address
  function agToken() external view returns (address);

  /// @notice Returns the Uniswap V4 PoolManager
  function poolManager() external view returns (IPoolManager);

  /// @notice Returns the Uniswap V4 PositionManager
  function positionManager() external view returns (IPositionManager);

  /// @notice Returns the Permit2 contract
  function permit2() external view returns (IAllowanceTransfer);

  /// @notice Returns the Universal Router contract
  function universalRouter() external view returns (IUniversalRouter);

  /// @notice Returns the Aegis V1 Hook address
  function aegisV1Hook() external view returns (IHooks);

  // -------------------------------------------------------------------------
  // Admin Addresses
  // -------------------------------------------------------------------------

  /// @notice Returns the emergency owner address (for emergency withdrawals)
  function emergencyOwner() external view returns (address);

  /// @notice Returns the protocol owner address (receives ownership of deployed contracts)
  function protocolOwner() external view returns (address);

  // -------------------------------------------------------------------------
  // String Configuration
  // -------------------------------------------------------------------------

  /// @notice Returns the chain name (e.g., "Unichain", "Base")
  function chainName() external view returns (string memory);

  /// @notice Returns the DFF token name (e.g., "Aegis DFF-Unichain")
  function dffName() external view returns (string memory);

  /// @notice Returns the DFF token symbol (e.g., "AGFF-Unichain")
  function dffSymbol() external view returns (string memory);

  /// @notice Returns the Shares token name (e.g., "Aegis Shares-Unichain")
  function sharesName() external view returns (string memory);

  /// @notice Returns the Shares token symbol
  function sharesSymbol() external view returns (string memory);

  // -------------------------------------------------------------------------
  // Numeric Configuration
  // -------------------------------------------------------------------------

  /// @notice Returns the delay in seconds before rebalancing is enabled
  function rebalanceDelaySeconds() external view returns (uint256);

  /// @notice Returns the primary TWAP period in seconds
  function twapPeriod() external view returns (uint32);

  /// @notice Returns the auxiliary TWAP period in seconds
  function twapAuxPeriod() external view returns (uint32);

  /// @notice Returns the maximum tick deviation for rebalance TWAP guard
  function rebalanceTwapMaxTicks() external view returns (uint24);

  /// @notice Returns the maximum tick deviation for redeem TWAP guard
  function redeemTwapMaxTicks() external view returns (uint24);

  // -------------------------------------------------------------------------
  // Vesting Configuration
  // -------------------------------------------------------------------------

  /// @notice Returns the vesting duration in days
  function vestingDurationDays() external view returns (uint256);

  /// @notice Returns the delay before vesting commencement in seconds
  function vestingCommencementDelay() external view returns (uint256);

  // -------------------------------------------------------------------------
  // Initialization
  // -------------------------------------------------------------------------

  /// @notice Initialize with chain-specific addresses and configuration (one-time only)
  /// @dev Can only be called by AEGIS_INITIALIZER and only once
  /// @param params The initialization parameters
  function initialize(InitParams calldata params) external;
}
