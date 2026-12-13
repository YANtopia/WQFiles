# WQ Files + MCP

This fork adds an on-device **MCP (Model Context Protocol)** server to
[WQ Files](https://github.com/kolbicz/WQFiles), so an agent on the same iPhone
(Minis Bot, for example) can browse and change files across app containers.

## Endpoint

```
http://127.0.0.1:18765/mcp
Authorization: Bearer <token>
```

* JSON-RPC 2.0 over HTTP (Streamable HTTP transport; plain `application/json`
  responses, notifications answered with `202`).
* Local mode binds `127.0.0.1` only. **LAN mode** binds `0.0.0.0` and is
  optional; HTTP is plaintext, so use it only on a trusted network.
* The Bearer token is generated on first use and stored in
  `Library/Application Support/WQMCP/token` (0600). It is shown and can be
  copied in the app.

## Enabling

WQ Files → Settings → **MCP Server** → turn the switch on. The panel shows the
address, the token and a **Copy Minis Config** button that puts a Claude-style
`servers.json` entry on the clipboard.

While MCP is on, a silent audio loop (`UIBackgroundModes: audio`) keeps the app
running in the background. Force-quitting WQ Files stops the server. The switch
is remembered across launches; LAN mode is not.

Deleting and cache cleaning honor **Settings → Allow Deleting**. Deleted items
go to **Recently Deleted** first.

## Tools

| Tool | What it does |
| --- | --- |
| `info` | Server/app/device status, access route, permissions |
| `apps` | Installed apps/extensions: bundle id, name, data container |
| `app_info` | One bundle id → data container and bundle path |
| `list` | Folder listing with type, size, mode, mtime, readability |
| `stat` | One path with owner, timestamps, link target |
| `read` | Read a range, UTF-8 or base64 (≤ 4 MiB per call) |
| `write` | Write a file, UTF-8 or base64 (existing files backed up) |
| `mkdir` | Create a folder including parents |
| `rename` | Rename in place |
| `move` | Move into another folder |
| `delete` | Delete file/folder (folder needs `recursive: true`) |
| `search` | Search names under a root, bounded depth and count |
| `clean_caches` | Empty `Library/Caches` and `tmp` of one app |
| `trash_list` | Recently Deleted |
| `trash_restore` | Restore a Recently Deleted item |

Paths are absolute, e.g.
`/private/var/mobile/Containers/Data/Application/<UUID>/Documents`.

## Build

`.github/workflows/build.yml` runs `build.sh` on a `macos-26` runner
(Xcode 26 SDK) and publishes an unsigned IPA as the `latest-mcp` release.
`build.sh` ad-hoc signs with `entitlements.plist`; re-sign with the usual
sideloading tool **keeping the App Group**, otherwise the sandbox escape cannot
open other apps' containers.

The host regression suite hangs on GitHub's macOS runners
(`WQScanInodeCheckpointTests`), so CI sets `WQ_SKIP_PREFLIGHT=1`. Run
`tests/run_all_tests.sh` locally when a Mac is available.
