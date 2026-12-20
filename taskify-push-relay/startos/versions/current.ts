import { IMPOSSIBLE, VersionInfo } from '@start9labs/start-sdk'

export const current = VersionInfo.of({
  version: '0.6.1:0',
  releaseNotes: {
    en_US: `**NIP-42 authentication for voice bots**

- Update Hermes to voice plugin 0.2.1 or newer before upgrading. Older plugins cannot register with this relay.
- Configure voice calls now offers Allowlist and Open. Existing lists are preserved. An empty Allowlist keeps voice disabled.
- Open permits any authenticated Nostr key to register and use TURN bandwidth. Configure coturn quotas before enabling it.`,
  },
  migrations: {
    up: async () => {},
    down: IMPOSSIBLE,
  },
})
