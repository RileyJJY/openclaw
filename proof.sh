#!/usr/bin/env bash
set -euo pipefail

target="$(cat /work/target)"
side="${PROOF_SIDE:?}"
repo=/work/repo
prefix=/work/npm-prefix
package_root="$prefix/lib/node_modules/openclaw"
home=/work/proof-home
run_dir=/work/proof-run
unit="$home/.config/systemd/user/openclaw-gateway.service"
drop_in="$unit.d/override.conf"

mkdir -p "$package_root" "$prefix/bin" "$home/.config/systemd/user" "$run_dir" /work/bin /work/run
git -C "$repo" archive "$target" | tar -x -C "$package_root"
ln -s "$repo/node_modules" "$package_root/node_modules"
ln -s "$package_root/openclaw.mjs" "$prefix/bin/openclaw"
chmod +x "$package_root/openclaw.mjs"

cat > /work/bin/systemctl <<'SH'
#!/bin/sh
case " $* " in
  *" --property=LoadState "*) printf 'not-found\n' ;;
  *" --property=UnitPath "*) printf '/usr/lib/systemd/system\n' ;;
  *" is-active "*) printf 'active\n' ;;
  *" is-enabled "*) printf 'enabled\n' ;;
  *" status "*) printf 'Active: active (running)\n' ;;
  *) printf 'active\n' ;;
esac
SH
chmod +x /work/bin/systemctl

cat > /work/bin/busctl <<'NODE'
#!/usr/bin/env node
const args = process.argv.slice(2).filter((arg) =>
  !["--json=short", "--auto-start=no", "--user", "--system"].includes(arg),
);
const unitPath = process.env.FIXTURE_UNIT;
const dropInPath = process.env.FIXTURE_DROPIN;
const packageRoot = process.env.FIXTURE_PACKAGE_ROOT;
const emit = (type, data) => process.stdout.write(JSON.stringify({ type, data }) + "\n");
const emitMany = (rows) => rows.forEach(([type, data]) => emit(type, data));

if (args[0] === "get-property" && args[3] === "org.freedesktop.systemd1.Manager") {
  if (args[4] === "Version") emit("s", "252.39");
  else if (args[4] === "UnitPath") emit("as", ["/usr/lib/systemd/system"]);
  else process.exit(91);
} else if (args[0] === "call") {
  const method = args[4];
  if (method === "GetNameOwner") emit("s", ":1.7");
  else if (method === "GetConnectionUnixUser") emit("u", Number(process.getuid()));
  else if (method === "LoadUnit" || method === "GetUnit") {
    emit("o", ["/org/freedesktop/systemd1/unit/openclaw_2dgateway_2eservice"]);
  } else if (method === "GetUnitFileState") emit("s", "enabled");
  else if (method === "GetUnitProcesses") emit("a(sus)", [[]]);
  else process.exit(92);
} else if (args[0] === "get-property" && args[3] === "org.freedesktop.systemd1.Unit") {
  const values = {
    FragmentPath: ["s", unitPath],
    DropInPaths: ["as", [dropInPath]],
    NeedDaemonReload: ["b", false],
    LoadState: ["s", "loaded"],
    UnitFileState: ["s", "enabled"],
    ActiveState: ["s", "active"],
    CanStart: ["b", true],
    RefuseManualStart: ["b", false],
    Id: ["s", "openclaw-gateway.service"],
    SubState: ["s", "running"],
    StartLimitBurst: ["u", 5],
  };
  emitMany(args.slice(4).map((name) => values[name]));
} else if (args[0] === "get-property" && args[3] === "org.freedesktop.systemd1.Service") {
  const values = {
    ExecStart: ["a(sasbttttuii)", [[process.execPath, [process.execPath, `${packageRoot}/openclaw.mjs`, "gateway"], false, 0, 0, 0, 0, 0, 0, 0]]],
    WorkingDirectory: ["s", packageRoot],
    Environment: ["as", ["OPENCLAW_SERVICE_MARKER=openclaw", "OPENCLAW_SERVICE_KIND=gateway", "OPENCLAW_PROFILE=default"]],
    EnvironmentFiles: ["a(sb)", []],
    UnsetEnvironment: ["as", []],
    Result: ["s", "success"],
    NRestarts: ["u", 0],
    MainPID: ["u", 1234],
    ExecMainStatus: ["i", 0],
    ExecMainCode: ["i", 0],
    KillMode: ["s", "control-group"],
    TasksCurrent: ["t", 1],
    MemoryCurrent: ["t", 4096],
    ControlGroup: ["s", "/user.slice/openclaw-gateway.service"],
  };
  emitMany(args.slice(4).map((name) => values[name]));
} else {
  process.stderr.write("unexpected busctl query\n");
  process.exit(93);
}
NODE
chmod +x /work/bin/busctl

