# SnoopBell

A small SwiftUI iOS app for viewing your own AIWIT / EKEN doorbell's cloud
recordings via the `api.v2.gdxp.com` REST API.

**Working scope (v0.1)**
- Sign in with your AIWIT/EKEN account (credentials kept in the iOS Keychain,
  device-only, never synced)
- List devices on the account
- Browse recordings by day
- Download a clip, decrypt it and remux it (no re-encode) to `.mp4`
  (HEVC + AAC), play it in-app, share/save it; files live in
  Files › On My iPhone › SnoopBell › Clips
- Copy a 5-minute signed OSS link

- **Live view (experimental)**: command-server wake-up, UDP relay, RTP
  decryption and hardware HEVC/H.264 decode, with an on-screen log you can share

**Not yet:** live audio, two-way talk, thumbnails.

## Live view protocol (as implemented)

1. TLS to `cmd_servers[0]` (`tls_port`) from the `list_v2` config. Normal
   certificate validation; if iOS rejects the certificate the app shows its
   SHA-256 and you can pin exactly that certificate for that host.
2. Bare JSON objects back to back: `app-login` (signed `k = "0" + md5(salt + udid + cmd)`),
   `heartbeat` every 20 s, `preview-finish` then `wakeup` for the camera.
3. The `wakeup` reply carries the session `pk`, relay `ip`, `video_port`,
   `speak_port`; `fast-streaming` follows once the camera streams. `ping` every 10 s.
4. UDP to `ip:video_port`: `0x90` + 11 zero bytes + XOR-wrapped JSON `sync`
   every 2 s; `rdsession-heartbeat` to `speak_port` every second.
5. Video arrives as RTP (payload type 96/100). The SSRC field holds the
   plaintext length (little-endian); the payload is AES-CBC with key = IV = `pk`.
   Packets sharing a timestamp form a frame; the marker bit ends it.

## The .ts2 clip format

A sequence of packets, each a 28-byte little-endian header followed by a
payload padded to a multiple of 16 bytes:

| Offset | Size | Field |
|---|---|---|
| 0 | 2 | magic `D1 1D` |
| 2 | 1 | type: 5 = video key frame, 1 = video frame, 2 = audio |
| 3 | 1 | header length (28) |
| 4 | 4 | timestamp (ms from clip start) |
| 8 | 4 | payload length before padding |
| 12 | 2 | `CD AB` |
| 14 | 2 / 2 | width / height |
| 18 | 1 | frame rate |
| 19 | 1 | video codec (2 = HEVC seen) |
| 20 | 2 | audio sample rate |
| 22 | 6 | unknown |

Each payload is independently encrypted with **AES-CBC, key = the
recording's `pk` (UTF-8), IV = the same 16 bytes**. Decrypted video payloads
are one HEVC access unit in Annex B form; audio payloads are one ADTS AAC
frame (16 kHz mono seen). See `Sources/Clips/TS2Reader.swift`.

## Build

GitHub Actions (`.github/workflows/build.yml`) on every push to `main`:
XcodeGen → unsigned `xcodebuild` → `SnoopBell.ipa`, published to a GitHub
Release tagged `build-<run number>` (and attached as an Actions artifact).
Install the IPA in LiveContainer.

Locally on a Mac: `brew install xcodegen && xcodegen generate && open SnoopBell.xcodeproj`.

## How the API works

| Step | Request |
|---|---|
| Login | `POST /app_group/login` form: `username`, `password`, `pushToken`, `appSn`, `sign = md5("user/password" + salt)` |
| Devices | `GET /app_group/list_v2/{session_id}/{appSn}` |
| Recordings | `GET /oss_get_files_v11/{session_id}/{yyyyMMdd}/{device_sn}/1/0/0` |
| STS token | `GET /sts/token/{session_id}/oss-us-west-1.aliyuncs.com/{ossFromId}` |
| Clip URL | Alibaba OSS V1 presigned GET (HMAC-SHA1), with `security-token` included in the signed canonical resource |

All responses are `{resultCode, msg, content}`; `resultCode == 0` is success.
The client sends the same app headers as the Android client (`OS: 2`,
`AppVersion: 3.5.6`), which is the combination known to work. On an API error
it signs in again once with the stored credentials and retries.

TLS uses the system's normal certificate validation (default `URLSession`, no
custom trust handling, no ATS exceptions).

## Credits

API behaviour was learned from
[The412Banner/aiwit-viewer](https://github.com/The412Banner/aiwit-viewer)
(Android). No code from that repository is included; this is an independent
Swift implementation.
