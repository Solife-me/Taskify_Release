import { readFileSync } from 'node:fs'
import { createVoiceServer } from './voice.js'

const config = JSON.parse(readFileSync(process.env.VOICE_CONFIG_PATH ?? '/voice/config.json', 'utf8'))
createVoiceServer(config).listen(Number(process.env.PORT || 8081))
