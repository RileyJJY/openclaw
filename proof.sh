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

if [[ "$PROOF_SIDE" == candidate ]]; then
  test -z "$(printenv GH_TOKEN || true)$(printenv GITHUB_TOKEN || true)$(printenv SSH_AUTH_SOCK || true)"
  test ! -e /var/run/docker.sock
  work="$(mktemp -d /work/published-npm-update-proof.XXXXXX)"
  trap 'rm -rf "$work"' EXIT
  npm_prefix="$work/npm"
  state_dir="$work/state"
  mkdir -p "$work/home" "$work/package" "$state_dir"
  export HOME="$work/home"
  export OPENCLAW_STATE_DIR="$state_dir"
  export OPENCLAW_CONFIG_PATH="$state_dir/openclaw.json"
  export npm_config_prefix="$npm_prefix"
  export NPM_CONFIG_PREFIX="$npm_prefix"
  export npm_config_cache="$work/npm-cache"
  export NPM_CONFIG_CACHE="$work/npm-cache"
  export OPENCLAW_NO_ONBOARD=1
  export OPENCLAW_NO_PROMPT=1
  export OPENCLAW_SKIP_PROVIDERS=1
  export OPENCLAW_SKIP_CHANNELS=1
  export OPENCLAW_DISABLE_BONJOUR=1
  export GATEWAY_AUTH_TOKEN_REF=upgrade-survivor-token
  export PATH="$npm_prefix/bin:$PATH"
  node - "$OPENCLAW_CONFIG_PATH" <<'NODE'
  const fs = require("node:fs");
  const config = {
    gateway: {
      mode: "local",
      port: 18789,
      bind: "loopback",
      reload: { mode: "off" },
      auth: {
        mode: "token",
        token: { source: "env", provider: "default", id: "GATEWAY_AUTH_TOKEN_REF" },
      },
    },
  };
  fs.writeFileSync(process.argv[2], JSON.stringify(config) + "\n", { mode: 0o600 });
NODE

  candidate_version="$(node -p 'require("./package.json").version')"
  baseline_version="$(npm view openclaw@latest version --silent)"
  node - "$baseline_version" <<'NODE'
  const assert = require("node:assert/strict");
  const value = process.argv[2];
  assert(/^\d{4}\.\d{1,2}\.\d+$/u.test(value), "npm latest did not resolve to a stable OpenClaw version");
  const parts = value.split(".").map(Number);
  assert(
    parts[0] > 2026 || (parts[0] === 2026 && (parts[1] > 12 || (parts[1] === 12 && parts[2] >= 13))),
    "published baseline is older than v2026.12.13",
  );
