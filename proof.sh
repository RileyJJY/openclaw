#!/usr/bin/env bash
set -euo pipefail
node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import { mkdir, mkdtemp, rename, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const MAIN_SHA = "5e66e92f71f2cb22bbd0047cbf6ed1313e730e20";
const CANDIDATE_SHA = "5737ad06b09a902067dac4b6b011b103314d77c6";
const VALIDATION_BASE_SHA = "6d317a3074340f6091e42810010e251d055be8c2";
const CANDIDATE_REF = "sunlit/fix/issue-195819";
const TARGET_CONFIG_BYTES = 300 * 1024;
const BENCHMARK_MODEL_PRIMARY = "fixture/first";
const side = process.env.PROOF_SIDE;
const inputPath = "/inputs.json";
const input = JSON.parse(await (await import("node:fs/promises")).readFile(inputPath, "utf8"));
const TARGET_AGENTS = input.probeAgents ?? 470;
if (![16, 470].includes(TARGET_AGENTS)) {
  throw new Error("Public proof probeAgents must be 16 for a handoff smoke or 470 for full evidence");
}
const CONFIG_RELOAD_ACCEPTANCE_TIMEOUT_MS = TARGET_AGENTS === 16 ? 120_000 : 10 * 60_000;
if (input.countOnly !== undefined && typeof input.countOnly !== "boolean") {
  throw new Error("The public proof countOnly input must be a boolean when supplied");
}
const countOnly = input.countOnly === true;

if (!["base", "candidate"].includes(side)) {
  throw new Error("PROOF_SIDE must be base or candidate");
}
if (input.head !== CANDIDATE_SHA || input.base !== VALIDATION_BASE_SHA || input.mainSha !== MAIN_SHA) {
  throw new Error("Public plan does not match the pinned PR head, validation base, and comparison main");
}
if (process.env.GH_TOKEN || process.env.GITHUB_TOKEN || process.env.SSH_AUTH_SOCK) {
  throw new Error("The proof container unexpectedly received a credential-bearing environment");
}

const accountRepo = input.repository;
if (typeof accountRepo !== "string" || !/^[A-Za-z0-9_.-]+\/openclaw$/u.test(accountRepo)) {
  throw new Error("Unexpected public candidate repository in the validation manifest");
}
const upstreamUrl = "https://github.com/openclaw/openclaw.git";
const candidateUrl = "https://github.com/" + accountRepo + ".git";
const workRoot = "/work/vincent-config-fingerprint";
const gitRepo = path.join(workRoot, "objects.git");
const mainTree = path.join(workRoot, "main");
const candidateTree = path.join(workRoot, "candidate");
const storePath = "/work/store";
const seededStateRoots = new Set();

function readCgroupText(name) {
  try { return readFileSync(path.join("/sys/fs/cgroup", name), "utf8").trim(); }
  catch { return null; }
}
function runnerMemorySnapshot() {
  return {
    memoryCurrent: readCgroupText("memory.current"),
    memoryMax: readCgroupText("memory.max"),
    memoryEvents: readCgroupText("memory.events"),
    hostTotalBytes: os.totalmem(),
    hostFreeBytes: os.freemem(),
    processConstrainedBytes: typeof process.constrainedMemory === "function" ? process.constrainedMemory() : null,
    processAvailableBytes: typeof process.availableMemory === "function" ? process.availableMemory() : null,
  };
}
const runnerMemoryAtStart = runnerMemorySnapshot();
let runnerMemoryPeakBytes = Number(runnerMemoryAtStart.memoryCurrent);
const runnerMemoryMonitor = setInterval(() => {
  const current = Number(readCgroupText("memory.current"));
  if (Number.isFinite(current)) runnerMemoryPeakBytes = Math.max(runnerMemoryPeakBytes, current);
}, 5_000);
runnerMemoryMonitor.unref();
console.log("VINCENT_RUNNER_MEMORY " + JSON.stringify({ phase: "start", ...runnerMemoryAtStart }));
process.on("exit", () => {
  clearInterval(runnerMemoryMonitor);
  console.log("VINCENT_RUNNER_MEMORY " + JSON.stringify({ phase: "exit", peakBytes: Number.isFinite(runnerMemoryPeakBytes) ? runnerMemoryPeakBytes : null, ...runnerMemorySnapshot() }));
});

await mkdir(workRoot, { recursive: true });
await mkdir(storePath, { recursive: true });
await mkdir("/work/home", { recursive: true });

const safeEnv = {
  PATH: process.env.PATH || "/work/bin:/usr/local/bin:/usr/bin:/bin",
  HOME: "/work/home",
  CI: "true",
  GIT_TERMINAL_PROMPT: "0",
};

function execute(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env || safeEnv,
    encoding: "utf8",
    timeout: options.timeoutMs || 120_000,
    maxBuffer: 16 * 1024 * 1024,
    stdio: options.stdio,
  });
  if (result.status !== 0) {
    const details = [result.error?.message, result.stderr, result.stdout, result.signal]
      .filter(Boolean)
      .join("\n") || "unknown error";
    throw new Error(command + " failed with status " + result.status + ": " + details.slice(-4000));
  }
  return String(result.stdout || "").trim();
}

function git(args, cwd) {
  return execute("git", args, { cwd, timeoutMs: 180_000 });
}

function remoteHead(url, ref) {
  const output = execute("git", ["ls-remote", "--heads", url, ref], { timeoutMs: 60_000 });
  return output.split(/\s+/u)[0] || "";
}

if (remoteHead(candidateUrl, CANDIDATE_REF) !== CANDIDATE_SHA) {
  throw new Error("The public PR head ref moved after the comparison SHA was pinned");
}

execute("git", ["init", "--bare", "-q", gitRepo]);
execute("git", [
  "--git-dir", gitRepo, "fetch", "--no-tags", "--depth=64", "--filter=blob:none",
  upstreamUrl, MAIN_SHA,
], { timeoutMs: 300_000 });
execute("git", ["--git-dir", gitRepo, "update-ref", "refs/remotes/upstream/pinned-main", "FETCH_HEAD"]);
execute("git", [
  "--git-dir", gitRepo, "fetch", "--no-tags", "--depth=64", "--filter=blob:none",
  candidateUrl, "refs/heads/" + CANDIDATE_REF + ":refs/remotes/candidate/pr",
], { timeoutMs: 300_000 });
assert.equal(execute("git", ["--git-dir", gitRepo, "rev-parse", "refs/remotes/upstream/pinned-main"]), MAIN_SHA);
assert.equal(execute("git", ["--git-dir", gitRepo, "rev-parse", "refs/remotes/candidate/pr"]), CANDIDATE_SHA);
execute("git", ["--git-dir", gitRepo, "worktree", "add", "--detach", mainTree, MAIN_SHA], { timeoutMs: 300_000 });
execute("git", ["--git-dir", gitRepo, "worktree", "add", "--detach", candidateTree, CANDIDATE_SHA], { timeoutMs: 300_000 });

const candidatePackage = JSON.parse(await (await import("node:fs/promises")).readFile(path.join(candidateTree, "package.json"), "utf8"));
const configWriterVersion = candidatePackage.version;
if (typeof configWriterVersion !== "string" || !configWriterVersion) {
  throw new Error("Pinned candidate package.json has no usable version for the config fixture");
}

for (const tree of [mainTree, candidateTree]) {
  execute("pnpm", ["install", "--frozen-lockfile", "--prefer-offline", "--store-dir", storePath], {
    cwd: tree,
    timeoutMs: 1_200_000,
    stdio: "ignore",
  });
}

function reservePort() {
  return new Promise((resolve, reject) => {
    const server = createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") {
        reject(new Error("Could not reserve a loopback port"));
        return;
      }
      const port = address.port;
      server.close((error) => (error ? reject(error) : resolve(port)));
    });
  });
}

function startProcess(command, args, cwd, env, timeoutMs = 120_000) {
  const child = spawn(command, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  const timer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
  child.stdout.on("data", (chunk) => {
    stdout = (stdout + chunk.toString()).slice(-(8 * 1024 * 1024));
  });
  child.stderr.on("data", (chunk) => {
    stderr = (stderr + chunk.toString()).slice(-300_000);
  });
  const done = new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("close", (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal, stdout, stderr });
    });
  });
  return { child, done };
}

function callGateway(repoRoot, env, port, method) {
  const args = [
    "--import", "tsx", "src/entry.ts", "gateway", "call", method,
    "--port", String(port), "--json",
  ];
  const { child, done } = startProcess(process.execPath, args, repoRoot, env, 90_000);
  return done.then(({ code, stderr, stdout }) => {
    if (code !== 0) {
      throw new Error(method + " failed with status " + code + ": " + (stderr || stdout).slice(-3000));
    }
    const response = parseGatewayJsonOutput(stdout, method);
    if (response.ok === false) {
      throw new Error(method + " returned an error: " + JSON.stringify(response.error));
    }
    return response;
  });
}

function parseGatewayJsonOutput(output, method) {
  const trimmed = String(output || "").trim();
  const matchesMethod = (value) => value && typeof value === "object" && (
    value.ok === false ||
    (method === "agents.list" && Array.isArray(value.agents)) ||
    (method === "sessions.list" && Array.isArray(value.sessions)) ||
    (method === "health" && typeof value.coreReady === "boolean")
  );
  try {
    const parsed = JSON.parse(trimmed);
    if (matchesMethod(parsed)) return parsed;
  } catch {
    // CLI startup or runtime notices can precede the JSON RPC payload.
  }
  for (let start = trimmed.indexOf("{"); start >= 0; start = trimmed.indexOf("{", start + 1)) {
    let depth = 0;
    let inString = false;
    let escaped = false;
    for (let index = start; index < trimmed.length; index += 1) {
      const character = trimmed[index];
      if (inString) {
        if (escaped) escaped = false;
        else if (character === "\\") escaped = true;
        else if (character === '"') inString = false;
        continue;
      }
      if (character === '"') inString = true;
      else if (character === "{") depth += 1;
      else if (character === "}") {
        depth -= 1;
        if (depth === 0) {
          try {
            const parsed = JSON.parse(trimmed.slice(start, index + 1));
            if (matchesMethod(parsed)) return parsed;
          } catch {
            break;
          }
        }
      }
    }
  }
  throw new Error(method + " returned non-JSON gateway output: " + JSON.stringify({
    prefix: trimmed.slice(0, 500),
    suffix: trimmed.slice(-1000),
  }));
}

assert.deepEqual(
  parseGatewayJsonOutput("Gateway notice before payload\n" + JSON.stringify({ ok: true, agents: [] }), "agents.list"),
  { ok: true, agents: [] },
  "Gateway CLI JSON parsing must tolerate a text notice before the complete RPC object",
);
assert.deepEqual(
  parseGatewayJsonOutput("Gateway notice before payload\n" + JSON.stringify({ ok: true, sessions: [] }), "sessions.list"),
  { ok: true, sessions: [] },
  "Gateway CLI JSON parsing must recognize a successful sessions.list response",
);
const largeGatewayResponse = {
  ok: true,
  agents: Array.from({ length: 470 }, (_, index) => ({
    id: "fleet-" + String(index).padStart(3, "0"),
    workspace: "/tmp/workspace/" + index,
    detail: "x".repeat(700),
  })),
};
const largeGatewayOutput = "Gateway notice before payload\n" + JSON.stringify(largeGatewayResponse) + " role=operator auth=none";
assert.ok(largeGatewayOutput.length > 300_000, "large fleet response must exceed the previous capture bound");
assert.equal(parseGatewayJsonOutput(largeGatewayOutput, "agents.list").agents.length, 470);

