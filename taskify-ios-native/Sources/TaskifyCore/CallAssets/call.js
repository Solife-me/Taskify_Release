// Bundled locally in both the PWA and native apps. Signing stays in the host.
export function mountCall(root, { endpoint, bot, account, sign, verify, dismiss, name, resize }) {
  const panel = document.createElement("section")
  panel.style.cssText = "display:grid;justify-items:center;align-content:center;gap:18px;background:#101e30;color:#f7fbff;font:16px system-ui;text-align:center;padding:32px 20px;min-height:340px;box-sizing:border-box;border-radius:22px"
  root.append(panel)
  function element(tag, text, style) {
    const node = document.createElement(tag)
    node.textContent = text
    node.style.cssText = style
    panel.append(node)
    return node
  }
  const title = element("strong", name || "Bot voice call", "font-size:22px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;max-width:100%")
  const status = element("div", new URL(endpoint).host, "color:#b7cfec;overflow-wrap:anywhere")
  status.setAttribute("role", "status")
  const privacy = element("label", " Relay only · hide my IP from bot", "cursor:pointer")
  const check = document.createElement("input")
  check.type = "checkbox"
  privacy.prepend(check)
  const transcript = element("label", " Save transcript in this DM", "cursor:pointer")
  const save = document.createElement("input")
  save.type = "checkbox"
  transcript.prepend(save)
  const button = "border:0;border-radius:32px;min-width:160px;padding:14px;font:600 16px system-ui;cursor:pointer;"
  const start = element("button", "Start call", button + "background:#6de2bf;color:#092725")
  const leave = element("button", "Cancel", button + "background:#a82d45;color:white")
  const audio = element("audio", "", "display:none")
  audio.autoplay = true
  const id = Array.from(crypto.getRandomValues(new Uint8Array(32)), n => n.toString(16).padStart(2, "0")).join("")
  let socket, pc, mic, challenge, accept, timeout, clock, started, closed = false

  if (resize) {
    // Compact mode only changes layout. The socket, media tracks and audio
    // element stay attached to this same page for the entire call.
    const header = element("button", "", "border:0;background:transparent;color:inherit;font:inherit;cursor:pointer;display:grid;justify-items:center;gap:6px;min-width:0;max-width:100%;padding:0")
    header.type = "button"
    header.setAttribute("aria-label", "Minimize call")
    const hint = element("span", "⌄  Minimize call", "color:#6de2bf;font:600 14px system-ui")
    header.append(title, status, hint)
    panel.prepend(header)
    const style = element("style", "", "")
    panel.dataset.callPanel = "expanded"
    style.textContent = `
      [data-call-panel] {grid-template-columns:minmax(0,1fr)}
      [data-call-panel="compact"] {display:flex!important;align-items:center;justify-content:flex-start;gap:6px!important;min-height:56px!important;height:56px;padding:5px 8px!important;border-radius:18px!important}
      [data-call-panel="compact"] label, [data-call-panel="compact"] span, [data-call-panel="compact"] audio,
      [data-call-panel="compact"] button[data-start] {display:none!important}
      [data-call-panel="compact"] button:first-child {flex:1;justify-items:start!important;text-align:left;gap:1px!important;height:44px;align-content:center;padding-left:6px!important}
      [data-call-panel="compact"] strong {font-size:15px!important}
      [data-call-panel="compact"] strong::before {content:"↗  ";color:#6de2bf}
      [data-call-panel="compact"] [role="status"] {font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:100%}
      [data-call-panel="compact"] button:not(:first-child) {flex-shrink:0;white-space:nowrap;min-width:0!important;min-height:44px;padding:8px 10px!important;font-size:14px!important}
    `
    start.dataset.start = "true"
    header.onclick = () => {
      const compact = panel.dataset.callPanel !== "compact"
      panel.dataset.callPanel = compact ? "compact" : "expanded"
      header.setAttribute("aria-label", compact ? "Expand call" : "Minimize call")
      resize(compact)
    }
  }

  function stop(message) {
    if (closed) return
    closed = true
    clearTimeout(timeout)
    clearInterval(clock)
    mic?.getTracks().forEach(t => t.stop())
    pc?.close()
    socket?.close()
    audio.srcObject = null
    start.hidden = privacy.hidden = transcript.hidden = true
    leave.textContent = "Close"
    status.textContent = message
  }
  leave.onclick = () => { stop("Ended"); dismiss() }
  async function send(op, fields = {}) {
    const event = await sign(JSON.stringify({ op, endpoint, challenge, to: bot, id, ...fields }))
    if (!closed) socket.send(JSON.stringify(event))
  }
  async function signal(frame) {
    if (closed) return
    if (frame.type === "challenge" && !challenge && /^[a-f0-9]{64}$/.test(frame.challenge)) {
      challenge = frame.challenge
      status.textContent = "Waiting for bot…"
      return send("call", { transcript: save.checked ? "yes" : "no" })
    }
    if (frame.type === "ended") return stop(accept ? "Call ended" : "Bot declined or disconnected before answering")
    const event = frame.event
    if (event.kind !== 20078 || event.pubkey !== bot || !Number.isSafeInteger(event.created_at) ||
        Math.abs(Date.now()/1000 - event.created_at) > 60 || !(await verify(event))) throw Error()
    if (closed) return
    const msg = JSON.parse(event.content)
    if (msg.id !== id || msg.to !== account || msg.endpoint !== endpoint || msg.op !== frame.type) throw Error()
    if (msg.op === "answer" && pc && msg.accept === accept) {
      return pc.setRemoteDescription({ type: "answer", sdp: msg.sdp })
    }
    if (msg.op !== "accept" || accept) throw Error()
    accept = event.id
    if (check.checked && !frame.ice.some(server => /^turns?:/.test(server.urls))) {
      return stop("Relay-only calling is unavailable")
    }
    // Don't open the microphone for offline bots or unauthenticated answers.
    status.textContent = "Starting microphone…"
    try {
      mic = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true } })
    } catch {
      return stop("Microphone unavailable. Check microphone access in Settings.")
    }
    if (closed) return mic.getTracks().forEach(t => t.stop())
    status.textContent = "Connecting audio…"
    pc = new RTCPeerConnection({ iceServers: frame.ice, iceTransportPolicy: check.checked ? "relay" : "all" })
    pc.ontrack = ({ track }) => {
      audio.srcObject = new MediaStream([track])
      audio.play().catch(() => {
        if (!closed) {
          audio.controls = true
          audio.style.display = "block"
        }
      })
    }
    pc.onconnectionstatechange = () => {
      if (closed) return
      if (pc.connectionState === "failed") return stop("Connection lost")
      if (pc.connectionState === "connected" && !started) {
        clearTimeout(timeout)
        started = Date.now()
        start.hidden = false
        delete start.dataset.start
        start.textContent = "Mute"
        start.onclick = () => {
          const track = mic.getAudioTracks()[0]
          track.enabled = !track.enabled
          start.textContent = track.enabled ? "Mute" : "Unmute"
        }
        const update = () => {
          const elapsed = Math.floor((Date.now() - started)/1000)
          status.textContent = (pc.connectionState === "connected" ? "Connected · " : "Reconnecting · ") +
            Math.floor(elapsed/60) + ":" + String(elapsed%60).padStart(2,"0")
        }
        update()
        clock = setInterval(update, 1000)
      }
    }
    pc.addTrack(mic.getAudioTracks()[0], mic)
    await pc.setLocalDescription(await pc.createOffer())
    // Non-trickle ICE keeps the candidates and fingerprints in one signed SDP.
    if (pc.iceGatheringState !== "complete") await new Promise(resolve => {
      const limit = setTimeout(resolve, 8000)
      pc.onicegatheringstatechange = () => {
        if (pc.iceGatheringState === "complete") { clearTimeout(limit); resolve() }
      }
    })
    if (closed) return
    const sdp = pc.localDescription.sdp
    if (!sdp.includes("a=candidate:")) return stop("No audio route available")
    await send("offer", { sdp, accept })
  }
  start.onclick = async () => {
    start.hidden = privacy.hidden = transcript.hidden = true
    status.textContent = "Connecting to voice relay…"
    leave.textContent = "End call"
    try {
      timeout = setTimeout(() => stop("Call timed out"), 40000)
      socket = new WebSocket(endpoint)
      socket.onclose = ({ code }) => {
        if (!challenge) return stop("Could not reach the voice relay. Check your connection.")
        if (!accept && code === 1008) return stop("Call refused. The bot may be offline or busy. Wait a few seconds and retry.")
        if (!accept) return stop("Voice relay disconnected before the bot answered")
        stop(started ? "Voice relay disconnected" : "Voice relay disconnected during audio setup")
      }
      socket.onmessage = async e => {
        try { await signal(JSON.parse(e.data)) } catch { stop("Could not verify or connect this call") }
      }
    } catch { stop("Could not open the voice relay connection") }
  }
  return () => { stop("Ended"); panel.remove() }
}
