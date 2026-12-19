import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { getPublicKey, nip19 } from "nostr-tools";

const cli = path.resolve(import.meta.dirname, "../dist/index.js");

/** A disposable HOME with the CLI's config directory, isolated from the developer's. */
function fixtureHome(): string {
  const home = mkdtempSync(path.join(tmpdir(), "taskify-setup-"));
  mkdirSync(path.join(home, ".taskify-cli"), { recursive: true });
  return home;
}

function run(home: string, args: string[], input = "") {
  const loader = path.join(home, "isolate.mjs");
  writeFileSync(loader, `import os from 'node:os'; import { syncBuiltinESMExports } from 'node:module'; os.homedir = () => ${JSON.stringify(home)}; syncBuiltinESMExports();`);
  const env = { ...process.env };
  delete env.TASKIFY_NSEC;
  return spawnSync(process.execPath, ["--import", pathToFileURL(loader).href, cli, ...args], {
    env, input, encoding: "utf8", timeout: 20_000,
  });
}

const config = (home: string) => JSON.parse(readFileSync(path.join(home, ".taskify-cli/config.json"), "utf8"));

test("setup without input reports the non-interactive commands instead of a Node warning", () => {
  const home = fixtureHome();
  try {
    const result = run(home, ["setup"]);
    assert.equal(result.status, 1, result.stderr);
    assert.equal(result.stdout, "", "no half-written prompt output on stdout");
    assert.match(result.stderr, /input ended|needs answers on standard input/);
    assert.match(result.stderr, /taskify setup --generate/);
    assert.match(result.stderr, /--import -/);
    assert.doesNotMatch(result.stderr, /unsettled top-level await|Warning: Detected/);
    // Nothing was written, so a later run starts clean.
    assert.equal(existsSync(path.join(home, ".taskify-cli/config.json")), false);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("setup --generate creates an identity without printing the private key", () => {
  const home = fixtureHome();
  try {
    const result = run(home, ["setup", "--generate"]);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /npub1[02-9ac-hj-np-z]+/);
    assert.doesNotMatch(result.stdout, /nsec1/, "the private key is never printed");
    assert.doesNotMatch(result.stderr, /nsec1/);
    const profile = config(home).profiles.default;
    assert.match(profile.nsec, /^nsec1/);
    assert.equal(nip19.npubEncode(getPublicKey(nip19.decode(profile.nsec).data as Uint8Array)), profile.nsec && result.stdout.match(/npub1[02-9ac-hj-np-z]+/)![0]);
    assert.ok(profile.relays.length > 0);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("setup --generate --json emits one JSON value with the npub and no private key", () => {
  const home = fixtureHome();
  try {
    const result = run(home, ["setup", "--generate", "--json"]);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout.trim().split("\n").length, 1, "one JSON value on stdout");
    const value = JSON.parse(result.stdout);
    assert.equal(value.generated, true);
    assert.equal(value.profile, "default");
    assert.match(value.npub, /^npub1/);
    assert.doesNotMatch(result.stdout, /nsec1/);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("setup --import - reads an existing key from stdin and never echoes it", () => {
  const home = fixtureHome();
  const key = nip19.nsecEncode(Uint8Array.from({ length: 32 }, (_, index) => index + 1));
  const npub = nip19.npubEncode(getPublicKey(Uint8Array.from({ length: 32 }, (_, index) => index + 1)));
  try {
    const result = run(home, ["setup", "--import", "-"], `${key}\n`);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Imported/);
    assert.ok(result.stdout.includes(npub), "the public key is shown");
    assert.ok(!result.stdout.includes(key), "the private key is not shown");
    assert.ok(!result.stderr.includes(key));
    assert.equal(config(home).profiles.default.nsec, key);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("setup --import rejects a malformed key and writes nothing", () => {
  const home = fixtureHome();
  try {
    const result = run(home, ["setup", "--import", "-"], "not-an-nsec\n");
    assert.equal(result.status, 1);
    assert.match(result.stderr, /not a valid nsec/);
    assert.equal(existsSync(path.join(home, ".taskify-cli/config.json")), false, "a rejected key writes nothing");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("setup keeps other profiles and existing board state when it replaces an identity", () => {
  const home = fixtureHome();
  try {
    writeFileSync(path.join(home, ".taskify-cli/config.json"), JSON.stringify({
      activeProfile: "other",
      profiles: {
        default: { relays: [], boards: [{ id: "board-1", name: "Keep me", kind: "lists", columns: [{ id: "todo", name: "Todo" }] }] },
        other: { relays: [], nsec: nip19.nsecEncode(new Uint8Array(32).fill(9)) },
      },
    }), { mode: 0o600 });
    const result = run(home, ["setup", "--generate", "--profile", "default"]);
    assert.equal(result.status, 0, result.stderr);
    const stored = config(home);
    assert.equal(stored.activeProfile, "other");
    assert.equal(stored.profiles.other.nsec, nip19.nsecEncode(new Uint8Array(32).fill(9)));
    assert.equal(stored.profiles.default.boards[0].name, "Keep me");
    assert.match(stored.profiles.default.nsec, /^nsec1/);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("setup refuses both --generate and --import", () => {
  const home = fixtureHome();
  try {
    const result = run(home, ["setup", "--generate", "--import", "-"], "");
    assert.equal(result.status, 1);
    assert.match(result.stderr, /not both/);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
