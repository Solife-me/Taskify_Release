import { useEffect, useState } from "react";
import { hermesApprovalReply, type HermesApproval } from "./hermesApprovals";

export function HermesApprovalButtons({ card, send }: {
  card: HermesApproval;
  send: (content: string, tags: string[][]) => Promise<void>;
}) {
  const [busy, setBusy] = useState(false);
  const [settled, setSettled] = useState(false);
  const [expired, setExpired] = useState(() => Date.now() >= card.expiresAt);
  const [error, setError] = useState<string>();
  useEffect(() => {
    const timeout = window.setTimeout(() => setExpired(true), Math.max(0, card.expiresAt - Date.now()));
    return () => window.clearTimeout(timeout);
  }, [card.expiresAt]);
  if (expired || settled) return null;

  async function answer(decision: Parameters<typeof hermesApprovalReply>[1]) {
    if (busy || Date.now() >= card.expiresAt) return;
    setBusy(true);
    setError(undefined);
    try {
      const reply = hermesApprovalReply(card, decision);
      await send(reply.content, reply.tags);
      setSettled(true);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Could not send the approval decision.");
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="chat-bubble__card-actions" aria-label="Hermes approval">
      <button className="secondary-button" type="button" disabled={busy} onClick={() => void answer("approve")}>Approve Once</button>
      {card.allowsSession && (
        <button className="secondary-button" type="button" disabled={busy} onClick={() => void answer("session")}>Approve for Session</button>
      )}
      <button className="secondary-button" type="button" disabled={busy} onClick={() => void answer("deny")}>Deny</button>
      {error && <div role="alert">{error}</div>}
    </div>
  );
}
