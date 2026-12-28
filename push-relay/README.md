# Taskify Push Relay

Taskify Push Relay is a restricted Nostr inbox relay and Apple Push Notification service bridge
for Taskify and Snapstr.
It stores encrypted NIP-59 gift wraps, exposes the NIP-17 inbox preference event, and sends a
metadata-free generic APNs alert when a new recipient copy arrives.

The independent Apple Watch client uses the same encrypted inbox through a narrow NIP-98 HTTPS
gateway. The Watch creates and signs every event, retrieves public kind `10050` preferences
through HTTPS, verifies them locally, and supplies the exact relay targets. The gateway performs
bounded public lookups but never selects or adds delivery targets. watchOS receives a metadata-free generic alert plus a
background refresh opportunity, then decrypts the inbox locally.

For task and board sync, the Watch sends a short-lived, board-key-signed access proof for each
board it currently subscribes to. The gateway queries only those exact derived board authors and
public board tags on the Watch-supplied relays, rejects unrelated results, and caches only the
latest encrypted replaceable event for each requested coordinate. It does not crawl or cache the
rest of any upstream relay. The Watch verifies signatures and decrypts all board and task payloads
locally. A Watch using Taskify's hosted gateway temporarily retries through
`https://taskify.solife.me`; a Watch configured for a self-hosted gateway never sends that signed
request or its board list to Taskify's Worker when its chosen service is unavailable.

The relay cannot decrypt the gift wrap. It sends only an app-specific generic alert; the app fetches and unwraps
the message locally. iPhone alerts also carry `mutable-content` and a random, 15-minute preview URL
so the iOS Notification Service Extension can fetch the encrypted gift wrap, decrypt it on the
device, and replace the generic text with a rich preview. The extension does not use Apple's
Notification Filtering entitlement, so encrypted category, block, and per-conversation mute choices
cannot suppress the remote arrival alert; they leave it generic instead. Payment notifications are created only after the app successfully redeems the Cashu token,
so `Payment Received` never reflects an unverified claimed amount. Device registration
uses a NIP-98 request signed by the user's Nostr identity. Gift-wrap reads and writes require
NIP-42 authentication; kind `10050` inbox preferences remain publicly discoverable as NIP-17
requires, but a public query must name the accounts it wants (`authors`), so the relay cannot be
asked for a list of everyone who uses it.

## Runtime

- HTTPS registration API: `PUT`/`DELETE /v1/registrations/:installationID`. Browsers may call it
  from any origin: it answers CORS preflights and sends `Access-Control-Allow-Origin: *`, never with
  credentials, since every request is authenticated by its NIP-98 signature.
- Watch inbox API: `POST /v1/watch/inbox/query`
- Watch propagation API: `POST /v1/watch/outbox/submit` and short-lived NIP-42 continuation at
  `POST /v1/watch/outbox/:session/authorize`
- Watch inbox-preference publication: `POST /v1/watch/inbox-preference/publish`
- Watch public inbox-preference lookup: `POST /v1/watch/inbox-preference/query`
- Watch task/board gather API: `POST /v1/watch/tasks/query`
- Watch task/board propagation API: `POST /v1/watch/task-events/publish`
- Nostr WebSocket relay: kinds `5`, `1059`, and `10050`
- Health endpoint: `GET /healthz`
- One-use preview retrieval: `GET /v1/previews/:opaqueToken` (expires after 15 minutes, works once).
  A NIP-98-signed fetch must be signed by the recipient; unsigned fetches from older iPhone builds
  are accepted until `REQUIRE_SIGNED_PREVIEWS=true`
- Persistent state: `/data/relay.sqlite` (SQLite, WAL journal). A `state.json` left by a release before 0.5.0 is imported on the first start and kept as `state.json.imported`
- APNs configuration: `/data/apns.json`
- Separate Taskify iOS, Taskify watchOS, Taskify macOS, and Snapstr iOS APNs topics; the defaults
  are `solife.me.Taskify.Native`, `solife.me.Taskify.Native.watchkitapp`,
  `solife.me.Taskify.Mac`, and `app.snapstr.ios`. Hosted deployments can override them with
  `APNS_TOPIC`, `APNS_WATCH_TOPIC`, `APNS_MAC_TOPIC`, and `APNS_SNAPSTR_TOPIC`; an existing
  `/data/apns.json` without `macTopic` safely receives the Mac default.
- Taskify web app (PWA) chat alerts through Web Push, when configured with the Taskify Worker's
  VAPID key pair (`WEB_PUSH_VAPID_PUBLIC_KEY`, `WEB_PUSH_VAPID_PRIVATE_KEY`,
  `WEB_PUSH_VAPID_SUBJECT`, or the Configure Web Push action). Each browser holds one push
  subscription, made with the Worker's public key for reminders, so the relay must sign with the
  same pair. A web registration (`platform: "web"`) carries the browser's subscription; only
  browser push service endpoints are accepted. The encrypted payload is `{"type":"message"}`, with
  no sender, conversation, event, or preview link; the web app reads its inbox when opened
