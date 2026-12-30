# nostr-dm-platform

Hermes Agent **platform plugin** implementing NIP-17 Nostr DMs.

Subscribes to kind-1059 gift wraps addressed to the bot key, decrypts
(NIP-44/NIP-59), dispatches to the agent, and replies with a fresh gift wrap.
Sends follow the NIP-17 relay-discovery rule (kind-10050 inbox list, NIP-65
fallback) over operator-approved routes, with configurable fallback relays.
Each gateway boot publishes the bot's signed kind-10050 inbox list for
`NOSTR_DM_RELAYS`, including NIP-13 proof of work required by those relays.

Version 0.2.7 stops advertising the retired `/sessions` command. The command
catalog, family menu, and permission receipts now list only `/resume`, whose
bare form lists named sessions and whose picker still opens from that listing.
Install the updated plugin and restart the gateway to apply the fix.

Version 0.2.6 registers model and session pickers before relay delivery so that
an immediate selection can be validated while the relay is still acknowledging
the listing. Install the updated plugin and restart the gateway to apply the fix.

## Optional WebRTC calls

Install the voice ZIP built with `scripts/package-hermes-voice.py` to include the dependencies in
`requirements-voice.txt` in the plugin manager manifest. For a source install, add those requirements
to the gateway environment. Set `NOSTR_DM_VOICE_URL=wss://voice.solife.me/v1` and enable STT and TTS in
the same profile. Provide the bot hex public key to the relay operator. Restart Hermes. Calls use
the existing DM tool policy for the owner and family. The bot dials out to the signaling service.
The plugin advertises calls only after registration succeeds. Check the gateway log for
`Voice <bot key prefix> registered`. A rejected NIP-42 handshake triggers a retry with backoff.
Keep the control socket private. See [deployment and privacy](../../docs/reference/bot-voice.md).

Version 0.2.5 keeps gateway interruption notices out of speech and the optional transcript.
A failed request leaves the call open for the next utterance. On hang-up or connection loss,
the plugin sends the opted-in transcript through the regular encrypted DM delivery queue
if the caller still has access. The gateway log includes the call duration and end reason.

### Call speed and CPU Phonon

Set these values in the calling profile's `.env` and restart the gateway. To adjust speed later,
edit the value and restart again. No plugin or client upgrade is needed.

```dotenv
NOSTR_DM_VOICE_TTS=phonon
NOSTR_DM_VOICE_SPEED=1.25
```

Speed applies to outgoing call speech across providers. The range is 0.75 to 2.0. The default
is 1.25 and normal speed is 1.0. The plugin adjusts tempo while preserving pitch. Neither
microphone capture nor regular DM voice messages change.

`phonon` runs Gradium's [ptts](https://github.com/gradium-ai/xn-ptts/tree/main/ptts-pyo3)
on CPU and takes precedence over the profile and Ollama during calls. Install the updated
voice dependencies in the gateway environment. The first authorized call loads the English
Phonon 31M checkpoint from Hugging Face and caches it. To download before calling, run
the following as the gateway user with the same Python environment and cache.

```sh
python -c 'import ptts; print(ptts.TTS(lang="en", device="cpu").voices)'
```

The model stays in memory across calls in each active profile. PCM streams as Phonon generates
the answer. If initialization fails, the adapter delivers text in the DM. Leave
`NOSTR_DM_VOICE_PHONON_VOICE` unset for the default voice. A named catalog voice can require
an additional download and has its own terms. Remove `NOSTR_DM_VOICE_TTS` to resume the previous
provider routing.

### Faster call speech with local Ollama

Set `NOSTR_DM_VOICE_OLLAMA_MODEL=lfm3-audio` in each calling profile and restart the gateway.
Use the installed tag from `ollama list`. A command wrapper with an arbitrary provider name
needs this setting. Profiles named `lfm3audio`, `ollama` or a combination of the two enable the
default automatically. Set `NOSTR_DM_VOICE_OLLAMA_MODEL=off` to disable the direct route.
Use `NOSTR_DM_VOICE_OLLAMA_VOICE` to override the profile voice with a supported name.

Once a caller passes authorization the bot starts an asynchronous, discarded “Hi.” on
`http://127.0.0.1:11434/v1/audio/speech`. Ollama must be reachable on the gateway's loopback
interface and support the model's PCM speech route. Only the warm-up phrase is used to prime it.
The gateway's existing streaming TTS takes precedence when available. For completed replies,
the plugin streams 24 kHz PCM as received and converts it into 20 ms WebRTC frames.
If warm-up or startup fails it uses the profile's configured TTS, which can be remote.
File-only providers synthesize short phrases in sequence. The logs report warm-up duration
and time from reply submission to first queued audio. These exclude client buffering.

