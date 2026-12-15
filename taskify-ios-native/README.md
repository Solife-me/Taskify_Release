# Taskify Native iOS

This is the clean native SwiftUI replacement for the current `taskify-ios/` WebView release app. The PWA is the behavior and visual reference. The WebView app remains untouched until the native parity gates are complete.

The iOS app no longer includes the Cashu wallet, payment services, or wallet recovery.
Existing native wallet storage is left in place. The PWA handles recovery for data
already available to it, including compatible backups.

## Native iPadOS layout

The native app and its iOS extensions now target both iPhone and iPad. They share
feature implementations, persistence, sync, and messaging services.
iPad supports every orientation and resizable windows. Its adaptive navigation rail mirrors the
PWA desktop shell: app pages stay at the top, the user's boards remain directly reachable below,
and board creation lives beside that list. The rail collapses for narrow split-screen and Stage
Manager windows. iPhone keeps the existing tab-bar layout.
Boards fit readable columns to the window and cap the floating entry controls.
Wide Chat windows show the conversation list beside the selected conversation;
wide Upcoming calendar windows show the selected day's agenda beside the calendar.
Settings keeps its content centered at a readable width.
Onboarding uses a centered panel capped at 540 points in wide windows, with its
welcome title and actions grouped together. All onboarding steps scroll when the
keyboard or accessibility text needs more space; compact windows keep the phone layout.

Compact windows use stacked navigation. Multiple independent app windows remain
disabled, consistent with the existing single-scene model. Physical iPad checks
for camera/scanning, Photos/Files, share extension, notifications,
keyboard/trackpad and live account sync remain part of release QA.

Validation on an iPad Pro 11-inch simulator: the Local build and the iPad UI
checks in `ChatComposerUITests` pass, including side-by-side conversation access,
draft retention across rotation, and launching Boards, Upcoming, Chat, and
Settings. Calendar/agenda layout was also visually inspected. The existing chat keyboard-dismissal
and draft-retention UI test also passes on an iPhone 18 Pro simulator. These are layout
checks with synthetic data, not live service parity tests. The unsigned simulator
build reports Keychain error -34018 when Taskify attempts identity storage.
Account validation requires a build with the proper signing entitlements.

Run the iPad checks with an available iPad simulator destination:

```sh
xcodebuild -project TaskifyNative.xcodeproj -scheme TaskifyNative \
  -configuration Local -destination 'platform=iOS Simulator,name=Taskify iPad QA' \
  CODE_SIGNING_ALLOWED=NO \
  -only-testing:TaskifyNativeUITests/ChatComposerUITests/testIPadMainScreenLayouts \
  -only-testing:TaskifyNativeUITests/ChatComposerUITests/testIPadConversationStaysBesideListAndPreservesDraftOnRotation test
```

## Current runnable slice

- Native SwiftUI shell matching the PWA's dark glass appearance
- Boards, Upcoming, Chat, and Settings navigation with native Liquid Glass tab and floating controls on iOS 26+
- Weekly board columns that open on today, with a shared floating Liquid Glass quick-entry control where Return adds continuously and Plus adds then dismisses the keyboard
- List-board creation, custom list columns, focus-aware quick task entry, free multi-column flick navigation, and proximity-accelerated edge scrolling while dragging tasks
- Advanced list management with synced rename/reorder controls and guarded deletion that can preserve tasks by moving them to a neighboring list
- Long-press task dragging and insertion feedback across weekly days and list columns, including synced reordering and cross-child movement within compound boards
- Drag the handles in Settings → Boards & Lists to change the board switcher order on this device. With VoiceOver, swipe up or down on a handle to adjust the board's position.
- In Settings → Boards, tap Archived to show archived boards and their Restore controls. The list starts collapsed.
- In the Bible Reading Tracker, expand a book and tap **Mark all as read** to fill its chapter grid. Use **Complete Book** to move it to the completed list.
- Tap a passage in Scripture Memory to paste or edit its verse text. A review card with saved text shows the task title. Open the task to read the passage. Clearing the text restores the usual card details.
- Immediate task completion with native success haptics and concurrent PWA-style checkmarks flying to the completed control
- Local task completion and PWA-style recurring deletion choices, with synced durable series
  cutoffs that prevent deleted future task/event occurrences from reappearing after relay replay
  (never for Scripture Memory reviews, whose series its settings run; see `docs/reference/app-state-sync.md`)
