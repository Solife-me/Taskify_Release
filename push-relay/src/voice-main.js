import { readFileSync } from 'node:fs'
import { createVoiceServer } from './voice.js'

const config = JSON.parse(readFileSync(process.env.VOICE_CONFIG_PATH ?? '/voice/config.json', 'utf8'))
// Only the paired first-party services exchange tickets. No cross-service
// access to the APNs signing key, TURN secret or device database.
async function wake(ticket) {
  const response = await fetch('https://push.solife.me/v1/call-wake', {
    method: 'POST', headers: { authorization: 'Bearer ' + ticket },
    signal: AbortSignal.timeout(8000), redirect: 'error',
  })
  if (!response.ok) throw Error('Wake unavailable')
}
createVoiceServer(config, {
  wake: config.endpoint === 'wss://voice.solife.me/v1' ? wake : null,
}).listen(Number(process.env.PORT || 8081))
