import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { nip19 } from "nostr-tools";
import { startMockRelay } from "../../taskify-runtime-nostr/tests/helpers/mockRelay.ts";

/**
 * The documented agent workflow against a real CLI process and a loopback relay, with a
 * disposable profile. No public relay or real key is involved.
 *
 * board create -> config set default-list -> add -> list -> show -> done, with an idempotent
 * retry and a read-back that checks the original creation time survived completion.
 */

const cli = path.resolve(import.meta.dirname, "../dist/index.js");
const secret = new Uint8Array(32).fill(5);
const nsec = nip19.nsecEncode(secret);

type Run = { status: number | null; stdout: string; stderr: string };

/**
 * Runs the CLI asynchronously. The mock relay runs in this process, so a blocking spawn would
 * prevent it from answering the child's WebSocket connections.
 */
async function run(home: string, args: string[]): Promise<Run> {
  const loader = path.join(home, "isolate.mjs");
  writeFileSync(loader, `import os from 'node:os'; import { syncBuiltinESMExports } from 'node:module'; os.homedir = () => ${JSON.stringify(home)}; syncBuiltinESMExports();`);
  const env = { ...process.env };
  delete env.TASKIFY_NSEC;
  return await new Promise<Run>((resolve, reject) => {
    const child = spawn(process.execPath, ["--import", pathToFileURL(loader).href, cli, ...args], {
      env, stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", (chunk) => { stdout += chunk; });
    child.stderr.setEncoding("utf8").on("data", (chunk) => { stderr += chunk; });
    child.once("error", reject);
    child.once("close", (status) => resolve({ status, stdout, stderr }));
  });
}

function envelope(result: Run, command: string) {
  assert.equal(result.status, 0, result.stderr);
  const lines = result.stdout.trim().split("\n");
  assert.equal(lines.length, 1, `one JSON value, got:\n${result.stdout}`);
  const value = JSON.parse(lines[0]);
  assert.equal(value.version, 1);
  assert.equal(value.ok, true, JSON.stringify(value));
  assert.equal(value.command, command);
  return value;
}

test("the board -> default list -> add -> list -> show -> done workflow keeps its creation time", async () => {
  const relay = await startMockRelay();
  const home = mkdtempSync(path.join(tmpdir(), "taskify-e2e-"));
  const configDir = path.join(home, ".taskify-cli");
  mkdirSync(configDir, { recursive: true });
  writeFileSync(path.join(configDir, "config.json"), JSON.stringify({
    activeProfile: "default",
    profiles: {
      default: {
        nsec,
        relays: [relay.url],
        defaultBoard: "",
        trustedNpubs: [],
        securityMode: "moderate",
        securityEnabled: true,
        boards: [],
        taskReminders: {},
      },
    },
  }), { mode: 0o600 });

  try {
    // A fresh board with one list.
    const created = await run(home, ["board", "create", "Agent Board", "--columns", "Queue"]);
    assert.equal(created.status, 0, created.stderr);
    const config = JSON.parse(readFileSync(path.join(configDir, "config.json"), "utf8"));
    const board = config.profiles.default.boards[0];
    assert.equal(board.name, "Agent Board");
    assert.equal(board.columns[0].name, "Queue");

    const defaulted = await run(home, ["config", "set", "default-list", "Agent Board", "Queue"]);
    assert.equal(defaulted.status, 0, defaulted.stderr);
    assert.match(defaulted.stdout, /Default list set/);

    // Create, then retry with the same idempotency key: same task id, no duplicate.
    const first = envelope(await run(home, [
      "add", "Ship the release", "--in", "Agent Board/Queue", "--idempotency-key", "ship-release",
    ]), "task.create");
    const taskId = first.data.task.id as string;
    assert.equal(first.data.idempotentReplay, false);

    const retry = envelope(await run(home, [
      "add", "Ship the release", "--in", "Agent Board/Queue", "--idempotency-key", "ship-release",
    ]), "task.create");
    assert.equal(retry.data.task.id, taskId, "the retry converges on the same task");
    assert.equal(retry.data.idempotentReplay, true);

    const listed = envelope(await run(home, ["list", "--in", "Agent Board/Queue"]), "task.list");
    assert.deepEqual((listed.data.tasks as Array<{ id: string }>).map((task) => task.id), [taskId]);

    const shown = envelope(await run(home, ["show", taskId, "--in", "Agent Board"]), "task.get");
    const createdAt = shown.data.task.createdAt as number;
    assert.equal(typeof createdAt, "number");
    assert.equal(shown.data.task.completed, false);

    const done = envelope(await run(home, ["done", taskId, "--in", "Agent Board"]), "task.done");
    assert.equal(done.data.task.completed, true);
    assert.equal(done.data.task.createdAt, createdAt, "completion keeps the creation time");
    assert.equal(typeof done.data.task.completedAt, "string");
    assert.notEqual(done.data.task.updatedAt, done.data.task.completedAt);

    // Read it back from the relay through a fresh command, rather than trusting the response.
    const readBack = envelope(await run(home, ["show", taskId, "--in", "Agent Board"]), "task.get");
    assert.equal(readBack.data.task.completed, true);
    assert.equal(readBack.data.task.createdAt, createdAt, "the relay read keeps the creation time");
    assert.equal(readBack.data.task.completedAt, done.data.task.completedAt);

    // `--status any` includes the completed task, `--status open` excludes it.
    const anyStatus = envelope(await run(home, ["list", "--in", "Agent Board/Queue", "--status", "any"]), "task.list");
    assert.deepEqual((anyStatus.data.tasks as Array<{ id: string }>).map((task) => task.id), [taskId]);
    const openOnly = envelope(await run(home, ["list", "--in", "Agent Board/Queue"]), "task.list");
    assert.deepEqual(openOnly.data.tasks, []);
  } finally {
    await relay.close();
    rmSync(home, { recursive: true, force: true });
  }
});
