#!/usr/bin/env node
import * as readline from "readline";
import { generateSecretKey, getPublicKey, nip19 } from "nostr-tools";
import { DEFAULT_RELAYS, loadConfig, saveProfiles, type ProfileConfig } from "./config.js";

/** A private key as nsec, validated. Returns null for anything else, without echoing the value. */
export function normalizeNsec(value: string | undefined): string | null {
  const trimmed = value?.trim() ?? "";
  if (!trimmed.startsWith("nsec1")) return null;
  try {
    const decoded = nip19.decode(trimmed);
    if (decoded.type === "nsec") return trimmed;
  } catch {
    return null;
  }
  return null;
}

/** A new identity: its nsec, and the npub that follows from it. */
export function generateIdentity(): { nsec: string; npub: string } {
  const sk = generateSecretKey();
  const pk = getPublicKey(sk);
  return { nsec: nip19.nsecEncode(sk), npub: nip19.npubEncode(pk) };
}

/** Everything `setup` needs to write a profile, without reading or writing configuration itself. */
export type SetupResult = {
  profileName: string;
  nsec: string;
  npub: string;
  relays: string[];
  defaultBoard: string;
  generated: boolean;
};

/**
 * Noninteractive setup for agents and scripts. Generates a fresh identity, or imports one from
 * `nsec`. The private key is written to the profile and never printed; only the npub is returned.
 */
export async function runNonInteractiveSetup(input: {
  profileName?: string;
  nsec?: string;
  relays?: string[];
  defaultBoard?: string;
}): Promise<SetupResult> {
  const imported = input.nsec === undefined ? null : normalizeNsec(input.nsec);
  if (input.nsec !== undefined && !imported) {
    throw new Error("The supplied private key is not a valid nsec.");
  }
  const generated = imported === null;
  const identity = imported === null ? generateIdentity() : null;
  const nsec = imported ?? identity!.nsec;
  const npub = identity?.npub ?? npubFromNsec(nsec);
  const relays = input.relays?.length ? [...input.relays] : [...DEFAULT_RELAYS];

  // Load the full config to preserve other profiles, then add or replace this one.
  const fullCfg = await loadConfig();
  const resolvedProfileName = input.profileName?.trim() || fullCfg.selectedProfile;
  const existingProfile = fullCfg.profiles[resolvedProfileName];
  const newProfile: ProfileConfig = {
    nsec,
    relays,
    boards: existingProfile?.boards ?? [],
    trustedNpubs: existingProfile?.trustedNpubs ?? [],
    inboundShareAllowlistOnly: existingProfile?.inboundShareAllowlistOnly === true ? true : undefined,
    securityMode: existingProfile?.securityMode ?? "moderate",
    securityEnabled: existingProfile?.securityEnabled ?? true,
    defaultBoard: input.defaultBoard?.trim() || existingProfile?.defaultBoard || "Personal",
    defaultLocation: existingProfile?.defaultLocation,
    taskReminders: existingProfile?.taskReminders ?? {},
    contacts: existingProfile?.contacts ?? [],
    fileStorageServer: existingProfile?.fileStorageServer,
    encryptedFileStorageServer: existingProfile?.encryptedFileStorageServer,
    powDifficulty: existingProfile?.powDifficulty,
    agent: existingProfile?.agent,
  };
  await saveProfiles(fullCfg.activeProfile, { ...fullCfg.profiles, [resolvedProfileName]: newProfile });

  return { profileName: resolvedProfileName, nsec, npub, relays, defaultBoard: newProfile.defaultBoard, generated };
}

function npubFromNsec(nsec: string): string {
  const decoded = nip19.decode(nsec);
  return nip19.npubEncode(getPublicKey(decoded.data as Uint8Array));
}

/**
 * Write the profile that a wizard run collected, without printing the private key. Shared by the
 * interactive wizard and the noninteractive path so both preserve the same existing fields.
 */
async function saveWizardProfile(profileName: string, input: {
  nsec: string;
  relays: string[];
  defaultBoard: string;
}): Promise<void> {
  const fullCfg = await loadConfig();
  const existingProfile = fullCfg.profiles[profileName];
  const newProfile: ProfileConfig = {
    nsec: input.nsec,
    relays: input.relays,
    boards: existingProfile?.boards ?? [],
    trustedNpubs: existingProfile?.trustedNpubs ?? [],
    inboundShareAllowlistOnly: existingProfile?.inboundShareAllowlistOnly === true ? true : undefined,
    securityMode: existingProfile?.securityMode ?? "moderate",
    securityEnabled: existingProfile?.securityEnabled ?? true,
    defaultBoard: input.defaultBoard,
    defaultLocation: existingProfile?.defaultLocation,
    taskReminders: existingProfile?.taskReminders ?? {},
    contacts: existingProfile?.contacts ?? [],
    fileStorageServer: existingProfile?.fileStorageServer,
    encryptedFileStorageServer: existingProfile?.encryptedFileStorageServer,
    powDifficulty: existingProfile?.powDifficulty,
    agent: existingProfile?.agent,
  };
  await saveProfiles(fullCfg.activeProfile, { ...fullCfg.profiles, [profileName]: newProfile });
}

export class SetupAbortedError extends Error {
  constructor() {
    super("Setup needs an answer on standard input; none arrived before input ended.");
    this.name = "SetupAbortedError";
  }
}

