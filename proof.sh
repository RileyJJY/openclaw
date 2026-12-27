#!/usr/bin/env bash
set -euo pipefail

: "${PROOF_SIDE:?PROOF_SIDE must be base or candidate}"
case "$PROOF_SIDE" in
  base|candidate) ;;
  *) echo "invalid PROOF_SIDE" >&2; exit 2 ;;
esac

if [[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}${TELEGRAM_BOT_TOKEN:-}" ]]; then
  echo "unexpected excluded-provider credential in proof environment" >&2
  exit 1
fi
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  echo "proof environment unexpectedly has a working systemd user manager" >&2
  exit 1
fi

proof_root="$(mktemp -d /work/issue-234189-proof.XXXXXX)"
package_dir="$proof_root/package"
install_prefix="$proof_root/prefix"
mkdir -p "$package_dir" "$install_prefix" "$proof_root/home/.openclaw"
export HOME="$proof_root/home"
export OPENCLAW_STATE_DIR="$HOME/.openclaw"
export OPENCLAW_CONFIG_PATH="$HOME/.openclaw/openclaw.json"
export OPENCLAW_PROFILE=default
export NPM_CONFIG_PREFIX="$install_prefix"
export npm_config_prefix="$install_prefix"
cat > "$OPENCLAW_CONFIG_PATH" <<'JSON'
{"gateway":{"mode":"local","bind":"loopback","port":18789,"auth":{"mode":"none"}},"channels":{}}
JSON

pnpm build:package
pnpm ui:build
OPENCLAW_PREPACK_PREPARED=1 OPENCLAW_PREPACK_ALLOW_UNRELEASED_CHANGELOG=1 pnpm pack --pack-destination "$package_dir" >/dev/null
tarball="$(find "$package_dir" -maxdepth 1 -type f -name '*.tgz' -print -quit)"
test -n "$tarball"
echo "proof: installing locally packed OpenClaw package"
npm install --prefix "$install_prefix" --no-audit --no-fund "$tarball" >/dev/null
package_root="$install_prefix/node_modules/openclaw"
bin="$install_prefix/node_modules/.bin/openclaw"
if [[ ! -x "$bin" || ! -f "$package_root/package.json" ]]; then
  echo "proof: npm install did not create expected local package or CLI shim" >&2
  ls -la "$install_prefix" "$install_prefix/node_modules" "$install_prefix/node_modules/.bin" >&2 || true
  exit 1
fi
echo "proof: local package and CLI shim are present"
node - "$package_root/package.json" <<'NODE'
const fs = require("node:fs");
const file = process.argv[2];
const pkg = JSON.parse(fs.readFileSync(file, "utf8"));
pkg.version = "2026.9.1";
fs.writeFileSync(file, `${JSON.stringify(pkg, null, 2)}\n`);
NODE

"$bin" gateway run --port 18789 --bind loopback --auth none --allow-unconfigured >"$proof_root/gateway.log" 2>&1 &
gateway_pid=$!
cleanup() {
  kill -TERM "$gateway_pid" >/dev/null 2>&1 || true
  wait "$gateway_pid" >/dev/null 2>&1 || true
  if [[ -s "$proof_root/gateway.log" && "${PROOF_KEEP_LOGS:-0}" == 1 ]]; then
    tail -n 80 "$proof_root/gateway.log" >&2
  fi
  rm -rf "$proof_root"
}
trap cleanup EXIT

ready=0
for _ in $(seq 1 60); do
  if ! kill -0 "$gateway_pid" >/dev/null 2>&1; then
    echo "foreground Gateway exited before becoming healthy" >&2
    tail -n 80 "$proof_root/gateway.log" >&2
    exit 1
  fi
  if "$bin" gateway health --json >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
if [[ "$ready" != 1 ]]; then
  echo "foreground Gateway did not become healthy" >&2
  tail -n 80 "$proof_root/gateway.log" >&2
  exit 1
fi

set +e
"$bin" update --channel beta --dry-run --json >"$proof_root/update.json" 2>"$proof_root/update.err"
update_status=$?
set -e
node - "$PROOF_SIDE" "$update_status" "$proof_root/update.json" "$package_root/package.json" <<'NODE'
const fs = require("node:fs");
const [side, statusText, outputPath, packagePath] = process.argv.slice(2);
const status = Number(statusText);
const output = JSON.parse(fs.readFileSync(outputPath, "utf8"));
const pkg = JSON.parse(fs.readFileSync(packagePath, "utf8"));
if (pkg.version !== "2026.9.1") throw new Error("dry-run changed the installed package version");
if (side === "base") {
  if (status === 0 || output.reason !== "gateway-stop-unverified") {
    throw new Error(`base did not reproduce gateway-stop-unverified: ${JSON.stringify(output)}`);
  }
} else {
  if (status !== 0 || output.dryRun !== true || !Array.isArray(output.actions)
      || !output.actions.some(action => /^Prepare package release/.test(action))) {
    throw new Error(`candidate did not produce the package release preview: ${JSON.stringify(output)}`);
  }
}
NODE

kill -0 "$gateway_pid"
"$bin" gateway health --json >/dev/null 2>&1
