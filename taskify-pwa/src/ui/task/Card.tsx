import React, { useState, useCallback, useRef, useMemo, useEffect } from "react";
import type { Task } from "../../domains/tasks/taskTypes";
import { bountyStateLabel } from "../../domains/tasks/taskUtils";
import { normalizeTimeZone } from "../../domains/dateTime/dateUtils";
import { toNpub } from "../../lib/nostr";
import { TaskTitle, useTaskPreview } from "./TaskTitle";
import { TaskMedia } from "./TaskMedia";
import type { TaskDocument } from "../../lib/documents";
import { currentPubkey } from "../../identity/identity";

type CardResizeHandler = () => void;

const cardResizeHandlers = new Map<Element, Set<CardResizeHandler>>();
const pendingCardResizeHandlers = new Set<CardResizeHandler>();
let sharedCardResizeObserver: ResizeObserver | null = null;
let sharedResizeFrame = 0;
let fallbackWindowListenerAttached = false;

function flushCardResizeHandlers(): void {
  sharedResizeFrame = 0;
  const handlers = Array.from(pendingCardResizeHandlers);
  pendingCardResizeHandlers.clear();
  handlers.forEach((handler) => {
    try {
      handler();
    } catch {
      // A stale or detached card must not prevent other cards from measuring.
    }
  });
}

function scheduleCardResizeHandler(handler: CardResizeHandler): void {
  pendingCardResizeHandlers.add(handler);
  if (sharedResizeFrame || typeof window === "undefined") return;
  sharedResizeFrame = window.requestAnimationFrame(flushCardResizeHandlers);
}

function handleFallbackWindowResize(): void {
  cardResizeHandlers.forEach((handlers) => {
    handlers.forEach(scheduleCardResizeHandler);
  });
}

function getSharedCardResizeObserver(): ResizeObserver | null {
  if (typeof ResizeObserver === "undefined") return null;
  if (!sharedCardResizeObserver) {
    sharedCardResizeObserver = new ResizeObserver((entries) => {
      entries.forEach((entry) => {
        cardResizeHandlers.get(entry.target)?.forEach(scheduleCardResizeHandler);
      });
    });
  }
  return sharedCardResizeObserver;
}

function observeCardTitle(element: Element, handler: CardResizeHandler): () => void {
  let handlers = cardResizeHandlers.get(element);
  if (!handlers) {
    handlers = new Set();
    cardResizeHandlers.set(element, handlers);

    const observer = getSharedCardResizeObserver();
    if (observer) {
      observer.observe(element);
    } else if (!fallbackWindowListenerAttached && typeof window !== "undefined") {
      window.addEventListener("resize", handleFallbackWindowResize);
      fallbackWindowListenerAttached = true;
    }
  }
  handlers.add(handler);
  scheduleCardResizeHandler(handler);

  return () => {
    pendingCardResizeHandlers.delete(handler);
    const current = cardResizeHandlers.get(element);
    current?.delete(handler);
    if (current?.size === 0) {
      cardResizeHandlers.delete(element);
      sharedCardResizeObserver?.unobserve(element);
    }
    if (cardResizeHandlers.size === 0 && fallbackWindowListenerAttached && typeof window !== "undefined") {
      window.removeEventListener("resize", handleFallbackWindowResize);
      fallbackWindowListenerAttached = false;
    }
  };
}

function ReminderBellIcon(props: React.SVGProps<SVGSVGElement>) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      {...props}
    >
      <path d="M10.3 21a1.9 1.9 0 0 0 3.4 0" />
      <path d="M4.8 17h14.4" />
      <path d="M6.5 17v-5.1a5.5 5.5 0 0 1 11 0V17" />
      <path d="M9.7 5.1a2.3 2.3 0 0 1 4.6 0" />
    </svg>
  );
}

function ReminderIndicator() {
  return (
    <span
      className="task-card__reminder-indicator"
      aria-label="Reminder set"
      title="Reminder set"
      role="img"
    >
      <ReminderBellIcon />
    </span>
  );
}

