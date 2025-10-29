// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

/// @notice ABI helpers for encoding unlock payloads
library AegisParams {
  enum Action {
    SeedBase,
    MintRanges,
    Rebalance,
    WithdrawToAsset,
    WithdrawEqual,
    Collect,
    Swap,
    EngineDepositFullRange,
    EngineWithdrawFullRange,
    DismantlePositions
  }

  struct RangeParams {
    bool enabled;
    int24 tickLower;
    int24 tickUpper;
    bytes32 salt;
  }

  struct SeedParams {
    PoolId pid;
    uint160 sqrtPriceX96IfNeeded;
    uint256 amountAg;
    int24 tickLower;
    int24 tickUpper;
    bytes32 salt;
  }

  struct MintParams {
    PoolId pid;
    uint256 agBudget;
    RangeParams base;
    RangeParams limit;
  }

  struct EngineDepositParams {
    PoolId pid;
    uint256 agBudget;
    uint256 otherBudget;
  }

  struct EngineWithdrawParams {
    PoolId pid;
    uint128 liquidity;
    address recipient;
  }

  struct RebalanceParams {
    PoolId pid;
    uint256 baseAgBudget;
    uint256 swapAmount;
    bool zeroForOne;
    RangeParams base;
    RangeParams limit;
  }

  struct WithdrawParams {
    PoolId pid;
    address owner;
    address recipient;
    uint256 shares;
  }

  struct CollectParams {
    PoolId pid;
    address recipient;
    bool collectBase;
    bool collectLimit;
  }

  struct DismantleParams {
    PoolId pid;
  }

  struct SwapParams {
    PoolId pid;
    bool zeroForOne;
    uint256 amountSpecified;
    uint256 amountOutMinimum;
    address payer;
  }

  // ---------- Encoders ----------

  function encodeSeed(SeedParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.SeedBase, params);
  }

  function decodeSeed(bytes calldata data) internal pure returns (SeedParams memory params) {
    (Action action, SeedParams memory inner) = abi.decode(data, (Action, SeedParams));
    if (action != Action.SeedBase) revert InvalidAction();
    return inner;
  }

  function encodeMint(MintParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.MintRanges, params);
  }

  function decodeMint(bytes calldata data) internal pure returns (MintParams memory params) {
    (Action action, MintParams memory inner) = abi.decode(data, (Action, MintParams));
    if (action != Action.MintRanges) revert InvalidAction();
    return inner;
  }

  function encodeRebalance(RebalanceParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.Rebalance, params);
  }

  function decodeRebalance(bytes calldata data) internal pure returns (RebalanceParams memory params) {
    (Action action, RebalanceParams memory inner) = abi.decode(data, (Action, RebalanceParams));
    if (action != Action.Rebalance) revert InvalidAction();
    return inner;
  }

  function encodeWithdrawToAsset(WithdrawParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.WithdrawToAsset, params);
  }

  function encodeWithdrawEqual(WithdrawParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.WithdrawEqual, params);
  }

  function decodeWithdraw(bytes calldata data)
    internal
    pure
    returns (WithdrawParams memory params, bool convertToAsset)
  {
    (Action action, WithdrawParams memory inner) = abi.decode(data, (Action, WithdrawParams));
    if (action != Action.WithdrawToAsset && action != Action.WithdrawEqual) revert InvalidAction();
    return (inner, action == Action.WithdrawToAsset);
  }

  function encodeCollect(CollectParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.Collect, params);
  }

  function decodeCollect(bytes calldata data) internal pure returns (CollectParams memory params) {
    (Action action, CollectParams memory inner) = abi.decode(data, (Action, CollectParams));
    if (action != Action.Collect) revert InvalidAction();
    return inner;
  }

  function encodeDismantle(DismantleParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.DismantlePositions, params);
  }

  function decodeDismantle(bytes calldata data) internal pure returns (DismantleParams memory params) {
    (Action action, DismantleParams memory inner) = abi.decode(data, (Action, DismantleParams));
    if (action != Action.DismantlePositions) revert InvalidAction();
    return inner;
  }

  function encodeSwap(SwapParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.Swap, params);
  }

  function decodeSwap(bytes calldata data) internal pure returns (SwapParams memory params) {
    (Action action, SwapParams memory inner) = abi.decode(data, (Action, SwapParams));
    if (action != Action.Swap) revert InvalidAction();
    return inner;
  }

  function encodeEngineDeposit(EngineDepositParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.EngineDepositFullRange, params);
  }

  function decodeEngineDeposit(bytes calldata data) internal pure returns (EngineDepositParams memory params) {
    (Action action, EngineDepositParams memory inner) = abi.decode(data, (Action, EngineDepositParams));
    if (action != Action.EngineDepositFullRange) revert InvalidAction();
    return inner;
  }

  function encodeEngineWithdraw(EngineWithdrawParams memory params) internal pure returns (bytes memory) {
    return abi.encode(Action.EngineWithdrawFullRange, params);
  }

  function decodeEngineWithdraw(bytes calldata data) internal pure returns (EngineWithdrawParams memory params) {
    (Action action, EngineWithdrawParams memory inner) = abi.decode(data, (Action, EngineWithdrawParams));
    if (action != Action.EngineWithdrawFullRange) revert InvalidAction();
    return inner;
  }

  function peekAction(bytes calldata data) internal pure returns (Action action) {
    if (data.length < 32) revert InvalidEncoding();
    assembly ("memory-safe") {
      action := calldataload(data.offset)
    }
  }

  // ---------- Errors ----------

  error InvalidAction();
  error InvalidEncoding();
}
