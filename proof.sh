#!/usr/bin/env bash
set -euo pipefail

case "${PROOF_SIDE:-}" in
  base|candidate) ;;
  *) echo "PROOF_SIDE must be base or candidate" >&2; exit 2 ;;
esac

proof_test="src/cli/update-cli/event-preview-proof.test.ts"
trap 'rm -f "$proof_test"' EXIT
cat > "$proof_test" <<'TEST'
import { expect, it, vi } from "vitest";
import { defaultRuntime } from "../../runtime.js";
import { invokeUpdateCli } from "../update-cli-invocation.test-support.js";
import { installFreshUpdateFixture } from "./update-command-fresh.test-support.js";

installFreshUpdateFixture();

it("reports actual dry-run restart intent for an absent local Gateway", async () => {
  expect(process.platform).toBe("linux");
  vi.spyOn(defaultRuntime, "log").mockImplementation(() => undefined);

  await invokeUpdateCli({ tag: "2026.9.4", yes: true, json: true, dryRun: true });
  const preview = vi.mocked(defaultRuntime.writeJson).mock.calls.at(-1)?.[0] as {
    actions?: string[];
    restart?: boolean;
  };
  expect(preview.restart).toBe(true);
  expect(preview.actions?.at(-1)).toBe(
    process.env.PROOF_SIDE === "base"
      ? "Restart gateway service and run doctor checks"
      : "Skip local Gateway restart (no Gateway service or listener is running) and run doctor checks",
  );

  vi.mocked(defaultRuntime.writeJson).mockClear();
  vi.mocked(defaultRuntime.log).mockClear();
  await invokeUpdateCli({ tag: "2026.9.4", yes: true, dryRun: true });
  expect(vi.mocked(defaultRuntime.log).mock.calls.flat().join("\n")).toContain(
    process.env.PROOF_SIDE === "base"
      ? "Restart gateway service and run doctor checks"
      : "Skip local Gateway restart (no Gateway service or listener is running) and run doctor checks",
  );

  vi.mocked(defaultRuntime.writeJson).mockClear();
  await invokeUpdateCli({ tag: "2026.9.4", yes: true, restart: false, dryRun: true });
  const negativeControl = vi.mocked(defaultRuntime.writeJson).mock.calls.at(-1)?.[0] as {
    actions?: string[];
  };
  expect(negativeControl.actions?.at(-1)).toBe("Skip restart (because --no-restart is set)");
});
TEST

pnpm exec vitest run "$proof_test" --maxWorkers=1
