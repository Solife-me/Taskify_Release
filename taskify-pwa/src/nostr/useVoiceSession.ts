/**
 * useVoiceSession — voice-to-task pipeline hook
 *
 * Architecture:
 *   Web Speech API (browser-native) → live transcript
 *   POST /api/voice/extract (Worker-side model) → TaskOperation[] → reducer → candidates
 *   POST /api/voice/finalize (Worker-side model) → FinalTask[]
 */
import { useCallback, useEffect, useRef, useReducer } from "react";
import { signTaskifyRequestHeaders } from "../lib/taskifyRequestAuth";
import type { Recurrence } from "../domains/tasks/taskTypes";
import { voiceRecoveryTaskTitles } from "taskify-core";

// ─────────────────────────────────────────────────────────────────────────────
// Shared types (mirrored from worker)
// ─────────────────────────────────────────────────────────────────────────────

export type TaskCandidate = {
  id: string;
  title: string;
  dueText?: string;
  reminderText?: string;
  notes?: string;
  recurrenceText?: string;
  boardId?: string;
  subtasks?: string[];
  status: "draft" | "confirmed" | "dismissed";
};

export type TaskOperation = {
  type: "create_task" | "update_task" | "delete_task" | "mark_uncertain";
  title?: string;
  dueText?: string;
  reminderText?: string;
  notes?: string;
  recurrenceText?: string;
  subtasks?: string[];
  targetRef?: string;
  changes?: Partial<Pick<TaskCandidate, "title" | "dueText" | "reminderText" | "boardId" | "subtasks" | "notes" | "recurrenceText">>;
};

export type FinalTask = {
  title: string;
  dueISO?: string;
  boardId?: string;
  columnId?: string;
  notes?: string;
  subtasks?: string[];
  priority?: 1 | 2 | 3;
  reminderMinutesBeforeDue?: number[];
  reminderTime?: string;
  recurrence?: Recurrence;
};

// Board context sent to /api/voice/finalize so the model can route tasks to a
// named board/list when the user asks for one. Mirrors the worker's
// VoiceBoardContext wire format.
export type VoiceBoardContext = {
  id: string;
  name: string;
  kind: string;
  columns?: { id: string; name: string }[];
};

// ─────────────────────────────────────────────────────────────────────────────
// Session state & actions
// ─────────────────────────────────────────────────────────────────────────────

export type VoiceExtractionStatus = "idle" | "ready" | "empty" | "error";

export type VoiceSessionError = {
  stage: "extract" | "finalize";
  message: string;
};

export type VoiceSession = {
  transcript: string;
  interimTranscript: string;
  candidates: TaskCandidate[];
  operations: TaskOperation[];
  isListening: boolean;
  isProcessing: boolean;
  quotaExhausted: boolean;
  extractionStatus: VoiceExtractionStatus;
  error: VoiceSessionError | null;
  notice: string | null;
  usedLocalSuggestions: boolean;
  speechError: string | null;
};

export type VoiceSessionAction =
  | { type: "SET_INTERIM"; text: string }
  | { type: "COMMIT_TRANSCRIPT"; text: string }
  | { type: "APPLY_OPERATIONS"; operations: TaskOperation[] }
  | { type: "SET_PROCESSING"; value: boolean }
  | { type: "SET_LISTENING"; value: boolean }
  | { type: "DISMISS_CANDIDATE"; id: string }
  | { type: "CONFIRM_CANDIDATE"; id: string }
  | { type: "SET_QUOTA_EXHAUSTED" }
  | { type: "SET_EXTRACTION_OUTCOME"; status: VoiceExtractionStatus; error: VoiceSessionError | null; notice: string | null }
  | { type: "SET_LOCAL_SUGGESTIONS"; titles: string[] }
  | { type: "SET_FINALIZE_ERROR"; message: string | null }
  | { type: "SET_SPEECH_ERROR"; message: string }
  | { type: "RESET" };

