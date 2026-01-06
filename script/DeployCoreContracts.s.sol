// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import { AegisDFF } from "../contracts/AegisDFF.sol";
import { AegisShares } from "../contracts/AegisShares.sol";
import { AegisDFFView } from "../contracts/AegisDFFView.sol";
import { AegisWithdrawal } from "../contracts/AegisWithdrawal.sol";
import { IUniversalRouter } from "../contracts/interfaces/external/IUniversalRouter.sol";
import { DeployConfig } from "./DeployConfig.sol";

/// @notice Deploy core Aegis contracts with a 5-year vest.
contract DeployCoreContracts is Script {
  uint256 constant COMMENCEMENT_DELAY = 1 hours;
  uint256 constant VESTING_DURATION_DAYS = 5 * 365; // ~5 years

  function run() external {
    uint256 deployerPk = vm.envUint("PRIVATE_KEY");
    address deployer = vm.addr(deployerPk);
    DeployConfig.ChainConfig memory chain = DeployConfig.forChain(block.chainid);
    address emergencyOwner = chain.emergencyOwner;
    address newOwner = chain.transferOwner;
    uint256 rebalanceDelay = chain.rebalanceDelaySeconds;
    uint16 agDffTransferBps = chain.agDffTransferBps;
    uint32 twapPeriod = chain.twapPeriod;
    uint32 twapAuxPeriod = chain.twapAuxPeriod;
    uint24 rebalanceTwapMaxTicks = chain.rebalanceTwapMaxTicks;
    uint24 redeemTwapMaxTicks = chain.redeemTwapMaxTicks;
    address agAddress = _resolveAgToken(chain);

    if (
      emergencyOwner == address(0) || newOwner == address(0) || rebalanceDelay == 0 || agDffTransferBps == 0
        || agDffTransferBps > 10_000 || twapPeriod == 0 || twapAuxPeriod == 0 || rebalanceTwapMaxTicks == 0
        || redeemTwapMaxTicks == 0
    ) {
      revert("DeployConfig: required settings missing");
    }

    console2.log("Deployer:", deployer);
    console2.log("Target chain:", chain.name);
    console2.log("Chain ID:", chain.chainId);
    console2.log("Emergency owner:", emergencyOwner);
    console2.log("Transfer ownership to:", newOwner);
    console2.log("AG token address:", agAddress);
    console2.log("Starting deploy...");

    vm.startBroadcast(deployerPk);

    uint256 rebalanceStart = block.timestamp + rebalanceDelay;
    AegisDFF dff = new AegisDFF(
      IERC20Metadata(agAddress),
      chain.name,
      IAllowanceTransfer(chain.permit2),
      rebalanceStart,
      IPoolManager(chain.poolManager),
      IPositionManager(chain.positionManager),
      IUniversalRouter(chain.universalRouter),
      emergencyOwner
    );
    console2.log("AegisDFF:", address(dff));
    console2.log("Rebalance start:", rebalanceStart);

    uint256 agBalance = IERC20(agAddress).balanceOf(deployer);
    uint256 agToTransfer = (agBalance * agDffTransferBps) / 10_000;
    if (agToTransfer > 0) {
      IERC20(agAddress).transfer(address(dff), agToTransfer);
      console2.log("Transferred AG to AegisDFF:", agToTransfer);
      console2.log("AG balance / bps:", agBalance, agDffTransferBps);
    } else {
      console2.log("WARNING: No AG transferred (balance or bps zero)");
    }

    AegisShares shares = new AegisShares(
      IERC20(address(dff)),
      block.timestamp + COMMENCEMENT_DELAY,
      VESTING_DURATION_DAYS,
      chain.name
    );
    console2.log("AegisShares:", address(shares));
    console2.log("Commencement:", block.timestamp + COMMENCEMENT_DELAY);
    console2.log("Duration (days):", VESTING_DURATION_DAYS);

    uint256 dffBalance = dff.balanceOf(deployer);
    if (dffBalance > 0) {
      dff.transfer(address(shares), dffBalance);
      console2.log("Transferred DFF to AegisShares:", dffBalance);
    } else {
      console2.log("WARNING: Deployer has zero DFF balance; no transfer made");
    }

    AegisDFFView viewHelper = new AegisDFFView(dff);
    console2.log("AegisDFFView:", address(viewHelper));

    AegisWithdrawal withdrawalHelper = new AegisWithdrawal(shares, dff);
    console2.log("AegisWithdrawal:", address(withdrawalHelper));

    // Configure hook + TWAP/tick limits if provided
    if (chain.aegisV1Hook != address(0)) {
      dff.setV1Hook(IHooks(chain.aegisV1Hook), true);
      console2.log("Whitelisted V1 hook:", chain.aegisV1Hook);
    } else {
      console2.log("WARNING: No V1 hook configured; skipping setV1Hook");
    }

    dff.setTwapPeriods(twapPeriod, twapAuxPeriod);
    console2.log("Set TWAP periods:", twapPeriod, twapAuxPeriod);

    dff.setRebalanceTwapMaxTicks(rebalanceTwapMaxTicks);
    dff.setRedeemTwapMaxTicks(redeemTwapMaxTicks);
    console2.log("Set rebalance tick max:", rebalanceTwapMaxTicks);
    console2.log("Set redeem tick max:", redeemTwapMaxTicks);

    if (newOwner != deployer) {
      dff.transferOwnership(newOwner);
      shares.transferOwnership(newOwner);
      withdrawalHelper.transferOwnership(newOwner);
      console2.log("Ownership transferred to:", newOwner);
    }

    vm.stopBroadcast();

    console2.log("\n=== DEPLOYMENT COMPLETE ===");
    console2.log("AG token:", agAddress);
    console2.log("AegisDFF:", address(dff));
    console2.log("AegisShares:", address(shares));
    console2.log("AegisDFFView:", address(viewHelper));
    console2.log("AegisWithdrawal:", address(withdrawalHelper));
  }

  function _resolveAgToken(DeployConfig.ChainConfig memory chain) internal view returns (address agAddr) {
    agAddr = chain.agToken;

    try vm.envAddress("AG_ADDRESS") returns (address envAg) {
      if (envAg != address(0)) {
        agAddr = envAg;
      }
    } catch {}

    if (agAddr == address(0)) {
      revert("AG token not set; configure DeployConfig.agToken or AG_ADDRESS");
    }
    if (agAddr.code.length == 0) {
      revert("AG token not deployed at configured address");
    }
  }
}
