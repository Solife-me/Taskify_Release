"""Optional live calls. Only the call's own gateway turn may write its audio."""
import asyncio
from collections import deque
import contextvars
from fractions import Fraction
import json
import logging
import re
import tempfile
import time
import wave

import av
import nostr_sdk as ns
import webrtcvad
from aiortc import AudioStreamTrack, RTCConfiguration, RTCIceServer, RTCPeerConnection, RTCSessionDescription
from websockets.asyncio.client import connect

log = logging.getLogger(__name__)
current = contextvars.ContextVar("taskify_voice_turn", default=None)
HEX = re.compile("[0-9a-f]{64}")


def signed(keys, content):
    builder = ns.EventBuilder(ns.Kind(20078), json.dumps(content, separators=(",", ":")))
    return sign_builder(keys, builder)


def sign_builder(keys, builder):
    if hasattr(builder, "finalize_unsigned"):
        event = builder.finalize_unsigned(keys.public_key()).sign(keys)
    else:
        event = builder.sign_with_keys(keys)
    return event.as_json()


def verified(raw, endpoint, recipient):
    event = ns.Event.from_json(json.dumps(raw))
    if not event.verify() or raw["kind"] != 20078 or abs(time.time() - raw["created_at"]) > 60:
        raise ValueError("invalid call signature")
    msg = json.loads(event.content())
    if msg["to"] != recipient or msg["endpoint"] != endpoint or not HEX.fullmatch(msg["id"]):
        raise ValueError("wrong call target")
    return event.author().to_hex(), msg


class Playout(AudioStreamTrack):
    """Paced mono PCM with at most two seconds of pending audio."""
    def __init__(self):
        super().__init__()
        self.queue = asyncio.Queue(100)
        self.pts = 0
        self.tick = 0

    def clear(self):
        while not self.queue.empty():
            self.queue.get_nowait()

    async def recv(self):
        self.tick = max(self.tick + .02, time.monotonic())
        await asyncio.sleep(max(0, self.tick - time.monotonic()))
        frame = self.queue.get_nowait() if not self.queue.empty() else av.AudioFrame(
            format="s16", layout="mono", samples=960)
        if not frame.sample_rate:
            frame.planes[0].update(bytes(frame.planes[0].buffer_size))
        frame.sample_rate = 48000
        frame.time_base = Fraction(1, 48000)
        frame.pts = self.pts
        self.pts += frame.samples
        return frame


class Turn:
    def __init__(self, call):
        self.call = call
        self.audible = False
        self.aborted = False
        self.resampler = av.AudioResampler(format="s16", layout="mono", rate=48000, frame_size=960)
        self.pending = b""

    def active(self):
        return self.call.turn is self and not self.aborted and not self.call.closed

    async def write(self, chunk, rate):
        if not self.active():
            return
        chunk = self.pending + chunk
        size = len(chunk) // 2
        self.pending = chunk[size * 2:]
        if size:
            frame = av.AudioFrame(format="s16", layout="mono", samples=size)
            frame.sample_rate = rate
            frame.planes[0].update(chunk[:size * 2])
            await self.push(frame)

    async def push(self, frame):
        for item in self.resampler.resample(frame):
            while self.active() and self.call.out.queue.full():
                await asyncio.sleep(.01)
            if not self.active():
                return
            self.call.out.queue.put_nowait(item)
            self.audible = True

    async def speak(self, text):
        # ctx.media's provider callback runs on a worker thread. Backpressure
        # keeps a fast provider from buffering a whole response in memory.
        loop = asyncio.get_running_loop()

        def receive(chunk, rate):
            if self.aborted:
                return False
            asyncio.run_coroutine_threadsafe(self.write(chunk, rate), loop).result(timeout=15)
            return not self.aborted

        def synthesize():
            media = self.call.service.media
            if media.stream_pcm(text, receive) or self.audible or self.aborted:
                return
            for path in media.synthesize(text).paths:
                with av.open(str(path)) as source:
                    converter = av.AudioResampler(format="s16", layout="mono", rate=48000)
                    for frame in source.decode(audio=0):
                        for pcm in converter.resample(frame):
                            if not receive(bytes(pcm.planes[0])[:pcm.samples * 2], 48000):
                                return

        if self.active() and not self.audible:
            await asyncio.to_thread(synthesize)
            if self.active():
                await self.push(None)