function createConfig(tempRoot, port, configWriterVersion) {
  const ids = ["default", ...Array.from({ length: TARGET_AGENTS - 1 }, (_, index) => "fleet-" + String(index).padStart(3, "0"))];
  const entries = Object.fromEntries(ids.map((id) => [id, {
    workspace: path.join(tempRoot, "workspace", id),
  }]));
  const config = {
    gateway: { mode: "local", bind: "loopback", port, auth: { mode: "none" } },
    agents: {
      ownership: "explicit",
      defaults: {
        workspace: path.join(tempRoot, "workspace"),
        timeoutSeconds: 600,
        systemAgent: { agentId: "default" },
        model: { primary: BENCHMARK_MODEL_PRIMARY },
        modelPolicy: { allow: ["fixture/first", "fixture/second"] },
        models: { "fixture/first": {}, "fixture/second": {} },
      },
      entries,
    },
    models: {
      providers: {
        fixture: {
          baseUrl: "http://127.0.0.1:1/v1",
          api: "openai-completions",
          apiKey: "synthetic",
          models: ["first", "second"].map((id) => ({
            id,
            name: id,
            reasoning: false,
            input: ["text"],
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
            contextWindow: 32768,
            maxTokens: 1024,
          })),
        },
      },
    },
    plugins: {
      enabled: false,
      allow: [],
      entries: { "benchmark-padding": { enabled: false, config: { payload: "" } } },
    },
    meta: { lastTouchedVersion: configWriterVersion },
  };
  const emptyBytes = Buffer.byteLength(JSON.stringify(config, null, 2));
  if (emptyBytes >= TARGET_CONFIG_BYTES) {
    throw new Error("The agent fixture alone exceeds the 300 KB target");
  }
  config.plugins.entries["benchmark-padding"].config.payload = "x".repeat(TARGET_CONFIG_BYTES - emptyBytes);
  const serialized = JSON.stringify(config, null, 2) + "\n";
  return { config, ids, configBytes: Buffer.byteLength(serialized), serialized };
}

async function prepareAgentDatabaseState(repoRoot, version, ids) {
  const stateRoot = path.join(workRoot, version, "state");
  if (seededStateRoots.has(version)) return stateRoot;
  await mkdir(stateRoot, { recursive: true });
  const home = path.join(workRoot, version, "home");
  await mkdir(home, { recursive: true });
  const moduleUrl = pathToFileURL(path.join(repoRoot, "src/state/openclaw-agent-db.ts")).href;
  const seed = [
    'const { openOpenClawAgentDatabase, closeOpenClawAgentDatabaseByPath } = await import(' + JSON.stringify(moduleUrl) + ');',
    'const ids = ' + JSON.stringify(ids) + ';',
    'for (const agentId of ids) {',
    '  const database = openOpenClawAgentDatabase({ agentId, env: process.env });',
    '  if (!closeOpenClawAgentDatabaseByPath(database.path, agentId)) throw new Error("Could not clean-close seeded agent database: " + agentId);',
    '}',
    'console.log("SEEDED_CLEAN_AGENT_DATABASES " + ids.length);',
  ].join("\n");
  const output = execute(process.execPath, ["--import", "tsx", "--input-type=module", "-e", seed], {
    cwd: repoRoot,
    env: {
      ...safeEnv,
      HOME: home,
      OPENCLAW_HOME: home,
      OPENCLAW_STATE_DIR: stateRoot,
    },
    timeoutMs: 1_200_000,
  });
  if (!output.includes("SEEDED_CLEAN_AGENT_DATABASES " + ids.length)) {
    throw new Error("OpenClaw did not confirm clean-close preparation for every agent database");
  }
  seededStateRoots.add(version);
  return stateRoot;
}

function expectedRows(tempRoot, ids) {
  return ids.map((id) => ({
    id,
    workspace: path.join(tempRoot, "workspace", id),
    model: BENCHMARK_MODEL_PRIMARY,
  })).sort((left, right) => left.id.localeCompare(right.id));
}

function projectRows(response) {
  if (!Array.isArray(response.agents)) {
    throw new Error("agents.list did not return an agents array");
  }
  return response.agents.map((agent) => ({
    id: agent.id,
    workspace: agent.workspace,
    model: agent.model?.primary ?? null,
  })).sort((left, right) => String(left.id).localeCompare(String(right.id)));
}

function assertFleet(response, expected, label) {
  const rows = projectRows(response);
  assert.equal(rows.length, TARGET_AGENTS, label + " returned the wrong agent count");
  assert.equal(new Set(rows.map((row) => row.id)).size, TARGET_AGENTS, label + " has duplicate IDs");
  assert.equal(new Set(rows.map((row) => row.workspace)).size, TARGET_AGENTS, label + " has duplicate workspaces");
  assert.deepEqual(rows, expected, label + " changed IDs, workspaces, or model selections");
  return rows;
}

async function waitForAgentFleet(gateway, repoRoot, env, port, expected, label) {
  const startedAt = performance.now();
  const deadline = Date.now() + 1_200_000;
  let last = null;
  while (Date.now() < deadline) {
    if (gateway.exitCode !== null) {
      throw new Error("Gateway exited before the complete agent fleet was queryable: " + gateway.logs.slice(-3000));
    }
    try {
      const response = await callGateway(repoRoot, env, port, "agents.list");
      const rows = projectRows(response);
      if (rows.length === TARGET_AGENTS) {
        assertFleet(response, expected, label + " readiness");
        return { rows, waitMs: performance.now() - startedAt };
      }
      last = "agents.list returned " + rows.length + " of " + TARGET_AGENTS + " configured agents";
    } catch (error) {
      last = String(error?.message || error);
    }
    await new Promise((resolve) => setTimeout(resolve, 2_000));
  }
  throw new Error("Timed out waiting for the full agent fleet to become queryable: " + last + " " + gateway.logs.slice(-3000));
}

const agentDatabaseActivityPattern = /(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}))(?:\s+\[state\/agent-admission\]\s+agent database startup preparation still running|\s+\[state\/agent-db\]\s+agent database clean-close receipt: ([^;\s\r\n]+);\s+agent=([^;\s\r\n]+))/u;

function recordAgentDatabaseActivityLine(activity, line) {
  const acceptedMatch = String(line || "").match(/config source revision (\d+) accepted \(file\)/u);
  if (acceptedMatch) activity.acceptedConfigRevisions.add(Number(acceptedMatch[1]));
  const startupMaintenanceMatch = String(line || "").match(
    /startup phase: post-ready\.startup-maintenance ([\d.]+)ms total=/u,
  );
  if (startupMaintenanceMatch) {
    activity.startupMaintenanceCompletedAt = Date.now();
    activity.startupMaintenanceDurationMs = Number(startupMaintenanceMatch[1]);
  }
  const match = String(line || "").match(agentDatabaseActivityPattern);
  if (!match) return;
  activity.latestActivityTimestamp = match[1];
  activity.latestActivitySignature = match[0];
  activity.lastActivityAt = Date.now();
  activity.parsedActivityCount += 1;
  if (match[2] === "clean" && match[3]) {
    activity.cleanCloseReceiptEventCount += 1;
    activity.cleanClosedAgentIds.add(match[3]);
  } else {
    activity.startupWarningCount += 1;
    activity.recentStartupWarnings.push(String(line).slice(0, 1_500));
    if (activity.recentStartupWarnings.length > 20) activity.recentStartupWarnings.shift();
  }
}

function createAgentDatabaseActivityTracker() {
  return {
    pendingByStream: { stdout: "", stderr: "" },
    cleanClosedAgentIds: new Set(),
    cleanCloseReceiptEventCount: 0,
    startupWarningCount: 0,
    recentStartupWarnings: [],
    startupMaintenanceCompletedAt: null,
    startupMaintenanceDurationMs: null,
    parsedActivityCount: 0,
    acceptedConfigRevisions: new Set(),
    latestActivityTimestamp: null,
    latestActivitySignature: null,
    lastActivityAt: null,
  };
}

function appendGatewayOutput(gateway, channel, chunk) {
  const text = chunk.toString();
  gateway.logs = (gateway.logs + text).slice(-300_000);
  const activity = gateway.agentDatabaseActivity;
  const lines = (activity.pendingByStream[channel] + text).split(/\r?\n/u);
  activity.pendingByStream[channel] = lines.pop() || "";
  for (const line of lines) recordAgentDatabaseActivityLine(activity, line);
}

function flushGatewayOutput(gateway, channel) {
  const activity = gateway.agentDatabaseActivity;
  const line = activity.pendingByStream[channel];
  if (line) recordAgentDatabaseActivityLine(activity, line);
  activity.pendingByStream[channel] = "";
}

function verifyAgentDatabaseActivityTracker() {
  const gateway = { logs: "", agentDatabaseActivity: createAgentDatabaseActivityTracker() };
  const firstReceipt = "2026-12-27T00:00:00.000Z [state/agent-db] agent database clean-close receipt: clean; agent=fleet-007";
  appendGatewayOutput(gateway, "stdout", Buffer.from(firstReceipt.slice(0, 37)));
  appendGatewayOutput(gateway, "stdout", Buffer.from(firstReceipt.slice(37) + "\n"));
  appendGatewayOutput(gateway, "stderr", Buffer.from("x".repeat(300_001) + "\n"));
  const agentIds = ["default", ...Array.from({ length: TARGET_AGENTS - 1 }, (_, index) => "fleet-" + String(index).padStart(3, "0"))];
  for (const id of agentIds) {
    if (id === "fleet-007") continue;
    appendGatewayOutput(gateway, "stdout", Buffer.from("2026-12-27T00:00:01.000Z [state/agent-db] agent database clean-close receipt: clean; agent=" + id + "\n"));
  }
  appendGatewayOutput(gateway, "stdout", Buffer.from("config source revision 1 accepted (file)\n"));
  appendGatewayOutput(gateway, "stderr", Buffer.from("2026-12-27T00:00:02.000Z [gateway] startup phase: post-ready.startup-maintenance 12.3ms total=456.7ms rssMb=12\n"));
  assert.equal(gateway.agentDatabaseActivity.startupMaintenanceDurationMs, 12.3, "startup maintenance completion must be retained");
  assert.ok(gateway.agentDatabaseActivity.startupMaintenanceCompletedAt !== null, "startup maintenance completion time must be retained");
  assert.equal(gateway.logs.length, 300_000, "Gateway diagnostic tail should remain bounded");
  assert.equal(gateway.agentDatabaseActivity.cleanClosedAgentIds.size, TARGET_AGENTS, "stream receipt tracking must retain all IDs after log-tail truncation");
  assert.equal(gateway.agentDatabaseActivity.cleanCloseReceiptEventCount, TARGET_AGENTS, "stream receipt tracking must count each clean close");
  assert.deepEqual([...gateway.agentDatabaseActivity.acceptedConfigRevisions], [1], "stream receipt tracking must retain accepted config revisions");
}

verifyAgentDatabaseActivityTracker();

