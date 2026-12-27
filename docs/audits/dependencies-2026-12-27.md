# Dependency audit — 27 December 2026

All eight npm projects passed both `npm audit` and `npm audit --omit=dev --audit-level=high` after clean installs with Node 22.23.5. The weekly workflow now includes the browser extension.

## Findings

The baseline at `638d7fc1` had 12 npm findings. Counts include packages affected through their dependencies, so several entries can share a root cause.

| Project | Full audit before | Full audit after | Production after | Resolution |
| --- | ---: | ---: | ---: | --- |
| Worker | 9 | 0 | 0 | Removed `link-preview-js` and its Cheerio tree. The existing Cloudflare `HTMLRewriter` collector now handles the whole bounded response in one pass. |
| PWA | 2 | 0 | 0 | Updated development dependencies to resolve `cross-spawn` 7.1.2 and `minimatch` 11.0.28. |
| Browser extension | 1 | 0 | 0 | Upgraded Vite from 8.3.4 to 8.4.6 to address the development server advisory. |
| CLI, core, Nostr runtime, push relay and StartOS wrapper | 0 | 0 | 0 | Refreshed manifests and lockfiles. |

`pip-audit` found no known vulnerabilities in the 24 packages resolved for the Hermes plugin and voice extras on Python 3.12. This covers the plugin dependencies, excluding the separate Hermes Agent host. The plugin pins `ptts` 0.10.1 because Hermes Agent's three-day release cutoff excluded 0.10.2 during testing.

The four Swift resolution files agree on CryptoSwift 1.10.0 and swift-secp256k1 0.25.1. Both matched their latest stable tags. OSV returned no advisories for the pinned versions or commits. Native dependencies were unchanged and native builds were outside this check.

## Compatibility and verification

- The PWA and StartOS wrapper retain TypeScript 6.0.3. The PWA's `typescript-eslint` 8.77.0 requires TypeScript below 6.1. An isolated TypeScript 7.1.2 trial passed the StartOS type check but failed in the `@vercel/ncc` TypeScript loader. The other TypeScript projects use 7.1.2.
- PWA lint, type checks and production build passed. Vitest reported 936 passing and 14 skipped. Splitting shared cryptography by usage kept wallet-only modules out of startup. The initial download measured 403.7 KB gzipped against a 440 KB budget.
- All eight extension test files passed, along with type checking and the build. The CLI passed 256 tests, core passed 212 and the Nostr runtime passed 101.
- The Worker passed type checking and 108 tests. Four local Wrangler fixtures covered streamed titles, relative assets, social metadata on a large page, JSON-LD, body fallbacks and URL filtering.
- The push relay passed 126 tests and its Docker image built locally. The StartOS wrapper passed four tests, type checking and bundling. The relay version is 0.6.2. The wrapper still references the published 0.6.1 image pending availability of 0.6.2 for both architectures.
- All 194 Hermes integration tests passed on Python 3.14 with Hermes Agent v1.1.1 and the plugin enabled in an isolated profile.

These checks cover known dependency advisories and local regressions. They do not assess deployed systems, container OS packages or live user accounts. No image or application was published.
