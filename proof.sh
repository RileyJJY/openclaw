#!/usr/bin/env bash
set -euo pipefail

case "${PROOF_SIDE:-}" in
  base|candidate) ;;
  *) echo "PROOF_SIDE must be base or candidate" >&2; exit 2 ;;
esac

pnpm exec tsx --eval '
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  OOM_SCORE_RESTORE_EXEC_ENV_SCRIPT,
  OOM_SCORE_WRAP_SCRIPT,
} from "./src/process/linux-oom-score-spawn.ts";

const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "openclaw-oom-proof-"));
try {
  const blockedTarget = path.join(tempDir, "directory-target");
  fs.mkdirSync(blockedTarget);
  const scripts = [OOM_SCORE_WRAP_SCRIPT, OOM_SCORE_RESTORE_EXEC_ENV_SCRIPT];
  for (const script of scripts) {
    const child = spawnSync(
      "/bin/bash",
      [
        "-c",
        script.replace("/proc/self/oom_score_adj", blockedTarget),
        "/bin/sh",
        "-c",
        "printf child-ok",
      ],
      { argv0: "sh", encoding: "utf8" },
    );
    assert.equal(child.status, 0, `${process.env.PROOF_SIDE}: child exit`);
    assert.equal(child.stdout, "child-ok", `${process.env.PROOF_SIDE}: child stdout`);
    if (process.env.PROOF_SIDE === "base") {
      assert.match(child.stderr, /Is a directory/, "base must expose the failed wrapper write");
    } else {
      assert.equal(child.stderr, "", "candidate wrapper stderr");
    }
  }
  console.log(`${process.env.PROOF_SIDE}: both wrapper scripts; child exit/stdout preserved; ${process.env.PROOF_SIDE === "base" ? "blocked-write error observed" : "blocked-write error suppressed"}`);
} finally {
  fs.rmSync(tempDir, { recursive: true, force: true });
}
'