async function waitForStableAgentDatabaseStartup(gateway, label, expectedAgentIds) {
  const startedAt = Date.now();
  const quietPeriodMs = 60_000;
  const deadline = startedAt + 1_800_000 + quietPeriodMs;
  let lastActivityAt = startedAt;
  let latestActivityTimestamp = null;
  let cleanClosedAgentIds = new Set();
  let missingCleanCloseAgentIds = [...expectedAgentIds];
  while (Date.now() < deadline) {
    if (gateway.exitCode !== null) {
      throw new Error(label + " Gateway exited before agent database startup settled: " + gateway.logs.slice(-3000));
    }
    const observation = gateway.agentDatabaseActivity;
    latestActivityTimestamp = observation.latestActivityTimestamp;
    cleanClosedAgentIds = observation.cleanClosedAgentIds;
    missingCleanCloseAgentIds = expectedAgentIds.filter((agentId) => !cleanClosedAgentIds.has(agentId));
    lastActivityAt = observation.lastActivityAt ?? startedAt;
    const startupMaintenanceCompletedAt = observation.startupMaintenanceCompletedAt;
    const quietSince = Math.max(lastActivityAt, startupMaintenanceCompletedAt ?? startedAt);
    const quietForMs = Date.now() - quietSince;
    if (
      missingCleanCloseAgentIds.length === 0 &&
      startupMaintenanceCompletedAt !== null &&
      quietForMs >= quietPeriodMs
    ) {
      return {
        quietPeriodMs,
        lastActivityTimestamp: latestActivityTimestamp,
        cleanCloseAgentCount: cleanClosedAgentIds.size,
        cleanCloseReceiptEventCount: observation.cleanCloseReceiptEventCount,
        startupWarningCount: observation.startupWarningCount,
        recentStartupWarnings: observation.recentStartupWarnings.slice(-10),
        startupMaintenanceDurationMs: observation.startupMaintenanceDurationMs,
        startupMaintenanceWaitMs: startupMaintenanceCompletedAt - startedAt,
        waitMs: Date.now() - startedAt,
      };
    }
    await new Promise((resolve) => setTimeout(resolve, 500));
  }
  throw new Error(
    label + " timed out waiting for all " + expectedAgentIds.length + " agent databases to clean-close and a " + quietPeriodMs + " ms quiet window: " +
    JSON.stringify({ lastActivityTimestamp: latestActivityTimestamp, cleanCloseAgentCount: cleanClosedAgentIds.size, cleanCloseReceiptEventCount: gateway.agentDatabaseActivity.cleanCloseReceiptEventCount, startupWarningCount: gateway.agentDatabaseActivity.startupWarningCount, recentStartupWarnings: gateway.agentDatabaseActivity.recentStartupWarnings.slice(-20), startupMaintenanceCompletedAt: gateway.agentDatabaseActivity.startupMaintenanceCompletedAt, startupMaintenanceDurationMs: gateway.agentDatabaseActivity.startupMaintenanceDurationMs, parsedActivityCount: gateway.agentDatabaseActivity.parsedActivityCount, logBufferChars: gateway.logs.length, missingCleanCloseAgentIds: missingCleanCloseAgentIds.slice(0, 20), gatewayLogs: gateway.logs.slice(-3000) }),
  );
}

async function writeConfig(configPath, config) {
  const nextPath = configPath + ".next";
  await writeFile(nextPath, JSON.stringify(config, null, 2) + "\n");
  await rename(nextPath, configPath);
}

async function waitForHealth(gateway, repoRoot, env, port) {
  const deadline = Date.now() + 1_200_000;
  let last = null;
  while (Date.now() < deadline) {
    if (gateway.exitCode !== null) {
      throw new Error("Gateway exited before ready: " + gateway.logs.slice(-3000));
    }
    try {
      const health = await callGateway(repoRoot, env, port, "health");
      last = {
        coreReady: health.coreReady,
        modelRuntimeDegraded: health.modelRuntime?.degraded,
        modelRuntimePendingAgents: Array.isArray(health.modelRuntime?.pendingAgents)
          ? health.modelRuntime.pendingAgents.length
          : null,
        modelRuntimeStage: health.modelRuntime?.stage ?? null,
        agentCount: Array.isArray(health.agents) ? health.agents.length : null,
      };
      if (
        health.coreReady === true &&
        health.modelRuntime?.degraded !== true &&
        (!Array.isArray(health.modelRuntime?.pendingAgents) || health.modelRuntime.pendingAgents.length === 0)
      ) {
        return health;
      }
    } catch {
      await new Promise((resolve) => setTimeout(resolve, 500));
      continue;
    }
    await new Promise((resolve) => setTimeout(resolve, 500));
  }
  throw new Error("Gateway health timed out: " + JSON.stringify(last) + " " + gateway.logs.slice(-3000));
}

