import { describe, expect, it } from "vitest";
import {
  formatInvalidConfigRecoveryHint,
  formatInvalidConfigRepairHint,
} from "./config-recovery-hints.js";

function invalidSyntaxSnapshot(): Parameters<typeof formatInvalidConfigRepairHint>[0] {
  return {
    valid: false,
    issues: [{ errorCode: "CONFIG_SOURCE_INVALID" }],
    warnings: [],
    legacyIssues: [],
    readError: undefined,
  } as unknown as Parameters<typeof formatInvalidConfigRepairHint>[0];
}

describe("config recovery hints for syntax errors", () => {
  it("does not recommend doctor --fix and names adjacent recovery copies", () => {
    const hint = formatInvalidConfigRepairHint(invalidSyntaxSnapshot(), "to repair, then retry.");

    expect(hint).not.toContain("doctor --fix");
    expect(hint).toContain(".last-good");
    expect(hint).toContain(".bak");
  });

  it("distinguishes syntax errors from config issues Doctor can repair", () => {
    const hint = formatInvalidConfigRecoveryHint();

    expect(hint).toContain("cannot repair JSON/JSON5 syntax errors");
    expect(hint).toContain(".last-good");
    expect(hint).toContain(".bak");
  });
});
