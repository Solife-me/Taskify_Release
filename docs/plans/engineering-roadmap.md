# Engineering Roadmap — Documentation & Testing Initiative

**Period:** March 2026 (weeks 1–2)
**Scope:** Documentation expansion and test coverage — no product code changes.

---

## Context

Taskify has a working product across two primary surfaces (PWA + Worker) with a small but meaningful test suite covering agent dispatch, Nostr startup stability, and onboarding gating. This roadmap formalizes the next steps to make the codebase approachable for contributors and AI agents, and to close the largest gaps in test coverage before the next feature cycle.

---

## Week 1 — Documentation Foundation

### Milestone 1.1: Core Onboarding Docs (Days 1–3)

**Deliverables:**
- [x] `AGENT.md` — project structure, architecture, protocols, branch flow, testing strategy, contribution rules
- [x] `docs/plans/engineering-roadmap.md` — this file
- [x] `.github/pull_request_template.md` — enforces docs-impact section on every PR

**Acceptance criteria:**
- A new contributor or AI agent can understand the architecture, find relevant files, and run tests by reading `AGENT.md` alone.
- PRs cannot be submitted without addressing the docs-impact checklist item.

---

### Milestone 1.2: Domain Documentation (Days 3–5)

**Deliverables:**

| File | Covers | Status |
|---|---|---|
| `docs/reference/nostr-session-layer.md` | SessionPool, RelayHealth, startup stability, relay auth (NIP-42) | ✅ Done |
| `docs/reference/cashu-wallet-layer.md` | Mint connections, swap flow, P2PK (NIP-61), NWC (NIP-47), seed derivation | ✅ Done |
| `docs/reference/worker-backend.md` | Cron behavior, KV schemas, D1 schema, push notification, voice, and public endpoint flows | ✅ Done |
| `docs/reference/agent-mode.md` | Full command reference (all 12 ops), security mode matrix, task shape, error codes | ✅ Done |

**Acceptance criteria:**
- Each doc covers: purpose, key files, data flow diagram or pseudocode, failure modes, and known limitations. ✅
- Docs reference specific file paths and line ranges where relevant. ✅

---

## Week 2 — Test Coverage Expansion

Current test count: 3 files. Target: expand to cover 6+ domains.

### Milestone 2.1: Nostr Layer Tests (Days 6–7)

**Target files:**
- `taskify-pwa/src/nostr/RelayHealth.test.ts` ✅ **Done** — 19 tests
- `taskify-pwa/src/nostr/PublishCoordinator.test.ts` — Deferred (requires deep NDK mock; low ROI vs. risk)