- Alerts are routed by the sending app. Gift wraps are opaque, so Snapstr adds
  `["client", "snapstr"]` to its NIP-42 sign-in here (and only here); its wraps alert only Snapstr
  devices. Any other sender alerts only Taskify devices, or an account's Snapstr devices when it
  has no Taskify device.
- Event retention: 30 days, at most 500 wraps and 8 MiB per recipient, and 100,000 wraps and 128 MiB
  in total (oldest evicted first)
- Gift wraps are stored only for accounts that use this relay as an inbox: a registered device or
  an inbox preference stored here. Others are refused with `restricted:`.
- At most 32 relay-authorization sessions per account and 256 in total wait for a Watch to sign
- Task/board cache retention: latest encrypted event per replaceable coordinate, discarded after
  30 days without being observed, at most 2,000 per public board author and 100,000 total
- Device registrations: at most 10 per Nostr account and 100,000 total. A registration not
  refreshed for 90 days expires (the apps re-register on every launch); when the table is full
  the registration refreshed longest ago is dropped to make room. Registrations identify their
  application so APNs uses the matching bundle topic; omitted application values remain Taskify
  for backward compatibility
- WebSocket: at most 2,000 connections per process, 64 per client address, and 100 messages per
  connection every 10 seconds; a connection that has not answered the NIP-42 challenge within
  60 seconds is closed, and one whose unsent frames pass 96 MiB is dropped as too slow
- Client address: behind a proxy every connection comes from the proxy, so per-address limits
  (the WebSocket cap above and the 1,200-a-minute NIP-98 request limit) read the address from the
  header named by `CLIENT_ADDRESS_HEADER`, grouping IPv6 by /64. The StartOS package sets
  `cf-connecting-ip` for the Cloudflare tunnel. Without the header, the per-address WebSocket cap
  is off and the request limit is shared by everyone. A client that can reach the port without
  going through the proxy can choose its own address
- NIP-98 requests: signature, then per-account rate limit, then the one-use record, which refuses
  new requests rather than forgetting live entries when full