// Queue-based readline helper that works correctly with piped stdin
function makeLineQueue(rl: readline.Interface): (prompt: string) => Promise<string | null> {
  const lineQueue: string[] = [];
  const waiters: Array<(line: string | null) => void> = [];
  let ended = false;
  rl.on("line", (line: string) => {
    if (waiters.length > 0) {
      waiters.shift()!(line);
    } else {
      lineQueue.push(line);
    }
  });
  rl.on("close", () => {
    ended = true;
    while (waiters.length > 0) waiters.shift()!(null);
  });
  return (prompt: string) => {
    if (ended) return Promise.resolve(null);
    // Prompts are interactive diagnostics: keep stdout free for machine-readable output.
    process.stderr.write(prompt);
    return new Promise<string | null>((resolve) => {
      if (lineQueue.length > 0) {
        resolve(lineQueue.shift()!);
      } else {
        waiters.push(resolve);
      }
    });
  };
}

/**
 * Run the onboarding wizard. When input ends before a question can be answered — `setup </dev/null`,
 * a closed pipe, an agent with no stdin — this throws `SetupAbortedError` rather than hanging or
 * dying with Node's "unsettled top-level await" warning.
 *
 * @param profileName - If provided, save to this profile name (re-configure).
 *                      If not provided, ask the user for a profile name.
 */
export async function runOnboarding(profileName?: string): Promise<void> {
  // The wizard is for a person at a terminal. Its banner and prompts go to stderr so stdout
  // stays clean for scripts; a non-TTY run never gets this far without a key flag.
  const say = (text: string) => process.stderr.write(`${text}\n`);
  say("");
  say("┌─────────────────────────────────────────┐");
  say("│  Welcome to taskify-nostr! 🦉           │");
  say("│  Nostr-powered task management CLI      │");
  say("└─────────────────────────────────────────┘");
  say("");

  const rl = readline.createInterface({
    input: process.stdin,
    output: process.stdout,
  });
  const ask = makeLineQueue(rl);
  const print = (text: string) => process.stderr.write(`${text}\n`);

  const DEFAULT_RELAYS = [
    "wss://relay.damus.io",
    "wss://nos.lol",
    "wss://relay.solife.me",
    ];

  let nsec: string | undefined;
  let relays: string[] = [...DEFAULT_RELAYS];

  // Step 1 — Private key
  print("Step 1 — Private key");
  const hasKey = await ask("Do you have a Nostr private key (nsec)? [Y/n] ");
  if (hasKey === null) {
    rl.close();
    throw new SetupAbortedError();
  }

  if (hasKey.trim().toLowerCase() !== "n") {
    // User has a key
    while (true) {
      const input = await ask("Paste your nsec: ");
      if (input === null) {
        rl.close();
        throw new SetupAbortedError();
      }
      const normalized = normalizeNsec(input);
      if (normalized) {
        nsec = normalized;
        break;
      }
      print("Invalid nsec. Try again or press Ctrl+C to abort.");
    }
  } else {
    // Generate new keypair
    const { nsec: generatedNsec, npub } = generateIdentity();
    nsec = generatedNsec;
    print("");
    print("✓ Generated new Nostr identity");
    print(`  npub: ${npub}`);
    print(`  nsec: ${nsec}  ← KEEP THIS SECRET — it is your password`);
    print("");
    print("Save this nsec somewhere safe. It cannot be recovered if lost.");
    const cont = await ask("Continue? [Y/n] ");
    if (cont === null) {
      rl.close();
      throw new SetupAbortedError();
    }
    if (cont.trim().toLowerCase() === "n") {
      rl.close();
      return;
    }
  }

  // Step 2 — Default board
  print("");
  print("Step 2 — Default board");
  const joinBoard = await ask("Do you want to join an existing board? [y/N] ");
  if (joinBoard === null) {
    rl.close();
    throw new SetupAbortedError();
  }
  let defaultBoard = "Personal";
  if (joinBoard.trim().toLowerCase() === "y") {
    const boardId = await ask("Board ID (Nostr event id): ");
    if (boardId === null) {
      rl.close();
      throw new SetupAbortedError();
    }
    if (boardId.trim()) {
      defaultBoard = boardId.trim();
    }
  }

  // Step 3 — Relays
  print("");
  print("Step 3 — Relays");
  const configRelays = await ask("Configure relays? Default relays will be used if skipped. [y/N] ");
  if (configRelays === null) {
    rl.close();
    throw new SetupAbortedError();
  }
  if (configRelays.trim().toLowerCase() === "y") {
    const customRelays: string[] = [];
    while (true) {
      const relay = await ask("Add relay URL (blank to finish): ");
      if (relay === null) {
        rl.close();
        throw new SetupAbortedError();
      }
      if (!relay.trim()) break;
      customRelays.push(relay.trim());
    }
    if (customRelays.length > 0) {
      relays = customRelays;
    }
  }

  // Step 4 — Profile name (only when not re-configuring an existing profile)
  let resolvedProfileName = profileName;
  if (!resolvedProfileName) {
    print("");
    print("Step 4 — Profile name");
    const nameInput = await ask("What should we name this profile? [default] ");
    if (nameInput === null) {
      rl.close();
      throw new SetupAbortedError();
    }
    resolvedProfileName = nameInput.trim() || "default";
  }

  rl.close();
  await saveWizardProfile(resolvedProfileName, { nsec, relays, defaultBoard });

  // Done
  print("");
  print(`✓ Setup complete! Profile: "${resolvedProfileName}"`);
  print("  Run `taskify boards` to see your boards.");
  print("  Run `taskify --help` to explore all commands.");
  print("");
}