def transcribe(media, pcm):
    with tempfile.NamedTemporaryFile(suffix=".wav") as file:
        with wave.open(file.name, "wb") as audio:
            audio.setparams((1, 2, 16000, 0, "NONE", ""))
            audio.writeframes(pcm)
        return media.transcribe(file.name).text.strip()


class Call:
    def __init__(self, service, peer, call_id, transcript=False):
        self.service, self.peer, self.id = service, peer, call_id
        self.out = Playout()
        self.pc = self.turn = self.reader = self.worker = None
        self.ice = []
        self.closed = False
        self.transcript = [] if transcript else None
        self.length = 0

    def record(self, label, text):
        if self.transcript is not None and self.length < 12000:
            line = (label + ": " + text)[:12000 - self.length]
            self.transcript.append(line)
            self.length += len(line) + 2

    def allowed(self):
        return not self.closed and self.service.allowed(self.peer)

    def interrupt(self):
        if self.turn:
            self.turn.aborted = True
        self.out.clear()

    async def close(self):
        self.closed = True
        self.interrupt()
        tasks = [task for task in (self.reader, self.worker) if task]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.out.stop()
        if self.pc:
            await self.pc.close()

    async def answer(self, sdp):
        if self.pc or not self.allowed() or not re.search(r"^a=fingerprint:sha-256 ", sdp, re.M | re.I):
            raise ValueError("invalid offer")
        if re.findall(r"^m=(\w+)", sdp, re.M) != ["audio"]:
            raise ValueError("expected one audio track")
        pc = self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[
            RTCIceServer(**server) for server in self.ice
        ]))
        pc.addTrack(self.out)

        @pc.on("track")
        def track_received(track):
            self.reader = asyncio.create_task(self.listen(track))

        await pc.setRemoteDescription(RTCSessionDescription(type="offer", sdp=sdp))
        await pc.setLocalDescription(await pc.createAnswer())
        return pc.localDescription.sdp

    async def listen(self, track):
        vad = webrtcvad.Vad(2)
        resample = av.AudioResampler(format="s16", layout="mono", rate=16000, frame_size=320)
        lead = deque(maxlen=10)
        frames = []
        speech = silence = 0
        while not self.closed:
            for frame in resample.resample(await track.recv()):
                data = bytes(frame.planes[0])[:640]
                talking = vad.is_speech(data, 16000)
                if not frames:
                    lead.append(data)
                    speech = speech + 1 if talking else 0
                    if speech < 4:
                        continue
                    self.interrupt()
                    frames = list(lead)
                    lead.clear()
                    silence = 0
                    continue
                frames.append(data)
                silence = 0 if talking else silence + 1
                if silence < 22 and len(frames) < 1500:
                    continue
                if self.worker and not self.worker.done():
                    self.worker.cancel()
                self.turn = Turn(self)
                self.worker = asyncio.create_task(self.process(self.turn, b"".join(frames)))
                frames, speech = [], 0

    async def process(self, turn, pcm):
        try:
            text = await asyncio.to_thread(transcribe, self.service.media, pcm)
            if not text or not turn.active() or not self.allowed():
                return
            self.record("You", text)
            token = current.set(turn)
            try:
                await self.service.dispatch(self.peer, text)
            finally:
                current.reset(token)
        except Exception as exc:
            log.warning("Voice turn failed (%s)", type(exc).__name__)
            self.closed = True


