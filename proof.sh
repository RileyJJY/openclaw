#!/usr/bin/env bash
set -euo pipefail

side="${PROOF_SIDE:?PROOF_SIDE must be base or candidate}"
case "$side" in
  base|candidate) ;;
  *) echo "unsupported PROOF_SIDE: $side" >&2; exit 2 ;;
esac

repo_root="$(git rev-parse --show-toplevel)"
proof_root="$(mktemp -d)"
trap 'rm -rf "$proof_root"' EXIT

make_home() {
  local name="$1"
  local home="$proof_root/$name"
  mkdir -p "$home/.openclaw/workspace-ops" "$home/.openclaw/workspace-ops-cn"
  cat >"$home/.openclaw/openclaw.json" <<'JSON'
{
  "agents": {
    "ownership": "explicit",
    "defaults": { "systemAgent": { "agentId": "main" } },
    "entries": {
      "main": { "name": "Coordinator" },
      "ops": { "name": "Operations" },
      "ops-cn": { "name": "Ops 中文" }
    }
  }
}
JSON
  printf 'ops-workspace\n' >"$home/.openclaw/workspace-ops/NOTES.md"
  printf 'ops-cn-workspace\n' >"$home/.openclaw/workspace-ops-cn/NOTES.md"
  printf '%s\n' "$home"
}

run_delete() {
  local home="$1"
  local target="$2"
  local output_file="$3"
  local status
  set +e
  (
    cd "$repo_root"
    env -u OPENCLAW_GATEWAY_URL -u OPENCLAW_PROFILE HOME="$home" \
      node --import tsx/esm src/entry.ts agents delete "$target" --force --json
  ) >"$output_file" 2>&1
  status=$?
  set -e
  sed "s|$home|<TEMP_HOME>|g" "$output_file"
  return "$status"
}

has_agent() {
  local home="$1"
  local id="$2"
  node -e 'const c=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")); process.exit(Object.hasOwn(c.agents.entries,process.argv[2])?0:1)' \
    "$home/.openclaw/openclaw.json" "$id"
}

primary_home="$(make_home primary)"
primary_output="$proof_root/primary-output.txt"
if [[ "$side" == base ]]; then
  if ! run_delete "$primary_home" 'Ops 中文' "$primary_output"; then
    echo "FAIL: base unexpectedly rejected the reported display-name input" >&2
    exit 1
  fi
  if ! grep -Fq '"agentId": "ops"' "$primary_output" || ! grep -Fq '"method": "trash"' "$primary_output"; then
    echo "FAIL: base did not report deleting the normalized ops target" >&2
    exit 1
  fi
  if has_agent "$primary_home" ops || ! has_agent "$primary_home" ops-cn; then
    echo "FAIL: base roster does not show the reported wrong-agent deletion" >&2
    exit 1
  fi
  if [[ -e "$primary_home/.openclaw/workspace-ops/NOTES.md" || ! -f "$primary_home/.openclaw/workspace-ops-cn/NOTES.md" ]]; then
    echo "FAIL: base workspace effects do not match the reported wrong-agent deletion" >&2
    exit 1
  fi
  echo "PASS base: display name selected ops and moved its workspace to Trash; ops-cn remained intact"
else
  if run_delete "$primary_home" 'Ops 中文' "$primary_output"; then
    echo "FAIL: candidate accepted a display name that normalizes to another ID" >&2
    exit 1
  fi
  if ! grep -Fq 'Ops 中文' "$primary_output"; then
    echo "FAIL: candidate rejection did not identify the supplied target" >&2
    exit 1
  fi
  if ! has_agent "$primary_home" ops || ! has_agent "$primary_home" ops-cn || \
    [[ ! -f "$primary_home/.openclaw/workspace-ops/NOTES.md" || ! -f "$primary_home/.openclaw/workspace-ops-cn/NOTES.md" ]]; then
    echo "FAIL: candidate mutated an agent roster entry or workspace on rejection" >&2
    exit 1
  fi
  echo "PASS candidate: display name rejected before roster or workspace mutation"
fi

control_home="$(make_home exact-id-control)"
control_output="$proof_root/control-output.txt"
if ! run_delete "$control_home" OPS "$control_output"; then
  echo "FAIL: exact case-insensitive agent ID was rejected" >&2
  exit 1
fi
if ! grep -Fq '"agentId": "ops"' "$control_output" || has_agent "$control_home" ops || ! has_agent "$control_home" ops-cn; then
  echo "FAIL: exact case-insensitive ID control did not affect only ops" >&2
  exit 1
fi
echo "PASS control: uppercase exact ID OPS still selects only ops"
