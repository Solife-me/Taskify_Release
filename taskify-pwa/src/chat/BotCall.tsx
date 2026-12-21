import { createContext, useContext, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { verifyEvent, type Event } from "nostr-tools";
import { mountCall } from "../../../taskify-ios-native/Sources/TaskifyCore/CallAssets/call.js";

export type VoiceGrant = {
  endpoint: string;
  account: string;
  bot: string;
  expires: number;
  sign: (content: string) => Event;
};

type CallRequest = { grant: VoiceGrant; name: string };
const StartCall = createContext<((request: CallRequest) => void) | null>(null);

// The runtime survives page navigation. Snapshot the grant on launch so a
// catalog refresh or switching threads cannot restart an established call.
export function BotCallHost({ account, children }: { account?: string; children: ReactNode }) {
  const [call, setCall] = useState<CallRequest | null>(null);
  const dialog = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    if (!call) return;
    if (call.grant.account !== account) {
      setCall(null);
      return;
    }
    const element = dialog.current!;
    element.showModal();
    const dispose = mountCall(element, {
      ...call.grant, name: call.name, verify: verifyEvent, dismiss: () => setCall(null),
      resize(compact) {
        // Switch the same dialog between modal and non-modal presentation.
        element.close();
        element.classList.toggle("bot-call--compact", compact);
        if (compact) element.show();
        else element.showModal();
      },
    });
    return () => { dispose(); element.close(); };
  }, [call, account]);

  return <StartCall.Provider value={call ? null : setCall}>
    {children}
    {call && call.grant.account === account && createPortal(
      <dialog className="bot-call" aria-label="Bot voice call" ref={dialog} onCancel={event => {
        event.preventDefault();
        event.currentTarget.querySelector<HTMLButtonElement>('[aria-label="Minimize call"]')?.click();
      }} />, document.body,
    )}
  </StartCall.Provider>;
}

export function BotCall({ grant, name }: CallRequest) {
  const start = useContext(StartCall);
  if (!start || grant.expires <= Date.now()) return null;
  return (
    <button type="button" className="ghost-button pressable" aria-label="Call bot" onClick={() => start({ grant, name })}>
      <svg width="21" height="21" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden>
        <path d="M5 3h4l2 5-3 2a17 17 0 0 0 6 6l2-3 5 2v4a2 2 0 0 1-2 2A18 18 0 0 1 3 5a2 2 0 0 1 2-2Z"/>
      </svg>
    </button>
  );
}
