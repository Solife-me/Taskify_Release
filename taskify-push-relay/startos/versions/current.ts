import { IMPOSSIBLE, VersionInfo } from '@start9labs/start-sdk'

export const current = VersionInfo.of({
  version: '0.6.0:0',
  releaseNotes: {
    en_US: `**Optional WebRTC calls with bots**

- Adds a Voice signaling interface and a separate process for signed call setup.
- Use Configure voice calls to allow bot public keys and connect an existing coturn service. The relay issues temporary TURN credentials after the bot accepts.
- Calls remain disabled until configured. Existing push settings and message data are preserved.`,
  },
  migrations: {
    up: async () => {},
    down: IMPOSSIBLE,
  },
})