async function connectInspector(port, tracker) {
  const deadline = Date.now() + 15_000;
  let url;
  while (Date.now() < deadline && !url) {
    try {
      const response = await fetch("http://127.0.0.1:" + port + "/json/list");
      if (response.ok) {
        const targets = await response.json();
        url = targets[0]?.webSocketDebuggerUrl;
      }
    } catch {
      // The loopback inspector may still be opening.
    }
    if (!url) await new Promise((resolve) => setTimeout(resolve, 100));
  }
  if (!url) throw new Error("Gateway inspector endpoint did not become ready");

  const socket = new WebSocket(url);
  await new Promise((resolve, reject) => {
    socket.addEventListener("open", resolve, { once: true });
    socket.addEventListener("error", () => reject(new Error("Gateway inspector websocket failed")), { once: true });
  });
  let nextId = 1;
  const pending = new Map();
  const parsedScripts = new Map();
  const activePauseHandlers = new Set();

  const command = (method, params = {}, timeoutMs = 30_000) => new Promise((resolve, reject) => {
    const id = nextId++;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error("Inspector command timed out: " + method));
    }, timeoutMs);
    pending.set(id, { resolve, reject, timer });
    socket.send(JSON.stringify({ id, method, params }));
  });

  socket.addEventListener("message", (event) => {
    const message = JSON.parse(String(event.data));
    if (message.id !== undefined) {
      const waiter = pending.get(message.id);
      if (!waiter) return;
      clearTimeout(waiter.timer);
      pending.delete(message.id);
      if (message.error) waiter.reject(new Error(message.error.message || "Inspector command failed"));
      else waiter.resolve(message.result);
      return;
    }
    if (message.method === "Debugger.scriptParsed") {
      parsedScripts.set(message.params.scriptId, message.params);
      return;
    }
    if (message.method === "Debugger.paused") {
      let task;
      task = handlePaused(message.params)
        .catch((error) => {
          tracker.errors.push(String(error?.stack || error));
          return command("Debugger.resume").catch(() => undefined);
        })
        .finally(() => activePauseHandlers.delete(task));
      activePauseHandlers.add(task);
    }
  });

  async function evaluateFrame(frame, expression) {
    const result = await command("Debugger.evaluateOnCallFrame", {
      callFrameId: frame.callFrameId,
      expression,
      returnByValue: true,
      silent: false,
    });
    if (result.exceptionDetails) {
      throw new Error("Debugger evaluation failed for " + expression + ": " + (result.exceptionDetails.text || "exception"));
    }
    return result.result?.value;
  }

  async function handlePaused(params) {
    const frames = params.callFrames || [];
    const top = frames[0];
    const purpose = tracker.breakpointPurpose.get(params.hitBreakpoints?.[0]);
    if (purpose) tracker.breakpointHits[purpose] = (tracker.breakpointHits[purpose] || 0) + 1;
    if (purpose === "reloadStart" && tracker.phase === "awaiting-reload-start") {
      tracker.handoffProbeExecuted = true;
      tracker.phase = tracker.countMode ? "probing-handoff" : "idle";
      tracker.reloadStartHits += 1;
      tracker.reloadStartCallerFrame = frames.slice(0, 14).map((item) => ({
        function: item.functionName,
        url: item.url,
        line: item.location?.lineNumber,
      }));
      tracker.events.push({ order: ++tracker.eventOrder, kind: "published-before-owner-replacement-handoff-read-start", route: "agents.list" });
      await command("Runtime.evaluate", {
        expression: "globalThis.__openclawBenchmarkCountWindow = " + (tracker.countMode ? "true" : "false") + "; globalThis.__openclawBenchmarkReloadStartArmed = false",
        returnByValue: true,
      });
      tracker.handoffReadStarted = true;
      tracker.handoffReadPromise = Promise.resolve(tracker.beginHandoffRead?.()).then(
        (value) => {
          tracker.handoffReadResult = {
            ok: value?.ok !== false,
            agentCount: Array.isArray(value?.agents) ? value.agents.length : null,
          };
          return value;
        },
        (error) => {
          tracker.handoffReadError = String(error?.stack || error);
          return undefined;
        },
      );
    } else if (purpose === "gatewayBatch" && !tracker.gatewayContextCaptured) {
      tracker.gatewayBatchHits += 1;
      const frame = frames.find((item) => item.functionName === "readPreparedServerMethodModelCatalogs") || top;
      const capture = await evaluateFrame(frame, "(() => { globalThis.__openclawBenchmarkSavedGatewayContext = context; globalThis.__openclawBenchmarkSavedAgentIds = agentIds; return { agentCount: agentIds.length, hasBatch: typeof context.readPreparedGatewayModelCatalogBatch === 'function' }; })()");
      tracker.gatewayContextCaptured = capture?.hasBatch === true;
      tracker.gatewayBatchAgentCount = capture?.agentCount ?? 0;
      tracker.gatewayCallerFrame = frames.slice(0, 12).map((item) => ({
        function: item.functionName,
        url: item.url,
        line: item.location?.lineNumber,
      }));
    } else if (purpose === "batchInternals" && !tracker.batchInternalsCaptured) {
      const frame = frames.find((item) => item.functionName === "readPreparedGatewayModelCatalogBatch") || top;
      const captured = await evaluateFrame(frame, "(() => { globalThis.__openclawBenchmarkLiveCatalogOwnerSnapshot = getPreparedModelCatalogOwnerSnapshot; globalThis.__openclawBenchmarkSyncCatalogBatch = (config, agentIds, options = {}) => withPreparedModelRuntimeReadBatch(() => withAgentRosterFactsBatch(config, () => agentIds.map((agentId) => { try { return { status: 'fulfilled', value: readPreparedGatewayModelCatalogSync(getPreparedModelCatalogOwnerSnapshot, config, { agentId, includeSessionRowPolicy: options.includeSessionRowPolicy }) }; } catch (reason) { return { status: 'rejected', reason }; } }))); globalThis.__openclawBenchmarkBatchInternalsCaptured = true; return true; })()");
      tracker.batchInternalsCaptured = captured === true;
      tracker.batchInternalsCallerFrame = frames.slice(0, 14).map((item) => ({
        function: item.functionName,
        url: item.url,
        line: item.location?.lineNumber,
      }));
    } else if (purpose === "fingerprint" && tracker.phase === "probing-handoff") {
      const frame = frames.find((item) => item.functionName === "modelRuntimeConfigFingerprint") || top;
      const objectId = await evaluateFrame(frame, "globalThis.__openclawBenchmarkObjectId(config)");
      const record = tracker.objects.get(objectId) || { objectId, newConfigIds: new Set(), fingerprintCalls: 0, hashCalls: 0, cacheHits: 0, serializations: 0, phases: {} };
      tracker.objects.set(objectId, record);
      record.fingerprintCalls += 1;
      tracker.events.push({ order: ++tracker.eventOrder, kind: "fingerprint", objectId });
      if (!tracker.fingerprintCallerFrame) {
        tracker.fingerprintCallerFrame = frames.slice(0, 12).map((item) => ({
          function: item.functionName,
          url: item.url,
          line: item.location?.lineNumber,
        }));
      }
    } else if (purpose === "hash" && (tracker.phase === "calibration" || tracker.phase === "probing-handoff")) {
      const frame = frames.find((item) => item.functionName === "hashRuntimeConfigValue") || top;
      const sample = await evaluateFrame(frame, "({ objectId: globalThis.__openclawBenchmarkObjectId(value), cacheHit: immutableConfigHashes.get(value) !== undefined, isProcessEnv: value === process.env, isPublishedConfig: value === globalThis.__openclawBenchmarkGetSnapshot(), isRuntimeConfig: value !== process.env && value !== null && typeof value === 'object' && Object.hasOwn(value, 'agents') && Object.hasOwn(value, 'models') })");
      if (tracker.phase === "calibration") {
        tracker.calibrationCalls += 1;
        if (!sample.cacheHit) tracker.calibrationMisses += 1;
      } else {
        const record = tracker.objects.get(sample.objectId) || { objectId: sample.objectId, valueKind: sample.isProcessEnv ? "process.env" : sample.isRuntimeConfig ? "runtime-config" : sample.isPublishedConfig ? "published-config" : "other", newConfigIds: new Set(), fingerprintCalls: 0, hashCalls: 0, cacheHits: 0, hashCacheMisses: 0, serializations: 0, phases: {} };
        tracker.objects.set(sample.objectId, record);
        record.hashCalls += 1;
        if (sample.cacheHit) record.cacheHits += 1;
        else {
          record.hashCacheMisses = (record.hashCacheMisses ?? 0) + 1;
          record.serializations += 1;
        }
        record.phases[tracker.phase] = (record.phases[tracker.phase] || 0) + 1;
        tracker.events.push({ order: ++tracker.eventOrder, kind: sample.cacheHit ? "hash-cache-hit" : "serialization", objectId: sample.objectId, cacheHit: sample.cacheHit });
        if (!tracker.serializationCallerFrame && !sample.cacheHit) {
          tracker.serializationCallerFrame = frames.slice(0, 12).map((item) => ({
            function: item.functionName,
            url: item.url,
            line: item.location?.lineNumber,
          }));
        }
        if (sample.isProcessEnv && !sample.cacheHit && !tracker.envSerializationCallerFrame) {
          tracker.envSerializationCallerFrame = frames.slice(0, 14).map((item) => ({
            function: item.functionName,
            url: item.url,
            line: item.location?.lineNumber,
          }));
        }
        if (sample.isRuntimeConfig && !sample.cacheHit && !tracker.runtimeConfigSerializationCallerFrame) {
          tracker.runtimeConfigSerializationCallerFrame = frames.slice(0, 16).map((item) => ({
            function: item.functionName,
            url: item.url,
            line: item.location?.lineNumber,
          }));
        }
      }
    } else if (purpose === "advance" && tracker.phase === "probing-handoff") {
      const frame = frames.find((item) => item.functionName === "advancePreparedModelRuntimeOwnerConfig") || top;
      const ids = await evaluateFrame(frame, "({ oldConfigId: globalThis.__openclawBenchmarkObjectId(owner.input.config), newConfigId: globalThis.__openclawBenchmarkObjectId(config) })");
      const record = tracker.objects.get(ids.oldConfigId) || { objectId: ids.oldConfigId, newConfigIds: new Set(), fingerprintCalls: 0, hashCalls: 0, cacheHits: 0, serializations: 0, phases: {} };
      record.newConfigIds.add(ids.newConfigId);
      tracker.objects.set(ids.oldConfigId, record);
      tracker.ownerAdvancesDuringHandoffWindow += 1;
      tracker.events.push({ order: ++tracker.eventOrder, kind: "owner-advance", oldConfigId: ids.oldConfigId });
      if (!tracker.ownerCallerFrame) {
        tracker.ownerCallerFrame = frames.slice(0, 12).map((item) => ({
          function: item.functionName,
          url: item.url,
          line: item.location?.lineNumber,
        }));
      }
    }
    await command("Debugger.resume");
  }

  return {
    command,
    async installBenchmarkBreakpoints(repoRoot, version) {
      await command("Runtime.enable");
      await command("Debugger.enable");
      await command("Runtime.evaluate", {
        expression: "globalThis.__openclawBenchmarkIds = new WeakMap(); globalThis.__openclawBenchmarkCountWindow = false; globalThis.__openclawBenchmarkReloadStartArmed = false; globalThis.__openclawBenchmarkReloadStarted = false; globalThis.__openclawBenchmarkNextId = 0; globalThis.__openclawBenchmarkObjectId = (value) => { let id = globalThis.__openclawBenchmarkIds.get(value); if (id === undefined) { id = ++globalThis.__openclawBenchmarkNextId; globalThis.__openclawBenchmarkIds.set(value, id); } return id; }; true",
        returnByValue: true,
      });
      const targets = [
        ["src/gateway/server-methods/optional-model-catalog.ts", "readPreparedServerMethodModelCatalogs", "gatewayBatch", "globalThis.__openclawBenchmarkSavedGatewayContext === undefined"],
        ["src/agents/prepared-model-runtime.owner.ts", "advancePreparedModelRuntimeOwnerConfig", "advance", "owner.input.config !== config"],
        ["src/agents/prepared-model-runtime.owner.ts", "modelRuntimeConfigFingerprint", "fingerprint", "config !== getRuntimeConfigSnapshot()"],
      ["src/config/runtime-snapshot-value-fact.ts", "hashRuntimeConfigValue", "hash", "globalThis.__openclawBenchmarkCountWindow === true"],
      ];
      for (const [relative, exportName, purpose, condition] of targets) {
        const suffix = "/" + relative;
        const scriptDeadline = Date.now() + 5_000;
        let script = [...parsedScripts.values()].find((item) => item.url?.endsWith(suffix));
        while (!script && Date.now() < scriptDeadline) {
          await new Promise((resolve) => setTimeout(resolve, 25));
          script = [...parsedScripts.values()].find((item) => item.url?.endsWith(suffix));
        }
        if (!script) throw new Error("Could not find parsed script for " + relative);
        const sourceResult = await command("Debugger.getScriptSource", { scriptId: script.scriptId });
        const source = sourceResult.scriptSource;
        const signature = "function " + exportName + "(";
        const functionStart = source.indexOf(signature);
        if (functionStart < 0) throw new Error("Could not find compiled function " + exportName + " in " + relative);
        const bodyStart = source.indexOf("{", functionStart + signature.length);
        if (bodyStart < 0) throw new Error("Could not find compiled function body for " + exportName);
        const sourceOffset = bodyStart + 1;
        const sourcePrefix = source.slice(0, sourceOffset);
        const sourceLineNumber = (sourcePrefix.match(/\n/gu) || []).length;
        const sourceLineStart = sourcePrefix.lastIndexOf("\n") + 1;
        const breakpoint = await command("Debugger.setBreakpoint", {
          location: { scriptId: script.scriptId, lineNumber: sourceLineNumber, columnNumber: sourceOffset - sourceLineStart },
          condition,
        });
        if (!breakpoint.actualLocation) throw new Error("Inspector did not resolve the source-position breakpoint for " + exportName);
        tracker.breakpointPurpose.set(breakpoint.breakpointId, purpose);
        tracker.breakpointLocations[purpose] = breakpoint.actualLocation;
      }
      const batchSuffix = "/src/gateway/server-model-catalog.ts";
      const batchScript = [...parsedScripts.values()].find((item) => item.url?.endsWith(batchSuffix));
      if (!batchScript) throw new Error("Could not find parsed Gateway model-catalog batch source");
      const batchSourceResult = await command("Debugger.getScriptSource", { scriptId: batchScript.scriptId });
      const batchSource = batchSourceResult.scriptSource;
      const batchFunctionStart = batchSource.indexOf("function readPreparedGatewayModelCatalogBatch(");
      const batchConfigPosition = batchFunctionStart < 0 ? -1 : batchSource.indexOf("const config", batchFunctionStart);
      const batchCallPosition = batchConfigPosition < 0 ? -1 : batchSource.indexOf("withPreparedModelRuntimeReadBatch", batchConfigPosition);
      if (batchCallPosition < 0) throw new Error("Could not find the synchronous body of readPreparedGatewayModelCatalogBatch");
      const batchPrefix = batchSource.slice(0, batchCallPosition);
      const batchLineNumber = (batchPrefix.match(/\n/gu) || []).length;
      const batchLineStart = batchPrefix.lastIndexOf("\n") + 1;
      const batchInternalsBreakpoint = await command("Debugger.setBreakpoint", {
        location: { scriptId: batchScript.scriptId, lineNumber: batchLineNumber, columnNumber: batchCallPosition - batchLineStart },
        condition: "globalThis.__openclawBenchmarkBatchInternalsCaptured !== true",
      });
      if (!batchInternalsBreakpoint.actualLocation) throw new Error("Inspector did not resolve the Gateway batch internals capture breakpoint");
      tracker.breakpointPurpose.set(batchInternalsBreakpoint.breakpointId, "batchInternals");
      tracker.breakpointLocations.batchInternals = batchInternalsBreakpoint.actualLocation;
      const reloadSuffix = "/src/gateway/server-reload-hot.ts";
      const reloadDeadline = Date.now() + 5_000;
      let reloadScript = [...parsedScripts.values()].find((item) => item.url?.endsWith(reloadSuffix));
      while (!reloadScript && Date.now() < reloadDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 25));
        reloadScript = [...parsedScripts.values()].find((item) => item.url?.endsWith(reloadSuffix));
      }
      if (!reloadScript) throw new Error("Could not find parsed script for publication-to-owner replacement");
      const reloadSourceResult = await command("Debugger.getScriptSource", { scriptId: reloadScript.scriptId });
      const publishPosition = reloadSourceResult.scriptSource.indexOf("runtime.publish()");
      const reloadStartPosition = publishPosition < 0 ? -1 : reloadSourceResult.scriptSource.indexOf("markPreparedModelRuntimeSnapshotsStale(", publishPosition);
      if (reloadStartPosition < 0) throw new Error("Could not find the post-publication prepared-owner replacement gate");
      const reloadStartPrefix = reloadSourceResult.scriptSource.slice(0, reloadStartPosition);
      const reloadStartLineNumber = (reloadStartPrefix.match(/\n/gu) || []).length;
      const reloadStartLineStart = reloadStartPrefix.lastIndexOf("\n") + 1;
      const reloadStartBreakpoint = await command("Debugger.setBreakpoint", {
        location: { scriptId: reloadScript.scriptId, lineNumber: reloadStartLineNumber, columnNumber: reloadStartPosition - reloadStartLineStart },
        condition: "globalThis.__openclawBenchmarkReloadStartArmed === true",
      });
      if (!reloadStartBreakpoint.actualLocation) throw new Error("Inspector did not resolve the post-publication replacement-gate breakpoint");
      tracker.breakpointPurpose.set(reloadStartBreakpoint.breakpointId, "reloadStart");
      tracker.breakpointLocations.reloadStart = reloadStartBreakpoint.actualLocation;
      console.log("VINCENT_COUNT_BREAKPOINTS_READY " + JSON.stringify({ version, targets: tracker.breakpointPurpose.size, postPublicationBeforeOwnerReplacement: true, locations: tracker.breakpointLocations }));
    },
    async close() {
      await this.flush();
      if (socket.readyState === WebSocket.OPEN) socket.close();
    },
    async flush() {
      while (activePauseHandlers.size) {
        await Promise.all([...activePauseHandlers]);
      }
    },
  };
}

async function installEventLoopMonitor(inspector) {
  const result = await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkLoop && globalThis.__openclawBenchmarkLoop.metrics()",
    returnByValue: true,
  });
  if (result.result?.value !== undefined) return;
  throw new Error("Gateway loop-delay bootstrap was not loaded");
}

