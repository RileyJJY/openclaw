#!/usr/bin/env bash
set -euo pipefail

: "${PROOF_SIDE:?PROOF_SIDE must be base or candidate}"
if [[ "$PROOF_SIDE" != "base" && "$PROOF_SIDE" != "candidate" ]]; then
  echo "unsupported PROOF_SIDE=$PROOF_SIDE" >&2
  exit 2
fi
command -v git-lfs >/dev/null 2>&1 || {
  archive=/work/git-lfs-linux-amd64-v3.8.1.tar.gz
  curl --fail --location --silent --show-error \
    https://github.com/git-lfs/git-lfs/releases/download/v3.8.1/git-lfs-linux-amd64-v3.8.1.tar.gz \
    --output "$archive"
  printf '%s  %s\n' e72cf723a4a660438862282e8aecf3885fc8123e88bfcad534cf6b941a354b75 "$archive" \
    | sha256sum --check --status
  tar -xzf "$archive" -C /work
  install -m 0755 /work/git-lfs-3.8.1/git-lfs /work/bin/git-lfs
}
git-lfs version

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
state="$root/state"
mkdir -p "$state"
export OPENCLAW_STATE_DIR="$state"
export OPENCLAW_CONFIG_PATH="$root/config.json"

node --import tsx/esm --input-type=module <<'NODE'
import { createGlobalDatabase } from "./src/snapshot/local-repository.schema.test-support.ts";
import { resolveOpenClawStateSqlitePath } from "./src/state/openclaw-state-db.paths.ts";
createGlobalDatabase(resolveOpenClawStateSqlitePath(process.env));
NODE

run_backup() {
  node --import tsx/esm src/entry.ts backup git "$@"
}

lfs_repo="$root/lfs-repo"
mkdir -m 700 "$lfs_repo"
git -C "$lfs_repo" init -q
git -C "$lfs_repo" lfs install --local --skip-repo >/dev/null
git -C "$lfs_repo" lfs track '*.jsonl' >/dev/null

if [[ "$PROOF_SIDE" == "base" ]]; then
  run_backup create --repository "$lfs_repo" --global --json >"$root/lfs-create.out" 2>&1
  commit=$(git -C "$lfs_repo" rev-parse HEAD)
  git -C "$lfs_repo" show "$commit:global/tables/schema_meta.jsonl" >"$root/committed-table"
  if ! head -n 1 "$root/committed-table" | rg -q '^version https://git-lfs.github.com/spec/v1$'; then
    echo "base did not commit an LFS pointer" >&2
    exit 1
  fi
  if run_backup verify --repository "$lfs_repo" --global --json >"$root/lfs-verify.out" 2>&1; then
    echo "base unexpectedly verified an LFS pointer backup" >&2
    exit 1
  fi
  if run_backup restore --repository "$lfs_repo" --global --target "$root/lfs-restored.sqlite" --json >"$root/lfs-restore.out" 2>&1; then
    echo "base unexpectedly restored an LFS pointer backup" >&2
    exit 1
  fi
  echo "base: create committed $commit with an LFS pointer; verify and restore both failed as reported"
else
  if run_backup create --repository "$lfs_repo" --global --json >"$root/lfs-create.out" 2>&1; then
    echo "candidate unexpectedly reported success for an LFS-transformed backup" >&2
    exit 1
  fi
  if ! rg -q 'was transformed by a Git clean filter' "$root/lfs-create.out"; then
    echo "candidate failed without the expected clean-filter diagnostic" >&2
    tail -n 20 "$root/lfs-create.out" >&2
    exit 1
  fi
  if git -C "$lfs_repo" rev-parse --verify HEAD >/dev/null 2>&1; then
    echo "candidate advanced HEAD despite rejecting the transformed backup" >&2
    exit 1
  fi
  echo "candidate: create rejected the LFS-transformed table before committing"
fi

plain_repo="$root/plain-repo"
mkdir -m 700 "$plain_repo"
git -C "$plain_repo" init -q
run_backup create --repository "$plain_repo" --global --json >"$root/plain-create.out" 2>&1
run_backup verify --repository "$plain_repo" --global --json >"$root/plain-verify.out" 2>&1
run_backup restore --repository "$plain_repo" --global --target "$root/plain-restored.sqlite" --json >"$root/plain-restore.out" 2>&1
node --input-type=module - "$root/plain-restored.sqlite" <<'NODE'
import { DatabaseSync } from "node:sqlite";
const database = new DatabaseSync(process.argv[2], { readOnly: true });
const result = database.prepare("PRAGMA integrity_check").get();
database.close();
if (result?.integrity_check !== "ok") {
  throw new Error(`SQLite integrity_check failed: ${JSON.stringify(result)}`);
}
NODE
echo "$PROOF_SIDE: plain-Git negative control created, verified, restored, and passed SQLite integrity_check"
