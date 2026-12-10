import { IMPOSSIBLE, VersionInfo } from '@start9labs/start-sdk'

export const current = VersionInfo.of({
  version: '0.5.3:0',
  releaseNotes: {
    en_US: `**Signed Nostr reports**

- Accepts signed NIP-56 reports that reference a gift wrap addressed to the reporter.
- Keeps reports in an operator-only queue for up to 30 days. Run \`node src/list-reports.js\` in the relay container to review them.

**Updating from before 0.5.0**

- The first start imports the relay's data into its SQLite database, which can take a minute or more. This cannot be undone by installing an older version.`,
  },
  migrations: {
    up: async () => {},
    down: IMPOSSIBLE,
  },
})
