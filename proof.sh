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
gateway_test=src/agents/bash-tools.exec-gateway-approval.e2e.test.ts
authority_test=src/gateway/server-methods/system-agent-approval-authority.test.ts
actual_head=$(git rev-parse HEAD)
case "$proof_side" in
  base) expected_head=$validation_base ;;
  candidate) expected_head=$candidate_head ;;
  *) echo "PROOF_SIDE must be base or candidate" >&2; exit 2 ;;
esac
test "$actual_head" = "$expected_head"
test -z "$(git status --porcelain)"

proof_root=$(mktemp -d)
restore_tests=0
cleanup() {
  local status=$?
  if [[ "$status" -ne 0 ]]; then
    for log_file in "$proof_root/gateway-vitest.log" "$proof_root/authority-vitest.log"; do
      if [[ -f "$log_file" ]]; then
        cat "$log_file" >&2
      fi
    done
  fi
  if [[ "$restore_tests" = 1 ]]; then
    cp "$proof_root/original-gateway-test.ts" "$repo_root/$gateway_test" || status=1
    cp "$proof_root/original-authority-test.ts" "$repo_root/$authority_test" || status=1
  fi
  rm -rf -- "$proof_root"
  return "$status"
}
trap cleanup EXIT

if [[ "$proof_side" = base ]]; then
  git show "$candidate_head:$gateway_test" > "$proof_root/candidate-gateway-test.ts"
  git show "$candidate_head:$authority_test" > "$proof_root/candidate-authority-test.ts"
  cp "$repo_root/$gateway_test" "$proof_root/original-gateway-test.ts"
  cp "$repo_root/$authority_test" "$proof_root/original-authority-test.ts"
  restore_tests=1
  cp "$proof_root/candidate-gateway-test.ts" "$repo_root/$gateway_test"
  cp "$proof_root/candidate-authority-test.ts" "$repo_root/$authority_test"
fi

gateway_log=$proof_root/gateway-vitest.log
PROOF_SIDE="$proof_side" PROOF_HEAD_SHA="$actual_head" \
  node scripts/run-vitest.mjs run "$gateway_test" --maxWorkers=1 \
    --testNamePattern 'recaptures stale admission and launches a real command through Gateway' \
    > "$gateway_log" 2>&1
cat "$gateway_log"
if [[ "$proof_side" = base ]]; then
  grep -Fq '"side":"base"' "$gateway_log"
  grep -Fq '"admissionRecaptured":false' "$gateway_log"
  grep -Fq '"delegationSucceeded":false' "$gateway_log"
  grep -Fq '"commandLaunched":false' "$gateway_log"
else
  grep -Fq '"side":"candidate"' "$gateway_log"
  grep -Fq '"admissionRecaptured":true' "$gateway_log"
  grep -Fq '"delegationSucceeded":true' "$gateway_log"
  grep -Fq '"commandOutput":"PR203858_GATEWAY_EXEC_LAUNCHED"' "$gateway_log"
fi

authority_log=$proof_root/authority-vitest.log
PROOF_SIDE="$proof_side" PROOF_HEAD_SHA="$actual_head" \
  node scripts/run-vitest.mjs run "$authority_test" --maxWorkers=1 --testTimeout=20000 \
    --testNamePattern 'recovers a stale approval read through the production proposal owner' \
    > "$authority_log" 2>&1
cat "$authority_log"
grep -Fq '"owner":"prepareDelegatedSystemAgentApproval"' "$authority_log"
grep -Fq '"staleAdmission":true' "$authority_log"
grep -Fq '"effectApplied":true' "$authority_log"
if [[ "$proof_side" = base ]]; then
  grep -Fq '"admissionInvalidated":true' "$authority_log"
  grep -Fq '"admissionRecaptured":false' "$authority_log"
  grep -Fq '"automatic":false' "$authority_log"
else
  grep -Fq '"admissionInvalidated":false' "$authority_log"
  grep -Fq '"admissionRecaptured":true' "$authority_log"
  grep -Fq '"automatic":true' "$authority_log"
fi
printf 'PR203858_BEHAVIOR_PROOF side=%s sha=%s\n' "$proof_side" "$actual_head"