During playback, speech detection requires at least 11 strong voiced frames in 280 ms.
The bot can pause while listening. An empty transcription releases the pause without losing
queued audio. A nonempty transcript replaces the previous turn. To test, briefly rustle the
microphone during a long reply, then interrupt clearly with “stop please”.

## Layout

| File | Purpose |
|---|---|
| `__init__.py` | Entry point; exports `register` |
| `plugin.yaml` | Plugin manifest: kind, version, deps, env schema |
| `adapter.py` | The platform adapter (connect, receive loop, send, media, groups) |
| `policy.py` | Role/tool gating (owner / family / friend), secret-key redaction |
| `groups.py` | Group-chat (Taskify room) handling |
| `loop_guard.py` | Prevents agent-to-agent reply loops |
| `network_policy.py` | Approved relay routes and pinned HTTPS downloads |
| `delivery_queue.py` | Durable delivery retries and inbound replay receipts |
| `attachment_exports.py` | File delivery from a chat's private attachment folder |
| `reply_history.py` | Encrypted cache of recent reply and reaction targets |
| `relay_pow.py` | NIP-13 proof-of-work for relays that require it |
| `audiobook_requests.py` | Audiobook-request DM flow |
| `taskify_commands.py` | Published command catalog and encrypted picker action binding |
| `tests/` | Plugin regression suite |

## Install

