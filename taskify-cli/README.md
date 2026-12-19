# Taskify CLI

Taskify CLI is the agent-facing client for Taskify. The iOS and PWA apps give humans a visual workspace; this CLI gives AI agents the same Nostr-backed boards, lists, tasks, assignments, and completion workflow through deterministic commands and stable JSON.

Core commands are non-interactive and emit one JSON envelope by default. Add `--human` when a person wants readable tables and prompts.

## Install

Requirements: Node.js 22.23.5 or newer (and below 23), matching the package's `engines` field and CI.

```bash
npm install --global taskify-nostr
taskify --help
```

For local development from the repository:

```bash
cd taskify-cli
npm install
npm link
taskify --help
```

## One-time setup

For agents and scripts, `setup` runs without a prompt. It never prints the private key:

```bash
taskify setup --generate          # fresh identity; prints the npub only
taskify setup --generate --json   # {"profile":"default","npub":"npub1...",...}
printf '%s\n' "$nsec" | taskify setup --import -   # import an existing key from stdin
```

To use the same Nostr identity as the Taskify iOS/PWA account whose boards should be available:

```bash
taskify config set nsec          # prompts without echoing; or pipe it in with: ... | taskify config set nsec -
# Or provide the key without storing it (read -s keeps it out of shell history):
read -rs TASKIFY_NSEC && export TASKIFY_NSEC
```

A wizard runs when `setup` is given no flags and standard input is a terminal. If input ends
before the first question (`taskify setup </dev/null`), it exits `1` with the non-interactive
commands above instead of hanging or failing with a Node warning.

Then discover the account catalog and verify connectivity:

```bash
taskify sync
taskify context
taskify doctor
```

`taskify context` includes `data.next`, the exact command for the profile's current state: a missing
identity → `taskify setup --generate`, no board → `taskify sync`, an ambiguous list → set one with
`taskify config set default-list`, and a ready profile → `taskify add`.

`sync` reads Taskify's encrypted account backup (kind `30078`, `d=taskify-app-backup`), imports its canonical Nostr board IDs and relay settings, and refreshes board/list metadata. If no backup exists, it also checks the identity's encrypted NIP-17 board-share inbox. It does not import wallet seed material or expose the private key.

If sync connects but reports `"ready": false`, publish account sync once from Taskify PWA and rerun it, receive a Taskify board share, or join a known board directly with `taskify board join <board-id> --name <name>`.

If the account has multiple writable destinations, set a home list once:

```bash
taskify config set default-list "Product Launch" "Agent Queue"
```

## The minimal agent workflow

```bash
# 1. Discover identity, boards, lists, and the current default
taskify context

# 2. Add work at an explicit location
taskify add "Draft release notes" \
  --in "Product Launch/Agent Queue" \
  --assign-me \
  --idempotency-key "release-notes-2026-08-26"

# 3. Find work assigned to this identity
taskify list --in "Product Launch/Agent Queue" --mine

# 4. Finish it using the returned task ID
taskify done <task-id> --in "Product Launch"
```

An agent should begin with `taskify context`, use the returned `Board/List` path, and retain task IDs returned by mutations. It does not need to inspect configuration files or infer board IDs.

## Location model

The hierarchy is:

```text
profile > board > list > task
```

Locations use a single `Board/List` path:

```bash
taskify list --in "Client Work/Needs Review"
taskify add "Check the proposal" --in "Client Work/Needs Review"
```

Names are case-insensitive, while IDs are accepted for exact targeting. Resolution follows a predictable order:

1. Explicit `--in "Board/List"` (or legacy `--board` plus `--column`)
2. The profile's structured default location
3. The only visible writable board, and its only list when unambiguous
4. A structured error containing valid candidates

The CLI never silently picks among multiple boards or lists. Compound boards can aggregate tasks for reads but are read-only destinations; choose one of their child boards when writing.

## Core commands

| Command | Purpose | Useful options |
|---|---|---|
| `context` | Return identity, hierarchy, defaults, board/list paths, and capabilities | `--human` |
| `sync` | Discover the encrypted account catalog and refresh board/list metadata | `--catalog-only`, `--human` |
| `doctor` | Check identity, catalog, default resolution, relays, and queued writes | `--human` |
| `list` | List tasks at a deterministic location | `--in`, `--status open\|done\|any`, `--column`, `--mine`, `--all-columns` (alias `--all`), `--refresh` |
| `add <title>` | Create a task | `--in`, `--due`, `--priority`, `--note`, `--assign-me`, `--assignee`, `--idempotency-key` |
| `show <taskId>` | Fetch one task; scans configured boards if no location is supplied | `--in`, `--human` |
| `search <query>` | Search title/note across boards or within one location | `--in`, `--mine`, `--human` |
| `update <taskId>` | Update fields or move a task | `--in`, `--title`, `--due`, `--priority`, `--note`, `--column` |
| `done <taskId>` | Mark a task complete; a recurring task opens its next occurrence (returned as `nextOccurrence`) | `--in`, `--title`, `--due` |
| `reopen <taskId>` | Reopen a task | `--in`, `--title`, `--due` |
| `delete <taskId>` | Delete a task | `--in`, `--force` |

