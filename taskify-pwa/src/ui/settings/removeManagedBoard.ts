import type { Dispatch, SetStateAction } from "react";
import { compoundChildMatchesBoard, isCompoundChildBoard } from "taskify-core";
import type { Board, Task } from "../../domains/tasks/taskTypes";
import { withBoardOrder } from "../../domains/tasks/boardUtils";
import { BIBLE_BOARD_ID } from "./settingsConstants";

export function removeManagedBoard({
  id, boards, setBoards, setTasks, currentBoardId, changeBoard, onBoardChanged,
}: {
  id: string;
  boards: Board[];
  setBoards: Dispatch<SetStateAction<Board[]>>;
  setTasks: Dispatch<SetStateAction<Task[]>>;
  currentBoardId: string;
  changeBoard: (id: string) => void;
  onBoardChanged: (id: string, options: { board: Board }) => void;
}): boolean {
  const board = boards.find((candidate) => candidate.id === id);
  if (!board || id === BIBLE_BOARD_ID) return false;

  const keepLinked = isCompoundChildBoard(board, boards);
  const prompt = keepLinked
    ? `Remove "${board.name}" from your standalone boards? It and its tasks will stay in your compound boards.`
    : `Delete board "${board.name}"? This will also remove its tasks.`;
  if (!window.confirm(prompt)) return false;

  if (keepLinked) {
    setBoards((previous) => previous.map((candidate) =>
      candidate.id === id ? { ...candidate, hidden: true, archived: false } : candidate,
    ));
  } else {
    const updatedCompounds: Board[] = [];
    setBoards((previous) => withBoardOrder(previous.filter((candidate) => candidate.id !== id).map((candidate) => {
      if (candidate.kind !== "compound") return candidate;
      const children = candidate.children.filter((child) => !compoundChildMatchesBoard(child, board));
      if (children.length === candidate.children.length) return candidate;
      const updated: Board = { ...candidate, children };
      if (updated.nostr) updatedCompounds.push(updated);
      return updated;
    })));
    updatedCompounds.forEach((updated) => {
      setTimeout(() => onBoardChanged(updated.id, { board: updated }), 0);
    });
    setTasks((previous) => previous.filter((task) => task.boardId !== id));
  }

  if (currentBoardId === id) {
    const next = boards.find((candidate) => candidate.id !== id && !candidate.hidden && !candidate.archived)
      ?? boards.find((candidate) => candidate.id !== id && !candidate.hidden);
    changeBoard(next?.id ?? "");
  }
  return true;
}
