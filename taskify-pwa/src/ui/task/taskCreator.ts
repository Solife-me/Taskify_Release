import { useEffect, useRef, useState } from "react";
import type { NostrEvent } from "nostr-tools";
import { compareEventVersions } from "taskify-core";
import { normalizeAgentPubkey } from "../../domains/tasks/assignmentUtils";
import { parseProfileContent, type Contact } from "../../lib/contacts";

export function indexTaskCreatorContacts(contacts: readonly Contact[]) {
  return new Map(contacts.map((contact) => [normalizeAgentPubkey(contact.npub), contact]));
}

export function taskCreatorContactName(contact: Contact | undefined): string | undefined {
  return contact?.name.trim() || contact?.displayName?.trim() || contact?.username?.trim() || undefined;
}

export function describeTaskCreator(
  author: string,
  ownKey: string,
  contact: Contact | undefined,
  publicKeyLabel: string,
  profileName?: string,
) {
  const namedCreator = taskCreatorContactName(contact) || profileName;
  const name = namedCreator || (author === ownKey ? "You" : publicKeyLabel);
  const initials = namedCreator?.split(/[\s@_.-]+/u).filter(Boolean).slice(0, 2)
    .map((word) => Array.from(word)[0]).join("");
  return { name, initials: initials?.toUpperCase() || (author === ownKey ? "Y" : publicKeyLabel.slice(-2).toUpperCase()) };
}

export function useTaskCreatorProfileNames(
  authors: readonly string[],
  fetchProfiles: (authors: string[]) => Promise<NostrEvent[]>,
): ReadonlyMap<string, string> {
  const [names, setNames] = useState<ReadonlyMap<string, string>>(() => new Map());
  const requestedAt = useRef(new Map<string, number>());

  useEffect(() => {
    if (!authors.length) return;
    const timer = setTimeout(() => {
      const now = Date.now();
      const missing = authors.filter((author) =>
        !names.has(author) && now - (requestedAt.current.get(author) ?? -Infinity) >= 60_000,
      );
      if (!missing.length) return;
      for (const author of missing) requestedAt.current.set(author, now);
      const requested = new Set(missing);

      void fetchProfiles(missing).then((events) => {
        const latest = new Map<string, NostrEvent>();
        for (const event of events) {
          if (event.kind !== 0 || !requested.has(event.pubkey)) continue;
          const previous = latest.get(event.pubkey);
          if (!previous || compareEventVersions(
            { createdAt: event.created_at, id: event.id },
            { createdAt: previous.created_at, id: previous.id },
          ) > 0) {
            latest.set(event.pubkey, event);
          }
        }
        const resolved = new Map<string, string>();
        for (const [author, event] of latest) {
          const profile = parseProfileContent(event.content);
          const name = profile.displayName || profile.username;
          if (name) resolved.set(author, name);
        }
        if (resolved.size) setNames((current) => new Map([...resolved, ...current]));
      }).catch(() => {
        // The public key remains visible while the relay is unavailable.
      });
    }, 100);
    return () => clearTimeout(timer);
  }, [authors, fetchProfiles, names]);

  return names;
}
