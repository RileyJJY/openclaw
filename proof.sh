#!/usr/bin/env bash
set -euo pipefail

if [[ "${PROOF_SIDE:-}" != "base" && "${PROOF_SIDE:-}" != "candidate" ]]; then
  echo "PROOF_SIDE must be base or candidate" >&2
  exit 1
fi

proof_file=".public-stream-context-proof.$$.ts"
trap 'rm -f "$proof_file"' EXIT
cat > "$proof_file" <<'TS'
import assert from "node:assert/strict";
import { isOperatorAuthorityUnavailable } from "./src/infra/operator-authority-error.ts";
import { prepareCronStreamSourceAuthority } from "./src/gateway/cron-stream-source-authority.ts";
import type { CronStoredJob } from "./src/cron/types.ts";

const side = process.env.PROOF_SIDE;
if (side !== "base" && side !== "candidate") {
  throw new Error("PROOF_SIDE must be base or candidate");
}

async function start(streamOperatorSource: unknown) {
  let revoked = 0;
  let error: unknown;
  let result: unknown;
  try {
    result = await prepareCronStreamSourceAuthority({
      job: {
        id: "proof-stream",
        streamSandbox: undefined,
        streamOperatorSource,
      } as unknown as CronStoredJob,
      scheduleKey: "proof-schedule",
      sourceIdentity: "proof-source",
      resolveGatewayContext: () => undefined,
      assertCurrent() {},
      revoked() {
        revoked += 1;
      },
    });
  } catch (caught) {
    error = caught;
  }
  return { error, result, revoked };
}

const missingContext = await start({ kind: "gateway", snapshot: {} });
const retryable = isOperatorAuthorityUnavailable(missingContext.error);
if (side === "base") {
  assert.equal(retryable, false, "base should expose the current non-retryable revoke behavior");
  assert.equal(missingContext.revoked, 1);
  assert.equal(missingContext.result, undefined);
} else {
  assert.equal(retryable, true, "candidate should return the existing retryable unavailable error");
  assert.equal(missingContext.revoked, 0);
  assert.equal(missingContext.result, undefined);
}

const missingSource = await start(undefined);
assert.equal(isOperatorAuthorityUnavailable(missingSource.error), false);
assert.equal(missingSource.revoked, 1, "missing saved source remains a revocation");
assert.equal(missingSource.result, undefined);

console.log(`side=${side} missing-context-retryable=${retryable} missing-context-revoked=${missingContext.revoked}`);
console.log(`side=${side} missing-source-retryable=false missing-source-revoked=${missingSource.revoked}`);
TS

pnpm exec tsx "$proof_file"