export const INITIAL_VOICE_SESSION: VoiceSession = {
  transcript: "",
  interimTranscript: "",
  candidates: [],
  operations: [],
  isListening: false,
  isProcessing: false,
  quotaExhausted: false,
  extractionStatus: "idle",
  error: null,
  notice: null,
  usedLocalSuggestions: false,
  speechError: null,
};

// ─────────────────────────────────────────────────────────────────────────────
// Pure reducer — all testable without DOM
// ─────────────────────────────────────────────────────────────────────────────

function generateId(): string {
  // crypto.randomUUID is available in modern browsers and Node 19+
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return crypto.randomUUID();
  }
  // Fallback for test environments
  return `${Date.now()}-${Math.random().toString(36).slice(2)}`;
}

function applyOperation(candidates: TaskCandidate[], op: TaskOperation): TaskCandidate[] {
  switch (op.type) {
    case "create_task": {
      const newCandidate: TaskCandidate = {
        id: generateId(),
        title: op.title ?? "",
        dueText: op.dueText,
        reminderText: op.reminderText,
        notes: op.notes ?? op.changes?.notes,
        recurrenceText: op.recurrenceText ?? op.changes?.recurrenceText,
        subtasks: op.subtasks,
        boardId: op.changes?.boardId,
        status: "confirmed",
      };
      return [...candidates, newCandidate];
    }

    case "update_task": {
      if (!candidates.length) return candidates;
      const target = resolveTargetRef(candidates, op.targetRef);
      if (target === -1) return candidates;
      return candidates.map((c, i) => {
        if (i !== target) return c;
        return {
          ...c,
          ...(op.changes?.title !== undefined ? { title: op.changes.title } : {}),
          ...(op.changes?.dueText !== undefined ? { dueText: op.changes.dueText } : {}),
          ...(op.changes?.reminderText !== undefined ? { reminderText: op.changes.reminderText } : {}),
          ...(op.changes?.boardId !== undefined ? { boardId: op.changes.boardId } : {}),
          ...(op.changes?.subtasks !== undefined ? { subtasks: op.changes.subtasks } : {}),
          ...(op.changes?.notes !== undefined ? { notes: op.changes.notes } : {}),
          ...(op.changes?.recurrenceText !== undefined ? { recurrenceText: op.changes.recurrenceText } : {}),
          // top-level title/dueText/subtasks fields on the op also apply
          ...(op.title !== undefined ? { title: op.title } : {}),
          ...(op.dueText !== undefined ? { dueText: op.dueText } : {}),
          ...(op.reminderText !== undefined ? { reminderText: op.reminderText } : {}),
          ...(op.notes !== undefined ? { notes: op.notes } : {}),
          ...(op.recurrenceText !== undefined ? { recurrenceText: op.recurrenceText } : {}),
          ...(op.subtasks !== undefined ? { subtasks: op.subtasks } : {}),
        };
      });
    }

    case "delete_task": {
      if (!candidates.length) return candidates;
      if (op.targetRef === "all") {
        return candidates.map((c) => ({ ...c, status: "dismissed" }));
      }
      const target = resolveTargetRef(candidates, op.targetRef);
      if (target === -1) return candidates;
      return candidates.map((c, i) =>
        i === target ? { ...c, status: "dismissed" } : c,
      );
    }

    case "mark_uncertain": {
      if (!candidates.length) return candidates;
      const target = resolveTargetRef(candidates, op.targetRef);
      if (target === -1) return candidates;
      // mark_uncertain leaves status as draft (already draft on create)
      return candidates.map((c, i) =>
        i === target ? { ...c, status: "draft" } : c,
      );
    }

    default:
      return candidates;
  }
}

