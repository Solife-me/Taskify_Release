// @ts-nocheck
import React, { useState, useMemo } from "react";
import { sharePolicyKeys } from "../../domains/inbox/sharePolicy";
import { kvStorage } from "../../storage/kvStorage";
import { nip19 } from "nostr-tools";
import { DEFAULT_NOSTR_RELAYS } from "../../lib/relays";
import { copyNsecToClipboard, useKeyBackupState } from "../../onboarding/keyBackup";
import type { Settings } from "../../domains/tasks/settingsTypes";
import { pillButtonClass } from "./settingsConstants";

function SharePolicy({ account }: { account: string }) {
  const keys = sharePolicyKeys(account);
  const [restricted, setRestricted] = useState(() => kvStorage.getBoolean(keys.restricted, false));
  const [list, setList] = useState(() => kvStorage.getString(keys.keys, ""));
  return <div className="space-y-2">
    <label><input type="checkbox" checked={restricted} onChange={e => {
      kvStorage.setBoolean(keys.restricted, e.target.checked);
      setRestricted(e.target.checked);
    }} /> Only accept shares from trusted senders</label>
    {restricted && <>
      <textarea className="w-full" aria-label="Trusted npubs or hex keys" value={list} onChange={e => {
        kvStorage.setItem(keys.keys, e.target.value);
        setList(e.target.value);
      }} />
      <p className="text-xs text-secondary">Separate npubs or hex keys with commas or spaces. Invalid keys are ignored. An empty list blocks all incoming shares on this device.</p>
    </>}
  </div>;
}

