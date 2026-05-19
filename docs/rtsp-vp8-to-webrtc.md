# VP8 RTSP → WebRTC Pipeline

End-to-end video distribution: an upstream VP8 source is published over RTSP,
ingested by a Dart bridge, and fanned out to any number of browser viewers
over WebRTC with **no transcoding** (the compressed VP8 frames are forwarded
unchanged). All three components are pure Dart with no native dependencies.

---

## 1. Architecture

```
+----------------------+      RTSP/TCP        +----------------------+
|  IVF / live encoder  |---- interleaved ---->|  RTSP VP8 server     |
|  (VP8 frames)        |    RTP on ch 0       |  bin/rtsp_server_vp8 |
+----------------------+                      +----------+-----------+
                                                         |
                                                         | RTSP/TCP
                                                         | (TCP-interleaved
                                                         |  RTP on ch 0)
                                                         v
+--------------------------------------------------------+-----------+
|  VP8 → WebRTC bridge   (bin/rtsp_vp8_to_webrtc.dart)               |
|                                                                    |
|  RtspVp8Client  --frames-->  Vp8Hub  --fan-out-->  per-viewer PC   |
|  (depacketize)               (broadcast +          (RTCPeerConn,   |
|                               keyframe cache)       Vp8Codec)      |
+--------+-----------------------------------------------+-----------+
         |  HTTP :8080 (viewer HTML)                     |  SRTP/DTLS
         |  WebSocket :8080/ws (signaling)               |  UDP
         v                                               v
   +-----+----------+                            +-------+--------+
   | Browser viewer | <-------- WebRTC --------- |   Browser      |
   | (recvonly VP8) |                            |   <video>      |
   +----------------+                            +----------------+
```

Three repos collaborate:

| Path                                             | Role                                     |
| ------------------------------------------------ | ---------------------------------------- |
| [bin/rtsp_server_vp8.dart](../bin/rtsp_server_vp8.dart) | RTSP/1.0 source server, VP8/90000 |
| [lib/rtsp_server.dart](../lib/rtsp_server.dart)   | Reusable RTSP server library (codec-agnostic) |
| [lib/vp8_rtsp_client.dart](../lib/vp8_rtsp_client.dart) | RTSP client + RFC 7741 depacketizer + hub |
| [bin/rtsp_vp8_to_webrtc.dart](../bin/rtsp_vp8_to_webrtc.dart) | HTTP/WS signaling + per-viewer WebRTC peer |
| `../dart-webrtc` (`pure_dart_webrtc`)            | Pure-Dart WebRTC stack (DTLS-SRTP, ICE)  |

---

## 2. Data plane in detail

### 2.1 RTSP transport

- **Profile**: `RTSP/1.0` with TCP-interleaved transport
  (`RTP/AVP/TCP;unicast;interleaved=0-1`). UDP RTP is **not** used between
  source and bridge: TCP-interleaved removes all NAT/firewall concerns for the
  ingress hop and is what the bridge supports.
- **SDP** advertised by the server:

  ```
  m=video 0 RTP/AVP 96
  a=rtpmap:96 VP8/90000
  a=control:trackID=1
  a=sendonly
  ```

- **State machine**: `OPTIONS → DESCRIBE → SETUP → PLAY → (GET_PARAMETER keep-alive every 30 s)`.
- **Keep-alive**: The bridge sends `GET_PARAMETER` every 30 s.
- **Reconnect**: The client wraps the session in `runForever()` with a 3 s
  back-off on any failure.

### 2.2 VP8 RTP framing

RFC 7741, simple-mode descriptor (1 byte):

| Byte 0 | Meaning                              |
| ------ | ------------------------------------ |
| `0x10` | Start of partition (first packet of frame) |
| `0x00` | Continuation                          |

The RTP **marker bit** terminates a frame. The bridge depacketizes by:

1. Stripping the 12-byte RTP header (and CSRC list / extension if present).
2. Stripping the 1-byte VP8 descriptor (extended descriptor handled defensively).
3. Concatenating consecutive RTP payloads sharing the same 90 kHz timestamp.
4. Flushing on `marker == 1` or on a timestamp change.

Keyframe detection (RFC 6386 §9.1): bit 0 of the first byte of the assembled
VP8 frame must be `0`.

### 2.3 The hub

