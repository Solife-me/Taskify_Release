import { useEffect, useRef, useState } from "react";
import { verifyEvent, type Event } from "nostr-tools";
import { mountCall } from "../../../taskify-ios-native/Sources/TaskifyCore/CallAssets/call.js";

export type VoiceGrant = {
  endpoint: string;
  account: string;
  bot: string;
  expires: number;
  sign: (content: string) => Event;
};

export function BotCall({ grant }: { grant: VoiceGrant }) {
  const [open, setOpen] = useState(false);
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    if (!open || !dialog.current) return;
    const element = dialog.current;
    element.showModal();
    const dispose = mountCall(element, { ...grant, verify: verifyEvent, dismiss: () => setOpen(false) });
    return () => { dispose(); element.close(); };
  }, [open, grant]);
  if (!open && grant.expires <= Date.now()) return null;
  return <>
    <button type="button" className="ghost-button pressable" aria-label="Call bot" onClick={() => setOpen(true)}>
      <svg width="21" height="21" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden>
        <path d="M5 3h4l2 5-3 2a17 17 0 0 0 6 6l2-3 5 2v4a2 2 0 0 1-2 2A18 18 0 0 1 3 5a2 2 0 0 1 2-2Z"/>
      </svg>
    </button>
    <dialog aria-label="Bot voice call" ref={dialog} onCancel={() => setOpen(false)}
      style={{ margin: "auto", padding: 0, border: 0, borderRadius: 22, width: "min(90vw,380px)" }} />
  </>;
}
