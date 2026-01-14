// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/// @notice Minimal interface for the Uniswap Universal Router
interface IUniversalRouter {
  /// @notice Executes a set of encoded commands
  /// @param commands Packed command identifiers (one byte per command)
  /// @param inputs ABI-encoded inputs for each command
  function execute(bytes calldata commands, bytes[] calldata inputs) external payable;

  /// @notice Executes a set of encoded commands with a deadline
  /// @param commands Packed command identifiers (one byte per command)
  /// @param inputs ABI-encoded inputs for each command
  /// @param deadline Timestamp after which the call should revert
  function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}
