import { MAX_CONCURRENT_BOARD_FETCHES, mapWithConcurrency } from "../shared/concurrency.js";
import { hexToBytes } from "@noble/hashes/utils.js";
import type { Command } from "commander";
import { getPublicKey, nip19 } from "nostr-tools";
import { findAccountCatalogBackup } from "../shared/accountBackup.js";
import { agentSuccess } from "../shared/agentOutput.js";
import { applyAccountCatalogBackup,mergeBoardsFromShareInbox } from "../shared/backupSync.js";
import { inboundSharePolicy } from "../shared/sharePolicy.js";
import { resolveCliLocation } from "../shared/cliLocation.js";
import {
createCliNostrSession,FileNostrOutboxStore,type CliNostrSession
} from "../shared/nodeRuntimeSession.js";
import { cliProofOfWorkSettings, cliRelayInfoCache } from "../shared/relaySettings.js";
import type { CommandContext,CoreErrorDetails } from "./context.js";


/**
 * The next command for a profile's state, so an agent that has just started never has to guess:
 * an identity before anything can be written, a board before a list can be chosen, a list before
 * work can be added, and `context` again once the profile is ready.
 */
export function nextCommand(
  config: Awaited<ReturnType<CommandContext["loadConfig"]>>,
  effectiveLocation: ReturnType<typeof resolveCliLocation> | null,
  effectiveLocationError: CoreErrorDetails | null,
): string {
  const hasIdentity = (() => {
    try {
      return Boolean(config.nsec) && nip19.decode(config.nsec!).type === "nsec";
    } catch {
      return false;
    }
  })();
  if (!hasIdentity) return "taskify setup --generate";
  const writable = config.boards.filter((board) => board.kind !== "compound" && !board.archived && !board.hidden);
  if (config.boards.length === 0) {
    return "taskify sync";
  }
  if (writable.length === 0) {
    return "taskify sync";
  }
  if (!effectiveLocation || effectiveLocationError) {
    const board = writable[0];
    // One visible writable list is the implicit destination, so record it. More than one needs
    // an explicit path; a board with no lists is read-only until one is added.
    if (!board.columns?.length) return `taskify board column-add "${board.name}" "<list name>"`;
    const onlyList = board.columns.length === 1 ? board.columns[0].name : null;
    return onlyList
      ? `taskify config set default-list "${board.name}" "${onlyList}"`
      : `taskify config set default-list "${board.name}" "<list name>"`;
  }
  return "taskify add \"Task title\" --idempotency-key <stable-key>";
}

