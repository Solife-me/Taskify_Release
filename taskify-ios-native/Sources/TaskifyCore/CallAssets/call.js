// Bundled locally in both the PWA and native apps. Signing stays in the host.
const hexToken = value => typeof value === "string" && /^[a-f0-9]{64}$/.test(value)

async function verifiedSignal(event, verify) {
  if (event?.kind !== 20078 || !Number.isSafeInteger(event.created_at) ||
      Math.abs(Date.now()/1000 - event.created_at) > 60 || !(await verify(event))) throw Error()
  return JSON.parse(event.content)
}

// Keep the registration socket through the call. A new connection would have a
// different challenge and could not answer this invitation.
export function listenForCalls(root, { endpoint, account, sign, auth, verify, present, dismiss, resize }) {
  let disposed = false, socket, retry, disposePanel
  let delay = 2000
  function reconnect() {
    if (disposed || disposePanel) return
    retry = setTimeout(connect, delay)
    delay = Math.min(60000, delay * 2)
  }
  function connect() {
    if (disposed) return
    try { socket = new WebSocket(endpoint) } catch { return reconnect() }
    const ws = socket
    let challenge, authID, stage = "challenge"
    const watchdog = setTimeout(() => ws.close(), 15000)
    ws.onclose = () => {
      clearTimeout(watchdog)
      reconnect()
    }
    async function receive(frame) {
      if (stage === "challenge" && frame.type === "challenge" && hexToken(frame.challenge)) {
        challenge = frame.challenge
        stage = "auth"
        const event = await sign(JSON.stringify({ op: "register", endpoint, challenge }))
        return ws.send(JSON.stringify(event))
      }
      if (stage === "auth" && frame[0] === "AUTH" && hexToken(frame[1])) {
        const signed = await auth(frame[1])
        authID = signed.id
        stage = "ok"
        return ws.send(JSON.stringify(["AUTH", signed]))
      }
      if (stage === "ok" && frame[0] === "OK" && frame[1] === authID && frame[2] === true) {
        stage = "registering"
        return
      }
      if (stage === "registering" && frame.type === "registered") {
        stage = "ready"
        clearTimeout(watchdog)
        delay = 2000
        return
      }
      if (stage !== "ready" || frame.type !== "call") throw Error()
      stage = "ringing"
      const event = frame.event
      const msg = await verifiedSignal(event, verify)
      if (msg.op !== "call" || msg.peer !== "v1" || msg.endpoint !== endpoint || msg.to !== account ||
          !hexToken(msg.id) || !hexToken(event.pubkey) || event.pubkey === account) throw Error()
      if (disposed || ws.readyState !== 1) return
      const name = await present(event.pubkey)
      if (disposed) return
      if (!name) return ws.close()
      if (ws.readyState !== 1) return dismiss()
      disposePanel = mountCall(root, {
        endpoint, bot: event.pubkey, account, sign, verify, name, resize, peer: true,
        incoming: { socket: ws, challenge, id: msg.id },
        dismiss() {
          disposePanel?.()
          disposePanel = undefined
          dismiss()
          connect()
        },
      })
    }
    // Serialize WebKit bridge replies, including a hangup while checking the caller.
    let queue = Promise.resolve()
    function register(e) {
      queue = queue.then(() => {
        if (disposed || ws.readyState !== 1) return
        if (ws.onmessage !== register) return ws.onmessage(e)
        return receive(JSON.parse(e.data))
      }).catch(() => ws.close())
      return queue
    }
    ws.onmessage = register
  }
  connect()
  return () => {
    disposed = true
    clearTimeout(retry)
    if (disposePanel) disposePanel()
    else socket?.close()
  }
}