[`Vp8Hub`](../lib/vp8_rtsp_client.dart) is a synchronous broadcast bus that:

- delivers every frame to every active subscriber, and
- caches the most recent keyframe and replays it immediately to new
  subscribers so browsers can lock onto the stream without waiting for the
  next on-stream keyframe.

This is the single fan-out point. There is exactly **one** `RtspVp8Client`
publishing into the hub, and **N** per-viewer subscribers.

### 2.4 WebRTC egress

For each viewer:

1. `RTCPeerConnection(RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]))`.
2. `addTransceiver(kind: video, direction: sendonly)`.
3. `pc.bind(ip, basePort + viewerIndex, announceAddress: ip)` — each
   viewer gets a dedicated UDP port (default `50000+`).
4. `createOffer()`, augment SDP with `a=ssrc:* cname:…` and `a=ssrc:* msid:…`
   (otherwise the browser will not surface the track to `ontrack`), then
   `setLocalDescription`.
5. Send offer + trickled ICE candidates over the signaling WebSocket.
6. On `RTCPeerConnectionState.connected`:
   - Look up the negotiated VP8 payload type from `tx.codecs`.
   - Subscribe to the hub; for each `Vp8Frame`, build RTP packets with
     `packetizeVp8Frame(...)` and push them via `tx.sender.send(p.rawData)`
     (the sender wraps each packet in SRTP using the DTLS-derived keys).

The browser side uses a plain `RTCPeerConnection` with
`addTransceiver('video', {direction:'recvonly'})`, queues ICE candidates that
arrive before the remote description is set, and renders into a
`<video autoplay playsinline muted>` element.

### 2.5 Signaling

JSON over a single WebSocket per viewer at `ws://<host>:<http-port>/ws`.

| `type`        | Direction        | Fields                                                  |
| ------------- | ---------------- | ------------------------------------------------------- |
| `offer`       | bridge → browser | `sdp`                                                   |
| `answer`      | browser → bridge | `sdp`                                                   |
| `candidate`   | both             | `candidate`, `sdpMid`, `sdpMLineIndex` (or `candidate:null` for end-of-candidates) |

Closing the WebSocket terminates the viewer's `RTCPeerConnection` and frees
its UDP port.

---

## 3. Configuration

### 3.1 RTSP server CLI

```
dart run bin/rtsp_server_vp8.dart [--bind ADDR] [--port N] [IVF_PATH]
```

| Flag       | Default        | Notes                                       |
| ---------- | -------------- | ------------------------------------------- |
| `--bind`   | `127.0.0.1`    | Bind address                                |
| `--port`   | `8554`         | RTSP listen port (use `8555` if 8554 busy)  |
| `IVF_PATH` | first existing | `example.ivf` → `output.ivf` → `output3.ivf` under `C:\www\dart\dart-webrtc\` |

### 3.2 Bridge CLI

```
dart run bin/rtsp_vp8_to_webrtc.dart \
    [--ip ADDR] [--http-port N] [--rtp-port N] <rtsp-url>
```

| Flag           | Default     | Notes                                              |
| -------------- | ----------- | -------------------------------------------------- |
| `--ip`         | `127.0.0.1` | Address used both for HTTP bind and as `announceAddress` for the WebRTC ICE host candidate. **Must be reachable from each viewer.** In a NAT'd deployment set this to the public IP. |
| `--http-port`  | `8080`      | HTTP + WebSocket port (single listener)            |
| `--rtp-port`   | `50000`     | Base UDP port for per-viewer media. Viewer N uses `--rtp-port + N`. |
| `<rtsp-url>`   | _required_  | Upstream source, e.g. `rtsp://127.0.0.1:8555/live.sdp` |

### 3.3 Firewall

| Port           | Proto | Direction | Used for                                |
| -------------- | ----- | --------- | --------------------------------------- |
| 8080           | TCP   | inbound   | Viewer HTML + WebSocket signaling       |
| 50000–50000+N  | UDP   | inbound   | One port per concurrent viewer (SRTP)   |
| 8555           | TCP   | outbound (or localhost) | RTSP fetch from source     |

Open the UDP range to match the maximum expected concurrent viewers.

---

## 4. Operations

### 4.1 Process layout (recommended)

