// @vitest-environment jsdom
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, test, vi } from "vitest";
import { ExpandableChatMessage } from "./ExpandableChatMessage";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const originalResizeObserver = globalThis.ResizeObserver;
const originalFonts = Object.getOwnPropertyDescriptor(document, "fonts");

afterEach(() => {
  vi.restoreAllMocks();
  if (originalResizeObserver) globalThis.ResizeObserver = originalResizeObserver;
  else delete (globalThis as { ResizeObserver?: unknown }).ResizeObserver;
  if (originalFonts) Object.defineProperty(document, "fonts", originalFonts);
  else delete (document as { fonts?: unknown }).fonts;
  document.body.replaceChildren();
});

function mount(children: React.ReactNode) {
  const container = document.createElement("div");
  const root = createRoot(container);
  return {
    container,
    root,
    async render(next: React.ReactNode = children) {
      await act(async () => root.render(next));
    },
  };
}

function toggle(container: HTMLElement): HTMLButtonElement {
  const button = container.querySelector(".chat-message__toggle");
  if (!(button instanceof HTMLButtonElement)) throw new Error("Show more button not found");
  return button;
}

test("short messages have no control and a reply that becomes long gains one", async () => {
  let height = 80;
  vi.spyOn(HTMLElement.prototype, "scrollHeight", "get").mockImplementation(() => height);
  const content = <ExpandableChatMessage><div><strong>Short</strong> reply</div></ExpandableChatMessage>;
  const view = mount(content);
  try {
    await act(async () => view.root.render(content));
    expect(view.container.querySelector("button")).toBeNull();
    expect(view.container.querySelector("strong")?.textContent).toBe("Short");
    expect(view.container.textContent).toContain("Short reply");
    height = 421;
    await act(async () => {
      window.dispatchEvent(new Event("resize"));
      view.root.render(<ExpandableChatMessage><div><strong>Now long</strong></div></ExpandableChatMessage>);
    });
    expect(toggle(view.container).textContent).toBe("Show more");
    expect(toggle(view.container).getAttribute("aria-expanded")).toBe("false");
  } finally {
    await act(async () => view.root.unmount());
  }
});

test("long messages expand and fold back in place without rebuilding or losing scroll position", async () => {
  vi.spyOn(HTMLElement.prototype, "scrollHeight", "get").mockReturnValue(900);
  const scroller = document.createElement("div");
  scroller.className = "chat-conversation__messages";
  Object.defineProperty(scroller, "scrollTop", { value: 137, writable: true });
  const content = (
    <div>
      <ExpandableChatMessage>
        <div><strong>First paragraph</strong><a href="https://example.com">example.com</a></div>
      </ExpandableChatMessage>
      <button type="button">Following message action</button>
    </div>
  );
  const view = mount(content);
  scroller.appendChild(view.container);
  document.body.appendChild(scroller);
  try {
    await act(async () => view.root.render(content));
    const button = toggle(view.container);
    expect(button.textContent).toBe("Show more");
    const firstChild = view.container.querySelector("strong");
    expect(view.container.querySelector(".chat-message__expandable--long")).not.toBeNull();
    expect(view.container.textContent).toContain("First paragraph");
    expect(view.container.querySelector("a")?.getAttribute("href")).toBe("https://example.com");

    await act(async () => button.click());
    expect(toggle(view.container).textContent).toBe("Show less");
    expect(toggle(view.container).getAttribute("aria-expanded")).toBe("true");
    expect(view.container.querySelector(".chat-message__expandable--expanded")).not.toBeNull();
    expect(view.container.querySelector("strong")).toBe(firstChild);
    expect(scroller.scrollTop).toBe(137);

    await act(async () => toggle(view.container).click());
    expect(toggle(view.container).textContent).toBe("Show more");
    expect(view.container.querySelector(".chat-message__expandable--expanded")).toBeNull();
    expect(view.container.querySelector("strong")).toBe(firstChild);
    expect(scroller.scrollTop).toBe(137);
  } finally {
    await act(async () => view.root.unmount());
    scroller.remove();
  }
});

test("a collapsed reply does not hide sibling controls such as approvals", async () => {
  vi.spyOn(HTMLElement.prototype, "scrollHeight", "get").mockReturnValue(900);
  const approve = vi.fn();
  const content = (
    <div>
      <ExpandableChatMessage><div>Long command warning</div></ExpandableChatMessage>
      <button type="button" onClick={approve}>Approve</button>
    </div>
  );
  const view = mount(content);
  try {
    await act(async () => view.root.render(content));
    const controls = [...view.container.querySelectorAll("button")];
    expect(controls.map((control) => control.textContent)).toEqual(["Show more", "Approve"]);
    expect(controls[0].closest(".chat-message__expandable")).not.toBe(controls[1]);
    await act(async () => controls[1].click());
    expect(approve).toHaveBeenCalledOnce();
  } finally {
    await act(async () => view.root.unmount());
  }
});
