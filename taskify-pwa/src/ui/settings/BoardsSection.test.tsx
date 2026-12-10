// @vitest-environment jsdom
import { act, useState } from "react";
import { createRoot } from "react-dom/client";
import type { Board } from "taskify-core";
import { expect, test, vi } from "vitest";
import { ToastProvider } from "../../context/ToastContext";
import { BoardsSection } from "./BoardsSection";

vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);

const boards: Board[] = [
  { id: "work", name: "Work", kind: "lists", columns: [] },
  { id: "bible", name: "Bible Tracker", kind: "bible" },
  { id: "home", name: "Home", kind: "lists", columns: [] },
];

function SettingsBoards({ initialBoards = boards, onBoardChanged = vi.fn(), setTasks = vi.fn() } = {}) {
  const [items, setItems] = useState(initialBoards);
  return (
    <ToastProvider>
      <BoardsSection
        boards={items}
        currentBoardId="work"
        setBoards={setItems}
        setTasks={setTasks}
        changeBoard={vi.fn()}
        shouldReloadForNavigation={() => false}
        onJoinBoard={vi.fn()}
        onBoardChanged={onBoardChanged}
        onManageBoard={vi.fn()}
        onClose={vi.fn()}
        defaultRelays={[]}
      />
      <output hidden data-boards={JSON.stringify(items)} />
    </ToastProvider>
  );
}

test("moves a board without dragging and keeps the Bible Tracker in place", async () => {
  const container = document.createElement("div");
  const root = createRoot(container);
  await act(async () => root.render(<SettingsBoards />));

  const names = () => Array.from(container.querySelectorAll(".board-list-item .truncate"), (name) => name.textContent);
  expect(names()).toEqual(["Work", "Bible Tracker", "Home"]);
  const moveUp = container.querySelector<HTMLButtonElement>('button[aria-label="Move Home up"]');
  expect(moveUp?.disabled).toBe(false);
  await act(async () => moveUp?.click());
  expect(names()).toEqual(["Home", "Bible Tracker", "Work"]);
  expect(moveUp?.disabled).toBe(true);
  expect(container.querySelector('button[aria-label="Move Bible Tracker up"]')).toBeNull();

  await act(async () => root.unmount());
});

test("removing an archived standalone board keeps all compound memberships and tasks", async () => {
  const linked: Board = {
    id: "linked", name: "Linked list", kind: "lists", columns: [], archived: true,
    nostr: { boardId: "shared-linked", relays: ["wss://relay.example"] },
  };
  const compounds: Board[] = [
    { id: "first", name: "First", kind: "compound", children: [linked.id] },
    { id: "second", name: "Second", kind: "compound", children: ["shared-linked"],
      nostr: { boardId: "shared-second", relays: [] } },
  ];
  const onBoardChanged = vi.fn();
  const setTasks = vi.fn();
  const confirm = vi.spyOn(window, "confirm").mockReturnValue(true);
  const container = document.createElement("div");
  document.body.append(container);
  const root = createRoot(container);
  const click = async (label: string) => {
    const button = Array.from(document.querySelectorAll("button")).find((node) => node.textContent?.trim() === label);
    expect(button).toBeDefined();
    await act(async () => button?.click());
  };

  try {
    await act(async () => root.render(<SettingsBoards initialBoards={[linked, ...compounds]} {...{ onBoardChanged, setTasks }} />));
    await click("Archived");
    await click("Remove");
    const saved: Board[] = JSON.parse(container.querySelector("output")!.getAttribute("data-boards")!);
    expect(saved).toMatchObject([{ ...linked, hidden: true, archived: false }, ...compounds]);
    expect(document.body.textContent).not.toContain(linked.name);
    expect(setTasks).not.toHaveBeenCalled();
    expect(onBoardChanged).not.toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
    container.remove();
    confirm.mockRestore();
  }
});
