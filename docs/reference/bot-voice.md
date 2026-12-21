# Taskify bot calls

A caller opens a one-to-one bot chat on iOS, macOS or the PWA, taps the phone and checks the displayed service domain before starting the microphone. Tap **Minimize call** to leave the chat and use other parts of Taskify while the call stays connected. Tap the bot’s name to expand the call, or use **Mute** and **End call** directly in the compact bar. Keep Taskify in the foreground. Switching accounts ends the call. The microphone stays live during playback unless muted.

The phone appears after a fresh verified bot catalog grants voice to the current account. Hermes permits owners and family members. It rechecks roles at connection, during the call and on dispatch. A friend, group or unknown account cannot call. One bot accepts one call at a time. Calls last at most an hour. A caller can make one attempt every five seconds.

## Operator setup

1. Update Hermes to the voice plugin 0.2.1 or newer before installing Taskify Push Relay 0.6.1. Older plugins cannot answer the registration challenge. Push and voice run in distinct subcontainers in the same package. A package restart can interrupt both.
2. In **Configure voice calls**, enter `wss://voice.solife.me/v1` and the ICE settings below. **Allowlist** (default) requires comma-separated 64-character lowercase hex bot keys. An empty allowlist disables the daemon. **Open** ignores the list and lets any NIP-42 authenticated key register. Anyone can generate keys and consume TURN allocations in this mode. Set coturn quotas before enabling it. Starting the daemon needs no inbound port on Hermes.
3. Route only the **Voice signaling** interface to `voice.solife.me` with TLS and WebSocket upgrades. The daemon listens on 8081 internally. Keep push on its existing interface. Check for HTTP 200 at `https://voice.solife.me/healthz`. The existing HTTP tunnel can carry signaling. Make coturn reachable separately on its listener and configured relay ports.
4. Build the plugin with `python3 scripts/package-hermes-voice.py /tmp/nostr-dm-platform-voice.zip` from the repository root. Install the directory inside the archive through the Hermes plugin manager so it resolves the optional Python wheels. Use a voice-capable gateway with the profile media API. Set `NOSTR_DM_VOICE_URL=wss://voice.solife.me/v1` in that bot’s profile, enable transcription and choose the STT and TTS providers. Restart the gateway, then reopen the DM to refresh discovery. The bot connects outbound over WSS. Keep its admin/control interface private.
5. Place a call on Wi-Fi and interrupt a long reply. Verify that the bot stops speaking and responds to the new request. Repeat from cellular with **Relay only** selected to test coturn. Check that a normal typed DM and a push wake still work after hangup. Use a test account with harmless tools.

### Coturn

Use the existing external service with TURN REST shared-secret authentication. Check compatibility with its current users before changing authentication. The following example assumes that all three listeners are enabled.

```
stun:turn.example.org:3478,turn:turn.example.org:3478?transport=udp,turns:turn.example.org:5349?transport=tcp
```

Use the matching server secret in the masked StartOS field. Never put it in the client or plugin. The relay generates independent temporary credentials for the two peers after bot acceptance. They expire after 65 minutes. They may still work after a hangup until expiry. Apply bandwidth and allocation quotas and appropriate peer address restrictions on coturn. The Python endpoint uses the first supported TURN entry. Test the transport order on the Hermes network.

Leaving the ICE list empty allows direct communication on suitable networks only. Relay-only calling fails closed without TURN. Relay-only mode limits the caller’s ICE candidates to TURN relays. The TURN operator and signaling infrastructure still see connection metadata. Direct mode can disclose peer network addresses. The relay sees SDP and public keys and keeps call state in memory. Keep bodies, credentials and WebSocket payloads out of proxy logs. Apply connection and request limits at the gateway.

### Standalone signaling

For staging, run `node src/voice-main.js` from `push-relay` with `VOICE_CONFIG_PATH` pointing to a mode-0600 JSON file readable by the service user. The Docker image uses the same command with working directory `/app`. Set `PORT` to override 8081. A direct-only example follows. Replace the example key with the real bot public key.

```json
{
  "endpoint": "wss://voice.solife.me/v1",
  "mode": "allowlist",
  "bots": ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],
  "urls": [],
  "secret": ""
}
```

## Wire protocol

The existing encrypted grant in the bot's kind-30078 catalog can include an optional `voice` string with the WSS endpoint. The catalog shape, command mask and public tags stay compatible. Credentials never appear in discovery.

- Each /v1 socket receives a random challenge. Clients return signed Nostr-format kind-20078 envelopes on this socket only. Their JSON content includes the endpoint, challenge and operation. These signals never go to Nostr relays. The relay rejects signatures older than 60 seconds or more than 60 seconds ahead.
- The bot signs `register`. Both modes require a fresh NIP-42 AUTH response (kind 22242) from the same key, bound to the configured WSS endpoint and a separate one-time socket challenge. The relay returns OK before confirming registration. The caller signs `call` with the bot key, random 256-bit call ID and transcript preference. The bot verifies the signed request and signs `accept` or `end`. Both peers receive temporary ICE settings after acceptance.
- The caller signs a complete non-trickle SDP offer and the bot signs the corresponding answer. Both include the recipient, call ID and the signed acceptance event ID. The receiver verifies the expected key, target, endpoint, session and signature before using the SDP. This binds WebRTC fingerprints to the Nostr identities. Opus audio uses DTLS-SRTP directly between endpoints or through TURN.
- Hangup closes the caller socket. Disconnect, timeout or revocation releases the call. Signaling loss ends the call. The bot reconnects for new calls.

## Speech and retention

Plugin 0.2.4 adds [call speed and CPU Phonon](../../integrations/hermes/README.md#call-speed-and-cpu-phonon).
Set `NOSTR_DM_VOICE_SPEED` in the bot profile to a value from 0.75 to 2.0 (default 1.25).
Set `NOSTR_DM_VOICE_TTS=phonon` for English speech on CPU. Restart the gateway after changing settings.

Hermes detects speech in 20 ms frames, buffers a short pre-roll and ends an utterance after roughly 600 ms of silence or 30 seconds. With plugin 0.2.3, sustained speech during playback pauses the queue. A nonempty transcription interrupts the previous reply. Noise with an empty transcription leaves it intact. Interrupting audio does not undo tools that already ran. The profile transcriber receives a temporary WAV. The transcript enters the same DM session with slash-command parsing disabled and normal tool permissions. With the default provider routing, streaming TTS uses the gateway's PCM adapter when available. For [local Ollama](../../integrations/hermes/README.md#faster-call-speech-with-local-ollama), the plugin can warm the speech model at acceptance and stream PCM from the speech API. Other providers can stream PCM or synthesize phrases once text arrives. Latency depends on the configured providers. Provider processing and Hermes session retention still apply. Choose local providers if audio must stay on Hermes.

**Save transcript in this DM** is off by default. With plugin 0.2.5, selecting this option sends the caller one encrypted DM at hang-up or after a connection loss. It includes up to 12,000 characters of recognized requests and generated replies. It can include text that was interrupted before playback finished. Hermes skips delivery for an empty transcript or a caller who has lost access. A gateway crash before the DM enters the delivery queue can still lose the transcript. Approvals, attachments and fallback text if synthesis fails can still appear in the DM independently.

The clients share a bundled call view. The Apple apps use WebKit with native Nostr signing, and the PWA uses its current identity. Incoming calls, background CallKit integration, native speech-to-speech models and human or group calling are outside this version.