async function startRuntime(version) {
  const repoRoot = version === "main" ? mainTree : candidateTree;
  const tempRoot = await mkdtemp(path.join(os.tmpdir(), "openclaw-vincent-proof-"));
  const configPath = path.join(tempRoot, "openclaw.json");
  const port = await reservePort();
  const inspectorPort = await reservePort();
  const fixture = createConfig(tempRoot, port, configWriterVersion);
  const stateRoot = await prepareAgentDatabaseState(repoRoot, version, fixture.ids);
  const env = {
    PATH: safeEnv.PATH,
    HOME: path.join(tempRoot, "home"),
    TMPDIR: tempRoot,
    OPENCLAW_HOME: path.join(tempRoot, "home"),
    OPENCLAW_STATE_DIR: stateRoot,
    OPENCLAW_CONFIG_PATH: configPath,
    OPENCLAW_SKIP_CHANNELS: "1",
    OPENCLAW_SKIP_CRON: "1",
    OPENCLAW_SKIP_CANVAS_HOST: "1",
    OPENCLAW_SKIP_PROVIDERS: "1",
  };
  await mkdir(env.HOME, { recursive: true });
  await writeFile(configPath, fixture.serialized);
  const bootstrapPath = path.join(tempRoot, "bench-bootstrap.mjs");
  await writeFile(bootstrapPath, [
    'import { getRuntimeConfigSnapshot } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/config/runtime-snapshot.ts")).href) + ';',
    'import { hashRuntimeConfigValue } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/config/runtime-snapshot-value-fact.ts")).href) + ';',
    'import { getPreparedModelCatalogOwnerSnapshot, getPublishedPreparedModelCatalogOwnerSnapshot } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/agents/prepared-model-catalog.ts")).href) + ';',
    'import { resolveAgentDir } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/agents/agent-scope-config.ts")).href) + ';',
    'import { getPendingPreparedModelRuntimeReplacement, getPreparedModelRuntimeSnapshot, refreshPreparedModelRuntimeSnapshots } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/agents/prepared-model-runtime.ts")).href) + ';',
    'import { readAgentDatabaseReadAdmissionRefusal } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/state/agent-database-admission.ts")).href) + ';',
    'import { readPreparedServerMethodModelCatalogs } from ' + JSON.stringify(pathToFileURL(path.join(repoRoot, "src/gateway/server-methods/optional-model-catalog.ts")).href) + ';',
    'import { monitorEventLoopDelay } from "node:perf_hooks";',
    'globalThis.__openclawBenchmarkGetSnapshot = getRuntimeConfigSnapshot;',
    'globalThis.__openclawBenchmarkHashFunction = hashRuntimeConfigValue;',
    'globalThis.__openclawBenchmarkReadPreparedServerMethodModelCatalogs = readPreparedServerMethodModelCatalogs;',
    'globalThis.__openclawBenchmarkBootstrapCatalogOwnerSnapshot = getPreparedModelCatalogOwnerSnapshot;',
    'globalThis.__openclawBenchmarkOwnerDiagnostics = (config, agentIds) => { const safeRead = (read) => { try { return read(); } catch (error) { return { error: String(error?.stack || error) }; } }; const inputFor = (agentId, cfg = config) => ({ agentId, agentDir: resolveAgentDir(cfg, agentId), config: cfg }); const published = agentIds.map((agentId) => safeRead(() => getPublishedPreparedModelCatalogOwnerSnapshot(inputFor(agentId)))); const runtime = agentIds.map((agentId) => safeRead(() => getPreparedModelRuntimeSnapshot(inputFor(agentId)))); const bootstrapExact = agentIds.map((agentId) => safeRead(() => getPreparedModelCatalogOwnerSnapshot(inputFor(agentId)))); const liveGetter = globalThis.__openclawBenchmarkLiveCatalogOwnerSnapshot; const liveExact = agentIds.map((agentId) => safeRead(() => liveGetter?.(inputFor(agentId)))); const livePreviousConfig = agentIds.map((agentId, index) => { const snapshot = published[index]; if (!snapshot || snapshot.error) return undefined; return safeRead(() => liveGetter?.(inputFor(agentId, snapshot.config))); }); return { sameGetter: liveGetter === globalThis.__openclawBenchmarkBootstrapCatalogOwnerSnapshot, pendingReplacement: Boolean(getPendingPreparedModelRuntimeReplacement()), publishedSnapshotCount: published.filter((snapshot) => snapshot && !snapshot.error).length, readableRuntimeSnapshotCount: runtime.filter((snapshot) => snapshot && !snapshot.error).length, bootstrapExactCurrentCount: bootstrapExact.filter((snapshot) => snapshot && !snapshot.error).length, liveExactCurrentCount: liveExact.filter((snapshot) => snapshot && !snapshot.error).length, liveExactPreviousConfigCount: livePreviousConfig.filter((snapshot) => snapshot && !snapshot.error).length, liveLookupErrors: [...liveExact, ...livePreviousConfig].filter((snapshot) => snapshot?.error).slice(0, 3), publishedSnapshotUsesCurrentConfig: published.filter((snapshot) => snapshot && !snapshot.error && snapshot.config === config).length }; };',
    'globalThis.__openclawBenchmarkHandoffProbeEnabled = false;',
    'globalThis.__openclawBenchmarkWarmPreparedCatalogOwners = async (agentIds) => { let pendingAgentIds = [...agentIds]; let preparedAgentIds = []; let attempts = 0; for (; attempts < 8 && pendingAgentIds.length; attempts += 1) { await refreshPreparedModelRuntimeSnapshots(getRuntimeConfigSnapshot(), { gatewayLifecycle: true, catalogMode: "static", agentIds: new Set(pendingAgentIds) }); const config = getRuntimeConfigSnapshot(); preparedAgentIds = agentIds.filter((agentId) => getPreparedModelCatalogOwnerSnapshot({ agentId, config }) !== undefined); const prepared = new Set(preparedAgentIds); pendingAgentIds = agentIds.filter((agentId) => !prepared.has(agentId)); if (pendingAgentIds.length && attempts < 7) await new Promise((resolve) => setTimeout(resolve, 5000)); } const config = getRuntimeConfigSnapshot(); const missingOwnerDiagnostics = pendingAgentIds.map((agentId) => { const diagnostics = { agentId }; for (const [name, read] of [["preparedRuntimeSnapshot", () => getPreparedModelRuntimeSnapshot({ agentId, config }) !== undefined], ["publishedOwnerSnapshot", () => getPublishedPreparedModelCatalogOwnerSnapshot({ agentId, config }) !== undefined], ["admissionRefusal", () => { const refusal = readAgentDatabaseReadAdmissionRefusal(agentId); return refusal ? { code: refusal.code, reason: refusal.reason } : null; }]]) { try { diagnostics[name] = read(); } catch (error) { diagnostics[name + "Error"] = String(error?.message || error); } } return diagnostics; }); return { agentCount: agentIds.length, preparedCatalogCount: preparedAgentIds.length, missingAgentIds: pendingAgentIds, missingOwnerDiagnostics, attempts }; };',
    'const delay = monitorEventLoopDelay({ resolution: 1 });',
    'delay.enable();',
    'globalThis.__openclawBenchmarkLoop = { reset() { delay.reset(); }, metrics() { return { p95Ms: delay.percentile(95) / 1e6, maxMs: delay.max / 1e6, meanMs: delay.mean / 1e6 }; } };',
    'globalThis.__openclawBenchmarkConfigBytes = () => Buffer.byteLength(JSON.stringify(getRuntimeConfigSnapshot()));',
    '',
  ].join("\n"));

  const gateway = spawn(process.execPath, [
    "--inspect=127.0.0.1:" + inspectorPort,
    "--import", "tsx",
    "--import", bootstrapPath,
    "src/entry.ts", "gateway", "run", "--allow-unconfigured", "--bind", "loopback", "--port", String(port), "--ws-log", "compact",
  ], { cwd: repoRoot, env, stdio: ["ignore", "pipe", "pipe"] });
  gateway.logs = "";
  gateway.agentDatabaseActivity = createAgentDatabaseActivityTracker();
  for (const [channel, stream] of [["stdout", gateway.stdout], ["stderr", gateway.stderr]]) {
    stream.on("data", (chunk) => appendGatewayOutput(gateway, channel, chunk));
    stream.on("end", () => flushGatewayOutput(gateway, channel));
  }

  const tracker = {
    phase: "startup",
    breakpointPurpose: new Map(),
    breakpointHits: {},
    breakpointLocations: {},
    errors: [],
    objects: new Map(),
    events: [],
    eventOrder: 0,
    ownerAdvancesDuringHandoffWindow: 0,
    reloadStartHits: 0,
    reloadStartCallerFrame: null,
    countMode: false,
    handoffReadStarted: false,
    handoffReadPromise: undefined,
    handoffReadResult: undefined,
    beginHandoffRead: undefined,
    gatewayContextCaptured: false,
    gatewayBatchHits: 0,
    gatewayBatchAgentCount: 0,
    batchInternalsCaptured: false,
    batchInternalsCallerFrame: null,
    previousPublishedConfigObjectId: null,
    catalogOwnerTraces: [],
    gatewayCallerFrame: null,
    handoffProbeExecuted: false,
    handoffProbeResults: 0,
    calibrationCalls: 0,
    calibrationMisses: 0,
    calibrated: false,
    ownerCallerFrame: null,
    fingerprintCallerFrame: null,
    serializationCallerFrame: null,
    envSerializationCallerFrame: null,
    runtimeConfigSerializationCallerFrame: null,
  };
  let inspector;
  try {
    const health = await waitForHealth(gateway, repoRoot, env, port);
    assert.equal(health.coreReady, true);
    assert.notEqual(health.modelRuntime?.degraded, true);
    const expected = expectedRows(tempRoot, fixture.ids);
    const readiness = await waitForAgentFleet(gateway, repoRoot, env, port, expected, version);
    const agentDatabaseStartup = await waitForStableAgentDatabaseStartup(gateway, version, fixture.ids);
    console.log("VINCENT_BENCHMARK_STARTUP_READY " + JSON.stringify({
      version,
      agentCount: expected.length,
      cleanCloseAgentCount: agentDatabaseStartup.cleanCloseAgentCount,
      cleanCloseReceiptEventCount: agentDatabaseStartup.cleanCloseReceiptEventCount,
      readinessMs: Math.round(readiness.waitMs),
      startupQuietWaitMs: agentDatabaseStartup.waitMs,
      quietPeriodMs: agentDatabaseStartup.quietPeriodMs,
      lastActivityTimestamp: agentDatabaseStartup.lastActivityTimestamp,
    }));
    inspector = await connectInspector(inspectorPort, tracker);
    await installEventLoopMonitor(inspector);

    const loadedConfigBytes = await inspector.command("Runtime.evaluate", {
      expression: "String(globalThis.__openclawBenchmarkConfigBytes())",
      awaitPromise: true,
      returnByValue: true,
    });
    const loadedConfigBytesValue = loadedConfigBytes.result?.value;
    const actualConfigBytes = typeof loadedConfigBytesValue === "number"
      ? loadedConfigBytesValue
      : typeof loadedConfigBytesValue === "string"
        ? Number(loadedConfigBytesValue)
        : Number.NaN;
    if (!Number.isFinite(actualConfigBytes) || actualConfigBytes < TARGET_CONFIG_BYTES * 0.95) {
      throw new Error(
        "Loaded runtime config byte measurement was invalid or below the 300 KB target: " +
        JSON.stringify({ actualConfigBytes, loadedConfigBytesValue, inspectorResult: loadedConfigBytes.result }),
      );
    }
    tracker.phase = "idle";
    return {
      version,
      repoRoot,
      tempRoot,
      configPath,
      port,
      fixture,
      currentConfig: fixture.config,
      nextRevision: 0,
      env,
      gateway,
      inspector,
      tracker,
      expected,
      readiness,
      agentDatabaseStartup,
      actualConfigBytes,
    };
  } catch (error) {
    if (inspector) await inspector.close().catch(() => undefined);
    if (gateway.exitCode === null) gateway.kill("SIGKILL");
    await rm(tempRoot, { recursive: true, force: true });
    throw error;
  }
}

async function warmPreparedCatalogOwners(runtime) {
  const startedAt = Date.now();
  const result = await runtime.inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkWarmPreparedCatalogOwners(" + JSON.stringify(runtime.fixture.ids) + ")",
    awaitPromise: true,
    returnByValue: true,
  }, 300_000);
  const warmup = result.result?.value;
  if (result.exceptionDetails || warmup?.agentCount !== TARGET_AGENTS || warmup?.preparedCatalogCount !== TARGET_AGENTS) {
    throw new Error("Gateway fixture did not prepare all 470 model-catalog owners before the count probe: " + JSON.stringify({ warmup, exception: result.exceptionDetails?.text, waitMs: Date.now() - startedAt }));
  }
  runtime.preparedCatalogOwnerWarmup = { ...warmup, waitMs: Date.now() - startedAt };
  return runtime.preparedCatalogOwnerWarmup;
}

