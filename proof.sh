#!/usr/bin/env bash
set -euo pipefail

: "${PROOF_SIDE:?The hosted runner must identify base or candidate}"
case "$PROOF_SIDE" in
  base|candidate) ;;
  *) echo "unsupported PROOF_SIDE: $PROOF_SIDE" >&2; exit 2 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME/.openclaw-issue229507proof"
config="$HOME/.openclaw-issue229507proof/openclaw.json"
printf '{\n  "gateway": { "mode": "local", "port": 18789 }\n' >"$config"
printf '{"gateway":{"mode":"local","port":18789}}\n' >"$config.last-good"
cp "$config.last-good" "$config.bak"
before_fix=$(sha256sum "$config" | cut -d ' ' -f 1)

run_cli() {
  timeout 30s pnpm exec tsx openclaw.mjs --profile issue229507proof "$@"
}

set +e
validate_output=$(run_cli config validate 2>&1)
validate_status=$?
gateway_output=$(run_cli gateway status 2>&1)
gateway_status=$?
doctor_output=$(run_cli doctor 2>&1)
doctor_status=$?
fix_output=$(run_cli doctor --fix 2>&1)
fix_status=$?
set -e

case "$PROOF_SIDE" in
  base)
    [[ "$validate_output" == *"doctor --fix"* ]] || { echo "base config validate did not show the reported hint" >&2; exit 1; }
    [[ "$doctor_output" == *"doctor --fix"* ]] || { echo "base Doctor did not show the reported hint" >&2; exit 1; }
    ;;
  candidate)
    [[ "$validate_output" != *"doctor --fix"* ]] || { echo "candidate config validate still recommends doctor --fix" >&2; exit 1; }
    [[ "$doctor_output" != *"doctor --fix"* ]] || { echo "candidate Doctor still recommends doctor --fix" >&2; exit 1; }
    [[ "$gateway_output" == *"cannot repair JSON/JSON5 syntax errors"* ]] || { echo "candidate Gateway status did not explain the syntax-error limit" >&2; exit 1; }
    [[ "$gateway_output" == *".last-good"* && "$gateway_output" == *".bak"* ]] || { echo "candidate Gateway status did not name adjacent recovery copies" >&2; exit 1; }
    [[ "$fix_output" == *"openclaw.json.last-good"* && "$fix_output" == *"openclaw.json.bak"* ]] || { echo "candidate doctor --fix did not name adjacent recovery copies" >&2; exit 1; }
    ;;
esac

[[ "$validate_status" -ne 0 && "$gateway_status" -ne 0 && "$doctor_status" -eq 2 && "$fix_status" -eq 2 ]] || {
  echo "unexpected malformed-config command statuses: validate=$validate_status gateway=$gateway_status doctor=$doctor_status fix=$fix_status" >&2
  exit 1
}
# Doctor --fix ran above; the malformed source must remain unchanged.
after_fix=$(sha256sum "$config" | cut -d ' ' -f 1)
[[ "$before_fix" == "$after_fix" ]] || { echo "Doctor modified the malformed config" >&2; exit 1; }

cp "$config.last-good" "$config"
set +e
restored_output=$(run_cli config validate 2>&1)
restored_status=$?
set -e
[[ "$restored_status" -eq 0 ]] || { echo "restored last-good config did not validate" >&2; exit 1; }
[[ "$restored_output" == *"Config valid"* ]] || { echo "restored config validation omitted success" >&2; exit 1; }

format_files=()
for path in \
  src/cli/config-recovery-hints.ts \
  src/cli/config-recovery-hints.test.ts \
  src/commands/doctor-engine-selection.ts \
  src/commands/doctor-config-preflight-legacy-config.ts \
  src/cli/database-engine-selection.test.ts; do
  if git cat-file -e "HEAD:$path" 2>/dev/null; then
    format_files+=("$path")
  fi
done
pnpm exec prettier --check "${format_files[@]}"

echo "proof-side=$PROOF_SIDE"
echo "config-validate-exit=$validate_status; gateway-status-exit=$gateway_status; doctor-exit=$doctor_status; doctor-fix-exit=$fix_status"
echo "doctor-fix-left-malformed-config-unchanged=true"
echo "restored-last-good-config-validate-exit=$restored_status"
echo "format-check=passed (${#format_files[@]} files present on this side)"
