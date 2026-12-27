// @vitest-environment jsdom
import { act, createRef } from "react";
import { createRoot } from "react-dom/client";
import { test, expect, vi } from "vitest";
import { ChatDraftInput } from "./ChatDraftInput";

test("multiline drafts and confirmed paste use separate send paths", async () => {
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
  const root = createRoot(document.createElement("div"));
  const inputRef = createRef<HTMLTextAreaElement>();
  const onSend = vi.fn();
  const onFiles = vi.fn();
  const confirm = vi.spyOn(window, "confirm").mockReturnValueOnce(false).mockReturnValueOnce(true);
  try {
    await act(() => root.render(<ChatDraftInput inputRef={inputRef} value={"one\ntwo"}
      onFocus={vi.fn()} onChange={vi.fn()} onSend={onSend} onFiles={onFiles} />));
    const input = inputRef.current!;
    const enter = (options: KeyboardEventInit) => input.dispatchEvent(new KeyboardEvent("keydown",
      { bubbles: true, cancelable: true, key: "Enter", ...options }));
    expect(enter({ shiftKey: true })).toBe(true);
    expect(enter({ isComposing: true })).toBe(true);
    expect(enter({})).toBe(false);
    expect(onSend).toHaveBeenCalledTimes(1);
    const paste = (files: File[]) => input.dispatchEvent(Object.assign(
      new Event("paste", { bubbles: true, cancelable: true }), { clipboardData: { files } }));
    const files = [new File(["a"], "a.txt"), new File(["b"], "b.txt")];
    expect(paste([])).toBe(true);
    expect(paste(files)).toBe(false);
    expect(onFiles).not.toHaveBeenCalled();
    paste(files);
    expect(onFiles).toHaveBeenCalledWith(files);
    expect(input.value).toBe("one\ntwo");
  } finally {
    confirm.mockRestore();
    await act(() => root.unmount());
  }
});