Run each component under a supervisor (`systemd`, `nssm`, `pm2`, container
orchestrator, …). The bridge and the source are independent processes; the
bridge already reconnects to the source automatically.

Example `systemd` unit:

```ini
[Unit]
Description=VP8 RTSP→WebRTC bridge
After=network.target

[Service]
ExecStart=/opt/dart/bin/dart run bin/rtsp_vp8_to_webrtc.dart \
    --ip 203.0.113.10 --http-port 8080 --rtp-port 50000 \
    rtsp://rtsp-source.internal:8555/live.sdp
WorkingDirectory=/opt/dart-rtsp
Restart=always
RestartSec=3
User=dart
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
```

### 4.2 Build / deploy

```powershell
cd C:\www\dart\dart-rtsp
dart pub get
# (optional) compile to a single native binary for production hosts:
dart compile exe bin/rtsp_vp8_to_webrtc.dart -o build/bridge.exe
dart compile exe bin/rtsp_server_vp8.dart   -o build/rtsp.exe
```

`dart compile exe` produces a self-contained native binary; the Dart SDK is
not required on the target.

### 4.3 Logging

Both processes log line-prefixed events to stdout/stderr; pipe into the
supervisor's journal.

Key log lines and what they mean:

| Line                                                              | Meaning |
| ----------------------------------------------------------------- | ------- |
| `[rtsp] connecting to … `                                         | client opening TCP to source |
| `[rtsp] <- 200 OK (CSeq=…)`                                       | OPTIONS/DESCRIBE/SETUP/PLAY ack from source |
| `[rtsp] PLAY OK — receiving VP8`                                  | media flowing into the hub |
| `[rtsp] socket closed` / `reconnecting in 3s ...`                 | source dropped; auto-reconnect armed |
| `[webrtc] new viewer on UDP <port> (VP8 passthrough)`             | viewer accepted; UDP port allocated |
| `[webrtc] DTLS connected on <port> — subscribing`                 | viewer is fully established; media starting |
| `[webrtc] port=… frames=… kf=… bytes=…` (every 2 s)              | per-viewer egress counters |
| `[webrtc] viewer on <port> disconnected`                          | WebSocket closed; PC torn down |

### 4.4 Monitoring

- Scrape the 2-second `[webrtc] port=… frames=… kf=… bytes=…` lines for
  per-viewer rate. `frames` must increase monotonically; if it plateaus while
  the source keeps publishing, the viewer's transport is broken.
- In the browser, inspect `RTCPeerConnection.getStats()`:
  - `inbound-rtp.framesDecoded` must climb at the source frame rate.
  - `inbound-rtp.packetsLost` should stay near zero on a sane network.
- Add a `/healthz` HTTP route in a future iteration if you need a probe
  endpoint for the orchestrator (currently absent; see §7).

### 4.5 Capacity planning

- One `RtspVp8Client` per upstream source. A bridge process can host many
  sources by replicating the hub/client pair; the current binary is
  single-source.
- One `RTCPeerConnection` + one UDP port per concurrent viewer. CPU cost is
  dominated by SRTP encryption (≈ AES-128-GCM). On a modern x86 core,
  100+ concurrent viewers at typical VP8 bitrates is realistic.
- Memory cost is roughly the keyframe size cached in the hub plus a few KB
  of state per viewer.

---

## 5. Security

The current build is **not** internet-exposed-safe out of the box. Before
production exposure you must address each item below.

1. **TLS for signaling.** HTTP + WS are plaintext. Terminate TLS in a
   reverse proxy (nginx, Caddy, Cloudflare) and serve `wss://`. The browser
   will refuse `ws://` from an `https://` page.
2. **AuthN/AuthZ for viewers.** Anyone who reaches `/ws` gets a stream.
   Add a short-lived token query parameter (`?token=…`) verified before the
   WebSocket upgrade. Tokens should be issued by your application and
   signed (JWT / HMAC).
3. **AuthN for RTSP source.** The server has no Digest/Basic auth; restrict
   it to localhost or an internal VLAN. If the source must be exposed,
   front it with a credentialed RTSP relay.
4. **Rate limiting / per-IP cap.** No limit on concurrent viewers per IP.
   Add a counter or use the reverse proxy.
5. **Resource exhaustion.** Port exhaustion is possible if `--rtp-port`
   range is too small for the expected viewer count. Size accordingly and
   set the firewall rule to match the exact range.
