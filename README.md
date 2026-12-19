# SnoopBell

A small SwiftUI iOS app for viewing your own AIWIT / EKEN doorbell's cloud
recordings via the `api.v2.gdxp.com` REST API.

**Working scope (v0.1)**
- Sign in with your AIWIT/EKEN account (credentials kept in the iOS Keychain,
  device-only, never synced)
- List devices on the account
- Browse recordings by day
- Download the raw `.ts2` clip (still encrypted) to
  Files › On My iPhone › SnoopBell › Clips, or copy a 5-minute signed OSS link

**Not yet:** live view, `.ts2` decryption / playback, thumbnails.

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