export function registerDiscoveryCommands(program: Command, context: Pick<CommandContext, "loadConfig" | "saveConfig" | "writeAgentJson" | "initRuntime" | "useHumanOutput" | "CliCommandError" | "commandErrorDetails" | "writeCoreFailure" | "profilePubkey" | "shareTransport" | "createCliNostrSession">) {
  const { loadConfig, saveConfig, writeAgentJson, initRuntime, useHumanOutput, CliCommandError, commandErrorDetails, writeCoreFailure, profilePubkey, shareTransport } = context;
  const openSession = context.createCliNostrSession;
  // ---- agent-first discovery and diagnostics ----
  program
    .command("context")
    .description("Describe the active profile, boards, lists, defaults, and core agent commands")
    .option("--human", "Render readable text instead of JSON")
    .option("--json", "Output one JSON envelope (the default; accepted for scripts that pass it)")
    .action(async (opts: { human?: boolean }) => {
      const config = await loadConfig(program.opts().profile as string | undefined);
      const identity = profilePubkey(config);
      const defaultBoard = config.defaultLocation
        ? config.boards.find((board) => board.id === config.defaultLocation?.boardId)
        : undefined;
      const defaultList = defaultBoard && config.defaultLocation?.listId
        ? defaultBoard.columns?.find((list) => list.id === config.defaultLocation?.listId)
        : undefined;
      let effectiveLocation: ReturnType<typeof resolveCliLocation> | null = null;
      let effectiveLocationError: CoreErrorDetails | null = null;
      try {
        effectiveLocation = resolveCliLocation(config, { intent: "write" });
      } catch (error) {
        effectiveLocationError = commandErrorDetails(error);
      }
      const data = {
        profile: {
          name: config.selectedProfile,
          active: config.selectedProfile === config.activeProfile,
          npub: identity?.npub ?? null,
          configured: Boolean(identity),
        },
        hierarchy: "profile > board > list > task",
        defaultLocation: config.defaultLocation
          ? {
              boardId: config.defaultLocation.boardId,
              boardName: defaultBoard?.name ?? null,
              listId: config.defaultLocation.listId ?? null,
              listName: defaultList?.name ?? null,
              path: defaultBoard
                ? `${defaultBoard.name}${defaultList ? `/${defaultList.name}` : ""}`
                : null,
            }
          : null,
        effectiveWriteLocation: effectiveLocation
          ? { ...effectiveLocation, path: `${effectiveLocation.boardName}${effectiveLocation.listName ? `/${effectiveLocation.listName}` : ""}` }
          : null,
        locationError: effectiveLocationError
          ? {
              code: effectiveLocationError.code,
              message: effectiveLocationError.message,
              details: effectiveLocationError.details,
            }
          : null,
        boards: config.boards.map((board) => ({
          id: board.id,
          name: board.name,
          kind: board.kind ?? "lists",
          visible: !board.archived && !board.hidden,
          writable: board.kind !== "compound" && !board.archived && !board.hidden,
          archived: Boolean(board.archived),
          hidden: Boolean(board.hidden),
          relays: board.relays?.length ? board.relays : config.relays,
          lists: (board.columns ?? []).map((list) => ({ id: list.id, name: list.name, path: `${board.name}/${list.name}` })),
        })),
        commands: {
          sync: "taskify sync",
          add: "taskify add \"Task title\" --in \"Board/List\" --idempotency-key <stable-key>",
          list: "taskify list --in \"Board/List\" --mine",
          done: "taskify done <task-id>",
          doctor: "taskify doctor",
        },
        // The one command to run next for the state this profile is actually in.
        next: nextCommand(config, effectiveLocation, effectiveLocationError),
      };

      if (!useHumanOutput(opts)) {
        writeAgentJson(agentSuccess("context", data, { profile: config.selectedProfile }));
        return;
      }
      console.log(`Profile: ${data.profile.name} (${data.profile.npub ?? "identity not configured"})`);
      console.log(`Destination: ${data.effectiveWriteLocation?.path ?? data.locationError?.message ?? "not set"}`);
      for (const board of data.boards) {
        console.log(`${board.writable ? "" : "[read-only] "}${board.name}  ${board.id}`);
        for (const list of board.lists) console.log(`  ${list.name}  ${list.id}`);
      }
      console.log(`Next: ${data.next}`);
    });

  program
    .command("sync")
    .description("Discover the account board catalog and refresh board/list metadata")
    .option("--catalog-only", "Skip per-board metadata refresh")
    .option("--human", "Render readable text instead of JSON")
    .option("--json", "Output one JSON envelope (the default; accepted for scripts that pass it)")
    .action(async (opts: { catalogOnly?: boolean; human?: boolean }) => {
      const command = "sync";
      const config = await loadConfig(program.opts().profile as string | undefined);
      let session: CliNostrSession | null = null;
      try {
        const transport = openSession(config, {
          verbose: Boolean(program.opts().verbose),
          relayInfoCache: cliRelayInfoCache(),
          proofOfWork: cliProofOfWorkSettings(),
        });
        if (!transport.secretKeyHex) {
          throw new CliCommandError("CONFIG_INVALID", "No valid nsec is configured for the active profile.");
        }
        session = transport.session;
        await session.init(transport.relays);
        const pubkey = getPublicKey(hexToBytes(transport.secretKeyHex));
        const backup = await findAccountCatalogBackup({
          session,
          pubkey,
          secretKeyHex: transport.secretKeyHex,
          relays: transport.relays,
        });
        const account = backup
          ? applyAccountCatalogBackup(config, backup)
          : {
              backupFound: false as const,
              backupEventId: null,
              boardsBefore: config.boards.length,
              boardsAfter: config.boards.length,
              boardsAdded: 0,
              relaysBefore: config.relays.length,
              relaysAfter: config.relays.length,
            };
        let boardShares = { sharesScanned: 0, boardSharesFound: 0, boardsAdded: 0 };
        if (!backup) {
          const policy = inboundSharePolicy(config);
          const inbox = (await shareTransport.fetchInbox({
            recipientSecretHex: transport.secretKeyHex,
            relays: transport.relays,
            limit: 100,
          })).filter((item) => policy.allowed(item.senderPubkey));
          boardShares = mergeBoardsFromShareInbox(config, inbox);
        }
        if (backup || boardShares.boardsAdded > 0) await saveConfig(config);
        await session.shutdown();
        session = null;

        const boardResults: Array<{ boardId: string; name: string; ok: boolean; lists: number; error?: string }> = [];
        if (!opts.catalogOnly && config.boards.length > 0) {
          const runtime = initRuntime(config);
          try {
            await mapWithConcurrency(config.boards, MAX_CONCURRENT_BOARD_FETCHES, async (board) => {
              try {
                const metadata = await runtime.syncBoard(board.id);
                boardResults.push({
                  boardId: board.id,
                  name: metadata.name ?? board.name,
                  ok: true,
                  lists: metadata.columns?.length ?? board.columns?.length ?? 0,
                });
              } catch (error) {
                boardResults.push({
                  boardId: board.id,
                  name: board.name,
                  ok: false,
                  lists: board.columns?.length ?? 0,
                  error: error instanceof Error ? error.message : String(error),
                });
              }
            });
          } finally {
            await runtime.disconnect();
          }
        }
        boardResults.sort((left, right) => left.name.localeCompare(right.name));
        const ready = config.boards.some((board) => !board.archived && !board.hidden);
        const nextActions = ready
          ? []
          : [
              "Publish account sync once from Taskify PWA, then rerun `taskify sync`.",
              "Or join a known board with `taskify board join <board-id> --name <name>` or receive a Taskify board share.",
            ];
        const data = { ready, account, boardShares, boards: boardResults, nextActions };
        if (!useHumanOutput(opts)) {
          writeAgentJson(agentSuccess(command, data, { profile: config.selectedProfile }));
          return;
        }
        if (account.backupFound) {
          console.log(`Account catalog synced (${account.boardsAdded} board(s) added).`);
        } else if (boardShares.boardSharesFound > 0) {
          console.log(`No account backup found; imported ${boardShares.boardsAdded} board(s) from encrypted shares.`);
        } else {
          console.log("Sync connected, but this identity has no published account catalog or board shares.");
        }
        for (const board of boardResults) {
          console.log(`${board.ok ? "✓" : "✗"} ${board.name} (${board.lists} lists)`);
        }
        for (const action of nextActions) console.log(`Next: ${action}`);
      } catch (error) {
        process.exitCode = writeCoreFailure(command, error, useHumanOutput(opts));
      } finally {
        await session?.shutdown().catch(() => undefined);
      }
    });

  program
    .command("doctor")
    .description("Check identity, defaults, relay connectivity, and queued writes")
    .option("--human", "Render readable text instead of JSON")
    .option("--json", "Output one JSON envelope (the default; accepted for scripts that pass it)")
    .action(async (opts: { human?: boolean }) => {
      const command = "doctor";
      const config = await loadConfig(program.opts().profile as string | undefined);
      let session: CliNostrSession | null = null;
      try {
        const identity = profilePubkey(config);
        let defaultCheck: { ok: boolean; message: string };
        try {
          const location = resolveCliLocation(config, { intent: "read" });
          defaultCheck = { ok: true, message: `${location.boardName}${location.listName ? `/${location.listName}` : ""}` };
        } catch (error) {
          defaultCheck = { ok: false, message: error instanceof Error ? error.message : String(error) };
        }

        const transport = openSession(config, {
          verbose: Boolean(program.opts().verbose),
          relayInfoCache: cliRelayInfoCache(),
          proofOfWork: cliProofOfWorkSettings(),
        });
        session = transport.session;
        await session.init(transport.relays);
        // Relays that challenge on connect get their NIP-42 AUTH answered within a moment.
        await new Promise((resolve) => setTimeout(resolve, 750));
        const relays = session.relayStatuses();
        const authRefused = relays.filter((relay) => relay.auth?.state === "failed" || relay.auth?.state === "no-key");
        const queuedWrites = (await new FileNostrOutboxStore().listPending()).length;
        const checks = {
          identity: { ok: Boolean(identity), npub: identity?.npub ?? null },
          catalog: { ok: config.boards.length > 0, boards: config.boards.length },
          defaultLocation: defaultCheck,
          relays: {
            ok: relays.some((relay) => relay.connected),
            connected: relays.filter((relay) => relay.connected).length,
            total: relays.length,
            entries: relays,
          },
          outbox: { ok: queuedWrites === 0, queuedWrites },
          // NIP-42 / NIP-13: relays this profile can't authenticate to, and those that need PoW.
          relayAccess: {
            ok: authRefused.length === 0,
            authRefused: authRefused.map((relay) => ({ url: relay.url, reason: relay.auth?.reason ?? relay.auth?.state ?? null })),
            proofOfWork: relays.filter((relay) => relay.minPowDifficulty > 0).map((relay) => ({ url: relay.url, difficulty: relay.minPowDifficulty })),
          },
        };
        const healthy = checks.identity.ok && checks.catalog.ok && checks.defaultLocation.ok && checks.relays.ok;
        if (!useHumanOutput(opts)) {
          writeAgentJson(agentSuccess(command, { healthy, checks }, { profile: config.selectedProfile }));
        } else {
          console.log(`${healthy ? "✓" : "✗"} Taskify CLI ${healthy ? "is ready" : "needs attention"}`);
          console.log(`${checks.identity.ok ? "✓" : "✗"} identity`);
          console.log(`${checks.catalog.ok ? "✓" : "✗"} catalog (${checks.catalog.boards} boards)`);
          console.log(`${checks.defaultLocation.ok ? "✓" : "✗"} default (${checks.defaultLocation.message})`);
          console.log(`${checks.relays.ok ? "✓" : "✗"} relays (${checks.relays.connected}/${checks.relays.total} connected)`);
          console.log(`${checks.outbox.ok ? "✓" : "!"} outbox (${queuedWrites} queued)`);
          const access = checks.relayAccess;
          const powNote = access.proofOfWork.length ? `, PoW on ${access.proofOfWork.length}` : "";
          console.log(`${access.ok ? "✓" : "!"} relay access (${access.authRefused.length ? `auth refused by ${access.authRefused.map((relay) => relay.url).join(", ")}` : "auth ok"}${powNote})`);
        }
        if (!healthy) process.exitCode = 1;
      } catch (error) {
        process.exitCode = writeCoreFailure(command, error, useHumanOutput(opts));
      } finally {
        await session?.shutdown().catch(() => undefined);
      }
    });

}
