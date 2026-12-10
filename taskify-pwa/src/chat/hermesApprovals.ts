import type { WalletDmMessage } from "./hooks/useDmState";

const NATIVE_HEADING = "⚠️ **Hermes wants to run a command that needs your OK**";
const FAMILY_HEADING = /^🔔 \*\*Hermes family approval ([0-9a-f]{4,16})\*\*$/;
const SESSION_HINT = "Session approval is available. Reply `/approve session` to allow it for this session.";
const RUMOR_ID = /^[0-9a-f]{64}$/;
type Decision = "approve" | "session" | "deny";

export type HermesApproval = {
  messageId: string;
  expiresAt: number;
  familyRequestId?: string;
  allowsSession: boolean;
};

export function pendingHermesApprovals(messages: WalletDmMessage[], bot: string) {
  const pending = new Map<string, HermesApproval>();
  const replied = new Set<string>();
  const familyDecisions = new Set<string>();
  let seenNativePrompt = false;
  let hasUnthreadedNativeDecision = false;
  for (const message of [...messages].sort((a, b) => a.createdAt - b.createdAt).reverse()) {
    if (message.groupId || message.peerPubkey !== bot ||
        (message.attachment && message.attachment.type !== "text")) continue;
    if (!message.isIncoming) {
      const command = message.content.toLowerCase().trim().replace(/\s+/g, " ");
      const familyId = /^\/(?:approve|deny) ([0-9a-f]{4,16})$/.exec(command)?.[1];
      if (!familyId && !/^\/(?:approve(?: session)?|deny)$/.test(command)) continue;
      if (message.replyToEventId) replied.add(message.replyToEventId);
      else if (familyId) familyDecisions.add(familyId);
      else hasUnthreadedNativeDecision = true;
      continue;
    }
    if (message.senderPubkey && message.senderPubkey !== bot) continue;
    const card = parseApproval(message);
    if (!card) continue;
    if (card.familyRequestId) {
      if (!replied.has(card.messageId) && !familyDecisions.has(card.familyRequestId)) {
        pending.set(message.eventId, card);
      }
    } else if (!seenNativePrompt) {
      seenNativePrompt = true;
      if (!hasUnthreadedNativeDecision && !replied.has(card.messageId)) pending.set(message.eventId, card);
    }
  }
  return pending;
}

function parseApproval(message: WalletDmMessage): HermesApproval | undefined {
  const id = message.rumorEventId;
  if (!id || !RUMOR_ID.test(id) ||
      (!message.content.startsWith(NATIVE_HEADING) && !message.content.startsWith("🔔 **Hermes family approval "))) return;
  const [heading, instruction, deadline, hint] = message.content.split(/\r?\n/).filter(Boolean);
  const familyRequestId = FAMILY_HEADING.exec(heading)?.[1];
  if (heading !== NATIVE_HEADING && !familyRequestId) return;
  const suffix = familyRequestId ? ` ${familyRequestId}` : "";
  if (instruction !== `Reply \x60/approve${suffix}\x60 to run it once, or \x60/deny${suffix}\x60 to cancel.`) return;
  const window = (familyRequestId
    ? /^Buttons expire after (\d+) (seconds?|minutes?|hours?)\.$/
    : /^If you don't answer within (\d+) (seconds?|minutes?|hours?) it will NOT run\.$/).exec(deadline);
  if (!window) return;
  const count = Number(window[1]);
  const unit = window[2].startsWith("hour") ? 3600 : window[2].startsWith("minute") ? 60 : 1;
  const expiresAt = (message.createdAt + count * unit) * 1000;
  if (!Number.isFinite(expiresAt) || count <= 0) return;
  return { messageId: id, expiresAt, familyRequestId, allowsSession: !familyRequestId && hint === SESSION_HINT };
}

export function hermesApprovalReply(card: HermesApproval, decision: Decision) {
  if (decision === "session" && !card.allowsSession) throw new Error("This request only offers one-time approval.");
  const prefix = decision === "session" ? "/approve session" : `/${decision}`;
  const action = ["taskify-bot-ui", "v1", "command-approval", card.messageId, decision];
  if (card.familyRequestId) action.push(card.familyRequestId);
  return {
    content: card.familyRequestId ? `${prefix} ${card.familyRequestId}` : prefix,
    tags: [["e", card.messageId], action],
  };
}