export function isCardDragEnabled(isSelectionMode?: boolean, isSelected?: boolean) {
  if (isSelectionMode) return !!isSelected;
  return true;
}

function formatTimeLabel(iso: string, timeZone?: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const safeZone = normalizeTimeZone(timeZone);
  return date.toLocaleTimeString([], {
    hour: "numeric",
    minute: "2-digit",
    ...(safeZone ? { timeZone: safeZone } : {}),
  });
}

export function getDraggedTaskId(dataTransfer: DataTransfer | null | undefined) {
  if (!dataTransfer) return null;
  const id = dataTransfer.getData("text/task-id") || dataTransfer.getData("text/plain");
  return id || null;
}

export function getDraggedTaskIds(dataTransfer: DataTransfer | null | undefined): string[] | null {
  if (!dataTransfer) return null;
  const raw = dataTransfer.getData("text/task-ids");
  if (!raw) return null;
  try { return JSON.parse(raw); } catch { return null; }
}

function CardComponent({
  task,
  meta,
  trailing,
  creatorName,
  creatorInitials,
  creatorPicture,
  onComplete,
  onEdit,
  onDropBefore,
  showStreaks,
  displayStreak,
  onToggleSubtask,
  onFlyToCompleted,
  onDragStart,
  onDragEnd,
  hideCompletedSubtasks,
  onOpenDocument,
  onOpenNote,
  onDismissInbox,
  isSelectionMode,
  isSelected,
  onToggleSelect,
  getSelectedTaskIds,
  syncPending,
}: {
  task: Task;
  meta?: React.ReactNode;
  trailing?: React.ReactNode;
  creatorName?: string;
  creatorInitials?: string;
  creatorPicture?: string;
  syncPending?: boolean;
  onComplete: (from?: DOMRect) => void;
  onEdit: () => void;
  onDropBefore: (dragId: string) => void;
  showStreaks: boolean;
  /** The series' running streak for this instance; defaults to the stored one. */
  displayStreak?: number;
  onToggleSubtask: (subId: string) => void;
  onFlyToCompleted: (rect: DOMRect) => void;
  onDragStart: (id: string) => void;
  onDragEnd: () => void;
  hideCompletedSubtasks: boolean;
  onOpenDocument: (task: Task, doc: TaskDocument) => void;
  /** Opens the note viewer; tapping the title still opens the editor. */
  onOpenNote?: () => void;
  onDismissInbox?: () => void;
  isSelectionMode?: boolean;
  isSelected?: boolean;
  onToggleSelect?: (id: string) => void;
  /** The selected tasks, read when a drag starts (a multi-select drag carries them all). */
  getSelectedTaskIds?: () => string[];
}) {
  const cardRef = useRef<HTMLDivElement>(null);
  const titleRef = useRef<HTMLDivElement>(null);
  const [overBefore, setOverBefore] = useState(false);
  const [isStacked, setIsStacked] = useState(false);
  const [failedCreatorPicture, setFailedCreatorPicture] = useState<string>();
  const visibleCreatorPicture = creatorPicture === failedCreatorPicture ? undefined : creatorPicture;
  const iconSizeStyle = useMemo(() => ({ '--icon-size': '1.85rem' } as React.CSSProperties), []);
  const visibleSubtasks = useMemo(() => (
    hideCompletedSubtasks
      ? (task.subtasks?.filter((st) => !st.completed) ?? [])
      : (task.subtasks ?? [])
  ), [hideCompletedSubtasks, task.subtasks]);
  const preview = useTaskPreview(task);
  const creatorNpub = useMemo(() => toNpub(task.createdBy || ""), [task.createdBy]);
  const lastEditorNpub = useMemo(
    () => toNpub(task.lastEditedBy || task.completedBy || task.createdBy || ""),
    [task.lastEditedBy, task.completedBy, task.createdBy],
  );
  const hasDetail =
    !!task.note?.trim() ||
    (task.images && task.images.length > 0) ||
    (task.documents && task.documents.length > 0) ||
    (visibleSubtasks.length > 0) ||
    !!task.bounty ||
    Boolean(preview);

  useEffect(() => {
    const el = titleRef.current;
    if (!el) return;

    const compute = () => {
      const styles = window.getComputedStyle(el);
      const lineHeight = parseFloat(styles.lineHeight || '0');
      if (!lineHeight) {
        setIsStacked(false);
        return;
      }
      const lines = Math.round(el.scrollHeight / lineHeight);
      setIsStacked(lines > 1);
    };

    // A single module-level ResizeObserver serves every task card. Browsers
    // without ResizeObserver use one shared window listener rather than one
    // listener per rendered card.
    return observeCardTitle(el, compute);
  }, [task.title, task.priority, task.note, task.images?.length, task.documents?.length, visibleSubtasks.length]);

  function handleDragStart(e: React.DragEvent) {
    if (!isCardDragEnabled(isSelectionMode, isSelected)) {
      e.preventDefault();
      return;
    }
    e.dataTransfer.setData('text/task-id', task.id);
    e.dataTransfer.setData('text/plain', task.id);
    const selectedTaskIds = isSelectionMode && isSelected ? getSelectedTaskIds?.() : undefined;
    const isMultiDrag = !!selectedTaskIds && selectedTaskIds.length > 1;
    if (isMultiDrag) {
      e.dataTransfer.setData('text/task-ids', JSON.stringify(selectedTaskIds));
    }
    e.dataTransfer.effectAllowed = 'move';

    if (isMultiDrag) {
      const count = selectedTaskIds.length;
      const cardEl = e.currentTarget as HTMLElement;
      const rect = cardEl.getBoundingClientRect();
      const container = document.createElement('div');
      container.style.cssText = `position:fixed;top:-9999px;left:-9999px;pointer-events:none;z-index:99999;`;
      const wrapper = document.createElement('div');
      wrapper.style.cssText = `position:relative;width:${rect.width}px;`;
      // Stacked offset cards behind
      const stackCount = Math.min(count - 1, 2);
      for (let i = stackCount; i >= 1; i--) {
        const layer = document.createElement('div');
        layer.style.cssText = `position:absolute;top:${i * 4}px;left:${i * 2}px;right:${-i * 2}px;height:${rect.height}px;border-radius:16px;background:rgba(255,255,255,0.06);border:1px solid rgba(255,255,255,0.08);`;
        wrapper.appendChild(layer);
      }
      // Clone the actual card
      const clone = cardEl.cloneNode(true) as HTMLElement;
      clone.style.cssText = `position:relative;width:${rect.width}px;border-radius:16px;overflow:hidden;`;
      wrapper.appendChild(clone);
      // Badge with count
      const badge = document.createElement('div');
      badge.textContent = String(count);
      badge.style.cssText = `position:absolute;top:-6px;right:-6px;min-width:22px;height:22px;border-radius:11px;background:var(--accent,#3b82f6);color:#fff;font-size:12px;font-weight:700;display:flex;align-items:center;justify-content:center;padding:0 6px;box-shadow:0 2px 6px rgba(0,0,0,0.4);`;
      wrapper.appendChild(badge);
      container.appendChild(wrapper);
      document.body.appendChild(container);
      e.dataTransfer.setDragImage(container, 0, 0);
      requestAnimationFrame(() => document.body.removeChild(container));
    } else {
      e.dataTransfer.setDragImage(e.currentTarget as HTMLElement, 0, 0);
    }

    onDragStart(task.id);
  }
  function handleDragOver(e: React.DragEvent) {
    e.preventDefault();
    const rect = (e.currentTarget as HTMLDivElement).getBoundingClientRect();
    const midpoint = rect.top + rect.height / 2;
    setOverBefore(e.clientY < midpoint);
  }
  function handleDrop(e: React.DragEvent) {
    e.preventDefault();
    e.stopPropagation();
    const dragId = getDraggedTaskId(e.dataTransfer);
    if (dragId && dragId !== task.id) onDropBefore(dragId);
    setOverBefore(false);
    onDragEnd();
  }
  function handleDragLeave() {
    setOverBefore(false);
  }
  function handleDragEnd() {
    onDragEnd();
  }

  function handleCompleteClick(e: React.MouseEvent<HTMLButtonElement>) {
    const rect = (e.currentTarget as HTMLButtonElement).getBoundingClientRect();
    if (!task.completed) {
      try { onFlyToCompleted(rect); } catch {}
    }
    onComplete(rect);
  }

  const handleEditKeyDown = useCallback(
    (event: React.KeyboardEvent<HTMLDivElement>) => {
      if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        onEdit();
      }
    },
    [onEdit],
  );

  const bountyClass = task.bounty
    ? task.bounty.state === 'unlocked'
      ? 'chip chip-accent'
      : task.bounty.state === 'revoked'
        ? 'chip chip-danger'
        : task.bounty.state === 'claimed'
          ? 'chip chip-warn'
          : 'chip'
    : '';
  const bountyLabel = task.bounty ? bountyStateLabel(task.bounty, currentPubkey()) : "";

  const stackedForm = isStacked || hasDetail;
  const hasReminder = Array.isArray(task.reminders) && task.reminders.length > 0;

  return (
    <div
      ref={cardRef}
      className="task-card group relative select-none"
      data-task-id={task.id}
      data-state={task.completed ? 'completed' : undefined}
      data-form={stackedForm ? 'stacked' : 'pill'}
      data-agent-entity="task"
      data-agent-creator-npub={creatorNpub || undefined}
      data-agent-last-editor-npub={lastEditorNpub || undefined}
      style={{ touchAction: 'auto' }}
      draggable={isCardDragEnabled(isSelectionMode, isSelected)}
      onDragStart={handleDragStart}
      onDragEnd={handleDragEnd}
      onDragOver={handleDragOver}
      onDrop={handleDrop}
      onDragLeave={handleDragLeave}
    >
      {overBefore && (
        <div
          className="absolute -top-[0.125rem] left-0 right-0 h-[0.1875rem] rounded-full"
          style={{ background: 'var(--accent)' }}
        />
      )}

      <div className="flex items-start gap-3">
        {isSelectionMode && (
          <div 
            className="flex-shrink-0 flex items-center justify-center pt-1" 
            onClick={(e) => { e.stopPropagation(); e.preventDefault(); onToggleSelect?.(task.id); }}
            role="checkbox"
            aria-checked={isSelected}
            tabIndex={0}
          >
            <div className={`w-5 h-5 rounded-full border-2 flex items-center justify-center ${isSelected ? 'bg-[var(--accent)] border-[var(--accent)]' : 'border-[var(--secondary)]'}`}>
              {isSelected && <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="white" strokeWidth="3" strokeLinecap="round" strokeLinejoin="round"><polyline points="20 6 9 17 4 12"></polyline></svg>}
            </div>
          </div>
        )}
        <button
          onClick={(e) => {
            if (isSelectionMode && onToggleSelect) {
              e.preventDefault();
              e.stopPropagation();
              onToggleSelect(task.id);
              return;
            }
            handleCompleteClick(e);
          }}
          aria-label={task.completed ? 'Mark incomplete' : 'Complete task'}
          title={task.completed ? 'Mark incomplete' : 'Mark complete'}
          className="icon-button pressable flex-shrink-0"
          style={iconSizeStyle}
          data-active={task.completed}
        >
          {task.completed && (
            <svg width="18" height="18" viewBox="0 0 24 24" className="pointer-events-none">
              <path
                d="M20.285 6.707l-10.09 10.09-4.48-4.48"
                fill="none"
                stroke="currentColor"
                strokeWidth={2.2}
                strokeLinecap="round"
                strokeLinejoin="round"
              />
            </svg>
          )}
        </button>

        <div
          className="flex-1 min-w-0 cursor-pointer space-y-1"
          role="button"
          tabIndex={0}
          onClick={(e) => {
            if (isSelectionMode && onToggleSelect) {
              e.preventDefault();
              e.stopPropagation();
              onToggleSelect(task.id);
            } else {
              onEdit();
            }
          }}
          onKeyDown={handleEditKeyDown}
        >
          <div
            ref={titleRef}
            className={`task-card__title ${task.completed ? 'task-card__title--done' : ''}`}
          >
            <TaskTitle key={`${task.id}:${task.priority ?? "none"}`} task={task} />
          </div>
          {showStreaks &&
            task.recurrence &&
            (task.recurrence.type === 'daily' || task.recurrence.type === 'weekly') &&
            typeof (displayStreak ?? task.streak) === 'number' && (displayStreak ?? task.streak)! > 0 && (
              <div className="flex items-center gap-1 text-xs text-secondary">
                <span role="img" aria-hidden>
                  🔥
                </span>
                <span>{displayStreak ?? task.streak}</span>
              </div>
            )}
          {task.dueTimeEnabled && (
            <div className="task-card__schedule-row text-xs text-secondary">
              <span>Due at {formatTimeLabel(task.dueISO, task.dueTimeZone)}</span>
              {hasReminder ? <ReminderIndicator /> : null}
            </div>
          )}
          {meta ? (
            <div className="task-card__meta task-card__meta--inline">
              <span>{meta}</span>
              {!task.dueTimeEnabled && hasReminder ? <ReminderIndicator /> : null}
            </div>
          ) : !task.dueTimeEnabled && hasReminder ? (
            <div className="task-card__meta task-card__meta--inline">
              <ReminderIndicator />
            </div>
          ) : null}
        </div>
        {(syncPending || trailing || creatorName) ? (
          <div className="task-card__trailing">
            {syncPending ? (
              <span
                className="task-card__sync-spinner"
                role="status"
                aria-label="Syncing to relays"
                title="Syncing to relays"
              />
            ) : null}
            {creatorName && (
              <span
                className={`contact-avatar !w-6 !h-6 !text-xs${visibleCreatorPicture ? " contact-avatar--image" : ""}`}
                role="img"
                aria-label={`Created by ${creatorName}`}
                title={`Created by ${creatorName}`}
              >
                {visibleCreatorPicture ? (
                  <img
                    className="contact-avatar__img"
                    src={visibleCreatorPicture}
                    alt=""
                    loading="lazy"
                    referrerPolicy="no-referrer"
                    onError={() => setFailedCreatorPicture(visibleCreatorPicture)}
                  />
                ) : creatorInitials}
              </span>
            )}
            {trailing}
          </div>
        ) : null}
      </div>

      <TaskMedia
        task={task}
        indent
        onOpenDocument={onOpenDocument}
        onOpenNote={isSelectionMode ? undefined : onOpenNote}
      />

      {visibleSubtasks.length ? (
        <ul className="task-card__details mt-2 space-y-1.5 text-xs text-secondary">
          {visibleSubtasks.map((st) => (
            <li key={st.id} className="subtask-row">
              <input
                type="checkbox"
                checked={!!st.completed}
                onChange={() => onToggleSubtask(st.id)}
                className="subtask-row__checkbox"
              />
              <span className={`subtask-row__text ${st.completed ? 'line-through text-tertiary' : 'text-secondary'}`}>{st.title}</span>
            </li>
          ))}
        </ul>
      ) : null}

      {task.inboxItem && !task.completed && onDismissInbox && (
        <div className="mt-2 flex gap-2">
          <button
            type="button"
            className="ghost-button button-sm pressable text-rose-400"
            onClick={onDismissInbox}
          >
            Delete
          </button>
        </div>
      )}

      {task.completed && task.bounty && task.bounty.state !== 'claimed' && (
        <div className="task-card__details mt-2 text-xs text-secondary">
          {task.bounty.state === 'unlocked' ? 'Bounty unlocked!' : 'Complete! - Unlock bounty'}
        </div>
      )}

      {task.bounty && (
        <div className="task-card__details mt-2">
          <span className={bountyClass}>
            Bounty {typeof task.bounty.amount === 'number' ? `• ${task.bounty.amount} sats` : ''} • {bountyLabel}
          </span>
        </div>
      )}
    </div>
  );
}

// Default shallow comparison is intentional: task objects are immutable, and
// callback props are still compared so memoization never captures stale
// behavior. Callers with stable props now avoid unrelated board rerenders.
export const Card = React.memo(CardComponent);
Card.displayName = "Card";
