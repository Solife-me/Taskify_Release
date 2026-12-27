import type { Task } from "taskify-core";

/** The task shape the panel works with, built from a decrypted task event. */
export function taskFromPayload(
  payload: Record<string, unknown>,
  options: { taskId: string; boardId: string; status: string; column: string; createdAt: number },
): Task {
  const created = payload.createdAt;
  const dueISO = typeof payload.dueISO === "string" ? payload.dueISO : "";
  const completedAt = typeof payload.completedAt === "string" ? payload.completedAt : undefined;
  const priority = payload.priority === 1 || payload.priority === 2 || payload.priority === 3 ? payload.priority : undefined;

  return {
    id: options.taskId,
    boardId: options.boardId,
    title: typeof payload.title === "string" ? payload.title : "",
    note: typeof payload.note === "string" ? payload.note : "",
    columnId: options.column,
    completed: options.status === "done",
    dueISO,
    ...(completedAt ? { completedAt } : {}),
    ...(priority ? { priority } : {}),
    ...(payload.recurrence ? { recurrence: payload.recurrence as Task["recurrence"] } : {}),
    ...(typeof payload.seriesId === "string" ? { seriesId: payload.seriesId } : {}),
    ...(typeof payload.hiddenUntilISO === "string" ? { hiddenUntilISO: payload.hiddenUntilISO } : {}),
    ...(Array.isArray(payload.subtasks) ? { subtasks: payload.subtasks as Task["subtasks"] } : {}),
    ...(Array.isArray(payload.assignees) ? { assignees: payload.assignees as Task["assignees"] } : {}),
    ...(Array.isArray(payload.documents) ? { documents: payload.documents as Task["documents"] } : {}),
    createdAt: typeof created === "number" && Number.isFinite(created) && created > 0
      ? (created >= 1e9 && created < 1e10 ? created * 1000 : created)
      : options.createdAt * 1000,
    updatedAt: new Date(options.createdAt * 1000).toISOString(),
  };
}