- Rich native task editing for title, notes, priority, due date/time, list placement, and subtasks, with PWA-familiar interactive inline checklists on task cards
- In the task editor, Add subtask opens the keyboard in the new row. Scroll up to reach more fields while typing. Opening the date or time controls dismisses the keyboard.
- Existing tasks open in a full-screen editor with the app’s selected background. The draft stays available if the board behind it changes. Use Save or Cancel to close the editor.
- Moving tasks between boards from the task editor's Board picker or the selection bar's Move, including list → week board (the task lands on the chosen day, or its date, in the current week); Copy Task (card menu or editor) puts the task on the clipboard in the PWA's JSON, and pasting that into any board's New Task field on either client recreates it (`TaskClipboard` in TaskifyCore)
- Markdown task notes (`TaskNoteMarkdown` in TaskifyCore, mirrored by the PWA's `noteMarkdown.ts`): tapping a card's note opens a viewer with tickable checklist items; Edit, or tapping the notes in the task editor, opens a Markdown editor with a formatting bar, Write/Preview, list continuation on Return, and conversion of the checklist into subtasks
- PWA-style completed-task presentation preferences, including a board-scoped newest-first Completed timeline with explicit restore/delete actions, optional in-list completed tasks, optional hiding of finished subtasks, and synced per-board Clear completed controls
- PWA-style per-weekday startup-board routing with a safe first-visible fallback and automatic cleanup when a destination is archived or deleted
- PWA-style board-scoped Upcoming timelines for week, list, and compound boards, with future tasks and Taskify events grouped by day and multi-day all-day events repeated across each future date
- PWA-compatible Saturday, Sunday, or Monday week starts across board ordering, quick-add dates, task moves, and current-week visibility, with later tasks kept in Upcoming until their week is active even when legacy payloads lack `hiddenUntilISO`
- PWA-compatible recurrence presets, custom intervals/weekdays, optional end dates, next-instance generation on completion, and series/date deduplication that prevents an incomplete legacy copy from reviving a completed occurrence
- Multiple relative reminders, exact custom reminder times, local Apple notification scheduling,
  and expanded task actions for background completion or a device-local one-hour snooze
- PWA-familiar Upcoming list/calendar views with one-tap switching, native monthly task-day dots, search, add flow, persisted sorting, board grouping, and board filters
- Opt-in Apple Calendar integration in both Upcoming views with native full-access permission handling, event-day dots, dated list sections, calendar colors, search, and live EventKit refreshes
- Taskify event scheduling compatible with the PWA, including per-event time zones, reminder metadata and local notifications, native event cards inside week/list/compound board columns, mixed task-and-event bulk selection/move/delete, board/list placement with replay-safe cross-board moves, contact-based attendee selection, stable per-attendee invite tokens, encrypted outbound invitations, authenticated organizer-side RSVP summaries with latest-response reconciliation, and lossless recurrence/series preservation across native edits
- Native recurring Taskify events with PWA-compatible deterministic instance IDs, bounded rolling future windows, DST-safe generation, repeat presets/end dates, scoped single/future deletion, and logical-ID deduplication for newly published or previously saved events
- Independently selectable Apple Reminders integration in both Upcoming views with due-day dots, dated list sections, list colors, priority/notes display, search, and completion writes back to Apple Reminders
- Per-item local alerts for Apple Calendar events and Apple Reminders, with persisted lead-time selections that survive calendar navigation and omit deleted events or completed reminders
- Voice task creation with notes, recurrence, multiple reminders, and named board/list routing on iPhone and Watch, including independent Watch saves
- iPhone voice capture starts when the sheet opens after permission is granted. Recognition continues across pauses and automatic speech segments. Stop allows up to two seconds for the last words, then uses the best available transcript. Approval uses the same cards and task-building code as saved tasks, with final dates resolved before review; saving uses those cached values. Failed extraction/finalization can be retried without recording again.
- If AI returns no tasks or extraction is unavailable, the phone can suggest tasks from explicit spoken requests and chores. These suggestions also work for recordings over the Worker’s five-minute daily budget or 8,000-character input limit. Review them before saving. They do not schedule spoken dates or reminders. Copy transcript retains the original wording outside the sheet.
- PWA-familiar Add Board flow directly from the board selector, with weekly/list/compound creation, paste-or-scan joining, selection, synced rename, local archive/restore, and guarded deletion with task and compound-reference cleanup
- Native compound-board creation and management with ordered child list boards, aggregated task columns, optional child-board labels, and PWA-compatible linked-board sync
- Atomic JSON persistence in Application Support
- Keychain-backed Nostr identity creation and nsec import
- Embedded independent watchOS companion with explicit reachable-only account provisioning,
  passcode-required device-only Keychain protection, a protected bounded task cache, and native
  Today, Upcoming, and Boards browsing. Watch task creation, Taskify Dictation, completion, and
  relay refresh work over the Watch's own Wi-Fi or cellular connection. Because general-purpose
  relay WebSockets are not a supported watchOS data path, the Watch signs and encrypts
  task events locally and an authenticated HTTPS bridge only forwards the opaque Nostr events to
  the configured relays. The same bridge delivers NIP-17 chat gift wraps to each recipient's
  kind-10050 inbox relays, with NIP-42 relay authorization, normalization-tolerant relay
  acknowledgements, bounded relay discovery that falls back to the account's relays (like the
  iPhone) rather than staying queued, recorded submit failures surfaced on failed bubbles, and a
  foreground-rearming durable outbox. Watch chat bubbles render the same shared NostrChatMarkdown
  model as the iPhone (headings, lists, quotes, code blocks, thematic breaks, and inline
  bold/italic/strikethrough/code/links), on a compressed watchOS type ramp and without the
  phone's tap-to-copy affordance because watchOS has no pasteboard API. The paired-iPhone path remains the preferred fast path and an idempotent,
  protected 30-day command queue reconciles direct changes with local iPhone state later.
