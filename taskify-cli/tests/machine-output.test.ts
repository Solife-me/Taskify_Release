import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { nip19 } from "nostr-tools";
import { runCli, type CliDependencies } from "../dist/cli.js";
import { captureConsole, harnessConfig, harnessDependencies, recordingRuntime } from "./helpers/cliHarness.ts";

/**
 * Machine mode writes one parseable JSON value to stdout and sends progress to stderr. These
 * exercise the two commands called out in the report plus the core list workflow.
 */

const cli = path.resolve(import.meta.dirname, "../dist/index.js");
const key = nip19.nsecEncode(Uint8Array.from({ length: 32 }, () => 1));

function fixtureHome(profile: Record<string, unknown> = {}) {
  const home = mkdtempSync(path.join(tmpdir(), "taskify-machine-"));
  mkdirSync(path.join(home, ".taskify-cli"), { recursive: true });
  writeFileSync(path.join(home, ".taskify-cli/config.json"), JSON.stringify({
    activeProfile: "default",
    profiles: { default: { relays: [], trustedNpubs: [], securityMode: "moderate", securityEnabled: true, boards: [], taskReminders: {}, ...profile } },
  }), { mode: 0o600 });
  return home;
}

function run(home: string, args: string[]) {
  const loader = path.join(home, "isolate.mjs");
  writeFileSync(loader, `import os from 'node:os'; import { syncBuiltinESMExports } from 'node:module'; os.homedir = () => ${JSON.stringify(home)}; syncBuiltinESMExports();`);
  const env = { ...process.env };
  delete env.TASKIFY_NSEC;
  return spawnSync(process.execPath, ["--import", pathToFileURL(loader).href, cli, ...args], {
    env, input: "", encoding: "utf8", timeout: 20_000,
  });
}

function parseSingleJson(stdout: string) {
  const trimmed = stdout.trim();
  assert.notEqual(trimmed, "", "stdout must carry a value");
  return JSON.parse(trimmed);
}

test("doctor accepts --json and writes one envelope to stdout", async () => {
  const { runtime } = recordingRuntime({});
  const fakeSession = {
    async init() {},
    async shutdown() {},
    relayStatuses() {
      return [{ url: "wss://relay.example", connected: true, authRequired: false, minPowDifficulty: 0 }];
    },
  };
  const harness = harnessDependencies(runtime, {
    createCliNostrSession: () => ({ session: fakeSession as never, relays: ["wss://relay.example"], secretKeyHex: "01".repeat(32) }),
  });
  const result = await captureConsole(() => runCli(["node", "taskify", "doctor", "--json"], harness.dependencies));

  // The flag is accepted (not "unknown option"); the envelope is on the JSON writer.
  assert.notEqual(result.status, 2);
  assert.equal(harness.output.length, 1, "exactly one machine value");
  const envelope = harness.output[0] as { version: number; ok: boolean; command: string; data: { healthy: boolean; checks: Record<string, unknown> } };
  assert.equal(envelope.version, 1);
  assert.equal(envelope.ok, true);
  assert.equal(envelope.command, "doctor");
  assert.equal(typeof envelope.data.healthy, "boolean");
  assert.ok(envelope.data.checks.identity);
});

test("doctor --json reports a relay failure in the same envelope on stdout", async () => {
  const { runtime } = recordingRuntime({});
  const fakeSession = {
    async init() {},
    async shutdown() {},
    relayStatuses() { return []; },
  };
  const harness = harnessDependencies(runtime, {
    createCliNostrSession: () => ({ session: fakeSession as never, relays: ["wss://relay.example"], secretKeyHex: "01".repeat(32) }),
  });
  const result = await captureConsole(() => runCli(["node", "taskify", "doctor", "--json"], harness.dependencies));
  assert.equal(result.status, 1, "no connected relay is a failed check");
  assert.equal(harness.output.length, 1);
  const envelope = harness.output[0] as { ok: boolean; command: string; data: { healthy: boolean } };
  assert.equal(envelope.ok, true);
  assert.equal(envelope.command, "doctor");
  assert.equal(envelope.data.healthy, false);
});

test("profile fetch-meta --json for a missing profile writes one JSON envelope and progress to stderr", () => {
  const home = fixtureHome({ nsec: key });
  try {
    const result = run(home, ["profile", "fetch-meta", "nosuch", "--json"]);
    assert.equal(result.status, 1);
    assert.equal(result.stderr.trim(), "", "no plain-text diagnostics on stderr in JSON mode");
    const value = parseSingleJson(result.stdout);
    assert.equal(value.version, 1);
    assert.equal(value.ok, false);
    assert.equal(value.command, "profile.fetch-meta");
    assert.equal(value.error.code, "CONFIG_INVALID");
    assert.match(value.error.message, /Profile not found/);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("list --json returns one envelope for an empty result and writes no stdout progress", async () => {
  const { runtime } = recordingRuntime({ listTasks: async () => [] });
  const harness = harnessDependencies(runtime);
  const result = await captureConsole(() => runCli(["node", "taskify", "list", "--json", "--status", "any"], harness.dependencies));

  assert.equal(result.status, 0);
  assert.deepEqual(result.stdout, [], "the JSON is written through the injected writer");
  const envelope = harness.output[0] as { ok: boolean; command: string; data: { tasks: unknown[]; count: number } };
  assert.equal(envelope.ok, true);
  assert.equal(envelope.command, "task.list");
  assert.deepEqual(envelope.data.tasks, []);
  assert.equal(envelope.data.count, 0);
});

test("list --json reports a runtime error as one failure envelope with a stable code", async () => {
  const { runtime } = recordingRuntime({ listTasks: async () => { throw new Error("relay connection refused"); } });
  const harness = harnessDependencies(runtime);
  const result = await captureConsole(() => runCli(["node", "taskify", "list", "--json"], harness.dependencies));

  assert.equal(result.status, 75, "temporary transport failures are retryable");
  const envelope = harness.output.at(-1) as { ok: boolean; command: string; error: { code: string; retryable: boolean } };
  assert.equal(envelope.ok, false);
  assert.equal(envelope.command, "task.list");
  assert.equal(envelope.error.code, "TEMPORARY_CONNECTIVITY");
  assert.equal(envelope.error.retryable, true);
});

test("the core list envelope is the versioned shape machine clients parse", () => {
  const home = fixtureHome({
    nsec: key,
    defaultLocation: { boardId: "board-a", listId: "todo" },
    boards: [{ id: "board-a", name: "Personal", kind: "lists", columns: [{ id: "todo", name: "Todo" }] }],
  });
  try {
    // No relay is reachable here, so this checks the startup failure path stays JSON and one value.
    const result = run(home, ["list", "--in", "Personal/Todo", "--json"]);
    const value = parseSingleJson(result.stdout);
    assert.equal(value.version, 1);
    assert.equal(typeof value.ok, "boolean");
    assert.equal(value.command.startsWith("task."), true);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
