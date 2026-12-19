import { nip19 } from "nostr-tools";

/** A public key as the 64-character lowercase hex string every other client stores. */
export function normalizePubkey(value: string): string | null {
  const trimmed = value.trim();
  if (!trimmed) return null;
  if (/^[0-9a-fA-F]{64}$/.test(trimmed)) return trimmed.toLowerCase();
  if (trimmed.startsWith("npub1")) {
    try {
      const decoded = nip19.decode(trimmed);
      if (decoded.type === "npub" && typeof decoded.data === "string") return decoded.data.toLowerCase();
    } catch {
      return null;
    }
  }
  return null;
}

/** A public key to display: an npub when it can be encoded, else the raw hex. */
export function displayPubkey(hex: string): string {
  try {
    return nip19.npubEncode(hex);
  } catch {
    return hex;
  }
}

/**
 * Whether a public key appears in a list that may mix hex and npub entries, and may be missing
 * or malformed. Never throws on bad stored data: an unreadable entry matches nothing.
 */
export function pubkeysMatch(list: readonly string[] | undefined, pubkey: string): boolean {
  const target = normalizePubkey(pubkey);
  if (!target || !Array.isArray(list)) return false;
  return list.some((entry) => typeof entry === "string" && normalizePubkey(entry) === target);
}
