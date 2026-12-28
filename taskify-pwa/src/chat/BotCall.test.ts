// @vitest-environment jsdom
import { afterEach, expect, test, vi } from "vitest";
import { mountCall } from "../../../taskify-ios-native/Sources/TaskifyCore/CallAssets/call.js";

afterEach(() => {
  vi.unstubAllGlobals();
  document.body.replaceChildren();
});

async function begin(valid = true, save = false) {
  const getUserMedia = vi.fn().mockRejectedValue(new Error("permission denied"));
  vi.stubGlobal("navigator", { mediaDevices: { getUserMedia } });
  const socket = { close: vi.fn(), send: vi.fn(), onmessage: vi.fn(), onclose: vi.fn() };
  vi.stubGlobal("WebSocket", class { constructor() { return socket; } });
  const endpoint = "wss://voice.example/v1";
  const event = { id: "a".repeat(64), pubkey: "bot", kind: 20078, tags: [], sig: "",
    created_at: Math.floor(Date.now() / 1000), content: "" };
  mountCall(document.body, { endpoint, bot: "bot", account: "caller", dismiss: vi.fn(),
    sign: content => ({ ...event, content }), verify: () => valid });
  if (save) document.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')[1].click();
  document.querySelector("button")!.click();
  const receive = (frame: unknown) => socket.onmessage({ data: JSON.stringify(frame) });
  await receive({ type: "challenge", challenge: "c".repeat(64) });
  const { id } = JSON.parse(JSON.parse(socket.send.mock.calls[0][0]).content);
  expect(getUserMedia).not.toHaveBeenCalled();
  const accept = () => receive({ type: "accept", ice: [], event: {
    ...event, content: JSON.stringify({ id, op: "accept", to: "caller", endpoint }),
  }});
  return { socket, getUserMedia, accept };
}

test("offline bot never requests microphone access", async () => {
  const { socket, getUserMedia } = await begin();
  socket.onclose({ code: 1008 });
  expect(document.body.textContent).toContain("offline or busy");
  expect(getUserMedia).not.toHaveBeenCalled();
});

test("a failed acceptance signature never requests microphone access", async () => {
  const { getUserMedia, accept } = await begin(false);
  await accept();
  expect(getUserMedia).not.toHaveBeenCalled();
  expect(document.body.textContent).toContain("Could not verify");
});

test("verified acceptance requests audio once and closes signaling on denial", async () => {
  const { socket, getUserMedia, accept } = await begin();
  await accept();
  expect(getUserMedia).toHaveBeenCalledTimes(1);
  expect(socket.close).toHaveBeenCalledOnce();
  expect(document.body.textContent).toContain("Microphone unavailable");
});


test.each([false, true])("the signed call carries the transcript choice %s", async save => {
  const { socket } = await begin(true, save);
  const request = JSON.parse(JSON.parse(socket.send.mock.calls[0][0]).content);
  expect(request.transcript).toBe(save ? "yes" : "no");
  socket.onclose({ code: 1008 });
});

test("minimizing preserves both call options without starting a call", () => {
  const resize = vi.fn();
  const sign = vi.fn();
  const dismiss = vi.fn();
  const connect = vi.fn();
  vi.stubGlobal("WebSocket", connect);
  const dispose = mountCall(document.body, {
    endpoint: "wss://voice.example/v1", bot: "bot", account: "caller", name: "Hermes",
    sign, verify: () => true, resize, dismiss,
  });
  const panel = document.querySelector("section")!;
  const options = [...panel.querySelectorAll("input")];
  expect(options.map(option => option.checked)).toEqual([false, false]);
  panel.querySelectorAll("label").forEach(row => row.click());
  panel.querySelector<HTMLButtonElement>('[aria-label="Minimize call"]')!.click();
  expect(resize).toHaveBeenCalledWith(true);
  panel.querySelector<HTMLButtonElement>('[aria-label="Expand call"]')!.click();
  expect(resize).toHaveBeenLastCalledWith(false);
  expect(options.map(option => option.checked)).toEqual([true, true]);
  [...panel.querySelectorAll("button")].find(button => button.textContent === "Cancel")!.click();
  expect(dismiss).toHaveBeenCalledOnce();
  expect(connect).not.toHaveBeenCalled();
  expect(sign).not.toHaveBeenCalled();
  dispose();
});