`list` shows the default list's open tasks. `--status any` includes completed tasks (the default
is `open`; use `done` for only completed). `--all-columns` shows every list on the board instead of
only the default one, and `--all` remains a compatibility alias:

```bash
taskify list --in "Product Launch/Agent Queue"          # open tasks, this list only
taskify list --in "Product Launch/Agent Queue" --status any   # including completed
taskify list --in "Product Launch" --all-columns        # every list on the board
taskify list --in "Product Launch" --all-columns --status done  # completed, across lists
```

Task records keep `createdAt` fixed at creation; completion and edits update `updatedAt` and, when
completed, `completedAt`.

Task creation and updates retain the richer Taskify fields used by the apps, including subtasks, recurrence, reminders, assignees, encrypted attachments, due time/time zone, and hidden-until time. Run `taskify <command> --help` for the complete option list.

### Bot commands (Taskify chat)

An agent that chats with users over Taskify DMs can advertise its commands so the mobile/web apps show a Telegram-style `/` menu. Publish the NIP-51 list with:

```bash
taskify bot publish-commands commands.json   # array of {"name","description"} objects
taskify bot show-commands                    # verify your published list
taskify bot show-commands npub1...           # inspect another bot's list
```

Command names are 1–32 chars of `[a-z0-9_]` (no leading slash), descriptions are one line up to 100 chars, and at most 100 commands are allowed. The published event is public — it must contain only command names and descriptions, never user data or secrets. See [docs/reference/bot-command-lists.md](../docs/reference/bot-command-lists.md) for the full wire contract.

## JSON contract

Successful core commands write exactly one JSON object to stdout:

```json
{"version":1,"ok":true,"command":"task.create","data":{"task":{"id":"...","title":"Draft release notes"},"location":{"boardId":"...","boardName":"Product Launch","listId":"...","listName":"Agent Queue"},"idempotentReplay":false},"meta":{"profile":"default"}}
```

Failures use the same envelope and include a stable code:

```json
{"version":1,"ok":false,"command":"task.create","error":{"code":"AMBIGUOUS_LIST","message":"Board \"Product Launch\" has multiple lists; specify Board/List.","details":{"candidates":[{"id":"...","name":"Agent Queue","path":"Product Launch/Agent Queue"}]},"retryable":false}}
```

Common codes include `AMBIGUOUS_BOARD`, `AMBIGUOUS_LIST`, `BOARD_NOT_FOUND`, `LIST_NOT_FOUND`, `READ_ONLY_BOARD`, `VALIDATION_ERROR`, `CONFIG_INVALID`, `NOT_FOUND`, `CONFIRMATION_REQUIRED`, `TEMPORARY_CONNECTIVITY`, and `WRITE_QUEUED`.

Exit codes:

- `0`: command completed
- `1`: deterministic configuration, validation, ambiguity, or not-found failure
- `75`: temporary transport failure; retry is appropriate

Diagnostics and progress are written to stderr; stdout carries the one JSON value. This holds for
empty results (`"tasks": []`, `count: 0`) and for errors. Commands that default to JSON, such as
`doctor`, `context`, and `sync`, also accept `--json` explicitly, so a script can pass it.

## Reliable retries and connectivity

Use `--idempotency-key` whenever an agent might retry task creation. Keys are persisted locally and scoped to the active profile and board. The task ID is reserved before publication, so concurrent retries and retries after a relay timeout converge on the same replaceable task event instead of creating duplicates.

Writes are persisted to `~/.taskify-cli/nostr-outbox.json` before publication. A write succeeds only after at least one target relay acknowledges it. If no relay acknowledges the event, the CLI returns `WRITE_QUEUED` with exit code `75`; the signed event remains in the outbox and is retried on a later connection. `taskify doctor` reports pending writes.

The transport uses the union of account relays and per-board relays, applies relay health/backoff, and closes connections cleanly after each invocation. Public relays receive one event immediately and then one every 10–12 seconds with jitter; pacing and rate-limit backoff are shared across CLI invocations in `~/.taskify-cli/relay-publish-budget.json`, so a rapid series of agent commands does not reset Damus's publish allowance on every process.

## Relay authentication (NIP-42) and proof of work (NIP-13)

Relays that gate access, including Taskify's own `wss://relay.solife.me`, work without extra setup:

- **NIP-42 auth.** When a relay sends an `AUTH` challenge, the CLI answers with the profile's key. Writes or reads the relay refused with `auth-required:` are resent once it accepts. A relay that refuses the AUTH event (for example an allow-list relay) fails that relay's writes cleanly; it never crashes the command. With no key configured, read-only commands answer challenges with a throwaway key.
- **NIP-13 proof of work.** Before signing, the CLI reads each target relay's NIP-11 `min_pow_difficulty` and mines a `nonce` tag to the highest one. If a relay doesn't advertise its requirement and rejects a write with `pow: … <target>`, the CLI remembers that target, mines a new copy and resends it once. Learned targets and NIP-11 limits are cached in `~/.taskify-cli/relay-info.json`, so later writes are mined correctly up front.

```bash
taskify relay info wss://relay.solife.me   # NIP-11 details: auth required? PoW difficulty?
taskify relay status                        # live connection, auth outcome and PoW per relay
taskify relay list --json                   # configured relays with access requirements
taskify config set pow 16                   # optional: mine at least this difficulty into every write (0 turns it off)
```

Mining uses Node's native SHA-256 on a single core: difficulty 20 typically takes under a second, 24 around 10–20 seconds. One event may be mined for up to two minutes; set `TASKIFY_POW_TIMEOUT_MS` to change that. In an interactive terminal, the CLI says so on stderr when a write needs difficulty 18 or more. `taskify doctor` reports relays that refused authentication and relays that require proof of work.

## Agent assignment patterns

Assign a task to the active CLI identity:

```bash
taskify add "Review pull request" --in "Engineering/Agent Queue" --assign-me
taskify list --in "Engineering/Agent Queue" --mine
```

Assign another Taskify identity:

```bash
taskify add "Approve copy" --in "Marketing/Review" --assignee npub1...
```

Existing collaboration commands such as `assign`, `unassign`, `share`, task-assignment responses, event invitations, and RSVPs remain available for advanced workflows.

## Human use

Add `--human` globally or to a core command:

```bash
taskify --human context
taskify list --in "Product Launch/Agent Queue" --human
taskify delete <task-id> --in "Product Launch" --human
```

Human mode renders readable output and may ask for confirmation where appropriate. Machine mode never prompts; destructive commands require `--force`.

## Profiles and security

Each profile has its own identity, relay catalog, boards, defaults, idempotency namespace, and trust settings.

### Trust labels and inbound shares

`taskify trust add <npub-or-hex>` validates and normalizes the public key, then marks it trusted.
**Marking a key trusted does not block anyone.** It only changes the label shown for tasks that
claim this key last edited them: every board member signs with the shared board key, so
`lastEditedBy` is a claim rather than a verified author.

To restrict who may send this profile Taskify shares over NIP-17, enable the per-profile
allowlist:

```bash
taskify trust add npub1...        # keys that may send you shares
taskify trust allowlist on        # ignore shares from everyone else
taskify trust allowlist status
taskify trust allowlist off       # back to accepting shares from anyone
```

When enabled, the CLI checks the verified sender **before** it displays or applies a share from
`taskify share inbox`, imports a shared board through `taskify sync`, or resolves an invitation for
`taskify event rsvp`. An empty allowlist accepts nobody. Profiles that haven't enabled it keep the
existing behavior and process shares from any sender.

This filters what the CLI processes. It does not stop relay delivery (the gift wraps still arrive
and count against relay limits), and it does not govern writes on a shared board, where every
member holds the board key.

```bash
taskify profile list
taskify profile add work
taskify profile use work
taskify --profile work context
taskify trust list --json
```

Configuration is stored in `~/.taskify-cli/config.json`. Writes are atomic; the directory is mode `0700` and files are mode `0600` on POSIX systems. Ordinary reads do not change permissions or rewrite legacy configuration. `taskify config show` recursively redacts private keys and API secrets.

## Advanced and compatibility commands

The broader CLI surface remains available for board administration, calendar events, contacts, shares, inbox triage, import/export, reminders, comments/activity, relay management, and shell completions. The `taskify agent` group is the legacy LLM-assisted natural-language helper; external AI agents should call the root core commands directly because they already provide the deterministic agent interface.

```bash
taskify board --help
taskify event --help
taskify share --help
taskify export --help
taskify completions --shell zsh
```

### Task ordering

Task lists respect the synced `order` field used by the PWA and iOS app. JSON task
records include `order` when set. Tasks without an order use zero; ties use task ID.

```sh
taskify reorder <taskId> 1 --board "Work"
taskify reorder <taskId> 3 --in "Work/To Do"
taskify update <taskId> --board "Work" --order 5
```

`reorder` accepts a full task ID or unique prefix and a **1-based position**.
It renumbers the selected board (or explicitly selected list) from zero, including
completed tasks, and publishes changed positions so other clients receive them.
Select a source child board when ordering tasks from a compound board.
`update --order` sets a single task's **zero-based** value without renumbering peers.
Reordering publishes each changed task separately; if publishing fails partway,
rerun the command to finish applying the requested order.
