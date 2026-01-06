import fs from "fs";
import path from "path";
import { AbiCoder, JsonRpcProvider, Wallet, getCreate2Address, keccak256, toBeHex } from "ethers";

/**
 * Brute-forces a CREATE2 salt for AegisToken to hit a prefix/suffix pattern.
 *
 * Env vars:
 * - PRIVATE_KEY (preferred): derive mintTo from this key (constructor arg).
 * - DEPLOYER (fallback): address that will deploy via CREATE2 (factory or EOA). Defaults to CREATE2 factory.
 * - TARGET_PREFIX (optional): hex nibble prefix after 0x; default "aaaa".
 * - TARGET_SUFFIX (optional): hex nibble suffix; default "aaaa".
 * - START (optional): integer start counter; default "0".
 * - BATCH (optional): attempts to run; default "1000000".
 *
 * Example:
 *   PRIVATE_KEY=0x... TARGET_PREFIX=aaaa TARGET_SUFFIX=bbbb START=0 BATCH=5000000 npx ts-node scripts/findAgSalt.ts
 */

async function main() {
  const artifactPath = path.join("out", "AegisToken.sol", "AegisToken.json");
  const artifact = JSON.parse(fs.readFileSync(artifactPath, "utf8"));
  const bytecode: string = artifact.bytecode?.object ?? artifact.bytecode ?? "";
  if (!bytecode || typeof bytecode !== "string") {
    throw new Error("Missing AegisToken bytecode in artifact; compile first.");
  }

  const pk = (process.env.PRIVATE_KEY ?? "").trim();
  const mintTo = pk ? new Wallet(pk).address : (process.env.MINT_TO ?? "").trim();
  const rpcUrl = (process.env.RPC_URL ?? process.env.PROVIDER_URL ?? "").trim();
  let deployer = (process.env.DEPLOYER ?? "0x4e59b44847b379578588920ca78fbf26c0b4956c").trim();

  if (!mintTo || !/^0x[0-9a-fA-F]{40}$/.test(mintTo)) {
    throw new Error("Set PRIVATE_KEY (preferred) or MINT_TO to a valid hex address (0x...).");
  }
  if (!/^0x[0-9a-fA-F]{40}$/.test(deployer)) {
    throw new Error("Set DEPLOYER to a valid hex address (0x...).");
  }

  if (rpcUrl) {
    const provider = new JsonRpcProvider(rpcUrl);
    try {
      const code = await provider.getCode(deployer);
      if (code === "0x") {
        console.warn("WARNING: Deployer has no code on this chain (factory missing):", deployer);
      } else {
        console.log("Deployer code size (bytes):", (code.length - 2) / 2);
      }
    } catch (err) {
      const reason = err instanceof Error ? err.message : String(err);
      console.warn("Could not fetch deployer code from RPC:", reason);
    }
  }

  const targetPrefix = (process.env.TARGET_PREFIX ?? "aaaa").toLowerCase();
  const targetSuffix = (process.env.TARGET_SUFFIX ?? "aaaa").toLowerCase();
  const start = BigInt(process.env.START ?? "0");
  const batch = BigInt(process.env.BATCH ?? "1000000");

  if (targetPrefix.length > 0 && !/^[0-9a-f]+$/i.test(targetPrefix)) {
    throw new Error("TARGET_PREFIX must be hex.");
  }
  if (targetSuffix.length > 0 && !/^[0-9a-f]+$/i.test(targetSuffix)) {
    throw new Error("TARGET_SUFFIX must be hex.");
  }

  const encodedArgs = AbiCoder.defaultAbiCoder().encode(["address"], [mintTo]);
  const initCode = bytecode + encodedArgs.slice(2);
  const initCodeHash = keccak256(initCode);

  const max = start + batch;
  let found = false;

  console.log("Starting search");
  console.log("deployer:", deployer);
  console.log("mintTo arg:", mintTo);
  console.log("initCodeHash:", initCodeHash);
  console.log("target prefix:", targetPrefix);
  console.log("target suffix:", targetSuffix);
  console.log("range:", start.toString(), "to", (max - 1n).toString());

  for (let i = start; i < max; i++) {
    const salt = toBeHex(i, 32);
    const addr = getCreate2Address(deployer, salt, initCodeHash).toLowerCase().slice(2);

    if (
      addr.startsWith(targetPrefix.toLowerCase()) &&
      addr.endsWith(targetSuffix.toLowerCase())
    ) {
      console.log("FOUND!");
      console.log("salt:", salt);
      console.log("address:", "0x" + addr);
      found = true;
      break;
    }

    if (i % 100000n === 0n) {
      console.log("Checked", i.toString(), "salts; last addr 0x" + addr);
    }
  }

  if (!found) {
    console.log("No match in this range. Increase BATCH or adjust START.");
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
