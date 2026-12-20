import { i18n } from './i18n'
export { createBackup } from './backups'
export { main } from './main'
export { init, uninit } from './init'
export { actions } from './actions'
import { buildManifest } from '@start9labs/start-sdk'
import { dependencies } from './dependencies'
import { manifest as sdkManifest } from './manifest'
import { versionGraph } from './versions'

export const manifest = buildManifest({
  versionGraph,
  manifest: sdkManifest,
  dependencies,
  i18n,
})
