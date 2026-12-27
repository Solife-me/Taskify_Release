import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { decryptFromBoard } from "taskify-core";
import { taskFromPayload } from "../src/lib/taskPayload.ts";

for (const client of ["ios", "pwa"]) {
  const fixture = JSON.parse(readFileSync(new URL(`../../taskify-core/fixtures/task-event-vectors-${client}.json`, import.meta.url)));
  for (const { board, event, expected } of fixture.vectors) {
    if (expected.status === "deleted") continue;
    const { plaintext } = await decryptFromBoard(fixture.boards[board].nostr.boardId, event.content);
    const payload = JSON.parse(plaintext);
    const options = { boardId: board, taskId: expected.id, status: expected.status, column: expected.columnId, createdAt: event.created_at };
    const task = taskFromPayload(payload, options);
    assert.equal(task.title, expected.title);
    assert.equal(task.updatedAt, new Date(event.created_at * 1000).toISOString());
    for (const createdAt of [1792500000, 1792500000000]) {
      assert.equal(taskFromPayload({ ...payload, createdAt }, options).createdAt, 1792500000000);
    }
    assert.equal(taskFromPayload({ ...payload, createdAt: null }, options).createdAt, event.created_at * 1000);
  }
}
