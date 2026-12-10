import { IMPOSSIBLE, VersionInfo } from '@start9labs/start-sdk'

export const current = VersionInfo.of({
  version: '0.5.4:0',
  releaseNotes: {
    en_US: `**Role-aware bot command catalogs**

- Accepts authenticated kind 30078 \`taskify-bot-commands\` catalogs and serves them to explicit author queries.
- Keeps only the newest replaceable catalog and rejects mismatched authors or malformed catalogs.
- Lets Taskify retrieve the published role-aware command list through this relay.`,
  },
  migrations: {
    up: async () => {},
    down: IMPOSSIBLE,
  },
})