export function mountCall(root, { endpoint, bot, account, sign, verify, dismiss, name, resize, peer = false, incoming }) {
  const panel = document.createElement("section")
  panel.dataset.callPanel = "expanded"
  root.append(panel)
  function element(parent, tag, className, text = "") {
    const node = document.createElement(tag)
    node.className = className
    node.textContent = text
    if (tag === "button") node.type = "button"
    parent.append(node)
    return node
  }
  const paths = {
    wave: "M3 10v4m4-8v12m5-16v20m5-15v10m4-7v4",
    down: "M5 9l7 7 7-7",
    up: "M5 15l7-7 7 7",
    shield: "M12 2l8 3v6c0 5-3 8-8 11-5-3-8-6-8-11V5z M8.5 11.5l2.5 2.5 4.5-5",
    transcript: "M6 3h12a3 3 0 0 1 3 3v9a3 3 0 0 1-3 3H9l-6 4V6a3 3 0 0 1 3-3z M8 8h8m-8 5h5",
    phone: "M5 3h4l2 5-3 2a17 17 0 0 0 6 6l2-3 5 2v4a2 2 0 0 1-2 2A18 18 0 0 1 3 5a2 2 0 0 1 2-2z",
    hangup: "M2 15v-3q10-8 20 0v3q0 2-2 2l-4-1v-4q-4-1-8 0v4l-4 1q-2 0-2-2z",
    mic: "M9 5a3 3 0 0 1 6 0v7a3 3 0 0 1-6 0z M5 11a7 7 0 0 0 14 0m-7 7v4",
    muted: "M3 3l18 18M9 5a3 3 0 0 1 6 0v6M9 9v3a3 3 0 0 0 4 3M5 11a7 7 0 0 0 11 6m3-6v2m-7 5v4",
  }
  function icon(key) {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg")
    svg.setAttribute("viewBox", "0 0 24 24")
    svg.setAttribute("aria-hidden", "true")
    const path = document.createElementNS(svg.namespaceURI, "path")
    path.setAttribute("d", paths[key])
    svg.append(path)
    return svg
  }
  element(panel, "style", "").textContent = `
    [data-call-panel] {
      --call-accent:var(--accent,#0a84ff); --call-on:var(--accent-on,#061428);
      display:flex;flex-direction:column;align-items:stretch;justify-content:center;gap:20px;
      color:#f8f8fc;background:#27272b;background-image:radial-gradient(ellipse at 50% 0%,color-mix(in srgb,var(--call-accent) 14%,transparent),transparent 65%);
      font:16px/1.3 system-ui,sans-serif;text-align:center;box-sizing:border-box;
      padding:24px 18px;min-height:380px;box-shadow:inset 0 0 0 1px #ffffff1a;border-radius:inherit;
    }
    [data-call-panel] [hidden] {display:none}
    [data-call-panel] svg {width:21px;height:21px;flex:none;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
    [data-call-panel] button {background:none;border:0;color:inherit;cursor:pointer;font:inherit;padding:0;min-height:44px;touch-action:manipulation}
    [data-call-panel] button:active {opacity:.75}
    [data-call-panel] :focus-visible {outline:2px solid white;outline-offset:2px}
    .call-heading {display:grid;grid-template-columns:minmax(0,1fr);justify-items:center;gap:4px;position:relative;text-align:center}
    .call-emblem,.call-chevron {display:grid;place-items:center;border-radius:50%;background:#ffffff12}
    .call-emblem {height:62px;width:62px;background:var(--call-accent);color:var(--call-on);margin-bottom:6px;box-shadow:0 0 0 6px #ffffff09}
    .call-emblem svg {width:32px;height:32px}
    .call-chevron {width:40px;height:40px;position:absolute;right:0;top:0}
    .call-heading strong,.call-status {max-width:100%;overflow:hidden;text-overflow:ellipsis}
    .call-heading strong {font-size:23px;white-space:nowrap;letter-spacing:-.4px}
    .call-status {font-size:14px;color:#c7cfe0;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
    .call-options {border-radius:18px;background:#ffffff0b;box-shadow:inset 0 0 0 1px #ffffff12;padding:0 14px}
    .call-options label {display:flex;align-items:center;text-align:left;gap:12px;min-height:60px;cursor:pointer}
    .call-options label+label {border-top:1px solid #ffffff16}
    .call-options svg {color:#c7cfe0}
    .call-options b {font-size:15px;font-weight:600}
    .call-options small {display:block;font-size:13px;color:#c7cfe0}
    .call-options input {appearance:none;border:none;box-sizing:border-box;margin:0 0 0 auto;flex:none;width:46px;height:28px;padding:3px;background:#616168;border-radius:18px;cursor:pointer}
    .call-options input::before {content:"";display:block;width:22px;height:22px;background:white;border-radius:50%;box-shadow:0 1px 4px #0004}
    .call-options input:checked {background:var(--call-accent)}
    .call-options input:checked::before {transform:translateX(18px)}
    .call-actions {display:flex;gap:10px}
    .call-actions button {display:flex;justify-content:center;align-items:center;gap:8px;flex:1;min-height:50px;border-radius:30px;background:#ffffff14;font-weight:600;white-space:nowrap}
    .call-actions .call-start {flex:1.5;background:var(--call-accent);color:var(--call-on)}
    .call-actions .call-end {background:#d83442;color:white}
    .call-actions [aria-pressed="true"] {background:white;color:#242428}
    .call-audio {max-width:100%;align-self:center}
    [data-call-panel="compact"] {flex-direction:row;align-items:center;gap:6px;min-height:56px;height:56px;padding:6px 8px}
    [data-call-panel="compact"] .call-heading {flex:1;min-width:0;grid-template-columns:28px minmax(0,1fr);gap:0 4px;justify-items:start;text-align:left;align-content:center}
    [data-call-panel="compact"] .call-chevron {position:static;grid-row:1/3;align-self:center;width:28px;height:28px}
    [data-call-panel="compact"] .call-heading strong {font-size:15px}
    [data-call-panel="compact"] .call-status {white-space:nowrap;font-size:12px}
    [data-call-panel="compact"] .call-actions {gap:6px}
    [data-call-panel="compact"] .call-actions button {min-height:44px;font-size:14px;padding:0 12px}
    [data-call-panel="compact"] :is(.call-emblem,.call-options,.call-start,.call-audio,.call-actions svg) {display:none}
    @media (max-width:340px) {
      .call-options label {gap:8px}
      .call-options svg {display:none}
      .call-actions button {font-size:14px;gap:5px}
    }
  `
  const header = element(panel, resize ? "button" : "div", "call-heading")
  const emblem = element(header, "span", "call-emblem")
  emblem.append(icon("wave"))
  if (resize) {
    // Keep the same WebRTC session and media elements when the host resizes.
    const chevron = element(header, "span", "call-chevron")
    chevron.append(icon("down"))
    header.setAttribute("aria-label", "Minimize call")
    header.onclick = () => {
      const compact = panel.dataset.callPanel !== "compact"
      panel.dataset.callPanel = compact ? "compact" : "expanded"
      header.setAttribute("aria-label", compact ? "Expand call" : "Minimize call")
      chevron.replaceChildren(icon(compact ? "up" : "down"))
      resize(compact)
    }
  }
  const title = element(header, "strong", "", name || "Voice call")
  const status = element(header, "span", "call-status", (incoming ? "Incoming call · " : "") + new URL(endpoint).host)
  status.setAttribute("role", "status")
  if (resize) {
    // The button's action label otherwise masks the contact and call state in VoiceOver.
    status.id = "bot-call-status"
    title.id = "bot-call-name"
    header.setAttribute("aria-describedby", "bot-call-name bot-call-status")
  }
  const options = element(panel, "div", "call-options")
  function option(symbol, title, detail) {
    const row = element(options, "label", "")
    row.append(icon(symbol))
    const copy = element(row, "span", "")
    element(copy, "b", "", title)
    element(copy, "small", "", detail)
    const input = element(row, "input", "")
    input.type = "checkbox"
    return input
  }
  const check = option("shield", "Relay only", peer ? "Hide my IP from the other person" : "Hide my IP from the bot")
  const save = !peer && option("transcript", "Save transcript", "Keep a copy in this chat")
  const actions = element(panel, "div", "call-actions")
  const start = element(actions, "button", "call-start", incoming ? "Answer" : "Start call")
  start.prepend(icon("phone"))
  const leave = element(actions, "button", incoming ? "call-end" : "", incoming ? "Decline" : "Cancel")
  const audio = element(panel, "audio", "call-audio")
  audio.autoplay = true
  const id = incoming?.id ?? Array.from(crypto.getRandomValues(new Uint8Array(32)), n => n.toString(16).padStart(2, "0")).join("")
  let socket = incoming?.socket, challenge = incoming?.challenge
  let pc, mic, accept, ice, timeout, clock, started, opening = false, closed = false

  function stop(message) {
    if (closed) return
    closed = true
    clearTimeout(timeout)
    clearInterval(clock)
    mic?.getTracks().forEach(t => t.stop())
    pc?.close()
    socket?.close()
    audio.srcObject = null
    start.hidden = options.hidden = true
    leave.className = ""
    leave.textContent = "Close"
    emblem.replaceChildren(icon("hangup"))
    status.setAttribute("aria-live", "polite")
    status.textContent = message
  }
  leave.onclick = () => { stop("Ended"); dismiss() }
  async function send(op, fields = {}) {
    const event = await sign(JSON.stringify({ op, endpoint, challenge, to: bot, id, ...fields }))
    if (closed) return
    if (op === "accept") accept = event.id
    socket.send(JSON.stringify(event))
  }
  async function signal(frame) {
    if (closed) return
    if (!incoming && frame.type === "challenge" && !challenge && hexToken(frame.challenge)) {
      challenge = frame.challenge
      status.textContent = peer ? "Calling…" : "Waiting for bot…"
      return send("call", peer ? { peer: "v1" } : { transcript: save.checked ? "yes" : "no" })
    }
    if (frame.type === "ended" && frame.id === id) {
      stop(accept ? "Call ended" : peer ? "Call declined or unanswered" : "Bot declined or disconnected before answering")
      if (incoming && !accept) dismiss()
      return
    }
    if (incoming && accept && frame.type === "ice" && frame.id === id && !ice) {
      ice = frame.ice
      return
    }
    const event = frame.event
    if (event?.pubkey !== bot) throw Error()
    const msg = await verifiedSignal(event, verify)
    if (closed) return
    if (msg.id !== id || msg.to !== account || msg.endpoint !== endpoint || msg.op !== frame.type) throw Error()
    if (!incoming && msg.op === "answer" && pc && msg.accept === accept) {
      return pc.setRemoteDescription({ type: "answer", sdp: msg.sdp })
    }
    if (opening) throw Error()
    if (incoming) {
      if (msg.op !== "offer" || !accept || msg.accept !== accept || !ice) throw Error()
    } else {
      if (msg.op !== "accept" || accept || (peer && msg.peer !== "v1")) throw Error()
      accept = event.id
      clearTimeout(timeout)
      timeout = setTimeout(() => stop("Call timed out"), 40000)
      ice = frame.ice
    }
    opening = true
    if (check.checked && !ice.some(server => /^turns?:/.test(server.urls))) {
      return stop("Relay-only calling is unavailable")
    }
    // The caller needs a signed acceptance. The answering side also needs
    // the matching signed offer before either microphone or ICE gathering starts.
    status.textContent = "Starting microphone…"
    try {
      mic = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true } })
    } catch {
      return stop("Microphone unavailable. Check microphone access in Settings.")
    }
    if (closed) return mic.getTracks().forEach(t => t.stop())
    status.textContent = "Connecting audio…"
    pc = new RTCPeerConnection({ iceServers: ice, iceTransportPolicy: check.checked ? "relay" : "all" })
    pc.ontrack = ({ track }) => {
      audio.srcObject = new MediaStream([track])
      audio.play().catch(() => {
        if (!closed) audio.controls = true
      })
    }
    pc.onconnectionstatechange = () => {
      if (closed) return
      if (pc.connectionState === "failed") return stop("Connection lost")
      if (pc.connectionState === "connected" && !started) {
        clearTimeout(timeout)
        started = Date.now()
        start.hidden = false
        start.className = ""
        start.replaceChildren(icon("mic"), "Mute")
        start.setAttribute("aria-pressed", "false")
        status.setAttribute("aria-live", "off")
        start.onclick = () => {
          const track = mic.getAudioTracks()[0]
          track.enabled = !track.enabled
          start.replaceChildren(icon(track.enabled ? "mic" : "muted"), track.enabled ? "Mute" : "Unmute")
          start.setAttribute("aria-pressed", String(!track.enabled))
          emblem.replaceChildren(icon(track.enabled ? "wave" : "muted"))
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
    if (incoming) await pc.setRemoteDescription({ type: "offer", sdp: msg.sdp })
    await pc.setLocalDescription(incoming ? await pc.createAnswer() : await pc.createOffer())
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
    await send(incoming ? "answer" : "offer", { sdp, accept })
  }
  function handleMessages() {
    socket.onmessage = async e => {
      try { await signal(JSON.parse(e.data)) } catch { stop("Could not verify or connect this call") }
    }
  }
  if (incoming) {
    handleMessages()
    socket.onclose = () => {
      if (closed) return
      stop("Voice relay disconnected")
      if (!accept) dismiss()
    }
    timeout = setTimeout(() => { stop("Missed call"); dismiss() }, 35000)
  }
  start.onclick = async () => {
    if (closed || start.hidden) return
    start.hidden = options.hidden = true
    status.textContent = "Connecting to voice relay…"
    leave.className = "call-end"
    leave.replaceChildren(icon("hangup"), "End call")
    try {
      clearTimeout(timeout)
      timeout = setTimeout(() => stop("Call timed out"), 40000)
      if (incoming) {
        status.textContent = "Answering…"
        return await send("accept", { peer: "v1" })
      }
      socket = new WebSocket(endpoint)
      socket.onclose = ({ code }) => {
        if (!challenge) return stop("Could not reach the voice relay. Check your connection.")
        if (peer && !accept) return stop("No answer. They may be offline or busy.")
        if (!accept && code === 1008) return stop("Call refused. The bot may be offline or busy. Wait a few seconds and retry.")
        if (!accept) return stop("Voice relay disconnected before the bot answered")
        stop(started ? "Voice relay disconnected" : "Voice relay disconnected during audio setup")
      }
      handleMessages()
    } catch { stop("Could not open the voice relay connection") }
  }
  return () => { stop("Ended"); panel.remove() }
}