- Review-before-apply PWA account bootstrap and ongoing native board-index publishing through signed kind-30078 Nostr backups, using interoperable NIP-44 v2 encryption, bounded multi-relay discovery, fetch-before-patch conflict protection, offline outbox delivery, and lossless wallet/PWA-only/future-field preservation
- PWA-compatible deterministic board keys, AES-256-GCM task payloads, and signed Nostr events
- Lossless preservation of assignments, bounties, inbox metadata, streaks, scripture state, and future encrypted PWA task fields across native edits, moves, completion, persistence, and relay merges
- Shared-board join flow, default relay subscriptions, configuration-aware replay coalescing, EOSE startup batching, and clock-based merges
- Encrypted PWA-compatible list-board metadata sync, including conversion of joined boards to their remote type and columns
- Disk-backed offline publish outbox with per-relay acknowledgements, latest-version coalescing, fresh-first/starvation-safe scheduling, four-event acknowledgement windows, adaptive NIP-01 rate-limit backoff, acknowledgement-timeout recovery, and a seven-day retry window for lagging replicas after another relay safely accepts the change; never-published changes are retained without an age limit
- Aggregate Nostr health reporting with per-relay status, queued-change visibility, and manual/foreground retry
- iOS background app refresh with an immediate background handoff, atomic persistence, bounded relay listening, durable-outbox delivery, automatic rescheduling, and expiration-safe completion
- Native NIP-17 shared-task and assignment inbox with encrypted gift-wrap verification, multi-relay deduplication, review-before-add, persisted delivery state, rich task-field import, and queued Accept/Decline/Maybe responses wrapped so PWA chat cannot misclassify them as eCash
- Task and event share sheets list all saved contacts without an eight-contact limit, search contacts and active group chats, and deliver shared items into the selected encrypted conversation. Assignments target individual contacts. Sharing an owned event adds recipients as attendees and persists RSVP tokens; forwarding an imported event retains its invitation.
- Boards sent to a contact or group appear as named board cards in the conversation. Recipients can add the board from the card.
- Native outbound task/contact/board/calendar sharing and assignments with npub/hex validation, kind-10050 inbox routing with compatibility fallbacks, independent recipient and sender gift wraps, persisted recent recipients, durable encrypted delivery, PWA-readable assignment messages, assignee-state badges, and authenticated response updates on the source task
- Native Nostr contact directory with encrypted PWA-compatible NIP-51 private-list sync, signed kind-0 profile names/photos, automatic inbox-relay discovery, add/edit/delete controls, and contact selection for task shares and assignments
- Native one-to-one Nostr Chat with PWA-compatible kind-14 NIP-17 text messages, separate recipient/self gift wraps sharing a canonical rumor ID, delivery to usable kind-10050 relays with fallback delivery when no usable list is resolved, a signed native kind-10050 preference publisher, a durable offline outbox, 30-day inbox recovery, multi-relay deduplication, persisted conversation history, unread state, contact-based compose, tappable contact headers, shared Photos/Files/Links contact tabs with photo URLs excluded from Links and non-photo attachments in Files, Markdown-formatted encrypted message bubbles, and tap-to-copy inline or fenced code
- Privacy-isolated NIP-17 relay sessions that may connect to recipient relays for outbound publishing but send the user's `#p` inbox subscription only to the user's own advertised inbox relays
- Opt-in native DM push through `push.solife.me`: NIP-98-authenticated APNs token registration, automatic signed kind-10050 inbox updates, NIP-42 relay authentication, opaque short-lived preview URLs, on-device NIP-17 decryption, rich message/activity previews with an inline Reply action that sends from the expanded notification without opening the app, and verified redeemed-amount payment notifications with separate message/payment/both controls
- Interoperable Chat replies and emoji reactions with canonical rumor references, PWA-style kind-7 reaction rumors, long-press actions, quoted reply previews, optimistic offline delivery, replacement/removal ordering, and out-of-order reaction recovery
- PWA-compatible encrypted group conversations with deterministic member-derived threads, synced group names, participant details, media/file/link tabs, encrypted photo/document attachments, newest-message opening, global individual-message results, and searchable conversation history with stable result navigation
- PWA-familiar Chat organization and presentation with a separate unknown-sender inbox, add/block safety actions, native archive/delete gestures, replay-safe local deletion, configurable local history retention and clearing, group mute/leave/rejoin controls, day and sender message grouping, compact link cards, and Liquid Glass composer/search controls
- Per-board Nostr relay management with ws/wss validation, normalization, default restoration, immediate connection reconfiguration, share-metadata publishing, and queued-event retargeting
- PWA-compatible task image/document metadata sync that survives native edits and recurrence
- Native decryption and display of current and legacy PWA encrypted attachments, with image zoom, Quick Look document viewing, and a persistent size-bounded disk cache of decrypted chat attachments so previously viewed images and files redisplay instantly
- Messages-style chat attachments and audio messages on iPhone, Mac and Watch: photos render as the bubble itself, a sender's back-to-back photos collapse into a fanned stack that opens a grid, files and audio sit in the thread as cards, and every attachment can be saved or shared from its long-press (Mac: context) menu, with photos also saved to Photos. Audio messages are recorded from the waveform button in the message field (hold to record and send with the keyboard closed, tap to record with it open), reviewed with play, "+ time" to record more, and send, and play back on a compact card with skip buttons and a scrubbable progress bar
- PWA-familiar stacked image and document previews with media overflow labels, retry states, and readable file metadata
- Behavior-preserving performance hardening for startup, populated boards, Upcoming filters, long Chat histories and attachment previews, with an interactive first-frame handoff, visible-board-only task grouping, single-pass task/count indexing, off-main relay merges and Watch projections, staggered relay and contact recovery, off-main media and NIP-17 replay decryption, deduplicated inbox batching, cached model projections, bounded media caches, and deterministic populated-screen UI regressions
- Native Photos and Files attachment controls with PWA-compatible AES-GCM encryption, remote-first Originless uploads, and task-level removal
- Cached native rich link cards generated from URLs in task titles and notes, with duplicate inline URLs suppressed in task-card presentation
- Native live-board and independent template sharing with PWA-compatible QR payloads, board-ID copy, the iOS share sheet, camera scanning, review-before-join, automatic board-name/relay import, and complete task plus Taskify-event template snapshots
- Shared-board task cards show the creator's Nostr profile photo, falling back to initials from their profile or saved nickname. The task editor shows the creator's name. iOS recognizes boards shared or joined locally and existing boards with another contributor.
- The board share sheet can search the full synced Nostr contact directory or send to a pasted npub or public key.
- Core unit and interoperability tests for state, persistence, list movement, recurrence, reminder timing, PWA task/attachment/account-backup/share-envelope cryptography fixtures, NIP-17 gift wraps, signing, merge clocks, and outbox behavior