class VoiceService:
    def __init__(self, endpoint, keys, media, allowed, dispatch, deliver=None):
        if len(endpoint) > 96 or not re.fullmatch(r"wss://[a-z0-9.-]+(?::[0-9]{1,5})?/v1", endpoint):
            raise ValueError("invalid voice endpoint")
        self.endpoint, self.keys, self.media = endpoint, keys, media
        self.allowed, self.dispatch, self.deliver = allowed, dispatch, deliver
        self.public = keys.public_key().to_hex()

    async def run(self):
        delay = 2
        while True:
            try:
                async with connect(self.endpoint, max_size=65536, compression=None, proxy=None) as socket:
                    delay = 2
                    await self.session(socket)
            except Exception as exc:
                log.warning("Reconnecting voice signaling (%s)", type(exc).__name__)
            await asyncio.sleep(delay)
            delay = min(60, delay * 2)

    async def session(self, socket):
        hello = json.loads(await asyncio.wait_for(socket.recv(), 10))
        if hello["type"] != "challenge" or not HEX.fullmatch(hello["challenge"]):
            raise ValueError("missing challenge")

        async def send(op, **kwargs):
            payload = dict(op=op, endpoint=self.endpoint, challenge=hello["challenge"], **kwargs)
            event = signed(self.keys, payload)
            await socket.send(event)
            return json.loads(event)["id"]

        await send("register")
        request = json.loads(await asyncio.wait_for(socket.recv(), 10))
        if isinstance(request, list) and len(request) == 2 and request[0] == "AUTH":
            if not isinstance(request[1], str) or not HEX.fullmatch(request[1]):
                raise ValueError("invalid AUTH challenge")
            builder = ns.EventBuilder(ns.Kind(22242), "").tags([
                ns.Tag.parse(["relay", self.endpoint]), ns.Tag.parse(["challenge", request[1]])])
            auth = json.loads(sign_builder(self.keys, builder))
            await socket.send(json.dumps(["AUTH", auth]))
            ack = json.loads(await asyncio.wait_for(socket.recv(), 10))
            if not isinstance(ack, list) or len(ack) != 4 or ack[:2] != ["OK", auth["id"]] or ack[2] is not True:
                raise ValueError("bot authentication denied")
            request = json.loads(await asyncio.wait_for(socket.recv(), 10))
        # Version 0.6.0 responds directly to the signed registration.
        if request != {"type": "registered"}:
            raise ValueError("bot registration failed")
        call = None
        try:
            while True:
                if call and (not call.allowed() or (call.reader and call.reader.done()) or
                             (call.pc and call.pc.connectionState in ("failed", "closed"))):
                    await send("end", to=call.peer, id=call.id)
                    await call.close()
                    call = None
                try:
                    frame = json.loads(await asyncio.wait_for(socket.recv(), 1))
                except asyncio.TimeoutError:
                    continue
                if frame["type"] == "registered":
                    continue
                if frame["type"] in ("ended", "ice"):
                    if call and call.id == frame["id"]:
                        if frame["type"] == "ended":
                            await call.close()
                            if call.transcript and self.deliver and self.allowed(call.peer):
                                await self.deliver(call.peer, "Voice call transcript\n\n" + "\n\n".join(call.transcript))
                            call = None
                        else:
                            call.ice = frame["ice"]
                    continue
                peer, msg = verified(frame["event"], self.endpoint, self.public)
                if msg["op"] == "call" and not call:
                    if not self.allowed(peer):
                        await send("end", to=peer, id=msg["id"])
                        continue
                    call = Call(self, peer, msg["id"], msg.get("transcript") == "yes")
                    call.accept = await send("accept", to=peer, id=call.id)
                elif (msg["op"] == "offer" and call and peer == call.peer and
                      msg["id"] == call.id and msg["accept"] == call.accept):
                    answer = await asyncio.wait_for(call.answer(msg["sdp"]), 20)
                    await send("answer", to=peer, id=call.id, accept=call.accept, sdp=answer)
                else:
                    raise ValueError("unexpected voice signal")
        finally:
            if call:
                await call.close()
