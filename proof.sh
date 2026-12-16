#!/usr/bin/env bash
set -euo pipefail
: "${PROOF_SIDE:?PROOF_SIDE must be base or candidate}"
node --import tsx --input-type=module <<'JS'
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import path from "node:path";
const fromRepo = (modulePath) => import(new URL(modulePath, `file://${process.cwd()}/`));
const [{ createOpenClawTestState }, ledger, reader, targetModule, reportModule, runtime, failures] = await Promise.all([
  fromRepo("src/test-utils/openclaw-test-state.ts"),
  fromRepo("src/infra/update-run-ledger.ts"),
  fromRepo("src/infra/update-run-reader.ts"),
  fromRepo("src/cli/update-cli/update-command-target.ts"),
  fromRepo("src/cli/update-cli/update-command-admission-report.ts"),
  fromRepo("src/runtime.ts"),
  fromRepo("src/cli/update-cli/update-command-result.ts"),
]);
const state = await createOpenClawTestState({ layout: "state-only" });
const env = state.env;
const originalWriteJson = runtime.defaultRuntime.writeJson;
const originalError = runtime.defaultRuntime.error;
runtime.defaultRuntime.writeJson = () => {};
runtime.defaultRuntime.error = () => {};
const createRun = () => ({ runId: ledger.createUpdateRun({ trigger: "cli" }, { env }).runId, env });
const createCompletedRun = () => {
  const run = ledger.createUpdateRun({ trigger: "cli" }, { env });
  ledger.finishUpdateRun(run.runId, { status: "succeeded" }, { env });
  return run;
};
const refusedTarget = async () => {
  const run = createRun();
  const prepared = {
    startedAt: Date.now(),
    postCoreUpdateResume: false,
    postCoreUpdateChannel: undefined,
    timeoutMs: 1000,
    shouldRestart: false,
    requestedChannel: null,
    devTarget: undefined,
    controlPlaneUpdateSentinelMeta: null,
    discoveredRoot: state.root,
    installKind: "package",
    servicePlan: undefined,
    pkgOwnership: { assertUnowned: async () => {}, assertEntryUnowned: async () => {} },
  };
  const error = await targetModule.resolveUpdateCommandTarget(
    { json: true, dryRun: true, tag: "main", run },
    { triageTarget: { root: state.root, env } },
    undefined,
    prepared,
    { enter: async () => ({ assertCurrent: () => {} }) },
    1000,
  ).catch((cause) => cause);
  assert(error instanceof failures.UpdateCommandFailure, "target refusal must remain a failed CLI request");
  const stored = ledger.getUpdateRun(run.runId, { env });
  assert.equal(stored?.reason, "unsupported-package-target", "actual package-target refusal reason");
  return { stored, exitCode: error.exitCode };
};
const recordMissingToolControl = async () => {
  const run = createRun();
  const error = await reportModule.reportPreMutationUpdateResult({
    root: state.root,
    mode: "npm",
    installKind: "package",
    before: { version: "2026.12.15-beta.2" },
    opts: { json: true, dryRun: true, run },
    controlPlaneUpdateSentinelMeta: null,
    reason: "missing-tool",
    message: "Required update tool is missing.",
  }).catch((cause) => cause);
  assert(error instanceof failures.UpdateCommandFailure, "missing-tool remains a failed request");
  return ledger.getUpdateRun(run.runId, { env });
};
try {
  await fs.writeFile(path.join(state.root, "package.json"), JSON.stringify({ name: "openclaw", version: "2026.12.15-beta.2" }));
  const completed = createCompletedRun();
  const { stored: refused, exitCode } = await refusedTarget();
  const afterRefusal = await reader.getUpdateRunHistoryStatusAsync({ env });
  const expectedRefusalStatus = process.env.PROOF_SIDE === "base" ? "failed" : "skipped";
  assert.equal(refused?.status, expectedRefusalStatus, "stored refused-preview status");
  const expectedLastRun = process.env.PROOF_SIDE === "base" ? refused?.runId : completed.runId;
  assert.equal(afterRefusal.lastRun?.runId, expectedLastRun, "lastRun after actual package-target refusal");
  const missingTool = await recordMissingToolControl();
  const afterControl = await reader.getUpdateRunHistoryStatusAsync({ env });
  assert.equal(missingTool?.status, "failed", "real pre-start failure remains failed");
  assert.equal(afterControl.lastRun?.runId, missingTool?.runId, "negative control remains lastRun");
  console.log(JSON.stringify({
    side: process.env.PROOF_SIDE,
    refusalExitCode: exitCode,
    refusedPreview: { status: refused?.status, reason: refused?.reason },
    lastRunAfterPreview: { status: afterRefusal.lastRun?.status, reason: afterRefusal.lastRun?.reason },
    negativeControl: { status: missingTool?.status, reason: missingTool?.reason },
    lastRunAfterControl: { status: afterControl.lastRun?.status, reason: afterControl.lastRun?.reason },
  }));
} finally {
  runtime.defaultRuntime.writeJson = originalWriteJson;
  runtime.defaultRuntime.error = originalError;
  await state.cleanup();
}
JS
