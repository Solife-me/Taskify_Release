// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import type { NostrEvent } from "nostr-tools";
import { nip19 } from "nostr-tools";
import { describe, expect, it, vi } from "vitest";
import { describeTaskCreator, indexTaskCreatorContacts, useTaskCreatorProfileNames } from "./taskCreator";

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
  const profile = (created_at: number, name: string): NostrEvent => ({
    id: String(created_at).padStart(64, "0"),
    pubkey: author, kind: 0, created_at, tags: [], content: JSON.stringify({ display_name: name }), sig: "",
  });
  const fetchProfiles = vi.fn().mockResolvedValue([profile(2, "Sam Rivera"), profile(1, "Old Name")]);
  const authors = [author];
  function CreatorBadge() {
    const names = useTaskCreatorProfileNames(authors, fetchProfiles);
    const creator = describeTaskCreator(author, ownKey, undefined, publicKeyLabel, names.get(author));
    return createElement("span", { title: creator.name }, creator.initials);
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
  } finally {
    await act(async () => root.unmount());
    vi.useRealTimers();
  }
});
