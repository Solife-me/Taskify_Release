# Chat latency pass

The PWA starts listening on configured fallback relays while it discovers the account's signed inbox
list. It adds the discovered relays without replacing the first subscription. Direct threads start
recipient discovery while the composer is open, and group recipients can publish concurrently.
A send refreshes discovery when its prefetch found no verified inbox. The sender copy follows the
remote publications.

The Brave panel keeps a live inbox while the panel is open, including on its other tabs. It renders
the outgoing message returned by the publish operation and merges relay copies by rumor ID. It
routes each gift wrap to its own addressee's signed inbox, with default relays when there is no
usable list. Group copies stay out of the panel's direct-only conversations.
The iPhone and iPad app starts relay sync after the first Chat frame, skipping the 350 ms startup
delay that applies when it opens on other tabs.

Hermes prepares and publishes independent recipient copies concurrently while retaining its durable
delivery queue. It stages the encrypted sender copy alongside the remote copies and makes it eligible
for background delivery after a remote relay acknowledges the message. Failed or interrupted sender
copies can retry after restart. Repeated copies of an authenticated wrap skip decryption and the
database write. The durable
rumor receipt still handles different wraps for the same message and gateway restarts.

## Render checks

The Brave figures are medians from a headless browser using the panel's Chat component and a local
WebSocket relay. The harness supplied synthetic keys and isolated the local relay. Receive timing
started at relay acceptance and ended when the message bubble had a layout box in the thread. The
cold run stored the message before reopening the panel document. The warm off-page run reopened the
thread immediately after acceptance.

| Receive state | Brave panel | PWA | iPhone simulator |
|---|---:|---|---|
| Thread open | 31 ms (10 runs) | Bubble rendered while discovery was held | Encrypted fixture bubble visible |
| App open outside the thread | 29 ms (10 runs) | Bubble rendered after navigation while discovery was held | Arrival appeared in the list, then the bubble rendered |
| Closed, then opened to chat | 489 ms (5 runs) | Stored arrival rendered while discovery was held | Startup fixture reached the thread after relaunch |

The Brave outgoing bubble rendered 247 ms after one send click. The PWA assertions use a React DOM
harness with controlled relay callbacks. The iPhone simulator receives encrypted fixtures through the
production queue without an external relay or APNs. Its composer test also passed with a simulated
five-second wait for relay acceptance. The macOS UI host compiled, and its runner timed out before
establishing a connection, so the macOS conversation cases remain unverified. Cached native test
builds passed all seven inbox latency tests and 57 Watch runtime tests. Watch rendering, physical
devices, and production relays remain outside these measurements.

## Hermes measurements

The original performance pass modeled 250 ms and 20 ms recipient relay acknowledgements, followed by a 150 ms
sender copy. Medians are from 10 sends per revision. The receive fixture processed 100 distinct
encrypted messages with two exact duplicate relay copies per message. It used the durable SQLite
receipt with a stubbed gateway handler.

| Metric | Before | After |
|---|---:|---:|
| Fast recipient acknowledgement | 286 ms | 31 ms |
| Group send result | 443 ms | 268 ms |
| Receive processing including two duplicates | 3.98 ms | 2.08 ms |

The Hermes suite passed on nostr-sdk 0.44.8 and 0.45.2. These measurements cover plugin transport
and dispatch, excluding model generation and production relay timing.
