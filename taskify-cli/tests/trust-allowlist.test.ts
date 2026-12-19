import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { getPublicKey, nip19 } from "nostr-tools";
import { runCli, type CliDependencies } from "../dist/cli.js";
import { normalizePubkey, pubkeysMatch } from "../src/shared/pubkeys.ts";
import { captureConsole, harnessConfig, harnessDependencies, recordingRuntime } from "./helpers/cliHarness.ts";

/**
 * Trust is a display label; only the opt-in allowlist restricts inbound shares. These run the real
 * command tree with a recording transport, so no key, board, or relay is real.
 */

const cli = path.resolve(import.meta.dirname, "../dist/index.js");

function isolatedHome(): string {
  const fixture = mkdtempSync(path.join(tmpdir(), "taskify-trust-"));
  mkdirSync(path.join(fixture, ".taskify-cli"), { recursive: true });
  return fixture;
}

/** Runs the bundled CLI against a disposable HOME, without a terminal. */
function runIsolated(home: string, args: string[], input = "") {
  const loader = path.join(home, "isolate.mjs");
  writeFileSync(loader, `import os from 'node:os'; import { syncBuiltinESMExports } from 'node:module'; os.homedir = () => ${JSON.stringify(home)}; syncBuiltinESMExports();`);
  const env = { ...process.env };
  delete env.TASKIFY_NSEC;
  return spawnSync(process.execPath, ["--import", pathToFileURL(loader).href, cli, ...args], {
    env, input, encoding: "utf8", timeout: 20_000,
  });
}