NODE

  OPENCLAW_RUN_NODE_SKIP_DTS_BUILD=0 pnpm build >"$work/build.log" 2>&1 || {
    tail -n 120 "$work/build.log"
    exit 1
  }
  node scripts/package-openclaw-for-docker.mjs --skip-build --allow-unreleased-changelog \
    --output-dir "$work/package" --output-name openclaw-candidate.tgz \
    >"$work/package.log" 2>&1 || {
      tail -n 120 "$work/package.log"
      exit 1
    }
  candidate_tarball="$work/package/openclaw-candidate.tgz"
  test -s "$candidate_tarball"
  npm install --global --prefix "$npm_prefix" "openclaw@$baseline_version" \
    --no-fund --no-audit >"$work/baseline-install.log" 2>&1 || {
      tail -n 120 "$work/baseline-install.log"
      exit 1
    }
  node --input-type=module - "$candidate_tarball" "$baseline_version" "$candidate_version" <<'NODE'
  import assert from "node:assert/strict";
  import { spawn, spawnSync } from "node:child_process";
  import path from "node:path";
  import { DatabaseSync } from "node:sqlite";
  const [tarball, baselineVersion, candidateVersion] = process.argv.slice(2);
  const env = { ...process.env };
  const command = (args, expectedStatus = 0) => {
    const result = spawnSync("openclaw", args, {
      encoding: "utf8",
      env: { ...env, ...(args[0] === "update" && args[1] === "--tag" && args[2]?.startsWith("file:")
        ? { OPENCLAW_UPDATE_PACKAGE_SPEC: "file:" + tarball }
        : {}) },
      maxBuffer: 4 * 1024 * 1024,
      timeout: 900_000,
    });
    assert.equal(result.error, undefined, "could not run openclaw " + args.join(" "));
    assert.equal(result.status, expectedStatus, "openclaw " + args.join(" ") + " exited unexpectedly");
    return { exitCode: result.status, stdout: result.stdout, stderr: result.stderr };
  };
  const upgraded = command([
    "update", "--tag", "file:" + tarball, "--yes", "--json", "--no-restart",
  ]);
  const upgradeResult = JSON.parse(upgraded.stdout);
  assert(["ok", "running"].includes(upgradeResult.status), "the installed CLI rejected the candidate package");
  const stateDir = process.env.OPENCLAW_STATE_DIR;
  assert(stateDir, "isolated state directory was not configured");
  const historyDb = new DatabaseSync(path.join(stateDir, "state/openclaw.sqlite"), { readOnly: true });
  const readRuns = () => historyDb.prepare(`
    SELECT run_id, created_at_ms, trigger, phase, status, reason,
           target_json, before_json, after_json, steps_json
    FROM update_runs ORDER BY created_at_ms DESC, run_id DESC
  `).all().map((row) => ({
    runId: row.run_id,
    createdAtMs: Number(row.created_at_ms),
    trigger: row.trigger,
    phase: row.phase,
    status: row.status,
    reason: row.reason,
    target: JSON.parse(row.target_json),
    before: JSON.parse(row.before_json),
    after: JSON.parse(row.after_json),
    steps: JSON.parse(row.steps_json),
  }));
  const waitForUpgrade = async () => {
    const deadline = Date.now() + 10 * 60_000;
    let latest;
    while (Date.now() < deadline) {
      latest = readRuns().find((run) =>
        run.trigger === "cli" && run.before.version === baselineVersion,
      );
      if (latest?.status === "succeeded" && latest.after.version === candidateVersion) {
        return latest;
      }
      if (latest?.status === "failed") {
        throw new Error("installed package upgrade failed: " + (latest.reason ?? "unknown reason"));
      }
      await new Promise((resolve) => setTimeout(resolve, 1_000));
    }
    throw new Error("installed package upgrade did not settle; status=" + (latest?.status ?? "missing"));
  };

  const gateway = spawn("openclaw", [
    "gateway", "--port", "18789", "--bind", "loopback", "--allow-unconfigured",
  ], { env, stdio: "ignore" });
  const waitForGateway = async () => {
    const deadline = Date.now() + 60_000;
    while (Date.now() < deadline) {
      if (gateway.exitCode !== null) throw new Error("candidate Gateway exited with " + gateway.exitCode);
      try {
        const response = await fetch("http://127.0.0.1:18789/healthz", {
          signal: AbortSignal.timeout(1_000),
        });
        if (response.ok) return;
      } catch {}
      await new Promise((resolve) => setTimeout(resolve, 500));
    }
    throw new Error("candidate Gateway did not become healthy");
  };
  try {
    await waitForGateway();
    const baselineRun = await waitForUpgrade();
    const refusal = command(["update", "--tag", "main", "--dry-run"], 1);
    assert.match(refusal.stdout + "\n" + refusal.stderr, /openclaw update --channel dev/u);
    const jsonStatus = command(["update", "status", "--json"]);
    const textStatus = command(["update", "status"]);
    const generalStatus = command(["status"]);
    const displayed = JSON.parse(jsonStatus.stdout);
    assert.equal(displayed.runStatusError, undefined);
    assert.equal(displayed.activeRun, undefined);
    assert.equal(displayed.lastRun?.runId, baselineRun.runId);
    assert.equal(displayed.lastRun?.status, "succeeded");
    const runs = readRuns();
    const preview = runs.find((entry) =>
      entry.reason === "unsupported-package-target" &&
      entry.createdAtMs > baselineRun.createdAtMs &&
      entry.target.tag === "main",
    );
    assert(preview, "the refused preview was not retained in installed update history");
    assert.equal(preview.status, "skipped");
    assert.equal(preview.trigger, "cli");
    assert.equal(preview.phase, "finished");
    assert.equal(preview.target.tag, "main");
    const failedStepCount = preview.steps.filter((step) => step.status === "failed").length;
    const syntheticFailureStep = preview.steps.some((step) =>
      step.step === "unsupported-package-target" ||
      step.failureFacts?.some((fact) => fact.code === "unsupported-package-target"),
    );
    assert.equal(failedStepCount, 0, "the refused preview must not record failed steps");
    assert.equal(syntheticFailureStep, false, "the refused preview must not record a synthetic failure step");
    assert.notEqual(preview.runId, displayed.lastRun.runId);
    console.log(JSON.stringify({
      side: "candidate",
      publishedBaseline: baselineVersion,
      candidate: candidateVersion,
      installedUpgrade: {
        status: baselineRun.status,
        from: baselineRun.before.version,
        to: baselineRun.after.version,
      },
      commands: [
        { command: "openclaw update --tag main --dry-run", exitCode: refusal.exitCode },
        { command: "openclaw update status --json", exitCode: jsonStatus.exitCode },
        { command: "openclaw update status", exitCode: textStatus.exitCode },
        { command: "openclaw status", exitCode: generalStatus.exitCode },
      ],
      selectedLastRun: {
        status: displayed.lastRun.status,
        reason: displayed.lastRun.reason ?? null,
        remainsPriorUpgrade: displayed.lastRun.runId === baselineRun.runId,
      },
      retainedPreview: {
        status: preview.status,
        reason: preview.reason,
        steps: preview.steps.length,
        failedSteps: failedStepCount,
        syntheticFailureStep,
      },
    }));
  } finally {
    if (gateway.exitCode === null) {
      const exited = new Promise((resolve) => gateway.once("exit", resolve));
      gateway.kill("SIGTERM");
      await Promise.race([exited, new Promise((resolve) => setTimeout(resolve, 5_000))]);
      if (gateway.exitCode === null) gateway.kill("SIGKILL");
    }
  }
NODE
fi
