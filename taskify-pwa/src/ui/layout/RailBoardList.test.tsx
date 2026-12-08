import { renderToStaticMarkup } from "react-dom/server";
import { expect, test, vi } from "vitest";
import { RailBoardList } from "./RailBoardList";

test("desktop board rows omit the shared-board dot and highlight the current board", () => {
  const markup = renderToStaticMarkup(
    <RailBoardList
      boards={[
        { id: "work", name: "Work Tasks", kind: "week", nostr: { boardId: "shared-work", relays: [] } },
        { id: "notes", name: "Notes", kind: "lists", columns: [] },
      ]}
      currentBoardId="work"
      boardsPageActive
      dragging={false}
      onSelect={vi.fn()}
      onAdd={vi.fn()}
      onDropTasks={vi.fn()}
    />,
  );

  expect(markup).not.toContain('title="Shared board"');
  expect(markup).toMatch(/<button[^>]+aria-current="page"[^>]*title="Work Tasks"/);
  expect(markup).toMatch(/<button[^>]+title="Notes"/);
  expect(markup.match(/aria-current="page"/g)).toHaveLength(1);
});
