import { IMPOSSIBLE, VersionInfo } from '@start9labs/start-sdk'

export const current = VersionInfo.of({
  version: '0.6.2:0',
  releaseNotes: {
    en_US: `**Relay dependency update**

- Updates the Nostr and WebSocket libraries used for push delivery and voice signaling.
- Existing settings and stored messages are preserved. Upgrading from 0.6.1 requires no configuration changes.
- The relay restarts during the update, which may interrupt active calls.`,
  },
  migrations: {
    up: async () => {},
    down: IMPOSSIBLE,
  },
})
