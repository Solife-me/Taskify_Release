/**
 * Where a peer's messages are waiting.
 *
 * A Nostr peer publishes a kind-10050 list naming the relays it reads its inbox from. The panel
 * looks that list up (signed by the peer, so it can be trusted) and sends the gift wraps there.
 * When the peer publishes no list, the default relays are used.
 */
import { inboxReadRelays } from "taskify-runtime-nostr";
import type { NostrEvent } from "nostr-tools";
import { getSession } from "./session";

const INBOX_LIST_KIND = 10050;

/** Route a copy to its addressee’s signed inbox list, falling back if none is available. */
export async function recipientInboxRelays(recipient: string, fallback: string[]): Promise<string[]> {
  const pubkey = (recipient || "").toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(pubkey)) return fallback;
  try {
    const session = await getSession(fallback);
    const events = await session.fetchEvents([{ kinds: [INBOX_LIST_KIND], authors: [pubkey] }], fallback, 6000);
    const advertised = inboxReadRelays((events ?? []) as NostrEvent[], pubkey, []);
    return advertised.length ? advertised : fallback;
  } catch {
    // No inbox list, or the relays were unreachable: the fallback is the best guess.
    return fallback;
  }
}
