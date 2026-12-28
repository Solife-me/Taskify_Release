// @vitest-environment jsdom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, test, vi } from "vitest";
import { BotCall, BotCallHost } from "./BotCall";

(globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

test.each(["hang up", "switch accounts"])("one call survives navigation until %s", async ending => {
  const close = vi.fn();
  vi.stubGlobal("WebSocket", class { close = close; });
  const proto = HTMLDialogElement.prototype;
  const original = Object.getOwnPropertyDescriptors(proto);
  const show = function(this: HTMLDialogElement) { this.open = true; };
  Object.assign(proto, { showModal: show, show, close(this: HTMLDialogElement) { this.open = false; } });
  const container = document.createElement("div");
  const root = createRoot(container);
  const grant = { bot: "bot", endpoint: "wss://voice.example/v1", account: "me", expires: Date.now() + 60000, sign: vi.fn() };
  const render = (chat: boolean, account = "me") => act(async () => root.render(
    <BotCallHost account={account}>
      {chat ? <BotCall name="Hermes" grant={{ ...grant }} /> : <div>Boards</div>}
    </BotCallHost>
  ));
  try {
    await render(true);
    await act(async () => container.querySelector("button")!.click());
    const dialog = document.querySelector("dialog")!;
    const panel = dialog.querySelector("section");
    const click = async (name: string) => act(async () =>
      [...dialog.querySelectorAll("button")].find(b => (b.ariaLabel || b.textContent) === name)!.click());
    await click("Start call");
    await click("Minimize call");
    await render(false);
    expect(dialog.open).toBe(true);
    expect(dialog.classList.contains("bot-call--compact")).toBe(true);
    expect(container.textContent).toBe("Boards");
    await render(true);
    expect(container.querySelector("button")).toBeNull();
    await click("Expand call");
    expect(document.querySelector("dialog section")).toBe(panel);
    expect(close).not.toHaveBeenCalled();
    if (ending === "hang up") await click("End call");
    else await render(false, "other");
    expect(close).toHaveBeenCalledTimes(1);
    expect(document.querySelector("dialog")).toBeNull();
  } finally {
    await act(async () => root.unmount());
    for (const key of ["show", "showModal", "close"] as const) {
      if (original[key]) Object.defineProperty(proto, key, original[key]);
      else Reflect.deleteProperty(proto, key);
    }
  }
});

test("a push inbox enables peer calls but cannot replace a bot grant", async () => {
  const { contactVoiceGrant } = await import("./BotCall");
  const identity = { pubkey: "me", secret: "07".repeat(32) };
  const bot = { account: "me", bot: "friend", expires: Date.now() + 60000, endpoint: "wss://bot.test/v1", sign: vi.fn() };
  expect(contactVoiceGrant(identity, "friend", true, false)).toMatchObject({ peer: true, bot: "friend" });
  expect(contactVoiceGrant(identity, "friend", false, false)).toBeUndefined();
  expect(contactVoiceGrant(identity, "me", true, false)).toBeUndefined();
  expect(contactVoiceGrant(identity, undefined, true, false)).toBeUndefined();
  expect(contactVoiceGrant(identity, "friend", true, true)).toBeUndefined();
  expect(contactVoiceGrant(identity, "friend", false, true, bot)).toBeUndefined();
  expect(contactVoiceGrant(identity, "friend", true, true, bot)).toBe(bot);
});