1. Copy (or symlink) this directory to `~/.hermes/plugins/nostr-dm-platform`.
2. `python_dependencies` is declared in `plugin.yaml`:
   `nostr-sdk>=0.45.2,<0.46` (skipped on Android: no wheels).
   Install through Hermes' package manager, not raw pip — a raw copy install runs no
   installer, so the environment keeps its old SDK until the gateway restarts under PM
   (which re-resolves the plugin's `python_dependencies`).
3. Set the options you need in `~/.hermes/.env`. Use [the environment template](.env.example) as a starting point.
   - `NOSTR_DM_NSEC` — bot private key (nsec or hex). **Required.**
   - `NOSTR_DM_RELAYS` — comma-separated `wss://` relays used for fallback delivery and advertised
     in the bot's signed NIP-17 kind-10050 inbox list at every gateway boot.
   - `NOSTR_DM_OWNER_NPUB` — your personal Nostr public key, as npub or hex. **Required.**
     If your old `NOSTR_DM_ALLOWED_NPUBS` contains your personal key, use that key here.
     The bot no longer claims an owner from the first message or reads the old auto-claim file.
   - `NOSTR_DM_PEER_RELAYS` — extra operator-approved `wss://` routes for peer inbox discovery.
   - `NOSTR_DM_ATTACHMENT_ORIGINS` — extra approved HTTPS origins for file downloads.
     Taskify's default Originless and Blossom origins are included.
   - `NOSTR_DM_OWNER_ATTACHMENT_MAX_MIB` — maximum incoming attachment size for the owner.
     Defaults to 512 MiB. For example, set it to `1024` for 1 GiB.
     Non-owner downloads retain a 64 MiB limit. Downloads stream to disk and require HTTPS.
   - `NOSTR_DM_OWNER_PRIVATE_ATTACHMENT_ORIGINS` — optional owner-only HTTPS origins for trusted
     internal services. For example, `https://files.home.example`. Configure the full origin,
     including any non-default port. The endpoint needs a trusted TLS certificate for its hostname.
     Public download origins still reject private IPs. Redirects remain disabled.
   - `NOSTR_DM_HOME_CHANNEL` / `NOSTR_DM_HOME_CHANNEL_NAME` — cron delivery target.
   - `NOSTR_DM_ROLES` — `npub=family,npub=friend` initial roles for new accounts.
     Saved assignments and removals take precedence over these defaults.
4. Restart the gateway after installing or upgrading so it uses the new adapter,
   republishes its command catalog, and republishes its NIP-17 inbox list.

For someone you trust to work with the files Hermes can read, assign the family role
from your owner DM:

```text
/role family <their-npub> --approval-only
```

Family members can chat, research the web, read files and installed skills, and manage
their current to-do list and personal sessions. Other tool calls, including Nextcloud
connector calls, file edits, terminal commands, automation, and media generation, go
through the owner approval flow. Connector calls require a configured service and an
enabled tool in the Hermes profile. The `--approval-only` flag clears any standing
tool allowances and unused approvals for that person. Review the exact operation in
your DM before approving. Configuration, model switches, restarts, and destructive
session commands stay under owner control.

To give a family member direct access to a Nextcloud MCP server named `nextcloud`,
send this once from the owner's DM:

```text
/role allow <their-npub> mcp:nextcloud
```

Use the server's configured name after `mcp:` if it differs from `nextcloud`.
The allowance covers all tools from that server in the family member's direct chat.
They use the Nextcloud permissions of the account connected to that server. The
server's own authorization and the Hermes profile's MCP trust settings still apply.
Use `/role deny <their-npub> mcp:nextcloud` to revoke the allowance.

To give a family member the owner's tool access, send this once from the owner's DM:

```text
/role allow <their-npub> all-tools
```

This applies to all enabled tools, including terminal, file changes, automation,
and connected services, in their DMs and in approved group turns Hermes can
attribute to them. Their chat still uses the family command menu and role permissions. The
plugin skips family tool approvals for that account. Native Hermes and connector
approval policies still apply, and native command approval prompts for their work
go to the configured owner. Revoke the grant with
`/role deny <their-npub> all-tools`.

The friend role provides a fresh, web-only agent turn with the referenced message
when available. Friend chats can use `/commands` and `/whoami`.
Restricted senders are refused if role enforcement is unavailable.

## Group access

Groups can ask Hermes questions and use public web research. For personal files,
Nextcloud, or other private work, open a direct chat with Hermes. The owner can
give a group access to private tools with `@Hermes /room allow` in that group.
Use `@Hermes /room deny` to close that access or `@Hermes /room` to check its status.
Approval covers the exact member set. Changing members creates a new room that
starts with public web access. Everyone in an approved room can see its replies
and attachments, so review the member list before approving it.

## Approval, delivery, and attachments

Hermes sends approval requests to the Nostr key configured as
`NOSTR_DM_OWNER_NPUB`. For a **family tool request**, use **Approve Once** or
**Deny** in the owner DM. You can also reply directly to the card with
`/approve` or `/deny`, or send `/approve <id>` or `/deny <id>` after reviewing
`/pending <id>`. An approval covers one call with the same arguments in the
requester's original conversation. Credential fields are masked in the review
and still bound to the approval. The card buttons expire after 15 minutes.

For the owner's **native Hermes command prompt**, `/approve` approves one
execution. When Hermes offers session approval, the card also shows
**Approve for Session** and accepts `/approve session`. A reply to the prompt
or a button tap targets that exact request. Without a reply, plain slash
commands follow Hermes's native pending-request rules. Native prompts depend on
the running gateway's `ExecApprovalPrompt` hook and expire on its configured
approval timeout or when the gateway restarts.

If the gateway asks for an additional native command approval during a family DM,
Hermes sends that prompt to the owner's DM with **Approve Once** and **Deny**.
The owner can also reply directly to the prompt. The gateway applies its own
`approvals.approvers` policy to the owner's decision.

Ordinary DMs, group replies, file messages, and scheduled sends persist a signed,
encrypted wrap for each recipient before trying delivery. The gateway retries only copies
without a relay acknowledgement, with exponential backoff and seven days of retention.
If the gateway is down when a scheduled send fails, pending copies wait for its next startup.
Interactive picker listings and live native command approvals are sent immediately.
Family requests use ordinary encrypted delivery retries and remain reviewable through `/pending`.
A relay acknowledgement records acceptance by the relay.

At gateway startup the command catalog publication waits up to eight seconds
for relay connections, then sends the signed replaceable event directly to each
discovery relay with a deadline. A partial publication logs the accepted count
and a complete failure warns with the per-relay errors, so a relay that missed
the update can be diagnosed rather than silently keeping an older catalog.

Inbound plaintext is staged privately. It becomes available to Hermes only after the
checksum and encryption authentication checks succeed. Completed turns remove their staged
files, and an automatic sweep removes abandoned files after 24 hours.

Taskify sends a separate kind-15 rumor for each file and a kind-14 rumor for the
instruction. Updated native clients add the encrypted `taskify-attachments`
version 1 tag to these rumors. The instruction lists each file's rumor ID in
composer order. Hermes joins files from the same sender and conversation into
one turn, even when the relay delivers the instruction first. It waits up to
eight seconds for missing files and reports how many are unavailable. For older
clients, uncaptioned standalone files wait three seconds for a reply linked by
an `e` tag. Only the file that older clients explicitly link can be joined.

Replies and reactions include the target's author and text when Hermes has
observed it in the same conversation. Group reactions open a turn only when
they target Hermes's own message. The plugin stores up to 512 encrypted quotes
for seven days in the Hermes profile, with separate lookup keys for each
conversation. This preserves recent context across restarts. Attachment entries
store their labels and captions for quoting. File contents and decryption keys
stay out of this cache. It starts filling as the updated plugin sees messages.

## Sending generated files

Ask Hermes to create and attach the file in your chat. Hermes receives a private
attachment folder for that chat and prepares the finished file there before calling
`send_attachment`. The tool accepts an absolute path to a regular file in that folder.
Files downloaded or generated elsewhere can be copied into the folder as part of
the request. The plugin encrypts the file, uploads it to `https://blossom.solife.me`,
and sends the Taskify kind-15 file message back to the same chat.

The upload uses Blossom's standard retention policy by default. Set `protected=true`
to request protected retention. Family members with `all-tools` can attach prepared
files without owner approval. Other family members use the one-time approval flow.
Hermes reports an attachment delivery failure if the upload or relay delivery fails.

The gateway records authenticated message IDs before dispatch so relay redelivery
after a restart cannot repeat a previously accepted command. If the gateway stops
mid-request and no result arrives, check the operation before sending a new request.
When upgrading from older versions, the gateway discards queued group copies whose
room approval cannot be verified. Direct-message delivery retries carry over.

## Taskify command menu

On startup the adapter publishes a signed kind-30078 `taskify-bot-commands`
list to its inbox and Taskify's discovery relays. The list contains the public
command names and descriptions from the Hermes gateway registry, so Taskify's
composer picker is populated from that published list. The list is the
union of what the bot understands. Each command includes `role:owner`,
`role:family`, and/or `role:friend` tags. The Nostr role policy, adapter command
gate, and Hermes gateway still enforce every command at dispatch time.

Hermes includes a NIP-44 encrypted grant for each admitted account in the
signed catalog. Taskify verifies the signature and opens the grant for its
active account to populate the picker. Discovery uses a relay read and sends
no chat message. Hermes republishes the catalog on startup, after role
changes through the adapter, and every 30 minutes. Grants expire one hour
after publication. Older clients can still request a permission receipt.

Open a direct chat with the bot in Taskify and use the commands button or type
`/` to filter by prefix. Selecting a command sends it immediately when it needs
no arguments. Commands marked `requires-arguments` open argument entry.
`/model` uses the gateway's provider catalog to show model buttons. `/resume`
uses the gateway's named-session reply with stable session IDs.

Send `/commands` in a direct chat for a readable list of the commands your role
can use, or `/whoami` to check your Nostr access role. Owners can type `/model`
to open the model picker. Family members can use `/new` or `/reset` to start
a fresh session in their DM and `/stop` to stop the work in that chat. Use bare
`/resume` to list named sessions and `/resume <session ID>` to switch to one offered in that
DM. Hermes also checks session ownership. If the Hermes profile uses its own
slash allowlist, only the commands it permits appear in the role menu. Grant
the family member no Hermes admin access. The family DM command keys available
through that allowlist are `new`, `stop`, `resume`, `title`, `status`, and `usage`.

Taskify clients that support encrypted picker actions bind each picker tap to its original encrypted reply.
Hermes checks the sender and the options it offered before passing the command
through its ordinary gateway handlers. Open the picker again after a gateway
restart, once the menu expires, or after opening a newer menu of the same type.

## Tests

Run from the plugin directory using Python from a Hermes Agent environment with
the plugin dependencies installed. Set `HERMES_AGENT_DIR` to the Hermes source
checkout. The gateway admission test discovers the plugin, so point
`HERMES_HOME` at an isolated test profile with this plugin installed.

```sh
PYTHONPATH="$HERMES_AGENT_DIR${PYTHONPATH:+:$PYTHONPATH}" python -m unittest discover -s tests
```

The command, delivery queue, and network policy tests also run with Python’s
standard library alone. The gateway admission test uses Hermes’s real authorization mixin.

## Build a standalone ZIP

Run from the Taskify checkout after committing the plugin version in `plugin.yaml`.
Set `version` to the manifest version and `ref` to the commit to package.

```sh
version=0.2.7
ref=HEAD
git archive --format=zip --prefix=nostr-dm-platform/ \
  --output="/tmp/nostr-dm-platform-${version}.zip" \
  "${ref}:integrations/hermes" -- README.md plugin.yaml .env.example requirements-voice.txt ':(glob)*.py'
```

The ZIP has one `nostr-dm-platform/` directory ready to extract to `~/.hermes/plugins/`.
Publish it to Blossom as a separate Hermes release. Keep live configuration, keys,
delivery queues, and decrypted attachments in the Hermes environment.
