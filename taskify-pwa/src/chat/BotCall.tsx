import { createContext, useContext, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { verifyEvent, type Event } from "nostr-tools";
import { LocalKeySigner } from "../identity/signer";
import type { NostrIdentity } from "./chatHelpers";
import { listenForCalls, mountCall } from "../../../taskify-ios-native/Sources/TaskifyCore/CallAssets/call.js";

export type VoiceGrant = {
  endpoint: string;
  account: string;
  bot: string;
  expires: number;
  peer?: boolean;
  sign: (content: string) => Event | Promise<Event>;
};

const endpoint = "wss://voice.solife.me/v1";

function signSignal(secret: string, content: string) {
  return new LocalKeySigner(secret).sign({
    kind: 20078, content, tags: [], created_at: Math.floor(Date.now()/1000),
  });
}

export function contactVoiceGrant(identity: NostrIdentity | null, peer: string | undefined,
  hasPushInbox: boolean, knownBot: boolean, botGrant?: VoiceGrant): VoiceGrant | undefined {
  if (!identity || !peer || peer === identity.pubkey || !hasPushInbox) return;
  if (knownBot) return botGrant?.bot === peer && botGrant.account === identity.pubkey ? botGrant : undefined;
  return { endpoint, bot: peer, account: identity.pubkey, peer: true, expires: Infinity,
    sign: content => signSignal(identity.secret, content) };
}

type CallRequest = { grant: VoiceGrant; name: string };
const StartCall = createContext<((request: CallRequest) => void) | null>(null);

// The runtime survives page navigation. Snapshot the grant on launch so a
// catalog refresh or switching threads cannot restart an established call.
export function BotCallHost({ account, receiver, callerName, children }: {
  account?: string;
  receiver?: NostrIdentity | null;
  callerName?: (key: string) => string | null;
  children: ReactNode;
}) {
  const [call, setCall] = useState<CallRequest | null>(null);
  const [incoming, setIncoming] = useState(false);
  const [visible, setVisible] = useState(!document.hidden);
  const dialog = useRef<HTMLDialogElement>(null);
  const lookup = useRef(callerName);
  useLayoutEffect(() => { lookup.current = callerName; }, [callerName]);
  useLayoutEffect(() => {
    const update = () => setVisible(!document.hidden);
    document.addEventListener("visibilitychange", update);
    return () => document.removeEventListener("visibilitychange", update);
  }, []);
  // A preference refresh or a new object for the same identity must not
  // remount a live WebRTC session.
  const listening = receiver && receiver.pubkey === account && (visible || incoming) && !call;
  const listenerKey = listening ? receiver.secret : undefined;
  useLayoutEffect(() => {
    if (call && call.grant.account !== account) {
      setCall(null);
      return;
    }
    if (!call && !listenerKey) return;
    const element = dialog.current!;
    function close() {
      element.close();
      element.classList.remove("bot-call--compact");
    }
    const host = {
      verify: verifyEvent,
      dismiss() {
        close();
        setIncoming(false);
        setCall(null);
      },
      resize(compact: boolean) {
        element.close();
        element.classList.toggle("bot-call--compact", compact);
        if (compact) element.show();
        else element.showModal();
      },
    };
    if (call) {
      element.showModal();
      const dispose = mountCall(element, { ...call.grant, name: call.name, ...host });
      return () => { dispose(); close(); };
    }
    if (!listenerKey || !account) return;
    const dispose = listenForCalls(element, {
      ...host, endpoint, account,
      sign: content => signSignal(listenerKey, content),
      auth: nonce => new LocalKeySigner(listenerKey).sign({
        kind: 22242, content: "", tags: [["relay", endpoint], ["challenge", nonce]],
        created_at: Math.floor(Date.now()/1000),
      }),
      present(peer) {
        const name = lookup.current?.(peer);
        if (!name || document.hidden) return null;
        element.showModal();
        setIncoming(true);
        return name;
      },
    });
    return () => { dispose(); close(); setIncoming(false); };
  }, [call, account, listenerKey]);

  return <StartCall.Provider value={call || incoming ? null : setCall}>
    {children}
    {(listening || (call && call.grant.account === account)) && createPortal(
      <dialog className="bot-call" aria-label="Voice call" ref={dialog} onCancel={event => {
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
    <button type="button" className="ghost-button pressable" aria-label={grant.peer ? `Call ${name}` : "Call bot"} onClick={() => start({ grant, name })}>
      <svg width="21" height="21" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden>
        <path d="M5 3h4l2 5-3 2a17 17 0 0 0 6 6l2-3 5 2v4a2 2 0 0 1-2 2A18 18 0 0 1 3 5a2 2 0 0 1 2-2Z"/>
      </svg>
    </button>
  );
}
