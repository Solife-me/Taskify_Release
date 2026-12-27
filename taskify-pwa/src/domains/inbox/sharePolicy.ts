import { kvStorage } from "../../storage/kvStorage";
import { normalizeNostrPubkey } from "../../lib/nostr";

export function sharePolicyKeys(account: string) {
  const prefix = "taskify.inboundShares." + (normalizeNostrPubkey(account) ?? account).toLowerCase();
  return { restricted: prefix + ".restricted", keys: prefix + ".keys" };
}

export function allowsShare(account: string, sender: string | null): boolean {
  const keys = sharePolicyKeys(account);
  if (!kvStorage.getBoolean(keys.restricted, false)) return true;
  const normalized = normalizeNostrPubkey(sender);
  return !!normalized && kvStorage.getString(keys.keys, "").split(/[\s,]+/)
    .some(key => normalizeNostrPubkey(key) === normalized);
}
