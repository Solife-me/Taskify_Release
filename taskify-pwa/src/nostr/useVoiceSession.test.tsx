// @vitest-environment jsdom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import {
  INITIAL_VOICE_SESSION,
  useVoiceSession,
  voiceSessionReducer,
  type UseVoiceSessionOptions,
  type UseVoiceSessionResult,
} from "./useVoiceSession";

vi.mock("../lib/taskifyRequestAuth", () => ({
  signTaskifyRequestHeaders: vi.fn(async () => ({ Authorization: "Nostr test" })),
}));

(globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;

class Recognizer {
  static instances: Recognizer[] = [];
  continuous = false;
  interimResults = false;
  lang = "";
  onresult: ((event: any) => void) | null = null;
  onerror: ((event: any) => void) | null = null;
  onend: (() => void) | null = null;
  start = vi.fn();
  stop = vi.fn();
  abort = vi.fn();

  constructor() { Recognizer.instances.push(this); }

  hear(text: string, isFinal: boolean) {
    const result = Object.assign([{ transcript: text, confidence: 0.95 }], { isFinal });
    this.onresult?.({ resultIndex: 0, results: [result] });
  }
}

const roots: Root[] = [];
let latest: UseVoiceSessionResult;
const onSave = vi.fn();
const options: UseVoiceSessionOptions = {
  workerBaseUrl: "https://taskify.test",
  npub: "npub-test",
  privateKeyHex: "test-key",
  defaultBoardId: "board",
  onSave,
};
const fetchMock = vi.fn();
async function flush() {
  await act(async () => { await new Promise(resolve => setTimeout(resolve, 2)); });
}
async function waitForState(predicate: () => boolean) {
  for (let attempt = 0; attempt < 80; attempt++) {
    if (predicate()) return;
    await flush();
  }
  throw new Error("Expected session state did not arrive");
}
const response = (body: unknown, status = 200) => ({
  ok: status >= 200 && status < 300,
  status,
  json: async () => body,
});
const stopWithFinal = async (rec: Recognizer, finalText?: string) => {
  await act(async () => {
    rec.stop();
    if (finalText) rec.hear(finalText, true);
    rec.onend?.();
  });
  await flush();
};
const mockExtractThenFinalize = () => {
  fetchMock.mockImplementation(async (url: string) => {
    if (url.endsWith("/api/voice/extract")) {
      return response({ operations: [{ type: "create_task", title: "Buy milk" }] });
    }
    return response({ tasks: [{ title: "Buy milk", dueISO: "2026-12-16T17:00:00.000Z" }] });
  });
};

beforeEach(() => {
  Recognizer.instances = [];
  fetchMock.mockReset();
  onSave.mockReset();
  vi.stubGlobal("fetch", fetchMock);
  (window as any).SpeechRecognition = Recognizer;
  vi.spyOn(console, "error").mockImplementation(() => {});
  // jsdom does not implement scrolling layout.
  Element.prototype.scrollIntoView = vi.fn();
});

afterEach(async () => {
  await act(async () => roots.splice(0).forEach(root => root.unmount()));
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  delete (window as any).SpeechRecognition;
});

async function renderHook(optionsOverride: Partial<UseVoiceSessionOptions> = {}) {
  const current = { ...options, ...optionsOverride };
  function Harness() {
    latest = useVoiceSession(current);
    return null;
  }
  const host = document.createElement("div");
  const root = createRoot(host);
  roots.push(root);
  await act(async () => root.render(<Harness />));
}

describe("voice session reducer", () => {
  test("keeps interim speech distinct from committed transcript", () => {
    let state = voiceSessionReducer(INITIAL_VOICE_SESSION, { type: "SET_INTERIM", text: "Call Sam" });
    state = voiceSessionReducer(state, { type: "COMMIT_TRANSCRIPT", text: "Call Sam tomorrow" });
    expect(state.transcript).toBe("Call Sam tomorrow");
    expect(state.interimTranscript).toBe("");
  });
});

describe("useVoiceSession", () => {
  test("automatic recognition end restarts without resetting or dropping earlier speech", async () => {
    mockExtractThenFinalize();
    await renderHook();
    await act(async () => latest.startListening());
    const first = Recognizer.instances[0];
    await act(async () => first.hear("I need to fix the dictation feature", true));
    await act(async () => first.onend?.());
    await waitForState(() => Recognizer.instances.length === 2);
    expect(latest.session.isListening).toBe(true);
    expect(latest.session.transcript).toBe("I need to fix the dictation feature");
    expect(first.start).toHaveBeenCalledTimes(1);
    expect(fetchMock).not.toHaveBeenCalled();

    // A duplicate/late end from the previous browser window cannot stop the replacement.
    await act(async () => first.onend?.());
    const second = Recognizer.instances[1];
    expect(second.start).toHaveBeenCalledTimes(1);

    await act(async () => second.hear("and build a chess app", true));
    await act(async () => latest.stopListening());
    await stopWithFinal(second);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const body = JSON.parse(fetchMock.mock.calls[0][1].body);
    expect(body.transcript).toBe("I need to fix the dictation feature and build a chess app");
    expect(latest.session.isListening).toBe(false);
    expect(latest.session.candidates.map(candidate => candidate.title)).toEqual(["Buy milk"]);
  });

  test("a long window chain stops cleanly when the browser ends synchronously in stop()", async () => {
    mockExtractThenFinalize();
    await renderHook();
    await act(async () => latest.startListening());
    for (let i = 0; i < 6; i++) {
      const rec = Recognizer.instances[i];
      await act(async () => rec.hear("chore number " + i, true));
      await act(async () => rec.onend?.());
      await waitForState(() => Recognizer.instances.length === i + 2);
    }
    const last = Recognizer.instances[6];
    last.stop.mockImplementation(() => last.onend?.());
    await act(async () => latest.stopListening());
    await waitForState(() => fetchMock.mock.calls.length === 1);
    expect(latest.session.isListening).toBe(false);
    expect(JSON.parse(fetchMock.mock.calls[0][1].body).transcript).toBe(
      "chore number 0 chore number 1 chore number 2 chore number 3 chore number 4 chore number 5"
    );
  });

  test("manual stop waits for final browser results and keeps the interim tail", async () => {
    mockExtractThenFinalize();
    await renderHook();
    await act(async () => latest.startListening());
    const rec = Recognizer.instances[0];
    await act(async () => rec.hear("Call Sam tomorrow", false));
    await act(async () => latest.stopListening());
    await waitForState(() => !latest.session.isListening);
    expect(rec.stop).toHaveBeenCalledOnce();
    expect(fetchMock).not.toHaveBeenCalled();

    await act(async () => rec.hear("Call Sam tomorrow", true));
    await act(async () => rec.onend?.());
    await waitForState(() => fetchMock.mock.calls.length === 1);
    await flush();
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(JSON.parse(fetchMock.mock.calls[0][1].body).transcript).toBe("Call Sam tomorrow");
  });

  test("an extraction failure is visible, keeps recovery tasks, and retry replaces them", async () => {
    fetchMock
      .mockResolvedValueOnce(response({ error: "voice_unavailable" }, 503))
      .mockResolvedValueOnce(response({ operations: [{ type: "create_task", title: "Fix dictation", dueText: "tomorrow" }] }));
    await renderHook();
    await act(async () => latest.startListening());
    const rec = Recognizer.instances[0];
    await act(async () => rec.hear("I need to fix the dictation feature", false));
    await act(async () => latest.stopListening());
    await stopWithFinal(rec);
    await waitForState(() => latest.session.extractionStatus === "error");

    expect(latest.session.transcript).toBe("I need to fix the dictation feature");
    expect(latest.session.extractionStatus).toBe("error");
    expect(latest.session.error?.stage).toBe("extract");
    expect(latest.session.error?.message).toContain("HTTP 503");
    expect(latest.session.usedLocalSuggestions).toBe(true);
    expect(latest.session.candidates.map(candidate => candidate.title)).toEqual(["fix the dictation feature"]);

    await act(async () => latest.retryExtraction());
    await waitForState(() => latest.session.error === null);
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(latest.session.error).toBeNull();
    expect(latest.session.usedLocalSuggestions).toBe(false);
    expect(latest.session.candidates.map(candidate => candidate.title)).toEqual(["Fix dictation"]);
    expect(latest.session.candidates[0].dueText).toBe("tomorrow");
  });

  test("a successful but malformed model reply is an error, not an empty task list", async () => {
    fetchMock.mockResolvedValueOnce(response({ tasks: "wrong schema" }));
    await renderHook();
    await act(async () => latest.startListening());
    const rec = Recognizer.instances[0];
    await act(async () => rec.hear("I need to fix the dictation feature", false));
    await act(async () => latest.stopListening());
    await stopWithFinal(rec);
    await waitForState(() => latest.session.extractionStatus === "error");
    expect(latest.session.error?.message).toContain("couldn’t read");
    expect(latest.session.candidates).toHaveLength(1);
  });

  test("a finalization failure retains tasks and is retriable instead of silently losing dates", async () => {
    fetchMock
      .mockResolvedValueOnce(response({ operations: [{ type: "create_task", title: "Buy milk", dueText: "tomorrow at 9 AM", reminderText: "at due time" }] }))
      .mockResolvedValueOnce(response({ error: "voice_unavailable" }, 503))
      .mockResolvedValueOnce(response({ tasks: [{ title: "Buy milk", dueISO: "2026-12-16T15:00:00.000Z", reminderMinutesBeforeDue: [0] }] }));
    await renderHook();
    await act(async () => latest.extractFromText("Remind me to buy milk tomorrow at 9 AM"));
    await flush();
    expect(latest.session.candidates[0].status).toBe("confirmed");

    await act(async () => latest.save());
    await waitForState(() => latest.session.error?.stage === "finalize");
    expect(onSave).not.toHaveBeenCalled();
    expect(latest.session.candidates[0].dueText).toBe("tomorrow at 9 AM");
    expect(latest.session.error?.stage).toBe("finalize");
    expect(latest.session.error?.message).toContain("HTTP 503");

    await act(async () => latest.save());
    await waitForState(() => latest.session.error === null);
    expect(onSave).toHaveBeenCalledWith([{
      title: "Buy milk",
      dueISO: "2026-12-16T15:00:00.000Z",
      reminderMinutesBeforeDue: [0],
    }]);
    expect(latest.session.error).toBeNull();
  });

  test("retry retains the transcript after a speech-network error and can succeed", async () => {
    fetchMock
      .mockResolvedValueOnce(response({ error: "voice_unavailable" }, 503))
      .mockResolvedValueOnce(response({ operations: [{ type: "create_task", title: "Buy milk" }] }));
    await renderHook();
    await act(async () => latest.startListening());
    const rec = Recognizer.instances[0];
    await act(async () => rec.hear("Buy milk", false));
    await act(async () => rec.onerror?.({ error: "network" }));
    await flush();
    expect(latest.session.speechError).toContain("lost its connection");
    expect(latest.session.transcript).toBe("Buy milk");
    expect(latest.session.error?.stage).toBe("extract");

    await act(async () => latest.retryExtraction());
    await waitForState(() => latest.session.error === null);
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(latest.session.error).toBeNull();
    expect(latest.session.candidates[0].title).toBe("Buy milk");
  });

  test("the modal shows errors and copy controls while retaining recovery tasks", async () => {
    fetchMock.mockResolvedValueOnce(response({ error: "voice_unavailable" }, 503));
    const { VoiceDictationModal } = await import("../components/VoiceDictationModal");
    const host = document.createElement("div");
    const root = createRoot(host);
    roots.push(root);
    await act(async () => root.render(<VoiceDictationModal
      isOpen onClose={() => {}} onSave={onSave} workerBaseUrl="https://taskify.test"
      npub="npub-test" privateKeyHex="test-key" defaultBoardId="board" testingMode
    />));
    const textarea = host.querySelector("textarea")!;
    const button = Array.from(host.querySelectorAll("button")).find(b => b.textContent === "Extract from text")!;
    const valueSetter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      valueSetter.call(textarea, "outside toys need to be put away");
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => button.click());
    for (let attempt = 0; attempt < 30 && !host.querySelector("[role=alert]"); attempt++) await flush();
    const alert = host.querySelector("[role=alert]")!;
    expect(alert.textContent).toContain("HTTP 503");
    for (let attempt = 0; attempt < 30 && !host.textContent?.includes("Dates and reminders"); attempt++) await flush();
    expect(host.textContent).toContain("Dates, reminders and board routing weren’t interpreted");
    expect(host.textContent).toContain("Copy transcript");
    expect(host.textContent).toContain("Retry");
    expect(host.textContent).toContain("outside toys need to be put away");
  });
});