async function prepareCountInstrumentation(runtime) {
  const { inspector, tracker, repoRoot } = runtime;
  await inspector.installBenchmarkBreakpoints(repoRoot, runtime.version);
  const captured = await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkPreviousPublishedConfig = globalThis.__openclawBenchmarkGetSnapshot(); globalThis.__openclawBenchmarkPreviousPublishedConfig !== undefined",
    returnByValue: true,
  });
  if (captured.result?.value !== true) throw new Error("Could not capture the published runtime config before count calibration");
  tracker.phase = "calibration";
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkCountWindow = true",
    returnByValue: true,
  });
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkCountTarget = Object.freeze(structuredClone(globalThis.__openclawBenchmarkPreviousPublishedConfig)); globalThis.__openclawBenchmarkHashFunction(globalThis.__openclawBenchmarkCountTarget)",
    returnByValue: true,
  });
  await inspector.flush();
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkCountWindow = false",
    returnByValue: true,
  });
  if (tracker.calibrationCalls !== 1 || tracker.calibrationMisses !== 1) {
    throw new Error("Serialization counter calibration expected exactly one uncached helper call: " + JSON.stringify({ calibrationCalls: tracker.calibrationCalls, calibrationMisses: tracker.calibrationMisses, breakpointHits: tracker.breakpointHits, errors: tracker.errors.slice(0, 3) }));
  }
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkCountTarget = globalThis.__openclawBenchmarkPreviousPublishedConfig",
    returnByValue: true,
  });
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkCountTarget = undefined",
    returnByValue: true,
  });
  tracker.calibrated = true;
  tracker.phase = "idle";
}