6. **Origin pinning.** The viewer HTML talks to the same origin; if you
   serve it elsewhere, lock down `Origin` on the WebSocket upgrade.
7. **Container hardening.** Run as an unprivileged user, read-only root,
   drop all caps. The pure-Dart stack needs only the listening ports.
8. **WebRTC.** DTLS-SRTP is mandatory and already in use. No further action
   needed for the media plane itself.

OWASP-Top-10 specifically relevant: **A01 Broken Access Control** (auth
gap), **A05 Security Misconfiguration** (cleartext signaling), **A07
Authentication Failures** (no AuthN on source/viewer). Items 1–3 above are
the minimum fixes.

---

## 6. Validation

After deployment, perform this smoke test from a viewer host:

```powershell
# Verify RTSP source is alive (no VLC / ffmpeg required):
dart run bin/rtsp_check.dart rtsp://rtsp-source.internal:8555/live.sdp 5
# Expect: > 0 RTP packets, > 0 reassembled frames, with the first being a keyframe.
```

Then open the viewer URL and confirm:

- The browser log shows `inbound pkts=… bytes=… frames=…` with `frames`
  growing every 2 s.
- The `<video>` element reports `videoWidth × videoHeight > 0` and
  `paused == false`.
- The bridge log shows `[webrtc] port=… frames=… kf=… bytes=…` increasing.

A single keyframe must transit before the browser can render anything; the
hub replays the last cached keyframe to new subscribers so first-frame
latency is bounded by the network RTT, not by the source keyframe interval.

---

## 7. Known limitations / future work

- **Single source per process.** Multi-source fan-out requires replicating
  `RtspVp8Client` + `Vp8Hub` and routing viewers to the correct hub (e.g.,
  by URL path `/ws?cam=front`).
- **No NACK / PLI handling on egress.** A packet loss burst on a viewer's
  UDP path will freeze video until the next on-stream keyframe. Mitigation
  today: keep upstream sources at a sane keyframe interval (≤ 2 s). Proper
  fix: honour incoming RTCP PLI/FIR by re-sending the cached keyframe and
  add NACK retransmission.
- **No simulcast / SVC.** All viewers receive the same bitrate.
- **No pacing on egress.** The bridge sends each frame's packets back-to-back.
  This is fine over loopback and LAN; for WAN viewers, integrate a leaky-bucket
  pacer.
- **No `/healthz`.** Add an HTTP route that returns 200 only while the
  upstream RTSP session is in `PLAY OK` state.
- **No metrics endpoint.** Promote the current stdout counters to a
  Prometheus `/metrics` endpoint for production observability.
- **Codec lock.** VP8 only. To add H.264, swap the depacketizer and the
  WebRTC codec (`H264Codec(profileLevelId:…)`) and add the `sprop-parameter-sets`
  handling on the source. The architecture supports both; only the
  payload-format glue is codec-specific.
- **IVF source loops.** When the demo `IvfFrameSource` wraps around, the
  RTP timestamp jumps backwards once; the browser tolerates this but it
  may cause a single decode hiccup. Live sources do not have this issue.

---

## 8. Runbook (quick reference)

**Start everything (local dev):**

```powershell
# Terminal 1
cd C:\www\dart\dart-rtsp
dart run bin/rtsp_server_vp8.dart --port 8555

# Terminal 2
cd C:\www\dart\dart-rtsp
dart run bin/rtsp_vp8_to_webrtc.dart --ip 127.0.0.1 --http-port 8080 `
    rtsp://127.0.0.1:8555/live.sdp

# Terminal 3
start http://127.0.0.1:8080/      # click "Watch"
```

**Restart only the bridge** (source keeps running, viewers reconnect):
restart the `bridge` service.

**Restart the source**: viewers' decode will pause until the bridge
re-establishes the RTSP session (≤ 3 s) and the next keyframe arrives.

**Drain for maintenance**: stop accepting new viewers by removing the host
from the load balancer; existing WebSockets continue until clients
disconnect.

**Verify a viewer is healthy**: in the browser console,

```js
const s = await pc.getStats();
s.forEach(v => v.type === 'inbound-rtp' && v.kind === 'video' && console.log(v));
```

`framesDecoded` must be increasing; `packetsLost` should be ≪ `packetsReceived`.
