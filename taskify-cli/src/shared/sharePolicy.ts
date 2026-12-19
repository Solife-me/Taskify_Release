import { normalizePubkey } from "./pubkeys.js";

/**
 * The profile's inbound-share policy. `inboundShareAllowlistOnly` is opt-in: when it is off, as it
 * is for every profile that hasn't enabled it, all shares are processed. When it is on, only
 * senders whose public key is marked trusted may send a Taskify share, and an empty list accepts
 * nobody.
 *
 * This filters what the CLI reads and applies. It does not stop relay delivery, and it does not
 * govern writes on shared boards, where every member holds the board key.
 */
export function inboundSharePolicy(profile: {
  trustedNpubs?: string[];
  inboundShareAllowlistOnly?: boolean;
}): { allowlistOnly: boolean; allowed: (senderPubkey: string) => boolean } {
  const allowedKeys = new Set((profile.trustedNpubs ?? []).map(normalizePubkey).filter(Boolean));
  const allowlistOnly = profile.inboundShareAllowlistOnly === true;
  return {
    allowlistOnly,
    allowed: (senderPubkey) => (allowlistOnly ? allowedKeys.has(normalizePubkey(senderPubkey) ?? "") : true),
  };
}
