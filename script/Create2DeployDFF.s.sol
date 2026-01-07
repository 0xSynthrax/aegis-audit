// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AegisDFFDependencies } from "../contracts/AegisDFFDependencies.sol";
import { AegisToken } from "../contracts/AegisToken.sol";
import { AegisDFF } from "../contracts/AegisDFF.sol";
import { AegisShares } from "../contracts/AegisShares.sol";
import { AegisDFFView } from "../contracts/AegisDFFView.sol";
import { AegisWithdrawal } from "../contracts/AegisWithdrawal.sol";
import { IAegisDFFDependencies } from "../contracts/interfaces/IAegisDFFDependencies.sol";

import { Create2AddressLib } from "./lib/Create2AddressLib.sol";
import { DFFDeployConfig } from "./base/DFFDeployConfig.sol";

/// @title Create2DeployDFF
/// @notice Multi-phase deterministic deployment of AEGIS DFF contracts
/// @dev Deployment flow:
///
/// Phase 1: Deploy Dependencies (Anyone)
///   forge script script/Create2DeployDFF.s.sol --sig "deployDependencies()" --rpc-url $RPC --broadcast
///
/// Phase 2: Initialize Dependencies (AEGIS_INITIALIZER only)
///   forge script script/Create2DeployDFF.s.sol --sig "initializeDependencies(address)" <agToken> --rpc-url $RPC --broadcast
///
/// Phase 3: Deploy Core Contracts (Anyone)
///   forge script script/Create2DeployDFF.s.sol --sig "deployCoreContracts()" --rpc-url $RPC --broadcast
///
/// Phase 4: Initialize Protocol (AEGIS_INITIALIZER only)
///   forge script script/Create2DeployDFF.s.sol --sig "initializeProtocol(uint256)" <agAmount> --rpc-url $RPC --broadcast
///
/// Or run all phases at once (requires AEGIS_INITIALIZER key):
///   forge script script/Create2DeployDFF.s.sol --sig "deployAll(address,uint256)" <agToken> <agAmount> --rpc-url $RPC --broadcast
contract Create2DeployDFF is Script {
  // -------------------------------------------------------------------------
  // Errors
  // -------------------------------------------------------------------------

  error Create2DeploymentFailed();
  error DependenciesNotDeployed();
  error DependenciesNotInitialized();
  error CoreContractsNotDeployed();
  error TokenNotDeployed();

  // -------------------------------------------------------------------------
  // Salts
  // -------------------------------------------------------------------------

  bytes32 public constant SALT_DEPS = keccak256("AEGIS_DFF_V1.0.0_DEPS");
  bytes32 public constant SALT_DFF = keccak256("AEGIS_DFF_V1.0.0_DFF");
  bytes32 public constant SALT_SHARES = keccak256("AEGIS_DFF_V1.0.0_SHARES");
  bytes32 public constant SALT_VIEW = keccak256("AEGIS_DFF_V1.0.0_VIEW");
  bytes32 public constant SALT_WITHDRAWAL = keccak256("AEGIS_DFF_V1.0.0_WITHDRAWAL");

  // -------------------------------------------------------------------------
  // Computed Addresses (set during execution)
  // -------------------------------------------------------------------------

  address public depsAddress;
  address public dffAddress;
  address public sharesAddress;
  address public viewAddress;
  address public withdrawalAddress;

  // -------------------------------------------------------------------------
  // Phase 1: Deploy Dependencies (Anyone)
  // -------------------------------------------------------------------------

  /// @notice Deploy AegisDFFDependencies contract via CREATE2
  /// @dev Can be called by anyone. Dependencies will have the same address across all chains.
  function deployDependencies() external returns (address deps) {
    uint256 deployerPk = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);

    deps = Create2AddressLib.computeDependenciesAddress(SALT_DEPS);
    console2.log("Deployer:", deployer);
    console2.log("Chain ID:", block.chainid);
    console2.log("Predicted Dependencies address:", deps);

    if (deps.code.length != 0) {
      console2.log("Dependencies already deployed; skipping.");
      return deps;
    }

    vm.startBroadcast(deployerPk);
    address deployed = _deployViaFactory(SALT_DEPS, type(AegisDFFDependencies).creationCode);
    vm.stopBroadcast();

    require(deployed == deps, "Address mismatch");
    console2.log("Dependencies deployed:", deployed);
    depsAddress = deployed;
  }

  // -------------------------------------------------------------------------
  // Phase 2: Initialize Dependencies (AEGIS_INITIALIZER only)
  // -------------------------------------------------------------------------

  /// @notice Initialize the AegisDFFDependencies contract with chain-specific config
  /// @dev Must be called by AEGIS_INITIALIZER. The agToken must be deployed first.
  /// @param agToken The deployed AegisToken address
  function initializeDependencies(address agToken) external {
    uint256 initializerPk = vm.envUint("PRIVATE_KEY");
    address initializer = vm.addr(initializerPk);

    depsAddress = Create2AddressLib.computeDependenciesAddress(SALT_DEPS);
    if (depsAddress.code.length == 0) revert DependenciesNotDeployed();

    IAegisDFFDependencies deps = IAegisDFFDependencies(depsAddress);
    if (deps.initialized()) {
      console2.log("Dependencies already initialized; skipping.");
      return;
    }

    console2.log("Initializer:", initializer);
    console2.log("Expected AEGIS_INITIALIZER:", deps.AEGIS_INITIALIZER());
    require(initializer == deps.AEGIS_INITIALIZER(), "Caller is not AEGIS_INITIALIZER");

    // Get chain config with the token address
    IAegisDFFDependencies.InitParams memory params = DFFDeployConfig.getChainConfigWithToken(agToken);

    console2.log("Initializing dependencies for chain:", params.chainName);
    console2.log("AG Token:", agToken);
    console2.log("Pool Manager:", params.poolManager);
    console2.log("Position Manager:", params.positionManager);

    vm.startBroadcast(initializerPk);
    deps.initialize(params);
    vm.stopBroadcast();

    console2.log("Dependencies initialized successfully");
  }

  // -------------------------------------------------------------------------
  // Phase 3: Deploy Core Contracts (Anyone)
  // -------------------------------------------------------------------------

  /// @notice Deploy AegisDFF, AegisShares, AegisDFFView, and AegisWithdrawal via CREATE2
  /// @dev Dependencies must be initialized first. Can be called by anyone.
  function deployCoreContracts() external returns (address dff, address shares, address view_, address withdrawal) {
    uint256 deployerPk = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);

    depsAddress = Create2AddressLib.computeDependenciesAddress(SALT_DEPS);
    if (depsAddress.code.length == 0) revert DependenciesNotDeployed();

    IAegisDFFDependencies deps = IAegisDFFDependencies(depsAddress);
    if (!deps.initialized()) revert DependenciesNotInitialized();

    console2.log("Deployer:", deployer);
    console2.log("Chain ID:", block.chainid);
    console2.log("Dependencies:", depsAddress);

    // Compute all addresses
    dff = Create2AddressLib.computeDFFAddress(SALT_DFF, depsAddress);
    shares = Create2AddressLib.computeSharesAddress(SALT_SHARES, depsAddress, dff);
    view_ = Create2AddressLib.computeViewAddress(SALT_VIEW, depsAddress, dff);
    withdrawal = Create2AddressLib.computeWithdrawalAddress(SALT_WITHDRAWAL, depsAddress, shares, dff);

    console2.log("Predicted AegisDFF:", dff);
    console2.log("Predicted AegisShares:", shares);
    console2.log("Predicted AegisDFFView:", view_);
    console2.log("Predicted AegisWithdrawal:", withdrawal);

    vm.startBroadcast(deployerPk);

    // Deploy AegisDFF
    if (dff.code.length == 0) {
      bytes memory dffInitCode = abi.encodePacked(type(AegisDFF).creationCode, abi.encode(depsAddress));
      address deployed = _deployViaFactory(SALT_DFF, dffInitCode);
      require(deployed == dff, "AegisDFF address mismatch");
      console2.log("AegisDFF deployed:", deployed);
    } else {
      console2.log("AegisDFF already deployed; skipping.");
    }

    // Deploy AegisShares
    if (shares.code.length == 0) {
      bytes memory sharesInitCode = abi.encodePacked(type(AegisShares).creationCode, abi.encode(depsAddress, dff));
      address deployed = _deployViaFactory(SALT_SHARES, sharesInitCode);
      require(deployed == shares, "AegisShares address mismatch");
      console2.log("AegisShares deployed:", deployed);
    } else {
      console2.log("AegisShares already deployed; skipping.");
    }

    // Deploy AegisDFFView
    if (view_.code.length == 0) {
      bytes memory viewInitCode = abi.encodePacked(type(AegisDFFView).creationCode, abi.encode(depsAddress, dff));
      address deployed = _deployViaFactory(SALT_VIEW, viewInitCode);
      require(deployed == view_, "AegisDFFView address mismatch");
      console2.log("AegisDFFView deployed:", deployed);
    } else {
      console2.log("AegisDFFView already deployed; skipping.");
    }

    // Deploy AegisWithdrawal
    if (withdrawal.code.length == 0) {
      bytes memory withdrawalInitCode =
        abi.encodePacked(type(AegisWithdrawal).creationCode, abi.encode(depsAddress, shares, dff));
      address deployed = _deployViaFactory(SALT_WITHDRAWAL, withdrawalInitCode);
      require(deployed == withdrawal, "AegisWithdrawal address mismatch");
      console2.log("AegisWithdrawal deployed:", deployed);
    } else {
      console2.log("AegisWithdrawal already deployed; skipping.");
    }

    vm.stopBroadcast();

    dffAddress = dff;
    sharesAddress = shares;
    viewAddress = view_;
    withdrawalAddress = withdrawal;

    console2.log("All core contracts deployed successfully");
  }

  // -------------------------------------------------------------------------
  // Phase 4: Initialize Protocol (AEGIS_INITIALIZER only)
  // -------------------------------------------------------------------------

  /// @notice Transfer AG tokens to DFF and DFF tokens to Shares
  /// @dev Must be called by AEGIS_INITIALIZER who holds the tokens
  /// @param agAmountToDff Amount of AG tokens to transfer to DFF vault
  function initializeProtocol(uint256 agAmountToDff) external {
    uint256 initializerPk = vm.envUint("PRIVATE_KEY");
    address initializer = vm.addr(initializerPk);

    depsAddress = Create2AddressLib.computeDependenciesAddress(SALT_DEPS);
    IAegisDFFDependencies deps = IAegisDFFDependencies(depsAddress);

    dffAddress = Create2AddressLib.computeDFFAddress(SALT_DFF, depsAddress);
    sharesAddress = Create2AddressLib.computeSharesAddress(SALT_SHARES, depsAddress, dffAddress);

    if (dffAddress.code.length == 0 || sharesAddress.code.length == 0) {
      revert CoreContractsNotDeployed();
    }

    address agToken = deps.agToken();
    IERC20 ag = IERC20(agToken);
    AegisDFF dff = AegisDFF(payable(dffAddress));

    console2.log("Initializer:", initializer);
    console2.log("AG Token:", agToken);
    console2.log("AegisDFF:", dffAddress);
    console2.log("AegisShares:", sharesAddress);
    console2.log("AG amount to deposit:", agAmountToDff);

    uint256 initializerAgBalance = ag.balanceOf(initializer);
    console2.log("Initializer AG balance:", initializerAgBalance);
    require(initializerAgBalance >= agAmountToDff, "Insufficient AG balance");

    vm.startBroadcast(initializerPk);

    // Approve and deposit AG to DFF
    ag.approve(dffAddress, agAmountToDff);
    uint256 dffShares = dff.deposit(agAmountToDff, sharesAddress);

    console2.log("DFF shares minted to AegisShares:", dffShares);

    vm.stopBroadcast();

    console2.log("Protocol initialization complete");
  }

  // -------------------------------------------------------------------------
  // Full Deployment (All Phases)
  // -------------------------------------------------------------------------

  /// @notice Deploy everything in one transaction (requires AEGIS_INITIALIZER key)
  /// @param agToken The deployed AegisToken address
  /// @param agAmountToDff Amount of AG tokens to transfer to DFF vault
  function deployAll(address agToken, uint256 agAmountToDff) external {
    console2.log("=== Phase 1: Deploy Dependencies ===");
    this.deployDependencies();

    console2.log("");
    console2.log("=== Phase 2: Initialize Dependencies ===");
    this.initializeDependencies(agToken);

    console2.log("");
    console2.log("=== Phase 3: Deploy Core Contracts ===");
    this.deployCoreContracts();

    console2.log("");
    console2.log("=== Phase 4: Initialize Protocol ===");
    this.initializeProtocol(agAmountToDff);

    console2.log("");
    console2.log("=== Deployment Complete ===");
    _printSummary();
  }

  // -------------------------------------------------------------------------
  // View Functions
  // -------------------------------------------------------------------------

  /// @notice Print all predicted addresses for the current chain
  function printAddresses() external view {
    address deps = Create2AddressLib.computeDependenciesAddress(SALT_DEPS);
    address dff = Create2AddressLib.computeDFFAddress(SALT_DFF, deps);
    address shares = Create2AddressLib.computeSharesAddress(SALT_SHARES, deps, dff);
    address view_ = Create2AddressLib.computeViewAddress(SALT_VIEW, deps, dff);
    address withdrawal = Create2AddressLib.computeWithdrawalAddress(SALT_WITHDRAWAL, deps, shares, dff);

    console2.log("Chain ID:", block.chainid);
    console2.log("");
    console2.log("Predicted Addresses:");
    console2.log("  Dependencies:", deps);
    console2.log("  AegisDFF:", dff);
    console2.log("  AegisShares:", shares);
    console2.log("  AegisDFFView:", view_);
    console2.log("  AegisWithdrawal:", withdrawal);
  }

  // -------------------------------------------------------------------------
  // Internal Functions
  // -------------------------------------------------------------------------

  /// @notice Deploy contract via Nick's deterministic deployment proxy
  function _deployViaFactory(bytes32 salt, bytes memory initCode) internal returns (address deployed) {
    (bool success, bytes memory result) = CREATE2_FACTORY.call(abi.encodePacked(salt, initCode));
    if (!success || result.length < 20) revert Create2DeploymentFailed();
    deployed = address(bytes20(result));
  }

  /// @notice Print deployment summary
  function _printSummary() internal view {
    console2.log("Dependencies:", depsAddress);
    console2.log("AegisDFF:", dffAddress);
    console2.log("AegisShares:", sharesAddress);
    console2.log("AegisDFFView:", viewAddress);
    console2.log("AegisWithdrawal:", withdrawalAddress);
  }
}