**Coverage goals:**
- RelayHealth: `canAttempt` / `nextAttemptIn` / `markSuccess` / `markFailure` / `onBackoffExpiry` ✅
- RelayHealth: severity weighting (low/high vs normal) ✅
- RelayHealth: exponential backoff grows with consecutive failures ✅
- RelayHealth: relay isolation (failure on one doesn't affect another) ✅
- PublishCoordinator: deferred — requires NDK internals stub

**Bonus (completed):**
- `taskify-pwa/src/agent/agentSecurity.test.ts` ✅ **27 tests** — covers `normalizeAgentSecurityConfig`, `addTrustedNpub`, `removeTrustedNpub`, `clearTrustedNpubs`, `annotateTrust`, `applyTrustFilter`, `summarizeTrustCounts`, `getEffectiveAgentSecurityMode`

**Acceptance criteria:**
- All tests pass with Node `--test` runner, no real network calls. ✅ (46/46 pass)

---

### Milestone 2.2: Wallet / Cashu Layer Tests (Days 7–9)

**Target files:**
- `taskify-pwa/src/mint/SwapManager.test.ts` ✅ **Done**
- `taskify-pwa/src/wallet/p2pk.test.ts` ✅ **Done**

**Coverage delivered:**
- SwapManager: throws when mint wallet has no `swap()` ✅
- SwapManager: verifies init → rate-limit wrapper → wallet.swap → DLEQ validation chain ✅
- SwapManager: supports both `{ proofs: [...] }` and direct array swap responses ✅
- P2PK: key extraction + normalization from `data`, `pubkeys`, and `refund` tags ✅
- P2PK: lock checks return true for matching keys and false for missing/invalid keys ✅

---

### Milestone 2.3: Worker Logic Tests (Days 9–10)

**Target files:**
- `worker/src/index.test.ts` ✅ **Added** (in-memory D1 mock)

**Coverage delivered:**
- `GET /api/config` contract validation ✅
- `PUT /api/reminders` unknown device behavior (404) ✅
- `POST /api/reminders/poll` drain semantics (returns + deletes pending rows) ✅
- `scheduled()` due-reminder path enqueues pending + sends push ping ✅
- Push dispatch 410-expiry cleanup assertion ✅
- VAPID signing-path header assertion (`Authorization`, `Crypto-Key`, `TTL`) ✅

**Still pending for full hardening:**
- Additional edge-case coverage for batched multi-device due-reminder windows

---

## Coverage Tracking

| Domain | Week 1 Start | Week 2 Result |
|---|---|---|
| Agent dispatch | Basic | ✅ Maintained |
| Agent security (trust, modes) | None | ✅ 27 new tests |
| Nostr startup stability | Basic | ✅ Maintained |
| Onboarding gating | Basic | ✅ Maintained |
| Nostr relay layer (RelayHealth) | None | ✅ 19 new tests |
| PublishCoordinator | None | Deferred (NDK stub complexity) |
| Wallet / Cashu | None | ✅ Added (SwapManager + p2pk) |
| Worker backend | None | ✅ Added baseline API/scheduler tests |

**Total new tests this cycle: 72** (19 RelayHealth + 27 agentSecurity + 1 agent happy-path smoke + 3 SwapManager + 5 p2pk + 5 worker)

---

## Beta Nostr Task Sync Coverage (2026-11-14)

Regression coverage exercises capped relay replay on the CLI and shared native engine,
tombstone version ordering on PWA reload and live merge, CLI refresh and compound-board
merges, and Watch account labels through snapshot trimming and command encoding.
See the [Beta sync audit](../audits/nostr-task-sync-beta-2026-11-14.md) for remaining release checks.

## Native Account Sync Coverage (2026-11-21)

Native regressions cover relay and preference edits awaiting a verified backup, loading the
last signed encrypted backup from disk, and keeping a device's relay exclusions across sync
reconfiguration. Board coverage includes old deletion markers after a rejoin, missing relay
hints, hidden linked boards, and an explicit newer archive or deletion. The iOS settings test
checks that editing App Relays immediately queues the encrypted backup to the updated list,
survives relaunch, and preserves each board’s relays.

## Week Board Drag Coverage (2026-11-17)

PWA task-command and native snapshot tests cover forward weekday drops and time of
day preservation. PWA tests also cover overdue tasks, same-column reorders, and a
task whose scheduled timezone places its due instant on a different weekday.

The iOS Settings board reorder test drags a board, relaunches the app, and checks
the saved order in Settings and the board switcher. Snapshot coverage checks
long-distance moves around archived, hidden, and Bible boards.

The iOS archived-board Settings test checks that archived rows start hidden, can be
shown and hidden again, and return to the active list after Restore.

The iOS Bible tracker test marks a partially read book fully read, checks the
chapter count and Complete Book action, and verifies that individual chapters can
still be edited and a neighboring book keeps its progress.

The iOS Scripture Memory flow saves a multiline passage and opens its review task
to read it. The Swift and TypeScript app-state vectors cover concurrent text edits,
clears, and review or scheduling changes across devices.

## Board Sharing and Local Reset Coverage

The PWA reset tests use disposable IndexedDB databases and verify that a
blocked deletion retains the marker for the next launch. Board share tests
decrypt direct and group copies and verify inbox routing, group membership, and
the common message ID. Chat coverage checks the sender's structured preview,
deduplication, and placement in the correct conversation, including cached
native group shares. macOS uses the native board-share and creator lookup paths
shared with iOS. The PWA board settings test moves a board without
dragging and checks that the Bible Tracker stays in place.

## PWA and TypeScript Core Maintenance Coverage

Recurrence tests cover the local fall-back transition, migration of hourly task rules to whole
calendar days, the task editor's day-or-longer repeat choices, and PWA completion of a migrated
task. Task editor merge tests verify that
editing a title or subtask preserves a concurrent reorder unless the editor explicitly reorders
the list. The service worker tests exercise offline deep links with aged startup files, protect
the precache from trimming, reject HTML from a different deployment, and let the standalone
privacy policy bypass the cached app shell.

Blossom storage tests cover prepaid checkout with monthly and yearly offers,
top-ups and restarts using server time, quantity-specific retries, and recovery
of an open invoice with its original terms. Settlement checks use the refreshed
plan expiry, and signing tests verify the exact order body for both checkout
versions. Native storage tests verify that an explicit Apple Sandbox origin uses HTTPS and
points to a separate Blossom host.

## Native Board Performance Coverage (2026-09-12)

`SnapshotLookupCacheTests` verifies domain-specific invalidation and cached board projections,
including compound membership, event removal, custom ordering, calendar/timezone changes, flat
Upcoming row identities, and repeated messaging writes against 5,000 additional tasks.
`ScrollPerformanceUITests` adds dense Upcoming/Completed scrolling and switching measurements,
using 500 future tasks on one date and 500 completed tasks. Device relay-traffic and thermal
acceptance checks remain manual. See [native board performance](../audits/native-board-performance-2026-09-12.md).

`ScrollPerformanceUITests` also verifies that an existing task can be renamed, annotated, and
given a subtask in one editing session, with focus preserved during upward scrolling and moved
to the new subtask as soon as it is added.
It also checks that switching the board behind an open list task keeps the editor and its
unsaved changes available, with all edits saved to the original task.

## Chat Latency Coverage (2026-12-11)

PWA regressions cover live delivery during inbox discovery, retrying an unsuccessful prefetch, and
group messages with one slow relay. Brave tests cover per-addressee signed relay routing and keep
group messages out of direct threads. iOS and macOS UI cases assert that encrypted arrivals reach the conversation timeline with the thread
open, with the app open elsewhere, and after a cold launch. Hermes tests cover replay deduplication and
concurrent recipient delivery with delayed acknowledgements and sender-copy recovery across
restarts. See the
[chat latency audit](../audits/chat-latency-2026-12-11.md) for measurements and remaining device coverage.

## Chat Preview Coverage

The shared Apple `ExpandableChatMessage` view caps long replies at 420 pt on iPhone, iPad and Mac
and 130 pt on Watch. A compact Show more control expands the full message inline and Show less folds
it back up; short replies have no control. iPhone/iPad, Mac and Watch use the same component, and
`ChatRenderUITests` checks that a long formatted iPhone reply expands, folds back up, and leaves the
next short message visible. PWA chat replies use `ExpandableChatMessage`, which keeps the full
message mounted, preserves the reader's scroll position, and leaves approval controls outside the
clipped area. `ExpandableChatMessage.test.tsx` covers short-to-long resizing, inline expansion and
folding, and clickable sibling approvals.

## Definition of Done

A milestone is complete when:

1. All deliverable files exist and pass a consistency review (no broken links, no placeholder sections).
2. All new test files pass `npm test` (or equivalent) with zero failures.
3. `npm run lint` passes with no new errors introduced.
4. A PR is opened against `New_Features_Fixes` with the PR template filled out, including the docs-impact section.
5. At least one reviewer approves the PR before merge.

---

## Out of Scope (This Cycle)

- E2E / browser-level tests (Playwright, Cypress) — planned for a future cycle
- Coverage percentage tooling (c8, nyc) — will be added once domain tests are in place
- CI/CD pipeline changes — separate infrastructure track
- Product feature work — this roadmap is documentation and testing only

---

Encrypted uploads now default to `https://blossom.solife.me`. Web, native, and CLI
regression coverage checks the default, legacy server matching, and whether a later
selection can survive the upgrade logic.

## Feature Backlog

### Originless File Attachment Integration

**Priority:** Medium  
**Blocked by:** Usage allowance availability  
**Source:** 2026-03-14 — reviewed Originless open-source project

Add IPFS-based file attachments to tasks using [Originless](https://github.com/besoeasy/Originless) as the storage backend.

#### Requirements

- **Encryption is mandatory**: Files must be encrypted to the board key client-side *before* upload — same encryption model as task content. The Originless server never sees plaintext.
- Decrypt on download using the board key, client-side.
- Use `documents` field already present in the task payload schema (zero schema changes needed).
- Document shape: `{ url: string, cid: string, filename: string, type: string }`
- Default to public gateway (`https://originless.besoeasy.com`); allow self-hosted URL override in settings.
- Check `/health` endpoint before rendering upload UI.

#### PWA scope
- "Attach file" on task create/edit → upload encrypted file → store document entry → display attachments inline

#### CLI scope
- `taskify attach <taskId> <file> --board <board>` — encrypt + upload + patch task
- `taskify attachments <taskId>` — list attached file URLs

#### Notes
- Self-hosted Originless runs via Docker (`ghcr.io/besoeasy/originless`) — no accounts, no API keys for basic ops
- Pin management (keep forever) requires Daku auth token — optional for initial implementation
- Fits cleanly into existing agent workflow: agent uploads → returns IPFS URL → patches task via normal update flow

## Entry-point organization pass — September 13, 2026

- Extracted PWA `DroppableColumn` into `src/ui/board/` with three interaction tests
  covering drop ordering, multiple selected tasks, plain-text/empty drops, and
  selection/keyboard controls.
- Extracted CLI bot and contact groups into `src/commands/`, preserving registration
  order and global option access. Seven bundled CLI checks cover command discovery,
  arguments/options, and isolated local contact operations across profiles.
- Updated existing contact contract checks to inspect the extracted module.
- Further extraction of task, board, calendar, and wallet orchestration remains
  incremental work; this pass does not change those behaviors.

### Second organization pass

- Moved saved board-print job persistence out of `App.tsx` into
  `src/storage/boardPrintJobs.ts`, preserving its key, defaults, and error handling.
  Four tests cover legacy data, per-board updates, malformed data, and write failures.
- Moved CLI trust, relay, and cache command groups into `src/commands/`.
  Bundled command checks now include these groups and isolated trust/relay
  mutations plus cache status/clearing. No live relay connections are needed.

### Third organization pass

- Extracted appearance effects and their color helpers into `theme/useAppAppearance.ts`.
  Four interaction tests cover font sizing, theme transitions, status-bar color,
  background object-URL lifecycle, and fallback rendering.
- Extracted shell-completion registration into `commands/completions.ts`.
  A bundled CLI regression checks all three shells, environment detection,
  combined fallback output, and invalid-shell errors using an isolated home API.

Native iOS sharing coverage (2026-09-14): contact search includes directories larger than eight entries; encrypted task and event shares round-trip for all group members and retain their group conversation after snapshot restoration.

Native iOS board sharing coverage includes selecting a contact beyond the first six in the share sheet and identifying the original task creator after a different person edits the task.

### Fourth organization pass — September 15, 2026

- Extracted CLI config command registration and the shared connection probe from
  the entry point, preserving command bodies and diagnostic behavior.
- Added isolated command regression coverage for selected-profile mutations,
  secret redaction, invalid input, and missing boards.
- Added four fake-WebSocket checks for success, error, timeout, and constructor
  failure. No real network connections or user configuration are used.

### Fifth through seventh organization passes — September 15, 2026

- Extracted profile command registration, including its piped-input queue, into
  `commands/profile.ts`. Isolated CLI tests cover creation, duplicate rejection,
  switching, renaming, key masking, removal guards, and piped onboarding.
- Extracted CLI CSV helpers into `src/csv.ts` without changing parsing semantics.
  Three tests cover quoting, escaped quotes, blank lines, and missing fields.
- Extracted PWA VAPID decoding and generic promise timeouts. Six tests cover
  URL-safe decoding, bad inputs, absent decoder support, completion/failure timer
  cleanup, and timeout errors. No live push registration is performed.

### Final standalone extraction pass — September 15, 2026

- Completed CLI command-group extraction. The entry point now configures the root
  program, assembles a typed command context, registers groups in the original
  order, and handles parse completion/errors.
- Existing source-contract tests now read command modules. Bundled command and
  local persistence tests remain in place; a full pre/post help-tree comparison
  checks that registration preserves arguments, options, descriptions, and order.
- Extracted the PWA reminder HTTP client with three tests for payload serialization,
  cancellation, missing setup, and HTTP failures.
- PWA stateful task/calendar/relay orchestration remains feature-level refactoring
  work, requiring state-transition coverage before changing its boundaries.

### Native Mac storage regression — September 17, 2026

Nine storage tests now cover unentitled macOS group URL resolution, private-store
save/reload, and migration that preserves existing stores. The App Group path is
selected only after checking the Mac process entitlement. Signed sandbox and
extension integration remain separate release checks.

### Native startup relay pressure — September 23, 2026

Regression coverage now verifies bounded ingress under a stalled consumer, lossless ordered
recovery, cancellation/termination, and shared publication/subscription cooldowns after a
rate-limited closure. The 90 targeted native sync tests pass. Device-specific crash/jetsam
capture and sign-in/relaunch on the affected older iPhone remain necessary to establish the
reported crash cause; these transport regressions do not replace that verification.

### Relay access hardening (September 2026)

- NIP-42: coalesce duplicate challenges in the shared runtime; configure standalone
  CLI publishers; retry auth-blocked SimplePool operations; authenticate NWC using
  its connection key. Native short-lived reads replay only after an AUTH OK.
- NIP-13: cache NIP-11 requirements and mine before signing in PWA/CLI and native
  board, calendar, account, NIP-17, NWC and Watch publishing paths. Keep persisted
  IDs immutable, bound mining duration, and run native work off the UI thread.
- Regressions: shared runtime proof-of-work/cancellation/auth concurrency tests;
  native/Watch signature parity, auth replay gating, relay backpressure and cooldown
  tests. Live strict-relay interoperability and the original device crash remain
  follow-up validation rather than claims established by unit tests.
- Watch gateway reads now use account-bound, expiring, single-use AUTH sessions;
  regression tests cover acknowledgement ordering, account mismatch, and replay.
  Deploy the matching gateway before relying on authenticated upstream reads.
- A Watch configured with a self-hosted task gateway never falls back to Taskify's
  Worker when that gateway fails. Taskify's hosted gateway keeps the compatibility
  fallback only until pre-gateway builds have expired and the Worker bridge is removed.
- PWA NWC sessions are isolated by client identity and reused across RPCs, with
  idle shutdown and explicit cleanup on disconnect; relay metadata is shared.


### iOS task queueing and chat responsiveness (November 2026)

- Task edits and shared-task imports sign and persist their board and task events before relay
  discovery or proof-of-work mining. The sync engine handles proof of work per relay after
  queueing. Pending task stamps still survive an interruption before the durable write.
- Opening an unread conversation reuses the list's message cache. Updating its read marker
  leaves the timeline presentation in cache. Adding a shared task updates the inbox and task
  snapshot together and schedules the assignment reply separately.
- The composer inserts the canonical outgoing bubble before relay discovery and wraps messages
  off the main actor. Sender copies and recipient copies have separate acknowledgements, and
  the durable outbox retains an ordinary event and a separate proof-of-work variant under
  one record. A message stays Sending until a recipient relay accepts a copy. Attachment uploads still happen before their chat bubbles
  appear so a failed upload can be retried from the composer.
- Coverage includes offline outbox persistence, optimistic rumor reconciliation, first-relay
  acceptance, and the iPhone composer with simulated delayed acceptance.


### On-device relay and Hermes follow-up (November 2026)

- The iOS build 202 CPU report matched the archive’s symbols and pointed to repeated relay
  proof-of-work mining. The repair pass schedules a flush only after it changes the outbox.
  Concurrent sends and repair passes share one job for each event, and a single background
  worker runs those jobs.
- Native outbox publication sends the original event to ordinary relays without waiting for
  relay metadata. Relays with a verified floor share a variant at the highest known target.
  Acknowledgements map either wire ID to the same durable entry. A relay’s explicit `pow:`
  refusals are remembered alongside advertised NIP-11 values.
- NIP-17 encrypts one gift wrap per recipient. The local outbox protects its retry signing key
  with the sender’s identity and reuses the same ciphertext for the mined variant. Chat shows
  Sent after the first recipient acceptance while outstanding relay copies remain queued.
- The PWA and CLI share relay-specific delivery for board, task, and calendar writes and
  share messages. Browser callers can continue after their first acknowledgement while the
  durable queue completes the strict-relay copies. The Watch applies the same routing through
  its gateway for independent task writes, chat and the inbox relay preference. Mac uses the
  native iPhone sync engine.
- Regression coverage checks that ordinary relays accept the original before mining, advertised
  and explicit requirements share a variant at the highest confirmed floor, a saved variant
  survives reopening the outbox, and the Watch learns explicit gateway refusals.
- The [Hermes plugin](../../integrations/hermes/README.md) and its regression tests live in the Taskify repo. The plugin retains its own manifest version and standalone ZIP. Plugin tests cover command argument tags, binding actions to encrypted replies, approval, delivery retries, and attachment cleanup.
- iOS shows Approve and Deny beneath the latest Hermes command warning in a known bot DM and reads the expiry from the prompt. The Hermes plugin binds the encrypted reply to the prompt rumor and settles only its original native gateway request. Tests cover encrypted decisions, mismatches, replays, owner identity recovery within a profile, and SDK 0.44.8 and 0.45.2 compatibility.
- Hermes plugin 0.1.4 preserves owner and approval delivery bindings across forced plugin reloads. Family grants use the authenticated conversation, and existing requests and grants need to be recreated. Native slash command modifiers go to Hermes's own approval queue.
- Hermes plugin 0.1.5 adds a `send_attachment` agent tool for generated images and files. It encrypts the file, uploads it to `blossom.solife.me` with standard retention by default (or protected when requested), and sends the kind-15 message in the authenticated conversation. Family uploads require one-time owner approval; friend access remains web-only.


### Independent relay retries

- The PWA and CLI retry each relay's queued writes in order and keep its retry deadline
  separate from other relays. An acknowledgement on one relay is saved while the other
  relays continue. The existing per-relay pacing and rate-limit cooldowns still apply,
  and PoW relays can share a signed variant of the same event.


### Mac board and Chat split view

- The isolated Mac UI test crosses the compact breakpoint in both directions
  and checks that the board, selected conversation, and unsent draft stay open.

### Native local account reset

- The relaunch UI regression covers canceling the reset and confirming it, then verifies that
  first-run onboarding returns with the old task removed and a different Nostr public key.

### Web board task attribution

- Regression tests cover matching a synced task creator to a saved contact, resolving an
  unsaved creator's current public profile, showing contact photos on task cards, and
  falling back to initials or a public-key badge when profile details are unavailable.

### Voice dictation

- PWA, iPhone, and Watch direct-network dictation accumulate recognition windows, finalize only
  once for the completed recording, and keep failed transcripts for Retry. The shared local
  recovery rules are tested in web and native code and only suggest recognizable task-like
  phrases without inventing dates or reminders. The Watch and phone bridge surface service and
  quota errors rather than dropping results silently. Worker tests simulate both Cloudflare
  models, timeouts, malformed replies, and quota accounting. Mac, extension, and CLI voice
  shortcuts use a separate Siri/App Intent path and do not call the Taskify voice Worker.
- Device check still needed. Dictate for two minutes with several pauses, end on a new task
  and tap Stop immediately. Check the opening and closing tasks in the preview. Retry an
  interrupted extraction and confirm that only the selected cards are saved. Production Worker
  deployment and authenticated real-device model calls also need verification.

### iOS background saves

- Store tests probe the former file lock during a transaction and race independent writers
  against one revision. The app, widget and intents coordinate on the same parent directory.
- On a device, background Taskify while chat is syncing, complete a task in the widget,
  then reopen the app. Verify both changes persist and check for new `0xdead10cc` reports.

### Cross-client interoperability

- Automated checks cover iOS and PWA encrypted task fixtures in the extension, legacy creation dates, signed profile metadata preservation, selected-board replay, sender filtering, chat drafts and encrypted upload failures.
- For a device check, edit a profile with a custom field in the PWA and reload it on Mac. Re-sync one of two shared boards, then check the other board for missing edits. Try one trusted and one untrusted sender with the filter enabled. Verify the Mac call accent and paste a file into a long draft on a touch device.

### One-to-one voice calls

- Automated checks cover the signed push inbox requirement, blocked and forged invitations, bot grants, call acceptance, decline, cancellation and microphone access.
- On two devices, check iOS, Mac and web interoperability with an open voice relay. Verify real audio in both directions, mute, hangup and TURN-only calling. Remove the recipient's push relay and verify the phone disappears after inbox discovery refreshes.

- Background coverage includes one-use wake tickets, pending-call cancellation, VoIP topic and expiry, web payloads and signed session binding. On physical iPhones test lock-screen answer, app switching, mute, Bluetooth, call interruption, cancellation and account changes against both deployed daemons. Test background Mac and Web Push separately with no other listener for the account.
