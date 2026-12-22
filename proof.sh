#!/usr/bin/env bash
set -euo pipefail

proof_test="src/commands/doctor-device-pairing-event-proof.test.ts"
log_file="$(mktemp)"
cleanup() {
  rm -f "$proof_test" "$log_file"
}
trap cleanup EXIT
test ! -e "$proof_test"

cat > "$proof_test" <<'TEST'
import path from "node:path";
import { expect, it, vi } from "vitest";
import { approveDevicePairing } from "../infra/device-pairing-approval.js";
import { runClientCredentialOperation } from "../infra/client-credential-store.js";
import { loadOrCreateDeviceIdentity, publicKeyRawBase64UrlFromPem } from "../infra/device-identity.js";
import { requestDevicePairing } from "../infra/device-pairing.js";
import { storeDeviceAuthToken } from "../infra/device-auth-store.js";
import { closeOpenClawStateDatabaseByPathAsync } from "../state/openclaw-state-db.js";
import { withEnvAsync } from "../test-utils/env.js";
import { withTempDir } from "../test-utils/temp-dir.js";
import { collectDevicePairingHealthFindings } from "./doctor-device-pairing.js";

it("matches a claimed v2 operator token and retains the unapproved-role warning", async () => {
  await withTempDir("openclaw-doctor-v2-proof-", async (stateDir) => {
    await withEnvAsync({ OPENCLAW_STATE_DIR: stateDir, OPENCLAW_TEST_FAST: "1" }, async () => {
      const identity = loadOrCreateDeviceIdentity();
      const publicKey = publicKeyRawBase64UrlFromPem(identity.publicKeyPem);
      const pairing = await requestDevicePairing({
        deviceId: identity.deviceId,
        publicKey,
        role: "operator",
        scopes: ["operator.read"],
        clientId: "control-ui",
        clientMode: "webchat",
        displayName: "Proof device",
      });
      await approveDevicePairing(pairing.request.requestId, { callerScopes: ["operator.read"] });

      const now = vi.spyOn(Date, "now").mockReturnValue(Date.now() + 1_000);
      try {
        await storeDeviceAuthToken({
          deviceId: identity.deviceId,
          role: "operator",
          token: "local-operator-token",
          scopes: ["operator.read"],
        });
      } finally {
        now.mockRestore();
      }
      expect(runClientCredentialOperation(process.env, {
        kind: "native.token.claim",
        device_id: identity.deviceId,
        role: "operator",
        gateway: "local",
      })).toEqual({ kind: "changed", changed: true });
      await storeDeviceAuthToken({
        deviceId: identity.deviceId,
        role: "node",
        token: "unapproved-node-token",
        scopes: [],
      });

      try {
        const findings = await collectDevicePairingHealthFindings({ cfg: { gateway: { mode: "local" } } });
        expect(findings).toEqual([
          expect.objectContaining({
            requirement: "local-role-no-longer-approved",
            target: `${identity.deviceId}:node`,
          }),
        ]);
      } finally {
        await closeOpenClawStateDatabaseByPathAsync(path.join(stateDir, "state", "openclaw.sqlite"));
      }
    });
  });
});
TEST

set +e
pnpm exec vitest run "$proof_test" --maxWorkers=1 >"$log_file" 2>&1
status=$?
set -e

if [[ "${PROOF_SIDE:-}" == "base" ]]; then
  if [[ "$status" -eq 0 || "$(<"$log_file")" != *"v2."* ]]; then
    tail -n 20 "$log_file"
    echo "Expected the pinned base to expose the encoded-role warning." >&2
    exit 1
  fi
  echo "Pinned base reproduces the v2 encoded-role warning; the unchanged node control is also checked."
elif [[ "${PROOF_SIDE:-}" == "candidate" ]]; then
  if [[ "$status" -ne 0 ]]; then
    tail -n 20 "$log_file"
    exit "$status"
  fi
  echo "Candidate matches the v2 operator token and preserves the unapproved-node warning control."
else
  echo "PROOF_SIDE must be base or candidate." >&2
  exit 1
fi