async function incomingCall(allowed = true) {
  const { listenForCalls } = await import("../../../taskify-ios-native/Sources/TaskifyCore/CallAssets/call.js");
  const { finalizeEvent, getPublicKey, verifyEvent } = await import("nostr-tools");
  const endpoint = "wss://voice.solife.me/v1";
  const key = new Uint8Array(32).fill(9);
  const account = getPublicKey(key);
  const caller = new Uint8Array(32).fill(5);
  const id = "a".repeat(64);
  const challenge = "c".repeat(64);
  const created_at = Math.floor(Date.now() / 1000);
  const getUserMedia = vi.fn().mockRejectedValue(new Error("permission denied"));
  vi.stubGlobal("navigator", { mediaDevices: { getUserMedia } });
  const socket = { readyState: 1, close: vi.fn(), send: vi.fn(), onmessage: vi.fn() };
  vi.stubGlobal("WebSocket", class { constructor() { return socket; } });
  const receive = (frame: unknown) => socket.onmessage({ data: JSON.stringify(frame) });
  const sent = () => JSON.parse(socket.send.mock.calls.at(-1)![0]);
  const present = vi.fn(() => allowed ? "Alice" : null);
  const dismiss = vi.fn();
  const dispose = listenForCalls(document.body, {
    endpoint, account, present, dismiss, verify: verifyEvent,
    sign: content => finalizeEvent({ kind: 20078, created_at, tags: [], content }, key),
    auth: async nonce => finalizeEvent({ kind: 22242, created_at, content: "",
      tags: [["relay", endpoint], ["challenge", nonce]] }, key),
  });
  await receive({ type: "challenge", challenge });
  expect(JSON.parse(sent().content)).toEqual({ op: "register", endpoint, challenge });
  await receive(["AUTH", "d".repeat(64)]);
  const [type, auth] = sent();
  expect(type).toBe("AUTH");
  expect(verifyEvent(auth)).toBe(true);
  await receive(["OK", auth.id, true, ""]);
  await receive({ type: "registered" });
  const frame = (op: string, fields = {}) => ({ type: op, event: finalizeEvent({
    kind: 20078, created_at, tags: [],
    content: JSON.stringify({ op, peer: "v1", endpoint, to: account, id, ...fields }),
  }, caller) });
  return { socket, receive, sent, frame, id, present, dismiss, dispose, getUserMedia };
}

test.each(["blocked", "forged", "wrong recipient"])("an incoming %s call never rings", async reason => {
  const call = await incomingCall(reason !== "blocked");
  try {
    const invite = call.frame("call", reason === "wrong recipient" ? { to: "another" } : {});
    if (reason === "forged") invite.event.sig = "0".repeat(128);
    await call.receive(invite);
    expect(document.querySelector("section")).toBeNull();
    expect(call.socket.close).toHaveBeenCalled();
    expect(call.getUserMedia).not.toHaveBeenCalled();
  } finally { call.dispose(); }
});

test.each(["decline", "caller cancels", "wrong acceptance", "answer"])("incoming peer call handles %s", async action => {
  const call = await incomingCall();
  try {
    await call.receive(call.frame("call"));
    expect(document.body.textContent).toContain("Incoming call");
    expect(document.body.textContent).not.toContain("Save transcript");
    expect(call.getUserMedia).not.toHaveBeenCalled();
    if (action === "caller cancels") await call.receive({ type: "ended", id: call.id });
    else if (action === "decline") document.querySelector<HTMLButtonElement>(".call-end")!.click();
    else {
      document.querySelector<HTMLButtonElement>(".call-start")!.click();
      await vi.waitFor(() => expect(JSON.parse(call.sent().content).op).toBe("accept"));
      const accept = call.sent().id;
      await call.receive({ type: "ice", id: call.id, ice: [] });
      expect(call.getUserMedia).not.toHaveBeenCalled();
      await call.receive(call.frame("offer", { accept: action === "answer" ? accept : "bad", sdp: "test" }));
    }
    expect(call.getUserMedia).toHaveBeenCalledTimes(action === "answer" ? 1 : 0);
    if (action === "decline" || action === "caller cancels") expect(call.dismiss).toHaveBeenCalledOnce();
  } finally { call.dispose(); }
});