export function NostrSection({
  settings,
  setSettings,
  defaultRelays,
  setDefaultRelays,
  pubkeyHex,
  onGenerateKey,
  onSetKey,
  showAdvanced,
  setShowAdvanced,
  onResyncBoardHistory,
  sharedBoards = [],
  sharedBoardCount = 0,
  embedded = false,
}: {
  settings: Settings;
  setSettings: (s: Partial<Settings>) => void;
  defaultRelays: string[];
  setDefaultRelays: (rls: string[]) => void;
  pubkeyHex: string;
  onGenerateKey: () => Promise<void>;
  onSetKey: (hex: string) => Promise<void>;
  showAdvanced: boolean;
  setShowAdvanced: (fn: (prev: boolean) => boolean) => void;
  sharedBoards?: {id: string; name: string}[];
  onResyncBoardHistory: (boardId?: string) => void;
  sharedBoardCount?: number;
  embedded?: boolean;
}) {
  const [target, setTarget] = useState("");
  const [customSk, setCustomSk] = useState("");
  const [switching, setSwitching] = useState(false);
  const [switchError, setSwitchError] = useState<string | null>(null);
  const changeKey = async (change: () => Promise<void>) => {
    setSwitching(true);
    setSwitchError(null);
    try {
      await change();
      setCustomSk("");
    } catch (error) {
      setSwitchError(error instanceof Error ? error.message : "Unable to switch accounts.");
    } finally {
      setSwitching(false);
    }
  };
  const keyBackup = useKeyBackupState();
  const keyUnsaved = !!keyBackup.createdHereAt && !keyBackup.savedAt;
  const [copyStatus, setCopyStatus] = useState<string | null>(null);
  const copyNsec = async () => {
    setCopyStatus(
      (await copyNsecToClipboard())
        ? "nsec copied. Keep it somewhere safe, like a password manager."
        : "Couldn't copy here. Download a backup below instead; it includes your key.",
    );
  };
  const [newDefaultRelay, setNewDefaultRelay] = useState("");
  const pubkeyNpub = useMemo(() => {
    const trimmed = (pubkeyHex || "").trim();
    if (!trimmed) return "";
    try {
      if (typeof (nip19 as any)?.npubEncode === "function") {
        return (nip19 as any).npubEncode(trimmed);
      }
    } catch {}
    return trimmed;
  }, [pubkeyHex]);

  return (
    <section className="wallet-section space-y-3">
      <div className={`flex items-center gap-2 ${embedded ? "" : "mb-3"}`}>
        {!embedded && <div className="text-sm font-medium">Nostr</div>}
        <div className="ml-auto" />
        <button
          className="ghost-button button-sm pressable"
          onClick={()=>setShowAdvanced(a=>!a)}
        >{showAdvanced ? "Hide advanced" : "Advanced"}</button>
      </div>
      {keyUnsaved && (
        <div className="rounded-xl border border-surface bg-surface-muted p-3 text-xs text-secondary">
          <div className="text-sm font-medium text-primary">Unsaved key</div>
          Your account key exists only on this device. Copy your nsec into a password manager so you can sign in elsewhere or recover your tasks if this device is lost.
        </div>
      )}
      {/* Quick actions available outside Advanced */}
      <div className="mb-3 flex gap-2">
        <button
          className="ghost-button button-sm pressable"
          onClick={() => { void copyNsec(); }}
        >Copy nsec</button>
        <button
          className="ghost-button button-sm pressable"
          onClick={()=>setDefaultRelays(DEFAULT_NOSTR_RELAYS.slice())}
        >Reload default relays</button>
        {sharedBoards.length > 1 && <select aria-label="Board history to re-sync" value={target} onChange={e => setTarget(e.target.value)}>
          <option value="">All shared boards</option>
          {sharedBoards.map(board => <option key={board.id} value={board.id}>{board.name}</option>)}
        </select>}
        <button
          className="ghost-button button-sm pressable"
          onClick={() => onResyncBoardHistory(target || undefined)}
          disabled={sharedBoardCount <= 0}
        >Re-sync board history</button>
      </div>
      {pubkeyHex && <SharePolicy key={pubkeyHex} account={pubkeyHex} />}
      {copyStatus && <div className="text-xs text-secondary">{copyStatus}</div>}
      {showAdvanced && (
        <>
          <div className="mb-3">
            <div className="text-sm font-medium mb-1">Encrypted sync backup</div>
            <div className="flex gap-2">
              <button
                className={pillButtonClass(settings.nostrBackupEnabled)}
                onClick={() => setSettings({ nostrBackupEnabled: true })}
              >
                On
              </button>
              <button
                className={pillButtonClass(!settings.nostrBackupEnabled)}
                onClick={() => setSettings({ nostrBackupEnabled: false })}
              >
                Off
              </button>
            </div>
          </div>
          {/* Public key */}
          <div className="mb-3">
            <div className="text-xs text-secondary mb-1">Your Nostr public key (npub)</div>
            <div className="flex gap-2 items-center">
              <input readOnly value={pubkeyNpub || "(generating…)"}
                     className="pill-input flex-1"/>
              <button className="ghost-button button-sm pressable" onClick={async ()=>{ if(pubkeyNpub) { try { await navigator.clipboard?.writeText(pubkeyNpub); } catch {} } }}>Copy</button>
            </div>
          </div>

          {/* Private key options */}
          <div className="mb-3 space-y-2">
            <div className="text-xs text-secondary mb-1">Custom Nostr private key (hex or nsec)</div>
            <div className="flex gap-2 items-center">
              <input value={customSk} onChange={e=>setCustomSk(e.target.value)}
                     className="pill-input flex-1" placeholder="nsec or hex"/>
              <button className="ghost-button button-sm pressable" disabled={switching} onClick={() => { void changeKey(() => onSetKey(customSk)); }}>Use</button>
            </div>
            <div className="flex gap-2">
              <button className="ghost-button button-sm pressable" disabled={switching} onClick={() => { void changeKey(onGenerateKey); }}>Generate new key</button>
              <button
                className="ghost-button button-sm pressable"
                onClick={() => { void copyNsec(); }}
              >Copy private key (nsec)</button>
            </div>
            {switchError && <p className="text-xs text-rose-400">{switchError}</p>}
          </div>

          {/* Default relays */}
          <div className="mb-3">
            <div className="text-xs text-secondary mb-1">Default relays</div>
            <div className="flex gap-2 mb-2">
              <input
                value={newDefaultRelay}
                onChange={(e)=>setNewDefaultRelay(e.target.value)}
                onKeyDown={(e)=>{ if (e.key === 'Enter') { const v = newDefaultRelay.trim(); if (v && !defaultRelays.includes(v)) { setDefaultRelays([...defaultRelays, v]); setNewDefaultRelay(""); } } }}
                className="pill-input flex-1"
                placeholder="wss://relay.example"
              />
              <button
                className="ghost-button button-sm pressable"
                onClick={()=>{ const v = newDefaultRelay.trim(); if (v && !defaultRelays.includes(v)) { setDefaultRelays([...defaultRelays, v]); setNewDefaultRelay(""); } }}
              >Add</button>
            </div>
            <ul className="space-y-2">
              {defaultRelays.map((r) => (
                <li key={r} className="p-2 rounded-lg bg-surface-muted border border-surface flex items-center gap-2">
                  <div className="flex-1 truncate">{r}</div>
                  <button className="ghost-button button-sm pressable text-rose-400" onClick={()=>setDefaultRelays(defaultRelays.filter(x => x !== r))}>Delete</button>
                </li>
              ))}
            </ul>
            <div className="mt-2 flex gap-2">
              <button
                className="ghost-button button-sm pressable"
                onClick={()=>setDefaultRelays(DEFAULT_NOSTR_RELAYS.slice())}
              >Reload defaults</button>
            </div>
          </div>
        </>
      )}
    </section>
  );
}