Native and PWA clients can exchange encrypted one-to-one/group messages, attachments, replies, and reactions as well as task shares and assignments, including Accept/Decline/Maybe status updates on the originating task, and both clients share the same encrypted private Nostr contact list. The current calendar slice reads calendars already available through Apple EventKit; PWA-managed Google account connection remains future work. Board and task relay sync has been manually confirmed in both directions between the native app and PWA. Compound boards retain their PWA child-board references and ordering, including hidden linked-board placeholders that continue syncing without cluttering the visible board picker. Synced PWA attachments are readable on iOS, native additions/removals use the PWA's encrypted remote attachment contract and configurable encrypted file server, and template shares publish a separate board, task, and Taskify-event snapshot that does not follow later live-board changes.

## Open and build

1. Open `TaskifyNative.xcodeproj` in Xcode 27 beta or newer.
2. Select the `TaskifyNative` scheme.
3. Run on an iOS 17.5 or newer simulator/device.

### Start over on an iPhone or iPad

In **Settings → Account & Data**, choose **Delete Local Account and Data** and confirm.
Swipe Taskify away in the app switcher, then reopen it. Before starting sync or loading the
workspace, Taskify clears this device’s Nostr identity, workspace, preferences, attachments,
and scheduled alerts. The app then opens **Welcome to Taskify** with a fresh identity.
Back up your Nostr key and any unsynced data before confirming. Existing copies on
Nostr relays, exported backups, and other devices such as Apple Watch are separate.

The `TaskifyWatch` watchOS 10 target is embedded in the iPhone app. To provision it, install the
companion build on a paired, passcode-protected Watch, open Taskify on the Watch, then open Taskify
on the iPhone when prompted. The app automatically
opens **Settings → Nostr & Sync → Apple Watch** for **Enable Watch sync**. The raw
Nostr key is sent only through an immediate paired-device message and stored with
`kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`; it is not put in the task cache, transfer queue,
backup, iCloud Keychain, logs, or UI. Wallet seeds, Cashu proofs, and tokens are never transferred.
After provisioning, the Watch can create and complete tasks and refresh already-authorized boards
without a reachable iPhone. Task plaintext, the account private key, board sync identifiers, board
signing material, and board encryption keys stay on the Watch. The HTTPS bridge receives the
account public key used for request authentication, configured relay URLs, signed event metadata,
and encrypted event content—the same public/opaque envelope delivered to Nostr relays. New board
membership or changed relay configuration still comes from the iPhone's protected snapshot during
a later companion sync.

The migration bundle identifier is `solife.me.Taskify.Native`, which allows the native build to coexist with the release WebView app during parity testing.

The native target includes an App Store-ready app-icon catalog based on the release app's Taskify artwork.