cat > "$unit" <<EOF
[Unit]
Description=OpenClaw Gateway

[Service]
ExecStart=$(command -v node) $package_root/openclaw.mjs gateway
WorkingDirectory=$package_root
Environment=OPENCLAW_SERVICE_MARKER=openclaw OPENCLAW_SERVICE_KIND=gateway OPENCLAW_PROFILE=default

[Install]
WantedBy=default.target
EOF
mkdir -p "$unit.d"
cat > "$drop_in" <<'EOF'
[Service]
Environment=FIXTURE_GROUP_WRITABLE=yes
EOF
chmod 0644 "$unit"
chmod 0755 "$(dirname "$unit")" "$unit.d"
chmod 0664 "$drop_in"
mkdir -p /work/run

export PATH="/work/bin:$prefix/bin:$PATH"
export HOME="$home"
export XDG_CONFIG_HOME="$home/.config"
export XDG_RUNTIME_DIR=/work/run
export DBUS_SESSION_BUS_ADDRESS=unix:path=/work/run/bus
export OPENCLAW_SYSTEMD_UNIT=openclaw-gateway.service
export OPENCLAW_STATE_DIR=/work/state
export OPENCLAW_CONFIG_PATH="$home/.openclaw/openclaw.json"
export NPM_CONFIG_PREFIX="$prefix"
export npm_config_prefix="$prefix"
export FIXTURE_UNIT="$unit"
export FIXTURE_DROPIN="$drop_in"
export FIXTURE_PACKAGE_ROOT="$package_root"

test "$(npm root -g)" = "$prefix/lib/node_modules"

node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";

const side = process.env.PROOF_SIDE;
const executable = "/work/npm-prefix/bin/openclaw";
const packageRoot = process.env.FIXTURE_PACKAGE_ROOT;
const dropIn = process.env.FIXTURE_DROPIN;
const run = () => {
  const result = spawnSync(executable, ["update", "--dry-run", "--tag", `file:${packageRoot}`, "--json"], {
    cwd: packageRoot,
    env: process.env,
    encoding: "utf8",
    timeout: 180_000,
    maxBuffer: 8 * 1024 * 1024,
  });
  assert.equal(result.error, undefined, result.error?.message);
  assert.equal(result.status, 0, (result.stderr || result.stdout).slice(-4000));
  return `${result.stdout}\n${result.stderr}`;
};

assert.equal(fs.statSync(dropIn).mode & 0o777, 0o664);
const unsafe = run();
const hasUnsafeRefusal = unsafe.includes("SERVICE_DEFINITION_UNKNOWN: [unsafe-permissions]");
const hasRecovery = unsafe.includes("chmod go-w");
if (side === "candidate") {
  assert.equal(hasUnsafeRefusal, true, "candidate preview omitted the real service permission refusal");
  assert.equal(hasRecovery, true, "candidate preview omitted chmod recovery guidance");
} else {
  assert.equal(hasUnsafeRefusal, false, "base preview unexpectedly contains the candidate refusal");
}

fs.chmodSync(dropIn, 0o644);
const control = run();
assert.equal(control.includes("SERVICE_DEFINITION_UNKNOWN: [unsafe-permissions]"), false);
console.log(`side=${side} npm-global-package-layout=yes drop-in-mode=0664 refusal=${hasUnsafeRefusal} chmod-guidance=${hasRecovery}`);
console.log("negative-control=0644 unsafe-refusal=false");
NODE
