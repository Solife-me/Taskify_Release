import type { Command } from "commander";
import chalk from "chalk";
import { loadConfig, saveConfig } from "../config.js";
import { agentSuccess, writeAgentJson } from "../shared/agentOutput.js";
import { displayPubkey, normalizePubkey } from "../shared/pubkeys.js";

export function registerTrustCommands(program: Command) {
  // ---- trust ----
  const trust = program
    .command("trust")
    .description("Label keys as trusted for display; optionally restrict inbound Taskify shares");

  trust
    .command("add <pubkey>")
    .description(
      "Mark a public key (npub or hex) trusted: labels tasks that claim it edited them; blocks nobody",
    )
    .action(async (pubkey: string) => {
      const hex = normalizePubkey(pubkey);
      if (!hex) {
        console.error(chalk.red(`Invalid public key: "${pubkey}". Use an npub (npub1...) or 64 hex characters.`));
        process.exitCode = 1;
        return;
      }
      const config = await loadConfig(program.opts().profile as string | undefined);
      // Store and compare in one canonical form, whatever the user typed.
      if (!config.trustedNpubs.some((entry) => normalizePubkey(entry) === hex)) {
        config.trustedNpubs.push(displayPubkey(hex));
      }
      await saveConfig(config);
      console.log(chalk.green(`✓ Marked trusted: ${displayPubkey(hex)}`));
      console.log(chalk.dim("  This labels tasks that claim this key edited them; it does not block the key."));
      if (config.inboundShareAllowlistOnly) {
        console.log(chalk.dim("  Inbound shares are allowlist-only for this profile, so this key may now send them."));
      } else {
        console.log(chalk.dim("  To accept Taskify shares from marked keys only: taskify trust allowlist on"));
      }
    });

  trust
    .command("remove <pubkey>")
    .description("Remove a public key from the trusted list")
    .action(async (pubkey: string) => {
      const hex = normalizePubkey(pubkey);
      if (!hex) {
        console.error(chalk.red(`Invalid public key: "${pubkey}". Use an npub (npub1...) or 64 hex characters.`));
        process.exitCode = 1;
        return;
      }
      const config = await loadConfig(program.opts().profile as string | undefined);
      const before = config.trustedNpubs.length;
      config.trustedNpubs = config.trustedNpubs.filter((entry) => normalizePubkey(entry) !== hex);
      await saveConfig(config);
      if (config.trustedNpubs.length === before) {
        console.error(chalk.yellow(`Not in the trusted list: ${displayPubkey(hex)}`));
        process.exitCode = 1;
        return;
      }
      console.log(chalk.green(`✓ Removed: ${displayPubkey(hex)}`));
      if (config.inboundShareAllowlistOnly) {
        console.log(chalk.dim("  Inbound shares are allowlist-only for this profile, so this key can no longer send them."));
      }
    });

  trust
    .command("list")
    .description("List public keys marked trusted")
    .option("--json", "Output as JSON")
    .action(async (opts: { json?: boolean }) => {
      const config = await loadConfig(program.opts().profile as string | undefined);
      if (opts.json) {
        writeAgentJson(agentSuccess("trust.list", {
          trustedNpubs: config.trustedNpubs,
          inboundShareAllowlistOnly: config.inboundShareAllowlistOnly === true,
        }, { profile: config.selectedProfile }));
        return;
      }
      if (config.trustedNpubs.length === 0) {
        console.log(chalk.dim("No public keys marked trusted."));
      } else {
        for (const npub of config.trustedNpubs) {
          console.log(npub);
        }
      }
      console.log(
        config.inboundShareAllowlistOnly
          ? chalk.dim("Inbound Taskify shares: allowlist-only (unmarked senders are ignored).")
          : chalk.dim("Inbound Taskify shares: accepted from anyone (taskify trust allowlist on to restrict)."),
      );
    });

  trust
    .command("allowlist <on|off|status>")
    .description("Restrict inbound NIP-17 Taskify shares to keys marked trusted")
    .action(async (state: string) => {
      const config = await loadConfig(program.opts().profile as string | undefined);
      const current = config.inboundShareAllowlistOnly === true;
      if (state === "status") {
        console.log(current ? "on" : "off");
        if (current) {
          console.log(chalk.dim(`  ${config.trustedNpubs.length} key(s) allowed; an empty list accepts nobody.`));
        }
        return;
      }
      if (state !== "on" && state !== "off") {
        console.error(chalk.red(`Invalid allowlist state: "${state}". Use on, off, or status.`));
        process.exitCode = 1;
        return;
      }
      config.inboundShareAllowlistOnly = state === "on";
      await saveConfig(config);
      if (state === "on") {
        console.log(chalk.green("✓ Inbound shares are now allowlist-only for this profile."));
        console.log(chalk.dim(`  ${config.trustedNpubs.length} key(s) allowed. An empty list accepts nobody.`));
        console.log(chalk.dim("  Add senders with: taskify trust add <npub>"));
      } else {
        console.log(chalk.green("✓ Inbound shares are accepted from any sender for this profile."));
      }
      console.log(chalk.dim("  This filters what the CLI processes; it does not stop relay delivery or govern writes on shared boards."));
    });
}
