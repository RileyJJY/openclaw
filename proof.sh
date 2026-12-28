#!/usr/bin/env bash
set -euo pipefail

case "${PROOF_SIDE:-}" in
  base|candidate) ;;
  *) echo "PROOF_SIDE must be base or candidate" >&2; exit 2 ;;
esac

proof_source="$(mktemp "$PWD/.minimax-usage-proof.XXXXXX.ts")"
trap 'rm -f "$proof_source"' EXIT
cat > "$proof_source" <<'TS'
import assert from "node:assert/strict";
import { fetchMinimaxUsage } from "./src/infra/provider-usage.fetch.minimax.js";

const start = 1_774_180_800_000;
const end = start + 4 * 3_600_000;
const response = {
  base_resp: { status_code: 0, status_msg: "success" },
  data: {
    model_remains: [
      {
        model_name: "general",
        start_time: start,
        end_time: end,
        current_interval_used_percent: "4%",
        current_interval_total_percent: "100%",
        current_interval_status: 1,
        current_weekly_used_percent: "0%",
        current_weekly_total_percent: "100%",
        current_weekly_status: 3,
        weekly_end_time: end,
      },
    ],
  },
};

let endpoint = "";
const fetchFn: typeof fetch = async (input) => {
  endpoint = String(input);
  return new Response(JSON.stringify(response), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
};
const snapshot = await fetchMinimaxUsage("public-proof-key", 5_000, fetchFn, {
  baseUrl: "https://api.minimax.io/anthropic",
});

if (process.env.PROOF_SIDE === "base") {
  assert.equal(endpoint, "https://api.minimax.io/v1/token_plan/remains");
  assert.equal(snapshot.error, "Unsupported response shape");
  assert.deepEqual(snapshot.windows, []);
} else {
  assert.equal(endpoint, "https://api.minimax.io/backend/account/token_plan/remains_percent");
  assert.deepEqual(snapshot.windows, [{ label: "4h", usedPercent: 4, resetAt: end }]);
  assert.equal(snapshot.plan, "Coding Plan · general");
}

const negativeControl = await fetchMinimaxUsage(
  "public-proof-key",
  5_000,
  async () => new Response(JSON.stringify({ data: { foo: "bar" } }), { status: 200 }),
  { baseUrl: "https://api.minimax.io/anthropic" },
);
assert.equal(negativeControl.error, "Unsupported response shape");
assert.deepEqual(negativeControl.windows, []);
console.log(JSON.stringify({ side: process.env.PROOF_SIDE, endpoint, windows: snapshot.windows, negativeControl: "unsupported response rejected" }));
TS

pnpm exec tsx "$proof_source"
