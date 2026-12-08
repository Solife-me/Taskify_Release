// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import type { NostrEvent } from "nostr-tools";
import { nip19 } from "nostr-tools";
import { describe, expect, it, vi } from "vitest";
import type { Task } from "../../domains/tasks/taskTypes";
import { BoardTaskCard, TaskActionsProvider, type TaskActions, type TaskView } from "./taskActions";
import { describeTaskCreator, indexTaskCreatorContacts, useTaskCreatorProfiles } from "./taskCreator";

const author = "a".repeat(62) + "b9";
const ownKey = "c".repeat(64);
const npub = nip19.npubEncode(author);
const publicKeyLabel = `${npub.slice(0, 10)}…${npub.slice(-6)}`;

describe("task creator attribution", () => {
  it("matches a synced task's raw creator key to the saved contact's npub", () => {
    const contacts = indexTaskCreatorContacts([{
      id: "scanner", kind: "nostr", name: "Eli Stone", displayName: "Elijah",
      address: "", paymentRequest: "", npub,
    }]);

    expect(describeTaskCreator(author, ownKey, contacts.get(author), publicKeyLabel)).toEqual({
      name: "Eli Stone", initials: "ES",
    });
  });

  it("keeps the saved contact name when the photo comes from a public profile", () => {
    const photo = "https://example.com/eli.png";
    const contacts = indexTaskCreatorContacts([{
      id: "scanner", kind: "nostr", name: "Eli Stone", address: "", paymentRequest: "", npub,
    }]);

    expect(describeTaskCreator(author, ownKey, contacts.get(author), publicKeyLabel, {
      displayName: "Elijah", picture: photo,
    })).toEqual({ name: "Eli Stone", initials: "ES", picture: photo });
  });

  it("uses the creator's key for the label and badge when no name is available", () => {
    expect(describeTaskCreator(author, ownKey, undefined, publicKeyLabel)).toEqual({
      name: publicKeyLabel, initials: publicKeyLabel.slice(-2).toUpperCase(),
    });
  });

  it("keeps the signed-in user's existing badge", () => {
    expect(describeTaskCreator(ownKey, ownKey, undefined, publicKeyLabel)).toEqual({
      name: "You", initials: "Y",
    });
  });
});

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

it("loads an unsaved scan creator's latest public profile for their badge", async () => {
  const profile = (created_at: number, name: string, picture?: string): NostrEvent => ({
    id: String(created_at).padStart(64, "0"),
    pubkey: author, kind: 0, created_at, tags: [], content: JSON.stringify({ display_name: name, picture }), sig: "",
  });
  const photo = "https://example.com/sam.png";
  const fetchProfiles = vi.fn().mockResolvedValue([
    profile(2, "Sam Rivera", photo), profile(1, "Old Name", "https://example.com/old.png"),
  ]);
  const authors = [author];
  function CreatorBadge() {
    const profiles = useTaskCreatorProfiles(authors, fetchProfiles);
    const creator = describeTaskCreator(author, ownKey, undefined, publicKeyLabel, profiles.get(author));
    return createElement("span", { title: creator.name, "data-picture": creator.picture }, creator.initials);
  }

  vi.useFakeTimers();
  const host = document.createElement("div");
  const root = createRoot(host);
  try {
    await act(async () => root.render(createElement(CreatorBadge)));
    expect(host.firstElementChild?.getAttribute("title")).toBe(publicKeyLabel);
    await act(async () => vi.advanceTimersByTimeAsync(100));
    expect(fetchProfiles).toHaveBeenCalledExactlyOnceWith([author]);
    expect(host.firstElementChild?.getAttribute("title")).toBe("Sam Rivera");
    expect(host.textContent).toBe("SR");
    expect(host.firstElementChild?.getAttribute("data-picture")).toBe(photo);
  } finally {
    await act(async () => root.unmount());
    vi.useRealTimers();
  }
});

it("shows the saved contact photo on the board card and falls back to initials if it fails", async () => {
  const photo = "https://example.com/eli.png";
  const contacts = indexTaskCreatorContacts([{
    id: "scanner", kind: "nostr", name: "Eli Stone", address: "", paymentRequest: "", npub, picture: photo,
  }]);
  const creator = describeTaskCreator(author, ownKey, contacts.get(author), publicKeyLabel);
  const task: Task = {
    id: "scan", boardId: "week", title: "Scan", createdBy: author, createdAt: 1,
    completed: false, dueISO: "2026-10-18T12:00:00.000Z",
  };
  const view: TaskView = {
    isSelectionMode: false, selectedItemIds: [], pendingTaskIds: new Set(), pendingEventIds: new Set(),
    runningStreakFor: () => undefined, creatorNameFor: () => creator.name,
    creatorInitialsFor: () => creator.initials, creatorPictureFor: () => creator.picture,
    showStreaks: false, hideCompletedSubtasks: false, completedTab: true, boardsById: new Map(), weekStart: 0,
  };
  const noop = () => {};
  const actions = new Proxy({}, { get: () => noop }) as TaskActions;
  const host = document.createElement("div");
  const root = createRoot(host);
  try {
    await act(async () => root.render(createElement(TaskActionsProvider, {
      actions, view, children: createElement(BoardTaskCard, { task }),
    })));
    const badge = host.querySelector('[aria-label="Created by Eli Stone"]');
    const image = badge?.querySelector("img");
    expect(image?.getAttribute("src")).toBe(photo);
    await act(async () => image?.dispatchEvent(new Event("error")));
    expect(badge?.querySelector("img")).toBeNull();
    expect(badge?.textContent).toBe("ES");
  } finally {
    await act(async () => root.unmount());
  }
});
