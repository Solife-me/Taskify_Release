/**
 * NIP-17 for the PWA: the protocol is taskify-core's (`nip17.ts`); this adds where to send
 * (the recipient's signed inbox relays) and how wraps are signed here (proof of work for the
 * relays that want it). Chat and the share inbox both send through it.
 */
import {
  buildNip17GiftWraps,
  nip17Timestamp,
  type Nip17Account,
  type Nip17Rumor,
  type Nip17SignedEvent,
} from "taskify-core";
import { inboxReadRelays, localEventSigner, newNip17WrapKey, normalizeRelayUrls, type EventSigner } from "taskify-runtime-nostr";
import { bytesToHex } from "@noble/hashes/utils.js";
import { NostrSession } from "../nostr/NostrSession";

const HEX_64 = /^[0-9a-f]{64}$/;

/** A verified inbox list. An unavailable lookup or missing list yields no advertised relays. */
export async function discoverRecipientInboxRelays(recipient: string, discoveryRelays: string[]): Promise<string[]> {
  const pubkey = recipient.toLowerCase();
  if (!discoveryRelays.length || !HEX_64.test(pubkey)) return [];
  try {
    const session = await NostrSession.init(discoveryRelays);
    const events = await session.fetchEvents([{ kinds: [10050], authors: [pubkey] }], discoveryRelays);
    return inboxReadRelays(events, pubkey, []);
  } catch {
    return [];
  }
}

/** Where to deliver to the recipient. Include configured fallback relays for compatibility. */
export async function recipientInboxRelays(recipient: string, fallback: string[]): Promise<string[]> {
  const relays = normalizeRelayUrls(fallback);
  return normalizeRelayUrls([...await discoverRecipientInboxRelays(recipient, relays), ...relays]);
}

/** Seal and wrap timestamps: now, or randomized up to two days back (NIP-59). */
export function nip17TimestampSource(mode: "now" | "random"): () => number {
  return () => nip17Timestamp(Date.now() / 1000, mode === "now" ? null : Math.random);
}

/** Sign the gift wraps and keep their one-time signers available for relay-specific proof. */
export async function giftWrapNip17Rumor(
  rumor: Nip17Rumor,
  account: Nip17Account,
  timestamp: () => number,
): Promise<Array<{ recipient: string; wrap: Nip17SignedEvent; signer: EventSigner }>> {
  const signers = new Map<string, EventSigner>();
  const wraps = await buildNip17GiftWraps(rumor, account, {
    newWrapKey: newNip17WrapKey,
    signWrap: async (template, key) => {
      const signer = localEventSigner(key.secretKey);
      const event = await signer.sign(template);
      signer.sealedKey = await account.nip44Encrypt(account.pubkey, bytesToHex(key.secretKey));
      signers.set(event.id, signer);
      return event;
    },
    timestamp,
  });
  return wraps.map(({ recipient, wrap }) => ({ recipient, wrap, signer: signers.get(wrap.id)! }));
}
