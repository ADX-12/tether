# Wire protocol v1

Frame: `u32 big-endian length` + body (max 65535 bytes).

Client's first frame: `mode` byte (0 = connect, 1 = pair) + Noise message 1. Prologue is `"tether/1"` + mode byte.
Server replies with Noise message 2. All later frames are Noise transport messages.

Decrypted body: first byte is the kind.

| Kind | Body |
|---|---|
| 0 | final (or only) fragment of a UTF-8 JSON message |
| 1 | JSON fragment, more follow |
| 2 | file data: 16-byte transfer UUID, u64 offset, bytes |

JSON messages have `t` (type). Requests carry `id`; answers are `{"t":"res","id":…,"ok":bool,"error"?:…}`.

| t | Fields |
|---|---|
| hello | name, platform, free, total, screen? : true if the sender knows screen.lock and screen.wake |
| ping / pong | |
| pair.request / pair.accept / pair.reject / pair.done | request: name; accept: psk, name |
| unpair | |
| relay.config | config: {apiKey, db, uid, refresh, maxMB} or null. Mac to phone only |
| clip | text, html? |
| fs.roots | → roots:[{id,name}] |
| fs.list | root, path → entries:[{name,dir,size,mtime}] |
| fs.search | root, path, query → entries (name is relative path) |
| fs.mkdir / fs.rename / fs.delete | root, path, (newName) |
| screen.lock / screen.wake | → note? : a remark to show. Answered after checking that the screen really locked or turned on |
| xfer.get | xid, root, path : ask the peer to send. A folder is sent as a ZIP |
| xfer.offer | xid, name, size, mtime, pull, root?, path?, rel?, conflict |
| xfer.exists | xid, size, sha256? : destination is taken |
| xfer.conflict | xid : to the receiver when it started the pull and must choose |
| xfer.accept | xid, offset |
| xfer.ack | xid, received |
| xfer.done | xid, sha256 |
| xfer.result | xid, ok, error?, identical? |
| xfer.cancel | xid, error? |

`conflict` is `ask`, `overwrite`, `rename` or `skip`. Times are milliseconds since 1970.

## Relay layout

Under `/relay/<uid>/`, where `tag` is the Mac's Bonjour tag and `call` is 32 random hex digits:

| Path | Written by | Content |
|---|---|---|
| `calls/<tag>/<call>` | phone | `true`. Tells the Mac to open the mailbox |
| `s/<tag>/<call>/up/<n>` | phone | Base64 of one or more frames, each with its 4-byte length |
| `s/<tag>/<call>/down/<n>` | Mac | the same |

`n` counts from 0, padded to 10 digits. Readers process entries in order and delete them. Either side deletes the mailbox when it closes.

## Quick Share

Google's own protocol, unrelated to the rest of this document. `QuickShare.swift` implements the receiving side over Wi-Fi: Bonjour `_FC9F5ED42C8A._tcp`,
a UKEY2 key exchange (P-256), then AES-256-CBC with HMAC-SHA256. Message formats: [google/nearby](https://github.com/google/nearby) and
[google/ukey2](https://github.com/google/ukey2). Order of messages: [NearDrop's notes](https://github.com/grishka/NearDrop/blob/master/PROTOCOL.md).
Sending to phones with Quick Share is not implemented: phones only appear after a Bluetooth signal that macOS apps cannot send.
