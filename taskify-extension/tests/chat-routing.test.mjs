import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { test } from "node:test";
import { finalizeEvent, getPublicKey } from "nostr-tools";
import { buildNip17GiftWraps, createNip17Rumor } from "taskify-core";
import { newNip17WrapKey, nip17Crypto } from "taskify-runtime-nostr";

const defaults = ["wss://fallback.test"];
const ourRelay = "wss://our-inbox.test";
const peerRelay = "wss://peer-inbox.test";
const ownSecret = new Uint8Array(32).fill(7);
const peerSecret = new Uint8Array(32).fill(8);
const otherSecret = new Uint8Array(32).fill(9);
const ownKey = getPublicKey(ownSecret);
const peerKey = getPublicKey(peerSecret);
const otherKey = getPublicKey(otherSecret);
const now = Math.floor(Date.now() / 1000);

const sessionShim = `data:text/javascript,${encodeURIComponent(`
  export const DEFAULT_RELAYS = ${JSON.stringify(defaults)};
  export async function getSession() { return globalThis.fixtureChatSession; }
`)}`;
const lib = new URL("../src/lib/", import.meta.url).href;
const hooks = registerHooks({
  resolve(specifier, context, nextResolve) {
    if (context.parentURL?.startsWith(lib) && specifier.startsWith(".")) {
      if (specifier === "./session") return { url: sessionShim, shortCircuit: true };
      const ts = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(ts)) return nextResolve(ts.href, context);
    }
    return nextResolve(specifier, context);
  },
});
const { sendChatMessage, fetchInbox, subscribeChatInbox } = await import("../src/lib/chat.ts");
const { nip17Account } = await import("../src/lib/chatCrypto.ts");
hooks.deregister();

test("the peer copy and sender copy use their respective signed inbox relays", async () => {
  const publish = new Map();
  const prepare = new Map();
  const list = (relay, secret) =>
    finalizeEvent({ kind: 10050, tags: [["relay", relay]], content: "", created_at: now }, secret);
  const advertised = new Map([[ownKey, list(ourRelay, ownSecret)], [peerKey, list(peerRelay, peerSecret)]]);
  globalThis.fixtureChatSession = {
    fetchEvents: async ([filter]) => [advertised.get(filter.authors[0])],
    prepareEventWith: async (event, signer, relays) => {
      prepare.set(event.tags[0][1], relays);
      return signer.sign(event);
    },
    publishRaw: async (event, { relayUrls }) => { publish.set(event.tags[0][1], relayUrls); },
  };

  const message = await sendChatMessage({
    pubkey: ownKey, secretKeyHex: "07".repeat(32), recipientPubkey: peerKey, text: "Hello",
  });
  assert.equal(message.peerPubkey, peerKey);
  assert.deepEqual(prepare, new Map([[peerKey, [peerRelay]], [ownKey, [ourRelay]]]));
  assert.deepEqual(publish, prepare);
});

test("a direct-only panel excludes group copies from history and live direct messages", async () => {
  const build = async (sender, bytes, recipients, text, group = false) => {
    const rumor = createNip17Rumor({ sender, recipients, content: text, createdAt: now, group }, nip17Crypto);
    const account = nip17Account(Buffer.from(bytes).toString("hex"), sender);
    const wraps = await buildNip17GiftWraps(rumor, account, {
      newWrapKey: newNip17WrapKey,
      signWrap: (event, key) => key.sign(event),
      timestamp: () => now,
    });
    return wraps.find(({ recipient }) => recipient === ownKey).wrap;
  };
  const wraps = [
    await build(ownKey, ownSecret, [peerKey], "Outgoing direct"),
    await build(peerKey, peerSecret, [ownKey], "Incoming direct"),
    await build(ownKey, ownSecret, [peerKey, otherKey], "Outgoing group", true),
    await build(peerKey, peerSecret, [ownKey, otherKey], "Incoming group", true),
  ];
  let subscriber;
  globalThis.fixtureChatSession = {
    fetchEvents: async ([filter]) => filter.kinds[0] === 1059 ? wraps : [],
    subscribe: async (_filters, { onEvent }) => {
      subscriber = onEvent;
      return { release() {} };
    },
  };

  const expected = ["Outgoing direct", "Incoming direct"];
  const inbox = await fetchInbox("07".repeat(32), ownKey);
  assert.deepEqual(inbox.map(message => message.content), expected);
  assert.ok(inbox.every(message => message.peerPubkey === peerKey));

  const controller = new AbortController();
  const live = [];
  try {
    await subscribeChatInbox("07".repeat(32), ownKey, message => live.push(message), controller.signal);
    for (const wrap of wraps) await subscriber(wrap);
    assert.deepEqual(live.map(message => message.content), expected);
  } finally {
    controller.abort();
  }
});