async function waitForCountEventsToSettle(inspector, tracker) {
  const startedAt = Date.now();
  const deadline = startedAt + 30_000;
  const quietPeriodMs = 2_000;
  let lastEventCount = tracker.events.length;
  let lastEventAt = Date.now();
  while (Date.now() < deadline) {
    await inspector.flush();
    if (tracker.events.length !== lastEventCount) {
      lastEventCount = tracker.events.length;
      lastEventAt = Date.now();
    }
    if (Date.now() - lastEventAt >= quietPeriodMs) {
      return { settled: true, eventCount: lastEventCount, quietPeriodMs, waitMs: Date.now() - startedAt };
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error("Inspector count window did not settle within 30000 ms: " + JSON.stringify({ eventCount: tracker.events.length, ownerAdvancesDuringHandoffWindow: tracker.ownerAdvancesDuringHandoffWindow, trackedConfigObjects: tracker.objects.size }));
}

async function waitForReloadPublication(inspector, expectedSecondModelName, version, revision) {
  const startedAt = Date.now();
  const deadline = startedAt + CONFIG_RELOAD_ACCEPTANCE_TIMEOUT_MS;
  const expression = "(() => { const current = globalThis.__openclawBenchmarkGetSnapshot(); const previous = globalThis.__openclawBenchmarkPreviousPublishedConfig; const model = current?.models?.providers?.fixture?.models?.find((item) => item.id === 'second'); return current !== previous && model?.name === " + JSON.stringify(expectedSecondModelName) + "; })()";
  while (Date.now() < deadline) {
    const result = await inspector.command("Runtime.evaluate", { expression, returnByValue: true });
    if (result.result?.value === true) {
      const observedAtMs = performance.now();
      await inspector.flush();
      return { waitMs: Date.now() - startedAt, observedAtMs };
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error("Timed out waiting for published runtime config before the prepared-owner replacement " + JSON.stringify({ version, revision, waitMs: Date.now() - startedAt }));
}

async function measureReload(runtime, condition, mode, shouldProfile, pairIndex) {
  const { version, repoRoot, env, port, fixture, configPath, gateway, inspector, tracker, expected } = runtime;
  if (condition === "warm") {
    const before = await callGateway(repoRoot, env, port, "agents.list");
    assertFleet(before, expected, version + " warmup");
  }

  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkSavedGatewayContext = undefined; globalThis.__openclawBenchmarkSavedAgentIds = undefined; globalThis.__openclawBenchmarkBatchInternalsCaptured = false; globalThis.__openclawBenchmarkSyncCatalogBatch = undefined; globalThis.__openclawBenchmarkLiveCatalogOwnerSnapshot = undefined",
    returnByValue: true,
  });

  tracker.countMode = mode === "count";
  tracker.handoffReadStarted = false;
  tracker.handoffReadPromise = undefined;
  tracker.handoffReadResult = undefined;
  tracker.handoffReadError = undefined;
  tracker.beginHandoffRead = () => callGateway(repoRoot, env, port, "agents.list");
  tracker.handoffProbeExecuted = false;
  tracker.reloadStartHits = 0;
  tracker.reloadStartCallerFrame = null;
  tracker.breakpointHits = {};
  tracker.gatewayContextCaptured = false;
  tracker.gatewayBatchHits = 0;
  tracker.gatewayBatchAgentCount = 0;
  tracker.batchInternalsCaptured = false;
  tracker.batchInternalsCallerFrame = null;
  tracker.gatewayCallerFrame = null;
  tracker.phase = "awaiting-reload-start";
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkCountWindow = false; globalThis.__openclawBenchmarkReloadStarted = false; globalThis.__openclawBenchmarkReloadStartArmed = true",
    returnByValue: true,
  });
  if (mode === "count") {
    tracker.objects.clear();
    tracker.events.length = 0;
    tracker.eventOrder = 0;
    tracker.ownerAdvancesDuringHandoffWindow = 0;
    tracker.ownerCallerFrame = null;
    tracker.fingerprintCallerFrame = null;
    tracker.serializationCallerFrame = null;
    tracker.envSerializationCallerFrame = null;
    tracker.runtimeConfigSerializationCallerFrame = null;
    tracker.handoffProbeResults = 0;
    tracker.errors.length = 0;
  }

  let profileStart = false;
  if (shouldProfile) {
    await inspector.command("Profiler.enable");
    await inspector.command("Profiler.setSamplingInterval", { interval: 1000 });
    await inspector.command("Profiler.start");
    profileStart = true;
  }

  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkLoop.reset()",
    returnByValue: true,
  });
  const nextConfig = structuredClone(runtime.currentConfig);
  const secondModel = nextConfig.models?.providers?.fixture?.models?.find((model) => model.id === "second");
  if (!secondModel || !["second", "seCond"].includes(secondModel.name)) {
    throw new Error("Benchmark fixture lost the unselected fixture/second model row");
  }
  secondModel.name = secondModel.name === "second" ? "seCond" : "second";
  const expectedSecondModelName = secondModel.name;
  if (Buffer.byteLength(JSON.stringify(nextConfig, null, 2) + "\n") !== fixture.configBytes) {
    throw new Error("Benchmark config reload changed the serialized byte count");
  }

  const handoffStarted = performance.now();
  runtime.nextRevision += 1;
  const revision = runtime.nextRevision;
  await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkPreviousPublishedConfig = globalThis.__openclawBenchmarkGetSnapshot(); globalThis.__openclawBenchmarkPreviousPublishedConfig !== undefined",
    returnByValue: true,
  });
  const previousPublishedConfigId = await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkObjectId(globalThis.__openclawBenchmarkPreviousPublishedConfig)",
    returnByValue: true,
  });
  tracker.previousPublishedConfigObjectId = previousPublishedConfigId.result?.value ?? null;
  if (!Number.isInteger(tracker.previousPublishedConfigObjectId)) {
    throw new Error("Could not identify the published config object before reload");
  }
  const configWriteStartedAt = performance.now();
  await writeConfig(configPath, nextConfig);
  runtime.currentConfig = nextConfig;
  const publication = await waitForReloadPublication(inspector, expectedSecondModelName, version, revision);
  await inspector.flush();
  if (tracker.reloadStartHits !== 1 || !tracker.handoffReadStarted) {
    throw new Error("The real agents.list read was not queued after config publication and before prepared-owner replacement: " + JSON.stringify({ version, revision, breakpointHits: tracker.reloadStartHits, handoffReadStarted: tracker.handoffReadStarted, errors: tracker.errors.slice(0, 3) }));
  }
  const publicationObservedAt = publication.observedAtMs;
  const accepted = "config source revision " + revision + " accepted (file)";
  const acceptanceStartedAt = Date.now();
  const deadline = acceptanceStartedAt + CONFIG_RELOAD_ACCEPTANCE_TIMEOUT_MS;
  while (Date.now() < deadline && !gateway.agentDatabaseActivity.acceptedConfigRevisions.has(revision)) {
    if (gateway.exitCode !== null) {
      throw new Error("Gateway exited during config reload: " + gateway.logs.slice(-3000));
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  if (!gateway.agentDatabaseActivity.acceptedConfigRevisions.has(revision)) {
    throw new Error("Timed out after " + (Date.now() - acceptanceStartedAt) + " ms waiting for config reload acceptance " + JSON.stringify({ version, revision, acceptedLog: accepted, acceptanceTimeoutMs: CONFIG_RELOAD_ACCEPTANCE_TIMEOUT_MS, lastAgentDatabaseActivity: gateway.agentDatabaseActivity.latestActivityTimestamp, cleanCloseReceiptEventCount: gateway.agentDatabaseActivity.cleanCloseReceiptEventCount, startupWarningCount: gateway.agentDatabaseActivity.startupWarningCount, gatewayLogs: gateway.logs.slice(-3000) }));
  }
  await tracker.handoffReadPromise;
  if (!tracker.handoffReadResult?.ok) {
    throw new Error("The live agents.list read failed during prepared-owner replacement: " + String(tracker.handoffReadError ?? "unknown result"));
  }
  if (tracker.handoffReadResult.agentCount !== TARGET_AGENTS) {
    throw new Error("The live agents.list request did not return the complete target fleet during prepared-owner replacement: " + JSON.stringify({ agentCount: tracker.handoffReadResult.agentCount, expected: TARGET_AGENTS }));
  }
  if (mode === "count") {
    await inspector.flush();
    await inspector.command("Runtime.evaluate", {
      expression: "globalThis.__openclawBenchmarkCountWindow = false; globalThis.__openclawBenchmarkReloadStartArmed = false",
      returnByValue: true,
    });
    tracker.events.push({ order: ++tracker.eventOrder, kind: "reload-count-window-end", route: "agents.list" });
    tracker.phase = "idle";
  }
  await inspector.flush();
  await new Promise((resolve) => setTimeout(resolve, 0));
  await inspector.flush();
  const listStarted = performance.now();
  const postPublicationToAgentsListMs = listStarted - publicationObservedAt;
  let response;
  if (mode === "count") {
    let lastError;
    for (let attempt = 0; attempt < 2; attempt += 1) {
      try {
        response = await callGateway(repoRoot, env, port, "agents.list");
        break;
      } catch (error) {
        lastError = error;
        if (attempt === 0 && gateway.exitCode === null) {
          await inspector.flush();
          await new Promise((resolve) => setTimeout(resolve, 500));
          await inspector.flush();
          continue;
        }
        throw error;
      }
    }
    if (!response) throw lastError || new Error("agents.list did not return after the prepared-owner handoff");
  } else {
    response = await callGateway(repoRoot, env, port, "agents.list");
  }
  const agentsListDurationMs = performance.now() - listStarted;
  const publicationToAgentsListResponseMs = performance.now() - publicationObservedAt;
  const rows = assertFleet(response, expected, version + " after model-runtime replacement " + revision);

  const handoffDurationMs = performance.now() - handoffStarted;
  const countWindow = mode === "count" ? await waitForCountEventsToSettle(inspector, tracker) : null;
  if (mode === "count") {
    await inspector.command("Runtime.evaluate", {
      expression: "globalThis.__openclawBenchmarkCountWindow = false",
      returnByValue: true,
    });
    tracker.phase = "idle";
  }
  const loopResult = await inspector.command("Runtime.evaluate", {
    expression: "globalThis.__openclawBenchmarkLoop.metrics()",
    returnByValue: true,
  });
  const eventLoopDelay = loopResult.result?.value;
  if (!eventLoopDelay || !Number.isFinite(eventLoopDelay.maxMs)) {
    throw new Error("Gateway did not return event-loop delay metrics");
  }

  let profile = null;
  if (profileStart) {
    const stopped = await inspector.command("Profiler.stop");
    profile = summarizeProfile(stopped.profile);
  }
  tracker.phase = "idle";
  if (tracker.errors.length) {
    throw new Error("Inspector counter failed: " + tracker.errors[0]);
  }

  const objectCounts = [...tracker.objects.values()].map((record) => {
    const advances = tracker.events.filter((event) => event.kind === "owner-advance" && event.oldConfigId === record.objectId);
    const firstAdvanceOrder = advances[0]?.order ?? null;
    const serializationEvents = tracker.events.filter((event) => event.kind === "serialization" && event.objectId === record.objectId && !event.cacheHit);
    return {
      objectId: record.objectId,
      valueKind: record.valueKind ?? "other",
      newConfigIds: [...record.newConfigIds].sort((left, right) => left - right),
      hashHelperCalls: record.hashCalls,
      hashCacheHits: record.cacheHits,
      hashCacheMisses: record.hashCacheMisses ?? 0,
      actualSerializations: record.serializations,
      fingerprintCalls: record.fingerprintCalls,
      readBatchMemoHits: Math.max(0, record.fingerprintCalls - record.hashCalls),
      firstOwnerAdvanceOrder: firstAdvanceOrder,
      actualSerializationsBeforeFirstOwnerAdvance: firstAdvanceOrder === null
        ? record.serializations
        : serializationEvents.filter((event) => event.order < firstAdvanceOrder).length,
      actualSerializationsAfterFirstOwnerAdvance: firstAdvanceOrder === null
        ? 0
        : serializationEvents.filter((event) => event.order > firstAdvanceOrder).length,
      ownerAdvanceCount: advances.length,
      phases: record.phases,
    };
  }).sort((left, right) => left.objectId - right.objectId);
  const sample = {
    version,
    sha: version === "main" ? MAIN_SHA : CANDIDATE_SHA,
    preparedCatalogOwnerWarmup: runtime.preparedCatalogOwnerWarmup ?? null,
    condition,
    mode,
    pairIndex,
    revision,
    configChangePath: "models.providers.fixture.models[id=second].name",
    configChangeValue: expectedSecondModelName,
    agentCount: rows.length,
    agentListReadinessMs: Math.round(runtime.readiness.waitMs * 100) / 100,
    agentDatabaseStartupQuietWaitMs: runtime.agentDatabaseStartup.waitMs,
    agentDatabaseStartupQuietPeriodMs: runtime.agentDatabaseStartup.quietPeriodMs,
    agentDatabaseStartupCleanCloseCount: runtime.agentDatabaseStartup.cleanCloseAgentCount,
    agentDatabaseStartupCleanCloseReceiptEventCount: runtime.agentDatabaseStartup.cleanCloseReceiptEventCount,
    configBytes: fixture.configBytes,
    loadedConfigBytes: runtime.actualConfigBytes,
    publicationDetectionWaitMs: publication.waitMs,
    publicationObservedAfterConfigWriteMs: Math.round((publicationObservedAt - configWriteStartedAt) * 100) / 100,
    postPublicationToAgentsListMs: Math.round(postPublicationToAgentsListMs * 100) / 100,
    publicationToAgentsListResponseMs: Math.round(publicationToAgentsListResponseMs * 100) / 100,
    handoffDurationMs: Math.round(handoffDurationMs * 100) / 100,
    agentsListDurationMs: Math.round(agentsListDurationMs * 100) / 100,
    eventLoopDelay: {
      p95Ms: Math.round(eventLoopDelay.p95Ms * 100) / 100,
      maxMs: Math.round(eventLoopDelay.maxMs * 100) / 100,
      meanMs: Math.round(eventLoopDelay.meanMs * 100) / 100,
    },
    modelSelectionValues: [...new Set(rows.map((row) => row.model))],
    countEvidence: mode === "count" ? {
      calibrationCalls: tracker.calibrationCalls,
      calibrationMisses: tracker.calibrationMisses,
      breakpointHits: tracker.breakpointHits,
      breakpointLocations: tracker.breakpointLocations,
      gatewayContextCaptured: tracker.gatewayContextCaptured,
      gatewayBatchHits: tracker.gatewayBatchHits,
      gatewayBatchAgentCount: tracker.gatewayBatchAgentCount,
      batchInternalsCaptured: tracker.batchInternalsCaptured,
      batchInternalsCallerFrame: tracker.batchInternalsCallerFrame,
      catalogOwnerTraces: tracker.catalogOwnerTraces,
      handoffProbeExecuted: tracker.handoffProbeExecuted,
      handoffProbeResults: tracker.handoffProbeResults,
      ownerAdvancesDuringHandoffWindow: tracker.ownerAdvancesDuringHandoffWindow,
      reloadStartHits: tracker.reloadStartHits,
      reloadStartCallerFrame: tracker.reloadStartCallerFrame,
      handoffReadStarted: tracker.handoffReadStarted,
      handoffReadResult: tracker.handoffReadResult,
      handoffReadError: tracker.handoffReadError,
      previousPublishedConfigObjectId: tracker.previousPublishedConfigObjectId,
      countWindow,
      events: tracker.events,
      objectCounts,
      ownerCallerFrame: tracker.ownerCallerFrame,
      gatewayCallerFrame: tracker.gatewayCallerFrame,
      fingerprintCallerFrame: tracker.fingerprintCallerFrame,
      serializationCallerFrame: tracker.serializationCallerFrame,
      envSerializationCallerFrame: tracker.envSerializationCallerFrame,
      runtimeConfigSerializationCallerFrame: tracker.runtimeConfigSerializationCallerFrame,
    } : null,
    cpuProfile: profile,
    host: { platform: os.platform(), arch: os.arch(), cpuCount: os.cpus().length, loadAvg: os.loadavg() },
  };
  console.log("VINCENT_BENCHMARK " + JSON.stringify(sample));
  return sample;
}

async function stopRuntime(runtime) {
  await runtime.inspector.close().catch(() => undefined);
  if (runtime.gateway.exitCode === null) {
    runtime.gateway.kill("SIGINT");
    await Promise.race([
      new Promise((resolve) => runtime.gateway.once("exit", resolve)),
      new Promise((resolve) => setTimeout(resolve, 10_000)),
    ]);
    if (runtime.gateway.exitCode === null) runtime.gateway.kill("SIGKILL");
  }
  await rm(runtime.tempRoot, { recursive: true, force: true });
}

function summarizeProfile(profile) {
  const nodes = profile?.nodes || [];
  const parents = new Map();
  for (const node of nodes) {
    for (const child of node.children || []) parents.set(child, node.id);
  }
  const targets = nodes.filter((node) => /stableConfigStringify/u.test(node.callFrame?.functionName || ""));
  return targets.slice(0, 5).map((node) => {
    const chain = [];
    let current = node;
    while (current) {
      chain.push({
        function: current.callFrame?.functionName,
        url: current.callFrame?.url,
        line: current.callFrame?.lineNumber,
        hitCount: current.hitCount,
      });
      const parentId = parents.get(current.id);
      current = parentId === undefined ? undefined : nodes.find((candidate) => candidate.id === parentId);
    }
    return chain.reverse();
  });
}

function percentile(values, p) {
  const ordered = [...values].sort((left, right) => left - right);
  if (!ordered.length) return null;
  return ordered[Math.max(0, Math.ceil(p * ordered.length) - 1)];
}

function summary(samples, field) {
  const values = samples.map((sample) => field(sample));
  return {
    samples: values.map((value) => Math.round(value * 100) / 100),
    median: Math.round(percentile(values, 0.5) * 100) / 100,
    p95: Math.round(percentile(values, 0.95) * 100) / 100,
    spread: Math.round((Math.max(...values) - Math.min(...values)) * 100) / 100,
  };
}

function increasePercent(baseline, candidate) {
  if (baseline === 0) return candidate === 0 ? 0 : null;
  return Math.round(((candidate - baseline) / baseline) * 10000) / 100;
}

const timingSamples = [];
const countSamples = [];
const runtimes = new Map();
const startupOrder = side === "candidate" ? ["candidate", "main"] : ["main", "candidate"];
const startupPromises = countOnly ? [] : startupOrder.map(async (version) => {
  runtimes.set(version, await startRuntime(version));
});
try {
  if (countOnly) {
    for (const version of (input.diagnosticOnly === true ? [side] : startupOrder)) {
      const runtime = await startRuntime(version);
      runtimes.set(version, runtime);
      const warmup = await warmPreparedCatalogOwners(runtime);
      console.log("VINCENT_PREPARED_OWNERS_READY " + JSON.stringify({ version, ...warmup }));
      await prepareCountInstrumentation(runtime);
      countSamples.push(await measureReload(runtime, "warm", "count", false, 100 + countSamples.length));
      await stopRuntime(runtime);
    }
  } else {
    await Promise.all(startupPromises);
    for (const version of ["main", "candidate"]) {
      const runtime = runtimes.get(version);
      const warmup = await warmPreparedCatalogOwners(runtime);
      console.log("VINCENT_PREPARED_OWNERS_READY " + JSON.stringify({ version, ...warmup }));
    }
    for (const version of ["main", "candidate"]) {
      await prepareCountInstrumentation(runtimes.get(version));
    }

    for (const condition of ["cold", "warm"]) {
      for (let pairIndex = 0; pairIndex < 5; pairIndex += 1) {
        const mainFirst = (pairIndex + (side === "candidate" ? 1 : 0)) % 2 === 0;
        const order = mainFirst ? ["main", "candidate"] : ["candidate", "main"];
        for (const version of order) {
          const sample = await measureReload(runtimes.get(version), condition, "timing", pairIndex === 0, pairIndex);
          timingSamples.push(sample);
        }
      }
    }

    for (const version of ["main", "candidate"]) {
      countSamples.push(await measureReload(runtimes.get(version), "warm", "count", false, 100 + countSamples.length));
    }
  }
} finally {
  await Promise.allSettled(startupPromises);
  for (const runtime of runtimes.values()) await stopRuntime(runtime);
}

if (input.diagnosticOnly === true) {
  const sample = countSamples[0];
  console.log("VINCENT_HANDOFF_DIAGNOSTIC_ONLY " + JSON.stringify({ mainSha: MAIN_SHA, candidateSha: CANDIDATE_SHA, side, targetAgents: TARGET_AGENTS, preparedCatalogOwnerWarmup: sample?.preparedCatalogOwnerWarmup, handoffProbeResults: sample?.countEvidence?.handoffProbeResults, breakpointHits: sample?.countEvidence?.breakpointHits, gatewayBatchAgentCount: sample?.countEvidence?.gatewayBatchAgentCount, catalogOwnerTraces: sample?.countEvidence?.catalogOwnerTraces, objectCounts: sample?.countEvidence?.objectCounts, fingerprintCallerFrame: sample?.countEvidence?.fingerprintCallerFrame, serializationCallerFrame: sample?.countEvidence?.serializationCallerFrame, ownerAdvancesDuringHandoffWindow: sample?.countEvidence?.ownerAdvancesDuringHandoffWindow }));
  await rm(workRoot, { recursive: true, force: true });
  await new Promise((resolve) => process.stdout.write("", resolve));
  process.exit(0);
}

const report = {
  mainSha: MAIN_SHA,
  candidateSha: CANDIDATE_SHA,
  validationBaseSha: VALIDATION_BASE_SHA,
  targetAgents: TARGET_AGENTS,
  side,
  sampling: { mode: countOnly ? "counts-only" : "timing-and-counts", freshGatewayStartsPerVersionPerJob: 1, coldAndWarmShareGatewayPair: true, timingPairsPerCondition: countOnly ? 0 : 5, countProbesPerVersion: 1, countProbeCondition: "warm" },
  p95Evaluated: !countOnly,
  preparedCatalogOwnerWarmups: Object.fromEntries([...runtimes].map(([version, runtime]) => [version, runtime.preparedCatalogOwnerWarmup ?? null])),
  timingSamples,
  countSamples,
  fleetStatePreserved: [...timingSamples, ...countSamples].length > 0 && [...timingSamples, ...countSamples].every((sample) => sample.agentCount === TARGET_AGENTS && sample.modelSelectionValues?.length === 1 && sample.modelSelectionValues[0] === BENCHMARK_MODEL_PRIMARY),
  };
let p95Regression = false;
let serializationRegression = false;
if (!countOnly) for (const condition of ["cold", "warm"]) {
  const baselineSamples = timingSamples.filter((sample) => sample.condition === condition && sample.version === "main");
  const candidateSamples = timingSamples.filter((sample) => sample.condition === condition && sample.version === "candidate");
  for (const version of ["main", "candidate"]) {
    const samples = timingSamples.filter((sample) => sample.condition === condition && sample.version === version);
    report[condition + "." + version] = {
      handoffDurationMs: summary(samples, (sample) => sample.handoffDurationMs),
      agentsListDurationMs: summary(samples, (sample) => sample.agentsListDurationMs),
      eventLoopP95Ms: summary(samples, (sample) => sample.eventLoopDelay.p95Ms),
      eventLoopMaxMs: summary(samples, (sample) => sample.eventLoopDelay.maxMs),
    };
  }
  const baseline = report[condition + ".main"];
  const candidate = report[condition + ".candidate"];
  const increases = {
      handoffP95Percent: increasePercent(baseline.handoffDurationMs.p95, candidate.handoffDurationMs.p95),
      agentsListP95Percent: increasePercent(baseline.agentsListDurationMs.p95, candidate.agentsListDurationMs.p95),
      eventLoopP95Percent: increasePercent(baseline.eventLoopP95Ms.p95, candidate.eventLoopP95Ms.p95),
  };
  report[condition + ".comparison"] = {
    increases,
    correctnessPreserved: baselineSamples.every((sample) => sample.agentCount === TARGET_AGENTS)
      && candidateSamples.every((sample) => sample.agentCount === TARGET_AGENTS),
  };
  if (Object.values(increases).some((value) => value === null || value >= 20)) p95Regression = true;
}
const baselineCount = countSamples.find((sample) => sample.version === "main");
const candidateCount = countSamples.find((sample) => sample.version === "candidate");
const countTotal = (sample, field) => sample.countEvidence.objectCounts.reduce((total, object) => total + object[field], 0);
const baselineSerializations = countTotal(baselineCount, "actualSerializations");
const candidateSerializations = countTotal(candidateCount, "actualSerializations");
const baselineHelperCalls = countTotal(baselineCount, "hashHelperCalls");
const candidateHelperCalls = countTotal(candidateCount, "hashHelperCalls");
const baselineCacheHits = countTotal(baselineCount, "hashCacheHits");
const candidateCacheHits = countTotal(candidateCount, "hashCacheHits");
const runtimeConfigObjects = (sample) => sample.countEvidence.objectCounts.filter((object) => object.valueKind === "runtime-config");
const runtimeConfigSerializationTotal = (sample) => runtimeConfigObjects(sample).reduce((total, object) => total + object.actualSerializations, 0);
const runtimeConfigHelperTotal = (sample) => runtimeConfigObjects(sample).reduce((total, object) => total + object.hashHelperCalls, 0);
const baselineRuntimeConfigSerializations = runtimeConfigSerializationTotal(baselineCount);
const candidateRuntimeConfigSerializations = runtimeConfigSerializationTotal(candidateCount);
const baselineRuntimeConfigHelperCalls = runtimeConfigHelperTotal(baselineCount);
const candidateRuntimeConfigHelperCalls = runtimeConfigHelperTotal(candidateCount);
const stackHas = (stack, predicate) => Array.isArray(stack) && stack.some(predicate);
const requiredCallerObserved = (sample) =>
  sample.countEvidence.reloadStartHits === 1
  && sample.countEvidence.handoffReadStarted === true
  && sample.countEvidence.handoffReadResult?.ok === true
  && sample.countEvidence.handoffReadResult.agentCount === TARGET_AGENTS
  && sample.countEvidence.gatewayContextCaptured === true
  && sample.countEvidence.gatewayBatchHits > 0
  && sample.countEvidence.gatewayBatchAgentCount === TARGET_AGENTS
  && sample.countEvidence.batchInternalsCaptured === true
  && sample.countEvidence.breakpointHits.batchInternals > 0
  && sample.agentCount === TARGET_AGENTS
  && stackHas(sample.countEvidence.reloadStartCallerFrame, (frame) => frame.url?.endsWith("/src/gateway/server-reload-hot.ts"))
  && stackHas(sample.countEvidence.gatewayCallerFrame, (frame) => frame.function === "readPreparedServerMethodModelCatalogs")
  && stackHas(sample.countEvidence.batchInternalsCallerFrame, (frame) => frame.function === "readPreparedGatewayModelCatalogBatch");
const reloadCallerObserved = requiredCallerObserved(baselineCount) && requiredCallerObserved(candidateCount);
const environmentObjects = (sample) => sample.countEvidence.objectCounts.filter((object) => object.valueKind === "process.env");
const environmentSerializationTotal = (sample) => environmentObjects(sample).reduce((total, object) => total + object.actualSerializations, 0);
const environmentHelperTotal = (sample) => environmentObjects(sample).reduce((total, object) => total + object.hashHelperCalls, 0);
const baselineEnvironmentSerializations = environmentSerializationTotal(baselineCount);
const candidateEnvironmentSerializations = environmentSerializationTotal(candidateCount);
const baselineEnvironmentHelperCalls = environmentHelperTotal(baselineCount);
const candidateEnvironmentHelperCalls = environmentHelperTotal(candidateCount);
const previousPublishedConfigRecord = (sample) => sample.countEvidence.objectCounts.find((object) => object.objectId === sample.countEvidence.previousPublishedConfigObjectId);
const previousPublishedConfigSerializations = (sample) => previousPublishedConfigRecord(sample)?.actualSerializations ?? 0;
const baselinePreviousPublishedConfigSerializations = previousPublishedConfigSerializations(baselineCount);
const candidatePreviousPublishedConfigSerializations = previousPublishedConfigSerializations(candidateCount);
const environmentCallerObserved =
  stackHas(baselineCount.countEvidence.envSerializationCallerFrame, (frame) => frame.function === "effectiveEnvironmentFingerprint")
  && stackHas(candidateCount.countEvidence.envSerializationCallerFrame, (frame) => frame.function === "effectiveEnvironmentFingerprint")
  && stackHas(baselineCount.countEvidence.envSerializationCallerFrame, (frame) => frame.function === "prepareModelRuntimeOwner")
  && stackHas(candidateCount.countEvidence.envSerializationCallerFrame, (frame) => frame.function === "prepareModelRuntimeOwner");
report.serializationCountComparison = {
  condition: "unselected fixture/second model-name reload with a live agents.list client queued after publication",
  measuredCaller: "Gateway agents.list -> readPreparedServerMethodModelCatalogs -> readPreparedGatewayModelCatalogBatch, with prepared-owner environment hashing through effectiveEnvironmentFingerprint",
  actualSerializationTotals: { main: baselineSerializations, candidate: candidateSerializations },
  helperCallTotals: { main: baselineHelperCalls, candidate: candidateHelperCalls },
  cacheHitTotals: { main: baselineCacheHits, candidate: candidateCacheHits },
  runtimeConfigObjectActualSerializationTotals: { main: baselineRuntimeConfigSerializations, candidate: candidateRuntimeConfigSerializations },
  runtimeConfigObjectHelperCallTotals: { main: baselineRuntimeConfigHelperCalls, candidate: candidateRuntimeConfigHelperCalls },
  previousPublishedConfigObjectIds: { main: baselineCount.countEvidence.previousPublishedConfigObjectId, candidate: candidateCount.countEvidence.previousPublishedConfigObjectId },
  previousPublishedConfigActualSerializationTotals: { main: baselinePreviousPublishedConfigSerializations, candidate: candidatePreviousPublishedConfigSerializations },
  environmentActualSerializationTotals: { main: baselineEnvironmentSerializations, candidate: candidateEnvironmentSerializations },
  environmentHelperCallTotals: { main: baselineEnvironmentHelperCalls, candidate: candidateEnvironmentHelperCalls },
  environmentActualSerializationsSaved: baselineEnvironmentSerializations - candidateEnvironmentSerializations,
  environmentCaller: "effectiveEnvironmentFingerprint -> hashRuntimeConfigValue(process.env)",
  environmentCallerObserved,
  helperCallsSaved: baselineHelperCalls - candidateHelperCalls,
  runtimeConfigHelperCallsSaved: baselineRuntimeConfigHelperCalls - candidateRuntimeConfigHelperCalls,
  specificCallerSavingsUnit: "actual process.env JSON serializations in effectiveEnvironmentFingerprint",
  perObjectCounts: { main: baselineCount.countEvidence.objectCounts, candidate: candidateCount.countEvidence.objectCounts },
  runtimeReloadCallerObserved: reloadCallerObserved,
  previousOwnerConfigCallerStacks: { main: baselineCount.countEvidence.runtimeConfigSerializationCallerFrame, candidate: candidateCount.countEvidence.runtimeConfigSerializationCallerFrame },
  realAgentsListReads: { main: baselineCount.countEvidence.handoffReadResult, candidate: candidateCount.countEvidence.handoffReadResult },
  specificCallerSavings: baselineEnvironmentSerializations > candidateEnvironmentSerializations
    && baselineEnvironmentHelperCalls > candidateEnvironmentHelperCalls
    && environmentCallerObserved
    && reloadCallerObserved,
};
report.serializationCountComparison.optimizationDemonstrated = report.serializationCountComparison.specificCallerSavings;
if (candidateRuntimeConfigSerializations > baselineRuntimeConfigSerializations
    || candidateEnvironmentSerializations > baselineEnvironmentSerializations) serializationRegression = true;
console.log("VINCENT_BENCHMARK_SUMMARY " + JSON.stringify(report));
if (p95Regression) throw new Error("Candidate p95 increased by at least 20% (or the baseline was zero) for the 470-agent Gateway handoff");
if (serializationRegression) throw new Error("Candidate performed more runtime-config or environment serializations than main during the Gateway agents.list handoff");
if (!report.fleetStatePreserved || !reloadCallerObserved || !report.serializationCountComparison.optimizationDemonstrated || !report.serializationCountComparison.specificCallerSavings) {
  throw new Error("Vincent handoff proof needs a real " + TARGET_AGENTS + "-agent Gateway agents.list batch caller, exact published-config and environment serialization counts, and a measured specific-caller saving on the candidate: " + JSON.stringify(report.serializationCountComparison));
}
await rm(workRoot, { recursive: true, force: true });
NODE
