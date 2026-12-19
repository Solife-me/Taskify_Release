import type { Command } from "commander";
import { createInterface } from "readline";
import { loadConfig } from "../config.js";
import { normalizeNsec, runNonInteractiveSetup, runOnboarding, SetupAbortedError } from "../onboarding.js";

export function registerSetupCommands(program: Command) {
  // ---- setup ----
  program
    .command("setup")
    .description("Create or replace this profile's identity (non-interactive flags below; otherwise a wizard)")
    .option("--profile <name>", "Profile to configure (defaults to active profile)")
    .option("--generate", "Generate a fresh identity without prompting; prints the npub, never the private key")
    .option("--import [nsec]", "Import an existing nsec; omit the value or pass - to read it from standard input")
    .option("--relay <url>", "Relay for this profile (repeatable)", (val: string, acc: string[]) => { acc.push(val); return acc; }, [] as string[])
    .option("--board <id|name>", "Default board for this profile")
    .option("--json", "Output the result as JSON (npub and profile only; never the private key)")
    .action(async (opts) => {
      // --profile on setup subcommand takes precedence over global --profile
      const targetProfile = opts.profile ?? (program.opts().profile as string | undefined);

      // Non-interactive: an explicit generate or import never prompts, and never prints the key.
      if (opts.generate || opts.import !== undefined) {
        try {
          if (opts.generate && opts.import !== undefined) {
            throw new Error("Use either --generate or --import, not both.");
          }
          const nsec = opts.generate ? undefined : await readImportedKey(opts.import);
          const result = await runNonInteractiveSetup({
            profileName: targetProfile,
            nsec,
            relays: opts.relay,
            defaultBoard: opts.board,
          });
          const summary = {
            profile: result.profileName,
            npub: result.npub,
            generated: result.generated,
            relays: result.relays,
            defaultBoard: result.defaultBoard,
          };
          if (opts.json) {
            // Machine mode: exactly one JSON value on stdout, on a single line.
            console.log(JSON.stringify(summary));
          } else {
            console.log(result.generated ? "✓ Generated a new Nostr identity." : "✓ Imported the private key.");
            console.log(`  profile: ${result.profileName}`);
            console.log(`  npub:   ${result.npub}`);
            console.log(`  relays: ${result.relays.join(", ")}`);
            console.log(chalkDim("  The private key was saved to the profile and not printed."));
            console.log(chalkDim("  Next: taskify context"));
          }
          return;
        } catch (error) {
          console.error(String(error instanceof Error ? error.message : error));
          process.exitCode = 1;
          return;
        }
      }

      const existing = await loadConfig(targetProfile);
      if (existing.nsec) {
        const rl = createInterface({ input: process.stdin, output: process.stdout });
        const ans = await new Promise<string | null>((resolve) => {
          rl.question(
            `⚠ Profile "${existing.selectedProfile}" already has a private key. This will replace it.\nContinue? [Y/n] `,
            resolve,
          );
          rl.on("close", () => resolve(null));
        });
        rl.close();
        if (ans === null) {
          console.error("Setup needs an answer on standard input; none arrived before input ended.");
          console.error("For a non-interactive run, use: taskify setup --generate  (or --import [nsec])");
          process.exitCode = 1;
          return;
        }
        if (ans.trim().toLowerCase() === "n") {
          return;
        }
      }
      try {
        await runOnboarding(targetProfile ?? existing.selectedProfile);
      } catch (error) {
        if (error instanceof SetupAbortedError) {
          console.error();
          console.error("Setup needs answers on standard input, but input ended before the first question.");
          console.error("No profile was changed. For a non-interactive run, use one of:");
          console.error("  taskify setup --generate                    # fresh identity");
          console.error('  taskify setup --import -                   # read an nsec from stdin');
          console.error("  printf 'nsec1...\\n' | taskify setup --import -");
          console.error("The private key is never printed in these modes; use --json for the npub.");
          process.exitCode = 1;
          return;
        }
        throw error;
      }
    });
}

/** The nsec for `--import`: an argument, `-` (all of stdin), or a hidden terminal prompt. */
async function readImportedKey(provided: string | undefined): Promise<string> {
  if (provided && provided !== "-") {
    process.stderr.write("\u001b[33mWarning: secrets passed as arguments are saved in shell history. Prefer --import - to read stdin.\u001b[0m\n");
    return provided.trim();
  }
  if (provided === "-" || !process.stdin.isTTY) {
    const chunks: Buffer[] = [];
    for await (const chunk of process.stdin) chunks.push(Buffer.from(chunk));
    return Buffer.concat(chunks).toString("utf8").trim();
  }
  return promptHidden("nsec: ");
}

function promptHidden(prompt: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const rl = createInterface({ input: process.stdin, output: process.stderr, terminal: true });
    let muted = false;
    (rl as unknown as { _writeToOutput: (text: string) => void })._writeToOutput = (text: string) => {
      if (!muted) process.stderr.write(text);
    };
    rl.question(prompt, (answer) => {
      rl.close();
      process.stderr.write("\n");
      resolve(answer.trim());
    });
    rl.on("close", () => reject(new Error("Setup needs a private key on standard input; none arrived before input ended.")));
    muted = true;
  });
}

function chalkDim(text: string): string {
  return `\u001b[2m${text}\u001b[0m`;
}