/** Returns the array index of the targeted candidate, or -1 if not found. */
function resolveTargetRef(candidates: TaskCandidate[], targetRef: string | undefined): number {
  if (!targetRef || targetRef === "last_task") {
    // Find the last non-dismissed candidate, fallback to absolute last
    for (let i = candidates.length - 1; i >= 0; i--) {
      if (candidates[i].status !== "dismissed") return i;
    }
    return candidates.length - 1;
  }
  if (targetRef.startsWith("task:")) {
    const id = targetRef.slice("task:".length);
    return candidates.findIndex((c) => c.id === id);
  }
  // Try matching by title substring (findLastIndex not available below ES2023 target)
  const lower = targetRef.toLowerCase();
  let idx = -1;
  for (let i = candidates.length - 1; i >= 0; i--) {
    if (candidates[i].title.toLowerCase().includes(lower)) {
      idx = i;
      break;
    }
  }
  return idx;
}

export function voiceSessionReducer(state: VoiceSession, action: VoiceSessionAction): VoiceSession {
  switch (action.type) {
    case "SET_INTERIM":
      return { ...state, interimTranscript: action.text };

    case "COMMIT_TRANSCRIPT": {
      const separator = state.transcript ? " " : "";
      return {
        ...state,
        transcript: state.transcript + separator + action.text,
        interimTranscript: "",
      };
    }

    case "APPLY_OPERATIONS": {
      let candidates = state.candidates;
      for (const op of action.operations) {
        candidates = applyOperation(candidates, op);
      }
      return { ...state, candidates, operations: [...state.operations, ...action.operations] };
    }

    case "SET_EXTRACTION_OUTCOME":
      if (action.status === "idle" || action.status === "ready") {
        return {
          ...state,
          extractionStatus: action.status,
          error: action.error,
          notice: action.notice,
          candidates: action.status === "idle" ? [] : state.candidates,
          usedLocalSuggestions: false,
        };
      }
      return {
        ...state,
        extractionStatus: action.status,
        error: action.error,
        notice: action.notice,
        // A failed model call may still leave useful on-device suggestions.
        usedLocalSuggestions: action.status === "error" ? state.usedLocalSuggestions : false,
      };

    case "SET_LOCAL_SUGGESTIONS":
      return {
        ...state,
        candidates: action.titles.map((title) => ({
          id: generateId(),
          title,
          status: "confirmed",
        })),
        usedLocalSuggestions: true,
      };

    case "SET_FINALIZE_ERROR":
      return {
        ...state,
        error: action.message ? { stage: "finalize", message: action.message } : null,
      };

    case "SET_SPEECH_ERROR":
      return { ...state, speechError: action.message };

    case "SET_PROCESSING":
      return { ...state, isProcessing: action.value };

    case "SET_LISTENING":
      return { ...state, isListening: action.value };

    case "DISMISS_CANDIDATE":
      return {
        ...state,
        candidates: state.candidates.map((c) =>
          c.id === action.id ? { ...c, status: "dismissed" } : c,
        ),
      };

    case "CONFIRM_CANDIDATE":
      return {
        ...state,
        candidates: state.candidates.map((c) =>
          c.id === action.id ? { ...c, status: "confirmed" } : c,
        ),
      };

    case "SET_QUOTA_EXHAUSTED":
      return { ...state, quotaExhausted: true };

    case "RESET":
      return { ...INITIAL_VOICE_SESSION };

    default:
      return state;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Web Speech API types (not in lib.dom.d.ts by default in all TS versions)
// ─────────────────────────────────────────────────────────────────────────────

interface SpeechRecognitionEvent extends Event {
  readonly resultIndex: number;
  readonly results: SpeechRecognitionResultList;
}

interface SpeechRecognitionResultList {
  readonly length: number;
  item(index: number): SpeechRecognitionResult;
  [index: number]: SpeechRecognitionResult;
}

interface SpeechRecognitionResult {
  readonly isFinal: boolean;
  readonly length: number;
  item(index: number): SpeechRecognitionAlternative;
  [index: number]: SpeechRecognitionAlternative;
}

interface SpeechRecognitionAlternative {
  readonly transcript: string;
  readonly confidence: number;
}

interface SpeechRecognition extends EventTarget {
  continuous: boolean;
  interimResults: boolean;
  lang: string;
  onresult: ((event: SpeechRecognitionEvent) => void) | null;
  onerror: ((event: Event) => void) | null;
  onend: (() => void) | null;
  start(): void;
  stop(): void;
  abort(): void;
}

// Both `SpeechRecognition` and `webkitSpeechRecognition` are accessed via
// `(window as any)` below, so no ambient declaration is needed.

export function isSpeechRecognitionSupported(): boolean {
  return (
    typeof window !== "undefined" &&
    (typeof (window as any).SpeechRecognition === "function" ||
      typeof (window as any).webkitSpeechRecognition === "function")
  );
}

function createSpeechRecognition(): SpeechRecognition | null {
  if (typeof window === "undefined") return null;
  const Ctor =
    ((window as any).SpeechRecognition ?? (window as any).webkitSpeechRecognition) as
      | (new () => SpeechRecognition)
      | undefined;
  if (!Ctor) return null;
  const rec: SpeechRecognition = new Ctor();
  rec.continuous = true;
  rec.interimResults = true;
  rec.lang = "en-US";
  return rec;
}

// ─────────────────────────────────────────────────────────────────────────────
// Hook options, transport helpers and result recovery
// ─────────────────────────────────────────────────────────────────────────────

export type UseVoiceSessionOptions = {
  workerBaseUrl: string;
  npub: string;
  privateKeyHex: string;
  defaultBoardId?: string;
  boards?: VoiceBoardContext[];
  onSave: (tasks: FinalTask[]) => void;
};

export type UseVoiceSessionResult = {
  session: VoiceSession;
  supported: boolean;
  startListening: () => void;
  stopListening: () => void;
  dismissCandidate: (id: string) => void;
  confirmCandidate: (id: string) => void;
  extractFromText: (text: string) => Promise<void>;
  retryExtraction: () => Promise<void>;
  save: () => Promise<void>;
  reset: () => void;
};

type ExtractEnvelope = { operations?: unknown };
type FinalizeEnvelope = { tasks?: unknown };

function extractionUnavailableMessage(status: number): string {
  return `Voice extraction is unavailable right now (HTTP ${status}). Your transcript is saved here—tap Retry.`;
}

function finalizationUnavailableMessage(status: number): string {
  return `Couldn’t resolve dates and reminders right now (HTTP ${status}). Your tasks are still here—tap Save to retry.`;
}

function networkFailureMessage(stage: "extract" | "finalize", error: unknown): string {
  const name = error instanceof Error ? error.name : "";
  if (stage === "finalize") {
    return "Couldn’t connect to Taskify to resolve dates and reminders. Your tasks are still here—reconnect and tap Save to retry.";
  }
  if (name === "TimeoutError") {
    return "Taskify took too long to find tasks. Your transcript is saved here—tap Retry.";
  }
  return "Couldn’t connect to Taskify. Your transcript is saved here—reconnect and tap Retry.";
}

function isExtractEnvelope(value: unknown): value is { operations: TaskOperation[] } {
  if (!value || typeof value !== "object") return false;
  const operations = (value as ExtractEnvelope).operations;
  if (!Array.isArray(operations)) return false;
  return operations.every((operation) => {
    if (!operation || typeof operation !== "object") return false;
    const op = operation as Partial<TaskOperation>;
    if (!["create_task", "update_task", "delete_task", "mark_uncertain"].includes(op.type ?? "")) return false;
    return op.type !== "create_task" || (typeof op.title === "string" && op.title.trim().length > 0);
  });
}

function isFinalizeEnvelope(value: unknown): value is { tasks: FinalTask[] } {
  if (!value || typeof value !== "object") return false;
  const tasks = (value as FinalizeEnvelope).tasks;
  return Array.isArray(tasks) && tasks.length > 0 && tasks.every((task) => (
    !!task && typeof task === "object"
    && typeof (task as Partial<FinalTask>).title === "string"
    && ((task as FinalTask).title.trim().length > 0)
  ));
}

export function voiceSessionErrorMessages(status: number) {
  return {
    extract: extractionUnavailableMessage(status),
    finalize: finalizationUnavailableMessage(status),
  };
}

// ─────────────────────────────────────────────────────────────────────────────
// Main hook
// ─────────────────────────────────────────────────────────────────────────────

const RESTART_DELAY_MS = 60;

function appendSpokenText(existing: string, addition: string): string {
  const next = addition.trim();
  if (!next) return existing;
  return existing ? `${existing} ${next}` : next;
}

function speechErrorMessage(code: string): string {
  switch (code) {
    case "not-allowed":
    case "service-not-allowed":
      return "Microphone access is blocked. Allow microphone access in your browser settings, then try again.";
    case "audio-capture":
      return "Couldn’t use the microphone. Check your audio input and try again.";
    case "network":
      return "Speech recognition lost its connection. Your words so far are saved here; tap Retry to find tasks.";
    case "language-not-supported":
      return "This browser doesn’t support English speech recognition.";
    default:
      return "Dictation stopped unexpectedly. Your words so far are saved here; tap Retry to find tasks.";
  }
}

interface SpeechRecognitionErrorEvent extends Event {
  readonly error: string;
}

export function useVoiceSession(options: UseVoiceSessionOptions): UseVoiceSessionResult {
  const { workerBaseUrl, npub, privateKeyHex, defaultBoardId, boards, onSave } = options;
  const [session, dispatch] = useReducer(voiceSessionReducer, INITIAL_VOICE_SESSION);

  const recRef = useRef<SpeechRecognition | null>(null);
  const activeRef = useRef(false);
  const restartTimerRef = useRef<number | null>(null);
  const generationRef = useRef(0);
  const sessionStartRef = useRef(0);
  const inFlightRef = useRef(false);
  const extractionAbortRef = useRef<AbortController | null>(null);
  const transcriptRef = useRef("");
  const interimRef = useRef("");
  const candidatesRef = useRef<TaskCandidate[]>([]);
  const quotaExhaustedRef = useRef(false);
  const mountedRef = useRef(true);

  useEffect(() => {
    transcriptRef.current = session.transcript;
    interimRef.current = session.interimTranscript;
    candidatesRef.current = session.candidates;
    quotaExhaustedRef.current = session.quotaExhausted;
  }, [session.transcript, session.interimTranscript, session.candidates, session.quotaExhausted]);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      generationRef.current += 1;
      activeRef.current = false;
      extractionAbortRef.current?.abort();
      extractionAbortRef.current = null;
      inFlightRef.current = false;
      if (restartTimerRef.current !== null) window.clearTimeout(restartTimerRef.current);
      restartTimerRef.current = null;
      recRef.current?.abort();
      recRef.current = null;
    };
  }, []);

  const callExtract = useCallback(async (transcript: string, generation: number) => {
    if (!transcript.trim() || inFlightRef.current) return;
    if (generation !== generationRef.current) return;
    inFlightRef.current = true;
    extractionAbortRef.current?.abort();
    const controller = new AbortController();
    extractionAbortRef.current = controller;
    dispatch({ type: "SET_PROCESSING", value: true });
    dispatch({ type: "SET_EXTRACTION_OUTCOME", status: "idle", error: null, notice: null });

    const sessionDurationSeconds = Math.max(0, Math.round((Date.now() - sessionStartRef.current) / 1000));

    const applyRecovery = (message: string) => {
      const titles = voiceRecoveryTaskTitles(transcript);
      if (titles.length > 0) dispatch({ type: "SET_LOCAL_SUGGESTIONS", titles });
      dispatch({ type: "SET_EXTRACTION_OUTCOME", status: "error", error: { stage: "extract", message }, notice: null });
    };

    try {
      const body = JSON.stringify({
        npub,
        transcript,
        candidates: candidatesRef.current,
        sessionDurationSeconds,
      });
      const extractUrl = `${workerBaseUrl}/api/voice/extract`;
      const authHeaders = await signTaskifyRequestHeaders(privateKeyHex, { method: "POST", url: extractUrl, body });
      if (generation !== generationRef.current) return;
      const res = await fetch(extractUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json", ...authHeaders },
        body,
        signal: controller.signal,
      });
      if (generation !== generationRef.current) return;

      if (res.status === 429) {
        dispatch({ type: "SET_QUOTA_EXHAUSTED" });
        const responseBody: unknown = await res.json().catch(() => null);
        if (isExtractEnvelope(responseBody) && responseBody.operations.length > 0) {
          dispatch({ type: "APPLY_OPERATIONS", operations: responseBody.operations });
          dispatch({ type: "SET_EXTRACTION_OUTCOME", status: "ready", error: null, notice: "Daily voice limit reached. Showing tasks already extracted." });
          return;
        }
        applyRecovery("Daily voice limit reached. On-device suggestions are a preview only; dates and reminders weren’t interpreted.");
        return;
      }

      if (!res.ok) {
        applyRecovery(extractionUnavailableMessage(res.status));
        return;
      }

      const responseBody: unknown = await res.json().catch(() => null);
      if (!isExtractEnvelope(responseBody)) {
        applyRecovery("Taskify couldn’t read the task results. Your transcript is saved here—tap Retry.");
        return;
      }
      if (responseBody.operations.length === 0) {
        applyRecovery("The AI found no tasks in that recording. Your transcript is saved here. Add a little more detail or tap Retry.");
        return;
      }
      dispatch({ type: "APPLY_OPERATIONS", operations: responseBody.operations });
      dispatch({ type: "SET_EXTRACTION_OUTCOME", status: "ready", error: null, notice: null });
    } catch (error) {
      if (generation !== generationRef.current || controller.signal.aborted) return;
      applyRecovery(networkFailureMessage("extract", error));
    } finally {
      if (extractionAbortRef.current === controller) {
        extractionAbortRef.current = null;
        inFlightRef.current = false;
        if (mountedRef.current) dispatch({ type: "SET_PROCESSING", value: false });
      }
    }
  }, [workerBaseUrl, npub, privateKeyHex]);

  // Only a stopped capture is sent to the model. Automatic onend while the
  // session is active restarts recognition without resetting this transcript.
  const completeCapture = useCallback((rec: SpeechRecognition, generation: number) => {
    if (recRef.current !== rec || generation !== generationRef.current) return;
    recRef.current = null;
    activeRef.current = false;
    try { rec.abort(); } catch { /* already ended */ }
    dispatch({ type: "SET_LISTENING", value: false });
    const tail = interimRef.current.trim();
    if (tail) dispatch({ type: "COMMIT_TRANSCRIPT", text: tail });
    interimRef.current = "";
    dispatch({ type: "SET_INTERIM", text: "" });
    const finalTranscript = appendSpokenText(transcriptRef.current, tail);
    transcriptRef.current = finalTranscript;
    if (!finalTranscript) return;
    void callExtract(finalTranscript, generation);
  }, [callExtract]);

  const cancelCapture = useCallback(() => {
    activeRef.current = false;
    generationRef.current += 1;
    if (restartTimerRef.current !== null) window.clearTimeout(restartTimerRef.current);
    restartTimerRef.current = null;
    extractionAbortRef.current?.abort();
    extractionAbortRef.current = null;
    inFlightRef.current = false;
    const rec = recRef.current;
    recRef.current = null;
    if (rec) {
      try { rec.abort(); } catch { /* already ended */ }
    }
    dispatch({ type: "SET_LISTENING", value: false });
    dispatch({ type: "SET_INTERIM", text: "" });
  }, []);

  const startListening = useCallback(() => {
    if (activeRef.current && recRef.current) return;
    cancelCapture();
    const rec = createSpeechRecognition();
    if (!rec) return;

    const generation = generationRef.current;
    activeRef.current = true;
    sessionStartRef.current = Date.now();
    transcriptRef.current = "";
    interimRef.current = "";
    candidatesRef.current = [];
    quotaExhaustedRef.current = false;
    dispatch({ type: "RESET" });

    const attachHandlers = (windowRec: SpeechRecognition): SpeechRecognition => {
      windowRec.onresult = (event: SpeechRecognitionEvent) => {
        if (recRef.current !== windowRec || generation !== generationRef.current) return;
        let interim = "";
        for (let i = event.resultIndex; i < event.results.length; i++) {
          const result = event.results[i];
          const text = (result[0]?.transcript ?? "").trim();
          if (!text) continue;
          if (result.isFinal) {
            dispatch({ type: "COMMIT_TRANSCRIPT", text });
            transcriptRef.current = appendSpokenText(transcriptRef.current, text);
          } else {
            interim = appendSpokenText(interim, text);
          }
        }
        interimRef.current = interim;
        dispatch({ type: "SET_INTERIM", text: interim });
      };

      windowRec.onerror = (event: Event) => {
        if (recRef.current !== windowRec || generation !== generationRef.current) return;
        const code = (event as SpeechRecognitionErrorEvent).error;
        if (code === "no-speech" || code === "aborted") return;
        activeRef.current = false;
        if (restartTimerRef.current !== null) window.clearTimeout(restartTimerRef.current);
        restartTimerRef.current = null;
        dispatch({ type: "SET_SPEECH_ERROR", message: speechErrorMessage(code) });
        completeCapture(windowRec, generation);
      };

      windowRec.onend = () => {
        // A late duplicate end from an older browser window must be ignored.
        if (recRef.current !== windowRec || generation !== generationRef.current) return;
        if (!activeRef.current) {
          completeCapture(windowRec, generation);
          return;
        }
        // Preserve the tail before a browser-imposed recognition restart. The
        // next window starts with a fresh result list and appends to this one.
        const tail = interimRef.current.trim();
        if (tail) {
          dispatch({ type: "COMMIT_TRANSCRIPT", text: tail });
          transcriptRef.current = appendSpokenText(transcriptRef.current, tail);
        }
        interimRef.current = "";
        dispatch({ type: "SET_INTERIM", text: "" });
        recRef.current = null;
        restartTimerRef.current = window.setTimeout(() => {
          restartTimerRef.current = null;
          if (!activeRef.current || generation !== generationRef.current || recRef.current) return;
          const next = attachHandlers(createSpeechRecognition() ?? windowRec);
          recRef.current = next;
          try {
            next.start();
          } catch {
            if (recRef.current === next) recRef.current = null;
            activeRef.current = false;
            dispatch({ type: "SET_SPEECH_ERROR", message: speechErrorMessage("restart-failed") });
            completeCapture(next, generation);
          }
        }, RESTART_DELAY_MS);
      };
      return windowRec;
    };

    const first = attachHandlers(rec);
    recRef.current = first;

    try {
      first.start();
      dispatch({ type: "SET_LISTENING", value: true });
    } catch {
      recRef.current = null;
      activeRef.current = false;
      dispatch({ type: "SET_SPEECH_ERROR", message: speechErrorMessage("start-failed") });
    }
  }, [cancelCapture, completeCapture]);

  const stopListening = useCallback(() => {
    if (!activeRef.current && !recRef.current) return;
    activeRef.current = false;
    dispatch({ type: "SET_LISTENING", value: false });
    const generation = generationRef.current;
    if (restartTimerRef.current !== null) window.clearTimeout(restartTimerRef.current);
    restartTimerRef.current = null;
    const rec = recRef.current;
    if (!rec) {
      dispatch({ type: "SET_LISTENING", value: false });
      const finalTranscript = appendSpokenText(transcriptRef.current, interimRef.current);
      transcriptRef.current = finalTranscript;
      interimRef.current = "";
      if (finalTranscript) void callExtract(finalTranscript, generation);
      return;
    }
    try {
      // Browser stop() can still deliver final results and then onend. Some
      // engines deliver the last final result synchronously inside stop().
      // Keep the recognizer attached until that boundary so its tail is kept.
      rec.stop();
      if (!recRef.current) return;
      window.setTimeout(() => {
        if (recRef.current === rec && generation === generationRef.current) completeCapture(rec, generation);
      }, 1500);
    } catch {
      completeCapture(rec, generation);
    }
  }, [callExtract, completeCapture]);

  const dismissCandidate = useCallback((id: string) => {
    dispatch({ type: "DISMISS_CANDIDATE", id });
  }, []);

  const confirmCandidate = useCallback((id: string) => {
    dispatch({ type: "CONFIRM_CANDIDATE", id });
  }, []);

  const extractFromText = useCallback(async (text: string) => {
    const transcript = (text || "").trim();
    if (!transcript) return;
    cancelCapture();
    const generation = generationRef.current;
    sessionStartRef.current = Date.now();
    transcriptRef.current = transcript;
    interimRef.current = "";
    candidatesRef.current = [];
    dispatch({ type: "RESET" });
    dispatch({ type: "COMMIT_TRANSCRIPT", text: transcript });
    await callExtract(transcript, generation);
  }, [cancelCapture, callExtract]);

  const retryExtraction = useCallback(async () => {
    const transcript = appendSpokenText(transcriptRef.current, interimRef.current);
    if (!transcript) return;
    await callExtract(transcript, generationRef.current);
  }, [callExtract]);

  const save = useCallback(async () => {
    const confirmed = candidatesRef.current.filter((c) => c.status === "confirmed");
    if (!confirmed.length) return;

    dispatch({ type: "SET_PROCESSING", value: true });
    dispatch({ type: "SET_FINALIZE_ERROR", message: null });
    const generation = generationRef.current;
    try {
      const requestBody = JSON.stringify({
        npub,
        candidates: confirmed,
        boardId: defaultBoardId,
        ...(boards?.length ? { boards } : {}),
        referenceDate: new Date().toISOString(),
        referenceTimeZone: Intl.DateTimeFormat().resolvedOptions().timeZone,
        referenceOffsetMinutes: new Date().getTimezoneOffset(),
      });
      const finalizeUrl = `${workerBaseUrl}/api/voice/finalize`;
      const authHeaders = await signTaskifyRequestHeaders(privateKeyHex, { method: "POST", url: finalizeUrl, body: requestBody });
      if (generation !== generationRef.current) return;
      const res = await fetch(finalizeUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json", ...authHeaders },
        body: requestBody,
      });
      if (generation !== generationRef.current) return;
      if (!res.ok) {
        dispatch({ type: "SET_FINALIZE_ERROR", message: finalizationUnavailableMessage(res.status) });
        return;
      }
      const body: unknown = await res.json().catch(() => null);
      if (!isFinalizeEnvelope(body)) {
        dispatch({ type: "SET_FINALIZE_ERROR", message: "Taskify couldn’t read the resolved dates and reminders. Your tasks are still here—tap Save to retry." });
        return;
      }
      if (generation !== generationRef.current) return;
      onSave(body.tasks);
    } catch (error) {
      if (generation !== generationRef.current) return;
      dispatch({ type: "SET_FINALIZE_ERROR", message: networkFailureMessage("finalize", error) });
    } finally {
      if (mountedRef.current && generation === generationRef.current) {
        dispatch({ type: "SET_PROCESSING", value: false });
      }
    }
  }, [workerBaseUrl, npub, privateKeyHex, defaultBoardId, boards, onSave]);

  const reset = useCallback(() => {
    cancelCapture();
    transcriptRef.current = "";
    interimRef.current = "";
    candidatesRef.current = [];
    quotaExhaustedRef.current = false;
    dispatch({ type: "RESET" });
  }, [cancelCapture]);

  return {
    session,
    supported: isSpeechRecognitionSupported(),
    startListening,
    stopListening,
    dismissCandidate,
    confirmCandidate,
    extractFromText,
    retryExtraction,
    save,
    reset,
  };
}
