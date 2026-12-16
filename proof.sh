#!/usr/bin/env bash
set -euo pipefail

repo_root=$(pwd -P)
validation_base=${VALIDATION_BASE:-}
candidate_head=${CANDIDATE_HEAD:-}
proof_side=${PROOF_SIDE:-}
if [[ -f /inputs.json ]]; then
  validation_base=${validation_base:-$(node -p 'require("/inputs.json").base')}
  candidate_head=${candidate_head:-$(node -p 'require("/inputs.json").head')}
fi
validation_base=${validation_base:?Set VALIDATION_BASE or run through public validation}
candidate_head=${candidate_head:?Set CANDIDATE_HEAD or run through public validation}
test_file=src/agents/bash-tools.exec-gateway-approval.e2e.test.ts
actual_head=$(git rev-parse HEAD)
case "$proof_side" in
  base) expected_head=$validation_base ;;
  candidate) expected_head=$candidate_head ;;
  *) echo "PROOF_SIDE must be base or candidate" >&2; exit 2 ;;
esac
test "$actual_head" = "$expected_head"
test -z "$(git status --porcelain)"

proof_root=$(mktemp -d)
restore_test=0
cleanup() {
  local status=$?
  if [[ "$restore_test" = 1 ]]; then
    cp "$proof_root/original-test.ts" "$repo_root/$test_file" || status=1
  fi
  rm -rf -- "$proof_root"
  return "$status"
}
trap cleanup EXIT

if [[ "$proof_side" = base ]]; then
  git show "$candidate_head:$test_file" > "$proof_root/candidate-test.ts"
  cp "$repo_root/$test_file" "$proof_root/original-test.ts"
  restore_test=1
  cp "$proof_root/candidate-test.ts" "$repo_root/$test_file"
fi

log_file=$proof_root/vitest.log
PROOF_SIDE="$proof_side" PROOF_HEAD_SHA="$actual_head" \
  node scripts/run-vitest.mjs run "$test_file" --maxWorkers=1 \
    --testNamePattern 'recaptures stale admission and launches a real command through Gateway' \
    > "$log_file" 2>&1
cat "$log_file"
if [[ "$proof_side" = base ]]; then
  grep -Fq '"side":"base"' "$log_file"
  grep -Fq '"admissionRecaptured":false' "$log_file"
  grep -Fq '"delegationSucceeded":false' "$log_file"
  grep -Fq '"commandLaunched":false' "$log_file"
else
  grep -Fq '"side":"candidate"' "$log_file"
  grep -Fq '"admissionRecaptured":true' "$log_file"
  grep -Fq '"delegationSucceeded":true' "$log_file"
  grep -Fq '"commandOutput":"PR203858_GATEWAY_EXEC_LAUNCHED"' "$log_file"
fi
printf 'PR203858_GATEWAY_BEHAVIOR_PROOF side=%s sha=%s\n' "$proof_side" "$actual_head"