DM push requires the Push Notifications capability on the `solife.me.Taskify.Native` App ID and
signing profile. The Notification Service Extension App ID (`solife.me.Taskify.Native.NotificationService`)
also requires App Groups and shared Keychain access. Install the StartOS package from `taskify-push-relay/`, configure its APNs Team ID,
Key ID, and `.p8` provider key, expose its interface as `https://push.solife.me` /
`wss://push.solife.me`, then enable the desired categories under Taskify Settings (first-run
onboarding's "Enable notifications" also opts in with the default categories). Message and
activity previews are decrypted in the extension without opening the app. The extension does not
use Apple's managed Notification Filtering entitlement, so it cannot hide a notification: payments,
categories the user did not select, blocked senders, muted or left group conversations, and events
it cannot fetch or decrypt keep the generic `New Message` alert. Payment redemption is a best-effort background operation and completes on the
next app run if iOS withholds background time.

The native target and its Swift package tests are validated with Xcode 27 beta, the iOS 27 SDK, and an iOS 26.4 simulator runtime.

## Watch background chat refresh

Direct Watch APNs wakes and SwiftUI `.appRefresh` fallback tasks share an inbox-only path.
It stops starting network work after an 18-second monotonic budget, caps each request at
eight seconds with cancellation, requests 20 envelopes per page, and saves each background
page immediately. At most ten pages run per wake; the saved cursor resumes unfinished work
on the next wake or foreground refresh. The remaining notification window is reserved for
bounded decryption, protected-file writes, and completion. Foreground refresh retains larger
batches, but saves fetched pages when a later request fails. Chat catch-up runs alongside,
rather than behind, task-board sync.

The fallback requests a refresh about 30 minutes later and re-arms after delivery. This is
an opportunity, not a polling guarantee: watchOS controls delivery and budgets, including
complication eligibility. Background inbox refresh does not start enrollment, phone-directory
requests, or outbox retries. Passcode-required device-only Keychain storage and complete file
protection remain unchanged. Unreadable caches are not treated as empty, and failed page
writes roll back the in-memory cursor so messages can be retried after unlocking.

In Console, filter subsystem `solife.me.Taskify.Native.watchkitapp` and category
`ChatBackgroundSync` for wake start/completion, busy/key-unavailable deferrals, timeout,
storage/transport failures, and scheduling/registration failures. Logs contain no message
content, sender IDs, keys, tokens, URLs, or raw server errors. A missing wake-start entry
does not by itself prove why watchOS withheld execution.

Chat complications (Messages, Conversation, New Message) read a small snapshot in App Group
defaults, because a locked Watch cannot read the complete-protection chat store. It holds
conversation names and unread counts only: never message text, and never the name of a message
request. Tapping a complication opens a `taskify-watch://chat` link, which only navigates. The
Watch's App Shortcuts (Open Messages, New Message, Open Conversation) use the same routes and
offer the conversations in that snapshot. Send Message runs without opening the app, always asks
for confirmation, and refuses message requests; it waits up to 12 seconds for relay acknowledgement
and only then says the message was sent, otherwise it stays in the durable outbox. watchOS has no
configuration screen for complications, so the Conversation choices in the face editor are the
provider's `recommendations()`.

#### Siri reminders (iPhone, Mac, Watch)

“Siri, in Taskify remind me to take out the trash tomorrow at 1pm” adds a task due tomorrow at
1:00 PM with a reminder at its due time, without opening the app. The phrases are the same on all
three clients (`TaskifyShortcuts`, and `TaskifyWatchShortcuts` on the Watch); “Remind me in
Taskify” asks what and when instead. `TaskifyReminderPhraseParser` (TaskifyWatchShared) splits the
sentence: `NSDataDetector` for calendar words, plus relative offsets (“in 20 minutes”) and a bare
hour (“at 5” is the next 5 o'clock). A day without a time reminds at the task's reminder time, 9:00
AM. Siri asks again for a missing subject or time and refuses a time already past. On the iPhone
and Mac the intent saves through `TaskifyExternalActions.addTask` and schedules the notification
itself (`TaskNotificationCoordinator.scheduleReminders`, same identifiers as the app's full
reschedule), so it fires even if the app isn't opened first. The Watch sends it as a one-task
dictation: through the iPhone, which schedules it, or straight to the relays when the iPhone is out
of reach (the reminder then fires once the iPhone syncs). On iOS 27 and macOS 27, Siri's
conversational route uses the reminders App Schema (`TaskifyCreateReminderIntent`), which keeps
the time and sets the same reminder. The Watch task editor sets reminders too, with the iPhone's
presets; an edit from an older Watch build carries none and leaves the iPhone's alone.

Physical-device acceptance checks (not established by simulator/unit tests):

1. Provision and open chat once, then background the app on an unlocked, worn Watch.
   Send a message, confirm a background completion log, and reopen without network to verify
   the message is already cached. Repeat with iPhone off and Watch Wi-Fi/cellular available.
2. Lock/remove the Watch, send messages, then unlock/reopen. Verify protected-data deferral
   and catch-up without losing previously cached messages or pending sends.
3. Delay/disconnect the network mid-refresh. Verify completed pages survive relaunch and
   catch-up neither skips nor duplicates messages.
4. With an active complication and Background App Refresh enabled, verify an eligible
   scheduled refresh updates the cache without replaying message alerts. Repeat with refresh
   disabled/Low Power Mode and confirm foreground catch-up remains usable.

Run deterministic transport/cache regression tests with:

```sh
xcrun swift test --package-path taskify-ios-native --build-system native \
  --scratch-path /tmp/taskify-native-swiftpm-native --filter TaskifyWatchChatRuntimeTests
```

## Relay pressure during sign-in and recovery

Native relay ingress keeps at most 64 decoded messages per connection plus the current
message waiting for capacity. When that queue fills, socket reads pause until the sync
consumer catches up. Events remain ordered and are not evicted to enforce the bound.
This reduces memory pressure during account history replay on older devices; it does not
bound the size of the account snapshot or prove the cause of a particular device crash.

A `rate-limited:` subscription closure now starts the same per-relay cooldown used for
rejected publications. Queued publications pause, subscription retries wait for the cooldown,
and retries recheck the deadline before sending. Other relays retain their independent pace.
The existing exponential retry and repeated-closure escalation remain in effect.

A relay can enforce proof of work in a write policy without advertising `min_pow_difficulty`
in its NIP-11 document. The sync engine reads the difficulty named in the relay's `pow:` refusal,
mines the queued change to that floor, and remembers it for a week so later events are prepared
correctly. Chat gift wraps are routed independently: ordinary relays receive their durable copy
immediately, while advertised or learned PoW relays receive a separately wrapped and mined copy.
Taskify does not invent a relay-specific floor when neither NIP-11 nor an explicit refusal reports
one; the November 14, 2026 audit found that nos.lol was accepting stored traffic without NIP-13.

`RelayRetryBackoffTests` covers a stalled consumer, ordered recovery, cancellation, and
termination. `RelayOutboxLatencyTests` covers the rate-limited subscription/publish pause
and subsequent recovery without duplicate publication. For a crash after sign-in, capture
the affected phone's crash or jetsam report and verify sign-in/relaunch with the same account
on that device; simulated transport tests cannot establish its specific termination cause.

## Validate

The Watch caches parsed Markdown by exact text and reuses chat/task indexes until their source
data changes. Pending completions, delivery expiry, midnight, and timezone changes remain live.
Verified received-photo thumbnails are encrypted on disk in a bounded 16 MB / 64-image cache;
legacy attachments without a content hash are not cached. Backgrounding drops decoded images
and Markdown from memory, while deleting chats, blocking a sender, clearing chat data, or replacing
the account clears received-photo and Markdown caches. Profile thumbnails remain available offline
and are conditionally revalidated with ETag/Last-Modified on foreground (with a five-minute check
interval within a session), replacing the former seven-day wait for same-URL photo updates.

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
  xcrun swift test --package-path taskify-ios-native \
  --build-system native \
  --scratch-path /tmp/taskify-native-swiftpm-native

DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
  xcodebuild -project taskify-ios-native/TaskifyNative.xcodeproj \
  -scheme TaskifyNative \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/taskify-native-derived \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Board projections use `TaskifyCore.SnapshotLookupCache`. Task, board, event, contact, and messaging
changes invalidate their dependent caches; chat read receipts and board selection preserve task
indexes and board projections. Upcoming uses individual lazy timeline rows, including within a
single crowded date. Calendar and date changes refresh date-sensitive projections on their next
read, and task visibility keeps its existing minute boundary. See the
[board performance implementation and validation](../docs/audits/native-board-performance-2026-09-12.md).

Idle chat checks in `ScrollPerformanceUITests` measure CPU and memory for 30 seconds each on
the populated inbox and conversation, then verify navigation/search still respond. Relay retries
back off until an actual response, and rejected subscriptions retry independently so healthy
histories are not replayed. Unchanged read/delivery updates do not invalidate the app snapshot;
chat projections are cached per snapshot and Watch projections are built after debouncing.
These simulator checks do not establish device temperature or long-session stability: validate
on iPhone by leaving Chat open for at least 20 minutes with no new messages, then repeat while
a configured relay is unavailable or rejecting a subscription.

A September 3, 2026 Solife device capture found bulk task publication competing with Chat:
date formatting plus task encryption/signing occupied the main thread, and per-task outbox
saves caused an iOS excessive-writes report (4,295 MB in 341 seconds). Task publication now
prepares ordered batches off the main thread, reuses locked ISO-8601 formatters, and durably
enqueues each batch with one outbox save before independent relay delivery. Backgrounding
waits for pending task preparation before flushing. `CryptoSyncTests` checks concurrent date
wire-format compatibility and durable reload of a 102-event batch, including a deletion.
The fixed build passed 69 targeted core tests and a temporary physical-device conversation
check: 0.081 seconds of CPU during a 30-second idle measurement, stable memory (about 120 MB),
and a successful scroll afterward. A separate two-minute chat-list capture used 0.80 seconds
of CPU with no additional disk writes. These are short follow-up checks, not a controlled
replay of the original task backlog or a long thermal soak.

For paired iPhone/Watch profiling, use the `Local` configuration with normal signing on both
simulators. `CODE_SIGNING_ALLOWED=NO` is suitable for a compile check, but it omits the simulated
Keychain entitlements needed to initialize the account and exercise configured Watch sync.
Install and authorize the Watch app through the phone's Watch setup, then set
`TASKIFY_INITIAL_TAB=chat` in each app's debug launch environment to open both on Chat. Include
an open Watch conversation in the idle check (`TASKIFY_INITIAL_CONVERSATION=<conversation ID>`
on Watch). `TASKIFY_UI_TEST_ONBOARDING=skip` suppresses the Watch's notification permission
request during that diagnostic; it does not grant access. Unchanged read positions and equivalent phone
projections must not advance the Watch cache timestamp, and phone replies to read updates
must not build or send another snapshot.

Incoming DMs are forwarded before the relay's history-complete signal and decrypted in groups
of at most eight, with live arrivals prioritized over recovery. Saved ordinary messages skip
repeat decryption. Relay event
streams retain arrivals while consumers are busy, and outgoing publish pacing never blocks
the relay listener. Push wakes refresh only inbox subscriptions on healthy sockets, repairing
failed sockets individually. `NIP17InboxLatencyTests` covers delayed/missing history completion,
slow consumers, replay deduplication, and live arrivals during recovery. Verify delivery on
iPhone both with a conversation already open and after resuming from the background.

Inbox refresh/reconnect cursors retain a two-day overlap plus clock slack: NIP-17 deliberately
backdates new gift wraps, so using only the newest envelope minus one minute can exclude live
messages. The overlap is deduplicated before decryption, rather than narrowing away valid arrivals.
`RelayOutboxLatencyTests` checks 100 messages replayed across three relays, a newly sent backdated
message, and future-dated envelopes. Conversation rows keep their divider and bubble in one stable
container, and superseded automatic scroll tasks are cancelled. The 100-message UI regression
uses current timestamps, injects encrypted plain-text arrivals in triplicate, measures 30 seconds
of idle CPU/memory, and verifies search still responds. Set `TASKIFY_UI_TEST_CHAT_COUNT=100` and
`TASKIFY_UI_TEST_CHAT_ARRIVALS=1` alongside `TASKIFY_UI_TEST_CHAT_FIXTURE=1` to run this fixture;
fixture mode skips contact/account discovery and relay startup so remote data cannot replace it.

Watch chat saves the encrypted outbox and displays the queued bubble before discovery or
delivery, without decrypting its own newly constructed sender copy. Retries start immediately
when due and share one coordinator flush. Successful relay lookups are cached for six hours
from the lookup time, rather than the age of the published preference; failed lookups do not
erase an existing signed preference. DM submissions opt into the gateway's first-acceptance
response while retaining pending replicas for retry. The relay no longer waits a fixed 150 ms
before each remote publish.

`TaskifyWatchChatRuntimeTests` exercises the production store and HTTPS client with a controlled
URL session: durable enqueue before networking, coalesced retries with immutable event IDs,
pending replica retention, and cancellation when clearing the account. HTTPS lookup tests cover
authenticated public-only requests, signature/author/kind validation, completion evidence, cold
sends, routing-cache reuse across sends, and gateway failure. Routing-cache tests
cover lookup freshness, seed replacement, unusable results, and bounded storage. The independent
Watch voice client is also checked against a controlled HTTP transport: signed Cloudflare Worker
extraction and finalization, quota versus service failures, malformed or incomplete model replies,
and recovery suggestions that never invent dates or save the raw transcript as a task.

Voice dictation is available in the PWA, iPhone app, and Apple Watch. The cloud endpoints accept
only Cloudflare Workers AI models (Gemma 4 as primary and Llama 3.3 Fast as fallback). Recognition
runs on-device for the PWA, iPhone, and Watch's direct network path, and the transcript is sent
for interpretation only after recording is stopped. A review failure retains the transcript for
Retry on the PWA and iPhone. The Watch's independent preview and the phone bridge also reject
malformed model replies. When extraction succeeds but finds no tasks, recognizable task-like
phrases can be offered as an explicitly labeled, undated on-device preview for review; the raw
transcript is never saved as a task. Native Mac, browser extension, and CLI voice entry points
use Siri/App Intents rather than these cloud endpoints.

Recipient discovery now uses NIP-98-authenticated HTTPS at
`/v1/watch/inbox-preference/query`, replacing direct Watch relay WebSockets. The request contains
one recipient public key and the bounded discovery-relay list. The gateway returns signed events
and completed-relay evidence; the Watch validates signatures, selects the newest preference,
and applies its own routing policy. Failed requests remain incomplete, and usable cached signed
preferences survive lookup failure. No contact-directory scan or gateway preference cache is
introduced. The gateway can observe lookup metadata, a tradeoff approved on 2026-09-02; message
encryption and signing remain on the Watch. Deploy the updated relay before the Watch build.

Physical Watch validation remains required. HTTPS is a supported watchOS networking path; see
[Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos).
Measure queued-bubble and first-recipient-acceptance times separately on paired Bluetooth,
Wi-Fi without the phone, and cellular, including a slow secondary relay.

## Nostr sync audit

The September 3, 2026 [pipeline audit](../docs/audits/nostr-sync-audit-2026-09-03.md) covers native,
Watch, shared web runtime, and gateway behavior, including fixes, tests, and remaining limits.
Taskify deliberately retains fallback DM delivery for recipients without a published inbox list,
as requested by the user. The phone also listens on configured app relays while its own list is
unavailable. Usable signed lists take precedence; the Watch's bounded degraded fallback policy
remains enabled. This compatibility behavior differs from strict NIP-17 routing.

Relay rejection never automatically suppresses an entire event kind or declares its queued
changes sent. The acceptance boolean controls delivery. Verified partial board history flushes
within 200 ms and before reconnect cleanup; incomplete history does not advance resume cursors.
Repeated copies avoid decryption, and malformed frames do not tear down healthy sockets.
Bulk task clocks advance per record instead of adding a second for each unrelated task.

The [Solife performance audit](../docs/audits/solife-performance-audit-2026-09-03.md) records physical-device
CPU, memory, thermal-state and hang measurements across navigation. Upcoming's calendar event
date parser now reuses synchronized formatters after repeated formatter construction appeared
in the device CPU stacks.

## Encrypted account backup

Changing App Relays starts backup publication immediately to the updated list. When available,
the app uses the last verified encrypted backup as its starting point. The previous list remains
available for lookup while the edit is pending. Local relay, board visibility, board relay, and
synced preference edits survive a restart while awaiting a matching verified backup.

An account backup can remove a visible board through a deletion marker or an explicit newer
archive. An omitted board or a hidden copy created for a compound board leaves local membership
intact. Rejoining a board from its share overrides an older deletion on that device. A previously
accepted invitation offers **Add Board Again** if the board is missing from the active list.

## Migration order

1. Native shell and offline task vertical slice (complete)
2. Nostr identity, Keychain, two-way encrypted PWA account-backup continuity, relay session, offline outbox, PWA-compatible task events, relay health UI, and two-way board/task interop (complete for the current slice)
3. Rich task editing, advanced list-board management, compound boards, recurrence, native reminders, polished link/media previews, encrypted attachment read/write, live-board sharing/scanning, independent template sharing, two-way NIP-17 task/assignment delivery, and NIP-51 contact directory (complete); remaining calendar parity remains
4. Encrypted Chat text, groups, replies, reactions, attachments, group details, search, conversation lifecycle controls, stranger separation, and refined PWA-familiar presentation (complete for the current slice); richer shared task, contact, and calendar cards remain
5. Background sync (complete); widgets, App Intents, and accessibility/performance soak remain
6. Switch the production target only after PWA/native interop and parity sign-off


## iOS share sheet and large attachments

Taskify's Share extension accepts up to ten photos, videos, files, links or text
items, lets the sender choose a DM, group or Note to Self, and queues encrypted file
uploads in an iOS background URL session. Native app launches retry interrupted
message delivery and reconcile sent receipts into chat history. Each gift wrap is
saved before publication so retries keep the same message identity. Files expire
from the share queue after 48 hours; incomplete private previews expire after 24 hours.

Chat accepts up to ten attachments per send from Photos, Files, pasted images,
camera captures, or document scans. Previews can be removed independently.
Every file uploads before the batch is queued; interrupted uploads retain the
staged files and reuse completed uploads on retry. Each recipient's deliveries
form an ordered chain, with an optional comment replying to the last file.

Chat attachments stay in a removable preview until the sender presses Send. Both
the chat composer and share extension accept an optional comment. Following
[NIP-17](https://github.com/nostr-protocol/nips/blob/master/17.md), the attachment is
a kind-15 file message and its comment is a separate kind-14 reply whose `e` tag
references the file's canonical rumor ID. The comment preserves the conversation's
recipients and group subject. Empty comments produce no extra message. A selection
of multiple shared files has one comment, replying to the last selected file.

Each recipient's comment waits for that recipient's attachment wrap to be
acknowledged. Both messages and their dependencies are persisted before delivery;
retries reuse the existing IDs and only resend unacknowledged copies. A failed
in-app upload or queue operation preserves the preview and comment. Chat history
uses reply relationships to keep parents first when timestamps tie, including
after history replay or restart.

Conversation suggestions are automatic, with no Taskify opt-in setting. The app
donates actual message interactions with display names and account-scoped opaque
identifiers. Message bodies, attachment filenames, keys and the contact directory
are not donated. iOS decides which conversations appear and how they rank.

The extension uses `group.solife.me.Taskify.Share` and a separate
`$(AppIdentifierPrefix)solife.me.Taskify.share` Keychain group containing only the
messaging identity. It does not receive the existing application storage/Keychain
groups or wallet data. Keep the existing Keychain group first in the app entitlement.
Register/provision the new Share extension bundle ID (`solife.me.Taskify.Native.Share`)
and App Group when preparing a signed device/TestFlight build.

Native task and chat attachments support 500 MiB (shown as 500 MB), subject to the
configured host's own limits. File import, AES-GCM, hashing, multipart creation and
download verification use bounded buffers and protected temporary files. Existing
PWA/0xchat DM and current/legacy task formats remain readable; other clients may
still have their own memory limits. CryptoSwift 1.10.0, by Marcin Krzyżanowski and
contributors, supplies incremental AES-GCM through the isolated TaskifyFileCipher
module. See the bundled ThirdPartyNotices.txt for its license.

The shared Xcode scheme runs the `Local` configuration. It copies the app targets'
Debug settings, including development signing, push environment, `DEBUG` and
debugger support, while Xcode builds Swift package dependencies with Release
optimization. Keep this configuration's name free of `debug` or `development`:
Xcode uses those substrings to choose SwiftPM's slow Debug configuration. A local
benchmark of the same incremental cipher took 5.39 seconds per MiB in Debug versus
0.047 seconds in Release; an 83 MiB attachment could otherwise appear stalled for
several minutes before the upload even starts. Test/Analyze still use Debug, and
Archive/Profile still use Release. This changes no file format or encryption key.

Both composers show encryption progress before queueing or uploading. In-app
sends also show transmitted bytes and distinguish waiting for the host from
sending the DM. Cancel stops preparation/upload and retains the preview and
comment for retry; it is disabled once message queueing starts. Upload failures
stay beside the attachment, including the rejecting host and HTTP status.

From `taskify-ios-native`, run focused validation:

```sh
swift test --build-system native --scratch-path /tmp/taskify-media-tests -c release \
  --filter 'AttachmentFileCryptoTests|ShareContractTests|NostrDirectMessageTests|BlossomClientTests'
swift test --build-system native --scratch-path /tmp/taskify-media-tests -c release \
  --filter 'AttachmentCommentTests|NostrDirectMessageTests|CryptoSyncTests|ShareContractTests'
TASKIFY_TEST_LARGE_FILES=1 swift test --build-system native \
  --scratch-path /tmp/taskify-media-tests -c release --filter AttachmentFileCryptoTests/test500MiBFileRoundTrip
```

For bounded-download and cancellation checks, run `python3 Scripts/attachment-test-server.py`
and use its printed port in `TASKIFY_DOWNLOAD_TEST_BASE_URL=http://127.0.0.1:PORT`
when running `swift test --filter AttachmentDownloadTests`. The fixture binds only
loopback and uses synthetic bytes.

For actual file-body transmission, start `python3 Scripts/attachment-upload-test-server.py`
and use its printed port:

```sh
TASKIFY_UPLOAD_TEST_BASE_URL=http://127.0.0.1:PORT TASKIFY_TEST_LARGE_FILES=1 \
  swift test --build-system native --scratch-path /tmp/taskify-media-tests -c release \
  --filter AttachmentUploadTests
```

This sends synthetic 83 MiB ciphertext through both Originless multipart and
authenticated Blossom PUT, downloads/decrypts it, checks hashes and progress, and
exercises rejection/cancellation. The HTTP endpoint is substituted only in the
test request; production uploads still require HTTPS. Device share-sheet behavior
and a full upload to the configured remote host still need release QA; local
integration tests do not establish remote-host capacity.

### Shared task destinations

In iOS chat and the shared-task inbox, Accept/Add Task opens a destination sheet.
Choose a board, then a list for list or combined boards, and confirm Add. Week
boards use the supplied due date, or today when none is supplied. Cancel leaves
the invitation pending; assignment acceptance is sent only after the task is added.
The PWA chat and inbox follow the same destination-selection flow. Archived,
hidden, and Bible boards are excluded, and empty list boards cannot be confirmed.

Long-press a shared task in chat and choose **Add Again** to create another copy
using the same board/list picker. This preserves the original invitation response
and does not send another assignment acceptance. PWA also offers this action in
the right-click message menu.

### Relay authentication and proof of work

Native iOS/macOS metadata connections answer NIP-42 challenges using the current
account. The sync engine retains its own paced authentication flow. Blocked short-lived requests wait for a successful
AUTH acknowledgement and replay at most once for each challenge.

NIP-11 `limitation.min_pow_difficulty` is cached (12 hours; failed discovery five
minutes). Signing prepares NIP-13 nonce commitments before event IDs enter message
references, response filters, or outboxes. Native and Watch mining runs off the UI
thread, honours cancellation, and stops after 30 seconds. Requirements above 32
bits fail explicitly. NIP-17 seals and authentication events are not mined.

Watch chat keeps its durable save-before-discovery flow. An unsent wrap can be
rebuilt from its encrypted sender copy after routes are known; the mined ID is
saved before submission. Previously submitted IDs remain immutable. Watch task
writes prepare work before sending. Existing outboxes cannot retrofit work into
an already-submitted signed event when a relay changes its requirements.

Relay ingress is bounded and rate-limit notices extend the shared send cooldown.
These address startup memory pressure and excessive retries; confirming the
reported iPhone SE/iOS beta crash still requires the device's crash or jetsam log.

Watch authenticated preference/task reads additionally require the corresponding
`taskify-push-relay` update: query responses carry challenges for local signing;
the gateway repeats the original read only after authentication succeeds.


## Blossom storage on iOS

Tap Total or Protected in Blossom storage to open Stored files. The file manager shows
thumbnails for images with a local attachment reference and opens matched files in Quick Look.
Choose Select to delete several files at once. Files that fail to delete remain selected for retry.

TestFlight purchases use Apple's sandbox. To test checkout and activation, archive with the
`TASKIFY_BLOSSOM_TESTFLIGHT_ORIGIN` Xcode build setting set to the HTTPS origin of a Blossom
instance configured for Apple Sandbox with a separate database and blob volume. Enable Apple
sales and configure the subscription mappings on that instance. The test device must trust the
host's TLS certificate. The regular Blossom usage and file manager continue to use the
production Blossom host in distribution builds. Test subscription access applies to the
sandbox instance. Production StoreKit transactions use the production Blossom host.