- Watch forwarding: at most 240 forwards a minute to any one destination host across all
  accounts (they all leave from this server's address), and at most 4 MiB buffered from one
  relay's answer to a query
- A refusal from another relay during Watch forwarding is returned as `502` with the relay's text
  in `relayMessage`, never as `401` or `429`
- APNs jobs survive restarts and retry temporary failures with bounded exponential backoff
- At most one unsent alert per device: further wraps repoint it at the newest wrap, and a device
  gets its next alert no sooner than 10 seconds after the last one Apple accepted
- One HTTP/2 connection to APNs per environment, kept open and reconnected when Apple closes it.
  Alerts that read the same (Watch, Mac, and iPhone alerts without a preview) carry a per-app
  `apns-collapse-id`, so a newer one replaces an older one on the device. Every alert expires
  after a day (`apns-expiration`)
- The container runs as the image's unprivileged `node` user. The StartOS package hands the
  root-mounted volume to that user before each start

The production public origins are intentionally pinned to `https://push.solife.me` and
`wss://push.solife.me` so NIP-98 and NIP-42 signatures cannot be replayed to a different origin.
Watch forwarding accepts only a bounded, non-empty list of unique public `wss://` targets and
rejects credentials, local/private/link-local hosts, and DNS answers containing private addresses.
Task-cache reads additionally require a fresh board-key proof bound to the authenticated Watch
account and this exact HTTPS endpoint. Durable task-cache entries contain only the public event
coordinate, signed ciphertext event, and last-observed time; no account, device, relay-list, or
subscription mapping is stored with them.

A history request to `/v1/watch/tasks/query` includes one board proof and an inclusive
`history: { since, until }` range for one relay. With `history.cacheOnly: true` and an empty
relay list it pages the gateway's own board cache separately. A page reports `historyPage: true`
and sets `refreshed` once the relay sends EOSE or the local cache read completes. Clients keep the
same timestamp boundary across a failed page and retry it later. Requests from older Watch
builds retain the recent-snapshot response.

Watch DM submissions can opt into `returnAfterFirstAccepted: true`. The gateway responds after
the first supplied target actually accepts the immutable gift wrap, with unfinished targets
reported as `pending` (HTTP 202). Local inbox ingestion is scheduled first when the caller
included this relay. Forwarding continues to every remaining supplied target with at most four
concurrent operations; the Watch keeps pending copies in its durable outbox and retries them
using the same event ID. Without an acceptance, the gateway waits for all results, including
NIP-42 challenges. Older clients that omit the flag still receive all results together. This
option applies only to DM outbox submissions, not task or preference publication.

The preference lookup takes exactly `{ recipientPublicKey, relays }` under body-bound NIP-98
authentication. It queries kind `10050` for that single recipient on at most eight caller-supplied
public discovery relays, with four concurrent queries, two seconds per remote query, and a
five-second overall deadline. The same DNS pinning/private-address protections apply as for
forwarding. If the local relay is selected, its existing public preference store is read directly.
The response is `{ events, completedRelays }`: at most four events per relay, each at most 8 KiB,
deduplicated and filtered to valid signatures for the requested author and kind. Completion
requires EOSE; failures, invalid results, and truncated replies do not establish absence. The
Watch independently verifies signatures, selects the newest event, and evaluates whether enough
independent relays completed before treating an empty result as absence.

Lookup results and sender-recipient associations are not persisted or logged by the lookup
handler. Lookup requests are made for pending recipients or the account's own inbox enrollment,
not to scan a contact directory. The Watch retains the routing cache. The gateway operator can
observe the authenticated account, queried recipient, discovery relays, timing, and connection
metadata. HTTPS does not conceal that information from the operator. Watch authentication is
never forwarded to upstream discovery relays, and private keys and message plaintext stay on
the client. This metadata tradeoff was explicitly approved on 2026-09-02.

Deploy this gateway before the updated Watch client. HTTPS discovery replaces the unsupported
direct `URLSessionWebSocketTask` path described in
[Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos).
An unavailable or older gateway produces an incomplete lookup, not confirmed absence; normal
durable outbox retry/fallback policy still applies.

## Protocol audit

See the [September 2026 pipeline audit](../docs/audits/nostr-sync-audit-2026-09-03.md). WebSocket history
is newest-first, resolves equal timestamps by ascending event ID, and applies each filter's
limit independently; limits do not suppress subsequent live events. ID/author filters use exact
matches. Forwarding honors the relay's OK acceptance boolean even if rejection text says
`duplicate`. The relay accepts NIP-09 kind-5 deletion requests and removes only referenced events
signed by the deletion author, including pending alerts and previews for a deleted gift wrap.
Existing retention limits continue to apply.

Client fallback DM delivery remains supported for users without published inbox preferences.
The gateway forwards only the targets explicitly supplied by the Watch and does not choose
fallbacks itself. These source changes require a gateway deployment to affect the running service.

## Development

```sh
npm ci
npm test
npm start
```

Build the same image CI publishes:

```sh
docker build -t taskify-push-relay:local .
```

## Plain Docker

The published image supports linux/amd64 and linux/arm64. Store the Apple Push configuration in a
private `apns.json` outside this repository, then run:

```sh
docker volume create taskify-push-relay-data
docker run -d --name taskify-push-relay --restart unless-stopped \
  -p 8080:8080 \
  -v taskify-push-relay-data:/data \
  -v /absolute/path/apns.json:/run/secrets/apns.json:ro \
  -e APNS_CONFIG_PATH=/run/secrets/apns.json \
  -e PUBLIC_BASE_URL=https://push.example.com \
  -e PUBLIC_RELAY_URL=wss://push.example.com \
  ghcr.io/solife-me/taskify-push-relay:0.5.0
```

Put the service behind HTTPS/WSS before exposing it. Set `CLIENT_ADDRESS_HEADER` only when that
trusted reverse proxy is the sole route to port 8080. Optional FCM and Web Push settings are listed
under Runtime above.

The StartOS package and its configuration actions remain in
[`../taskify-push-relay`](../taskify-push-relay/).

Never commit an APNs `.p8` key. On StartOS, use the **Configure Apple Push** action; the key is
entered by pasting the complete `.p8` contents into the masked field. It is stored mode `0600` in
the encrypted service volume and included in StartOS backups.

The iOS Notification Service Extension ships without Apple's managed Notification Filtering
entitlement, so decrypted categories the user did not select and payment gift wraps keep the
generic alert. Adding the entitlement later lets the extension hide them instead; suppression
requires the `apns-push-type: alert` header this relay already sends.

Watch authenticated reads use the same short-lived NIP-42 session exchange as
outbox writes. Preference/task queries can return `authorizations`; the Watch
signs each challenge locally and POSTs it to the existing authorize endpoint.
The gateway retains the original socket, waits for AUTH acceptance, then repeats
the bounded query. Returned events must pass the original query's validation.
Sessions are account-bound, single-use, expire automatically, and read sessions
are capped at 256. Deploy this gateway update with the matching Watch client to
support upstream relays requiring authenticated reads. No private keys leave the
Watch.

### Signed reports

Taskify Push Relay accepts NIP-56 kind 1984 reports through the WebSocket `EVENT` command. The reporter signs in with the same key used to sign the report and references one gift wrap stored for that key. Reports stay in a separate operator queue for up to 30 days, bounded to the newest 10,000 reports. The relay does not distribute reports to subscriptions, send push alerts for them, or remove content automatically.

An operator with shell access to the relay container can run `node src/list-reports.js` to read the newest 50 reports as JSON lines. Pass a count up to 500 to change the limit. The command uses the container’s `DATA_DIR` setting.

## Optional voice signaling

Run `node src/voice-main.js` as a separate process with its own configuration volume and port.
It carries signed WebRTC setup messages and issues temporary coturn credentials after acceptance.
Version 0.7.0 adds a one-use wake ticket for pending person-to-person calls. For the hosted endpoints, route POST /v1/call-wake to push and POST /v1/redeem to voice. Forward bearer headers privately and never log them. Both services must be updated together. The NIP-98 registration API accepts separate Taskify `voip` installations for PushKit tokens. Ordinary chat delivery excludes these installations.
See [call setup, limits and privacy](../docs/reference/bot-voice.md).
