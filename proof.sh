#!/usr/bin/env bash
set -euo pipefail

: "${PROOF_SIDE:?public validation must select base or candidate}"
case "$PROOF_SIDE" in
  base|candidate) ;;
  *) exit 2 ;;
esac

proof_file="$(mktemp "$PWD/.proof-node-only-update.XXXXXX.mts")"
trap 'rm -f "$proof_file"' EXIT
cat >"$proof_file" <<'TS'
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { isNodeOnlyUpdateInstallation } from "./src/update/installation-identity.js";

const side = process.env.PROOF_SIDE;
if (side !== "base" && side !== "candidate") {
  throw new Error("PROOF_SIDE must be base or candidate");
}

const home = await fs.mkdtemp(path.join(os.tmpdir(), "openclaw-node-update-proof-"));
try {
  const state = path.join(home, "state");
  const configPath = path.join(state, "openclaw.json");
  await fs.mkdir(path.join(home, ".config"), { recursive: true });
  await fs.mkdir(path.join(home, ".runtime"), { recursive: true });
  await fs.mkdir(state, { recursive: true });
  const env: NodeJS.ProcessEnv = {
    PATH: process.env.PATH,
    HOME: home,
    XDG_CONFIG_HOME: path.join(home, ".config"),
    XDG_RUNTIME_DIR: path.join(home, ".runtime"),
    OPENCLAW_STATE_DIR: state,
    OPENCLAW_CONFIG_PATH: configPath,
  };

  await fs.writeFile(
    configPath,
    JSON.stringify({ nodeHost: { autoUpdate: { enabled: false } } }),
    { mode: 0o600 },
  );
  const nodeOnly = await isNodeOnlyUpdateInstallation(env);
  const expected = side === "candidate";
  if (nodeOnly !== expected) {
    throw new Error(`${side}: expected node-only=${expected}, received ${nodeOnly}`);
  }
  console.log(`${side}: node-only package route=${nodeOnly}`);

  await fs.writeFile(
    configPath,
    JSON.stringify({
      gateway: { mode: "local" },
      nodeHost: { autoUpdate: { enabled: false } },
    }),
    { mode: 0o600 },
  );
  const gatewayControl = await isNodeOnlyUpdateInstallation(env);
  if (gatewayControl) {
    throw new Error(`${side}: local Gateway negative control was classified as node-only`);
  }
  console.log(`${side}: local Gateway negative control=false`);
} finally {
  await fs.rm(home, { recursive: true, force: true });
}
TS

pnpm exec tsx "$proof_file"
