// @vitest-environment jsdom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { finalizeEvent, getPublicKey } from "nostr-tools";
import { NostrSession } from "../../nostr/NostrSession";
import { expect, test, vi } from "vitest";
import { useDmSend, type UseDmSendOptions } from "./useDmSend";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("../../nostr/NostrSession", () => ({ NostrSession: { init: vi.fn() } }));

async function mountDmSend() {
  let hook!: ReturnType<typeof useDmSend>;
  function Harness() {
    hook = useDmSend({
      nip17TimestampMode: "now",
      defaultNostrRelays: [],
      ensureNostrPool: vi.fn<UseDmSendOptions["ensureNostrPool"]>(),
      safePublish: vi.fn(),
      readNostrIdentity: vi.fn(),
      handleDmEvent: vi.fn(),
      setDmReactions: vi.fn(),
      setDmMessageActions: vi.fn(),
      groupChatsRef: { current: [] },
      setPendingMessages: vi.fn(),
      showToast: vi.fn(),
      fileStorageServer: "",
      fileServers: "",
      encryptedFileStorageServer: "",
      encryptedFileServers: "",
    });
    return null;
  }
  const root = createRoot(document.createElement("div"));
  await act(async () => root.render(<Harness />));
  return { ...hook, unmount: () => act(async () => root.unmount()) };
}

test("a slow group recipient does not block the others, and the sender copy follows delivery", async () => {
  const senderSecret = "07".repeat(32);
  const senderHex = getPublicKey(new Uint8Array(32).fill(7));
  const slowPeer = getPublicKey(new Uint8Array(32).fill(8));
  const fastPeer = getPublicKey(new Uint8Array(32).fill(9));
  let releaseSlow!: () => void;
  const slowAcknowledgement = new Promise<void>(resolve => { releaseSlow = resolve; });
  const launched: string[] = [];
  const { publishNip17Giftwraps, unmount } = await mountDmSend();
  const delivery = publishNip17Giftwraps({
    relays: [],
    content: "Group message",
    senderHex,
    senderSecret,
    recipientHex: slowPeer,
    recipientHexes: [slowPeer, fastPeer],
    publish: async event => {
      const peer = event.tags.find(tag => tag[0] === "p")?.[1];
      if (!peer) throw new Error("Gift wrap has no recipient");
      launched.push(peer);
      if (peer === slowPeer) await slowAcknowledgement;
    },
  });
  try {
    await vi.waitFor(() => expect(launched).toContain(fastPeer));
    expect(launched).toContain(slowPeer);
    expect(launched).not.toContain(senderHex);
    releaseSlow();
    const { selfWrapEvent } = await delivery;
    expect(selfWrapEvent?.tags).toContainEqual(["p", senderHex]);
    expect(launched.at(-1)).toBe(senderHex);
  } finally {
    releaseSlow();
    await delivery.catch(() => {});
    await unmount();
  }
});

test.each(["settled", "in flight"])("send refreshes fallback-only %s prefetches", async state => {
  const secret = new Uint8Array(32).fill(8);
  const peer = getPublicKey(secret);
  const preferred = "wss://preferred.test";
  const fallback = ["wss://fallback.test"];
  const preference = finalizeEvent({ kind: 10050, tags: [["relay", preferred]], content: "", created_at: 100 }, secret);
  let finishFirst!: (events: []) => void;
  const first = new Promise<[]>(resolve => { finishFirst = resolve; });
  const fetchEvents = vi.fn()
    .mockReturnValueOnce(first)
    .mockResolvedValue([preference]);
  vi.mocked(NostrSession.init).mockResolvedValue({ fetchEvents } as unknown as Awaited<ReturnType<typeof NostrSession.init>>);
  const { resolveNip17Relays, unmount } = await mountDmSend();
  try {
    const prefetch = resolveNip17Relays(peer, fallback, { prefetch: true });
    if (state === "settled") {
      finishFirst([]);
      await expect(prefetch).resolves.toEqual(fallback);
    }
    const send = resolveNip17Relays(peer, fallback);
    finishFirst([]);
    await expect(send).resolves.toEqual(expect.arrayContaining([...fallback, preferred]));
    await expect(resolveNip17Relays(peer, fallback)).resolves.toEqual(expect.arrayContaining([...fallback, preferred]));
    expect(fetchEvents).toHaveBeenCalledTimes(2);
  } finally {
    await unmount();
  }
});

test("call discovery never counts delivery fallbacks or a superseded push inbox", async () => {
  const secret = new Uint8Array(32).fill(13);
  const peer = getPublicKey(secret);
  const push = "wss://push.solife.me";
  const listed = finalizeEvent({ kind: 10050, tags: [["relay", push]], content: "", created_at: 20 }, secret);
  const removed = finalizeEvent({ kind: 10050, tags: [["relay", "wss://other.test"]], content: "", created_at: 21 }, secret);
  const fetchEvents = vi.fn().mockResolvedValue([listed, removed]);
  vi.mocked(NostrSession.init).mockResolvedValue({ fetchEvents } as unknown as Awaited<ReturnType<typeof NostrSession.init>>);
  const { resolveNip17Relays, unmount } = await mountDmSend();
  try {
    const inbox = await resolveNip17Relays(peer, [push], { prefetch: true, advertisedOnly: true });
    expect(inbox).toEqual(["wss://other.test"]);
    expect(await resolveNip17Relays(peer, [push])).toContain(push);
    expect(fetchEvents).toHaveBeenCalledOnce();
  } finally {
    await unmount();
  }
});