test("trust add validates and normalizes public keys instead of storing arbitrary text", () => {
  const home = isolatedHome();
  const config = () => JSON.parse(readFileSync(path.join(home, ".taskify-cli/config.json"), "utf8"));
  try {
    assert.equal(runIsolated(home, ["trust", "add", "not-a-key"]).status, 1);
    assert.equal(runIsolated(home, ["trust", "add", ""]).status, 1);
    assert.equal(runIsolated(home, ["trust", "add", "npub1invalid"]).status, 1);
    assert.equal(existsSync(path.join(home, ".taskify-cli/config.json")), false, "a rejected key writes nothing");

    const secret = new Uint8Array(32).fill(7);
    const hex = getPublicKey(secret);
    const npub = nip19.npubEncode(hex);

    // Hex in, npub out: one canonical stored form.
    const addedHex = runIsolated(home, ["trust", "add", hex]);
    assert.equal(addedHex.status, 0, addedHex.stderr);
    assert.match(addedHex.stdout, /blocks nobody|does not block/);
    assert.deepEqual(config().profiles.default.trustedNpubs, [npub]);

    // Adding the same key in its other spelling does not duplicate it.
    assert.equal(runIsolated(home, ["trust", "add", npub]).status, 0);
    assert.deepEqual(config().profiles.default.trustedNpubs, [npub]);

    const listed = runIsolated(home, ["trust", "list"]);
    assert.match(listed.stdout, new RegExp(npub));
    assert.match(listed.stdout, /accepted from anyone/, "the allowlist is off by default");
    const listedJson = JSON.parse(runIsolated(home, ["trust", "list", "--json"]).stdout);
    assert.equal(listedJson.version, 1);
    assert.equal(listedJson.ok, true);
    assert.equal(listedJson.command, "trust.list");
    assert.deepEqual(listedJson.data, { trustedNpubs: [npub], inboundShareAllowlistOnly: false });

    // Removing by the other spelling works too.
    assert.equal(runIsolated(home, ["trust", "remove", hex]).status, 0);
    assert.deepEqual(config().profiles.default.trustedNpubs, []);
    assert.equal(runIsolated(home, ["trust", "remove", hex]).status, 1, "not in the list");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("the allowlist is opt-in, and an empty allowlist accepts nobody", () => {
  const home = isolatedHome();
  const config = () => JSON.parse(readFileSync(path.join(home, ".taskify-cli/config.json"), "utf8"));
  try {
    assert.match(runIsolated(home, ["trust", "allowlist", "status"]).stdout, /^off$/m);
    const on = runIsolated(home, ["trust", "allowlist", "on"]);
    assert.equal(on.status, 0, on.stderr);
    assert.equal(config().profiles.default.inboundShareAllowlistOnly, true);
    assert.match(on.stdout, /empty list accepts nobody/);
    assert.match(on.stdout, /does not stop relay delivery/);
    assert.match(runIsolated(home, ["trust", "allowlist", "status"]).stdout, /^on$/m);
    assert.equal(runIsolated(home, ["trust", "allowlist", "sideways"]).status, 1);

    // The empty-list rule is enforced end to end below: with the allowlist on and nothing
    // marked, no share is applied.
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("pubkey helpers accept hex and npub, and match across spellings", () => {
  const hex = getPublicKey(new Uint8Array(32).fill(3));
  assert.equal(normalizePubkey(hex.toUpperCase()), hex);
  assert.equal(normalizePubkey(nip19.npubEncode(hex)), hex);
  assert.equal(normalizePubkey("  " + hex + "  "), hex);
  for (const bad of ["", "npub1", "0x1234", "zz".repeat(32), hex.slice(0, 62)]) {
    assert.equal(normalizePubkey(bad), null, bad);
  }
  assert.equal(pubkeysMatch([nip19.npubEncode(hex)], hex.toUpperCase()), true);
  assert.equal(pubkeysMatch([hex], "cd".repeat(32)), false);
  assert.equal(pubkeysMatch(undefined, hex), false);
  assert.equal(pubkeysMatch([42 as unknown as string], hex), false);
});

test("share inbox applies and lists only allowed senders when the allowlist is on", async () => {
  const allowed = "ab".repeat(32);
  const blocked = "cd".repeat(32);
  const inbox = [
    { wrapId: "w1", rumorId: "r1", senderPubkey: allowed, createdAt: 2, raw: "", envelope: { v: 1, kind: "taskify-share", item: { type: "task", title: "Allowed" } } },
    { wrapId: "w2", rumorId: "r2", senderPubkey: blocked, createdAt: 1, raw: "", envelope: { v: 1, kind: "taskify-share", item: { type: "task", title: "Blocked" } } },
  ];
  const config = structuredClone(harnessConfig);
  config.trustedNpubs = [nip19.npubEncode(allowed)];
  config.profiles.test.trustedNpubs = config.trustedNpubs;

  const run = (allowlistOnly: boolean, argv: string[]) => {
    const value: TaskifyConfig = structuredClone(config);
    value.inboundShareAllowlistOnly = allowlistOnly;
    const { runtime, calls } = recordingRuntime({
      getDefaultBoardId: () => "board-1",
      createTaskFull: async (input: { title: string }) => ({ id: input.title, boardId: "board-1", title: input.title, completed: false }),
    });
    const harness = harnessDependencies(runtime, {
      shareTransport: {
        send: async () => {},
        fetchInbox: async () => inbox as never,
      },
    }, value);
    return captureConsole(() => runCli(["node", "taskify", ...argv], harness.dependencies))
      .then((result) => ({ ...result, calls, saved: harness.saved }));
  };

  const on = await run(true, ["share", "inbox", "--apply"]);
  assert.equal(on.status, 0, on.stderr.join("\n"));
  assert.deepEqual(on.calls.filter((call) => call[0] === "createTaskFull").map((call) => (call[1] as { title: string }).title), ["Allowed"]);
  assert.deepEqual(on.saved.at(-1)?.processedInboxRumorIds, ["r1"], "the blocked share is not marked processed");

  // Displaying follows the same rule as applying.
  const shown = await run(true, ["share", "inbox", "--json"]);
  assert.deepEqual(JSON.parse(shown.stdout.join("\n")).map((item: { envelope: { item: { title: string } } }) => item.envelope.item.title), ["Allowed"]);

  const off = await run(false, ["share", "inbox", "--apply"]);
  assert.deepEqual(off.calls.filter((call) => call[0] === "createTaskFull").map((call) => (call[1] as { title: string }).title), ["Allowed", "Blocked"]);
  assert.deepEqual(off.saved.at(-1)?.processedInboxRumorIds, ["r1", "r2"]);
});

test("sync imports a shared board only from an allowed sender", async () => {
  const allowed = "ab".repeat(32);
  const blocked = "cd".repeat(32);
  const share = (sender: string, boardId: string) => ({
    wrapId: `w-${boardId}`, rumorId: `r-${boardId}`, senderPubkey: sender, createdAt: 1, raw: "",
    envelope: { v: 1, kind: "taskify-share", item: { type: "board", boardId, boardName: boardId, relays: [] } },
  });
  const config = structuredClone(harnessConfig);
  config.boards = [];
  config.profiles.test.boards = [];
  config.trustedNpubs = [allowed];
  config.profiles.test.trustedNpubs = [allowed];

  const run = (allowlistOnly: boolean) => {
    const value = structuredClone(config);
    value.inboundShareAllowlistOnly = allowlistOnly;
    // A relay session that holds no account backup, so `sync` falls through to the share inbox.
    const fakeSession = {
      async init() {},
      async shutdown() {},
      async relayStatuses() { return []; },
      async fetchEvents() { return []; },
    };
    const { runtime } = recordingRuntime({});
    const harness = harnessDependencies(runtime, {
      createCliNostrSession: () => ({ session: fakeSession as never, relays: [], secretKeyHex: "01".repeat(32) }),
      shareTransport: { send: async () => {}, fetchInbox: async () => [share(allowed, "board-ok"), share(blocked, "board-no")] as never },
    }, value);
    return captureConsole(() => runCli(["node", "taskify", "sync", "--catalog-only"], harness.dependencies))
      .then((result) => ({ ...result, output: harness.output, saved: harness.saved }));
  };

  const on = await run(true);
  assert.equal(on.status, 0, on.stderr.join("\n"));
  const onData = (on.output[0] as { data: { boardShares: { boardsAdded: number } } }).data;
  assert.equal(onData.boardShares.boardsAdded, 1, "the blocked share did not become a board");
  assert.deepEqual(on.saved.at(-1)?.boards.map((board) => board.id), ["board-ok"]);

  const off = await run(false);
  assert.equal(off.status, 0, off.stderr.join("\n"));
  assert.equal((off.output[0] as { data: { boardShares: { boardsAdded: number } } }).data.boardShares.boardsAdded, 2);
  assert.deepEqual(off.saved.at(-1)?.boards.map((board) => board.id).sort(), ["board-no", "board-ok"]);
});

test("an invitation from a sender outside the allowlist is not resolved for RSVP", async () => {
  const secretKey = new Uint8Array(32).fill(1);
  const attendeeHex = getPublicKey(secretKey);
  const organizer = "ef".repeat(32);
  const eventId = "11111111-2222-4333-8444-555555555555";
  const invitation = {
    wrapId: "w", rumorId: "invite", senderPubkey: organizer, createdAt: 1, raw: "",
    envelope: { v: 1, kind: "taskify-share", item: {
      type: "event", eventId, canonical: `30310:${"aa".repeat(32)}:${eventId}`, view: `30311:${"aa".repeat(32)}:${eventId}`,
      eventKey: "k", inviteToken: "t", title: "Dinner", relays: ["wss://board.example"],
    } },
  };
  const run = (allowlistOnly: boolean) => {
    const config = structuredClone(harnessConfig);
    config.trustedNpubs = [];
    config.profiles.test.trustedNpubs = [];
    config.inboundShareAllowlistOnly = allowlistOnly;
    const published: unknown[] = [];
    const withStandaloneSession = (async (open: { relays: string[] }, work: (session: unknown) => Promise<unknown>) =>
      work({ async publish(template: unknown) { published.push(template); return { event: { id: "e".repeat(64), pubkey: attendeeHex, sig: "s" }, relays: open.relays }; } })) as NonNullable<CliDependencies["withStandaloneSession"]>;
    const { runtime } = recordingRuntime({});
    const harness = harnessDependencies(runtime, {
      withStandaloneSession,
      shareTransport: { send: async () => {}, fetchInbox: async () => [invitation] as never },
    }, config);
    return captureConsole(() => runCli(["node", "taskify", "event", "rsvp", eventId, "accepted"], harness.dependencies))
      .then((result) => ({ ...result, published }));
  };

  const blocked = await run(true);
  assert.equal(blocked.status, 1);
  assert.match(blocked.stderr.join("\n"), /No invitation to event/);
  assert.deepEqual(blocked.published, [], "nothing is published for a sender outside the allowlist");

  const allowed = await run(false);
  assert.equal(allowed.status, 0, allowed.stderr.join("\n"));
  assert.equal(allowed.published.length, 1);
});
