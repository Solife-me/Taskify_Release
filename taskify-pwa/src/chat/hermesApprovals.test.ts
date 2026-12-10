import { describe, expect, it } from "vitest";
import { hermesApprovalReply, pendingHermesApprovals } from "./hermesApprovals";
import type { WalletDmMessage } from "./hooks/useDmState";

const BOT = "b".repeat(64);
const NATIVE_ID = "a".repeat(64);
const FAMILY_ID = "c".repeat(64);
const native = [
  "⚠️ **Hermes wants to run a command that needs your OK**",
  "Reply `/approve` to run it once, or `/deny` to cancel.",
  "If you don't answer within 5 minutes it will NOT run.",
  "Session approval is available. Reply `/approve session` to allow it for this session.",
].join("\n");
const family = [
  "🔔 **Hermes family approval 00ab**",
  "Reply `/approve 00ab` to run it once, or `/deny 00ab` to cancel.",
  "Buttons expire after 15 minutes.",
].join("\n");

function message(id: string, content: string, extra: Partial<WalletDmMessage> = {}): WalletDmMessage {
  return {
    id, eventId: id, rumorEventId: id, peerPubkey: BOT, content, preview: content,
    isIncoming: true, createdAt: 123, ...extra,
  };
}

describe("Hermes approval cards", () => {
  it("binds family decisions to the displayed request and offers only one-time approval", () => {
    const cards = pendingHermesApprovals([message(NATIVE_ID, native), message(FAMILY_ID, family)], BOT);
    const card = cards.get(FAMILY_ID)!;
    expect(card.expiresAt).toBe((123 + 900) * 1000);
    expect(hermesApprovalReply(card, "approve")).toEqual({
      content: "/approve 00ab",
      tags: [["e", FAMILY_ID], ["taskify-bot-ui", "v1", "command-approval", FAMILY_ID, "approve", "00ab"]],
    });
    expect(() => hermesApprovalReply(card, "session")).toThrow();
    expect(hermesApprovalReply(cards.get(NATIVE_ID)!, "session").content).toBe("/approve session");
  });

  it("rejects quoted and group prompts and closes only the card that was answered", () => {
    const cards = pendingHermesApprovals([
      message(NATIVE_ID, native), message(FAMILY_ID, family),
      message("quote", "Forwarded:\n" + family),
      message("group", family, { groupId: "group" }),
      message("decision", "/deny 00ab", { isIncoming: false, createdAt: 124, replyToEventId: FAMILY_ID }),
    ], BOT);
    expect([...cards.keys()]).toEqual([NATIVE_ID]);
  });
});
