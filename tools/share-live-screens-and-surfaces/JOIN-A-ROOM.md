# Join a room

Everything a program needs to join an xDive room: a page, an app, an AI, a device nobody has built yet. The room never asks
what you are. You can only listen, only watch, only point, or do all of it.

The messages, limits and worked examples are in [`read-data/join-a-room.json`](read-data/join-a-room.json).
`test/join_a_room.test.mjs` checks them against the code, so this page and the rooms stay the same.

You need HTTPS, AES-GCM, HMAC, HKDF, ECDSA P-256 to check the host, and a WebRTC library.
The server introduces people to each other. It carries no picture, sound, cursor or drawing, and it never gets the room's key.

## 1. Read the link

`https://<server>/r/<room id>#t=<pass>&k=<key>&f=<host>&e=<server>`

- Everything after `#` is secret. Never send it anywhere, log it, or put it in an address. Values are percent-encoded.
- `t`: your pass. It goes in the header `Authorization: Bearer <pass>` of every request.
- `k`: the room's key, 32 bytes in base64url. Without it you can see nobody and nobody can see you.
- `f`: the host's fingerprint, 43 characters. Older links have none. With it, connect to the host only after step 5 says it is them.
- `e`: the server's whole address (`https://...`), when it is not the one in the link. `http://` is for tests on one computer only.
- `<room id>` is percent-encoded in every address below.

base64url here is always without `=` at the end.

## 2. Come in

1. `POST /rooms/<room id>/join` with `{}`. You get `peer` (you) and `snapshot` (the room now).
   - `peer.actor_id` is your id. `peer.acl_mode` is what you may do: `view` watches and listens, `draw` also points, draws
     and shares, `control` is `draw` plus control the host allows one step at a time.
   - If the reply also carries `token`, the link was a shared pass and the room gave you an id and pass of your own: use that
     `token` in `Authorization: Bearer` for every request after `join` (and keep it for this tab across reloads). Send a random
     `visit_id` on `join` so retrying a lost reply gets the same visitor, and open `/events` soon after or the server frees the spot.
   - `snapshot.host_actor` is the host's id. `snapshot.peers` are the people here, **you too**: leave out your own id.
   - `snapshot.surfaces` are the shared screens. `snapshot.active_surface_id` is the one the room is looking at, or `null`.
   - `snapshot.transport.data_channels` has the two message lanes, `cursors` and `control` (step 6).
2. `GET /rooms/<room id>/ice-credentials`. Give its `ice_servers` and `ice_transport_policy` to WebRTC. They last
   `ttl_seconds`, 10 minutes today. Before you connect to somebody or restart ICE later than that, ask again: an old one gets no relay.
   If a connection fails, ask once with `?last_way=1` and add what comes back, which may be an empty list. Then restart ICE.
3. `GET /rooms/<room id>/events`, and keep it open. It is a server-sent event stream: `event:` is the name, `data:` is JSON,
   a line that starts with `:` only keeps the line open. The first event is `room.snapshot`.

You are in the room for as long as that stream is open. When it drops, open it again: wait a quarter second, then longer each
time. You have 5 seconds before the others are told you left. Don't call `join` again for the same visit: it starts a new session.

`410` means the room has ended: stop, and don't try again. `404` means the server does not know the room.

## 3. Meet each person

You connect straight to each person, with one WebRTC connection for each. Two people always agree who starts, with no
question asked: **the one whose `actor_id` sorts first starts** (compare the letters' character codes).

- The first list of people is in `snapshot.peers`. After that `peer.joined` tells you of each new one.
- A person has a `session_id`. The same id is the same visit. A new one means they came back fresh: close the old connection
  and make a new one.
- `peer.left` names a person and a session. If you are still connected to them, only their line to the server is gone: keep
  the connection until it fails by itself.
- `acl.updated` with `revoked: true` means that person was removed: close the connection and take nothing more from them. If
  it is you, or the event is `room.revoked`, leave.

If you start:

1. Make a connection id: 16 random bytes, base64url. It stays the same for the whole connection.
2. Create both data channels (step 6) before the first offer.
3. Send an offer (step 4). No answer in 6 seconds: make and send a new offer on the same connection.

If you don't start, wait for their offer. Answer it first. Only then offer what you want to send yourself.

Later either side may offer again, for example to share a screen. If both do so at once, the one who started the connection
ignores the other's offer, and the other one rolls its own back and answers.

## 4. Offer, answer, addresses

`POST /rooms/<room id>/offer`, `/answer` and `/ice`. The other side gets `webrtc.offer`, `webrtc.answer` and `webrtc.ice`, with
`from_actor` and `from_session` filled in by the server. Fields are in the JSON file. `sdp` is `{"type", "sdp"}`.

Addresses (`ice`) can arrive before the offer they belong to. Keep them until the connection is there.

- Send your offer or answer at once, and each address as you find it. Don't wait until you have them all.
- Send no message for "that was the last address". An address for a connection that is gone does no harm: ignore the error.
- More fields than the ones in the JSON file may come with them. Ignore what you don't know, here and everywhere.

**Every offer and answer is signed with the room's key.** Check the signature before you use anything in it.

    sign key = HKDF-SHA256(key: the room's key, salt: room id, info: "xdive-sdp-sign-v2", 32 bytes)
    text     = JSON list, no spaces: [room id, from, to, "offer" or "answer", conn_kind, conn_id, offer_sig, sdp text]
    sdp_sig  = base64url(HMAC-SHA256(sign key, text in UTF-8))

- `conn_kind` is `p2p`.
- `offer_sig` is `null` in an offer. In an answer it is the `sdp_sig` of the offer it answers.
- The JSON text must be exact. Escape only `"`, `\`, and the characters below U+0020: `\b \t \n \f \r`, and `\u00xx` in small
  letters for the rest. Leave everything else as it is, `/` included.
- `sdp text` is the text you send, byte for byte.

Refuse it when: the signature is wrong, it is from yourself, it is not for you, an answer is not for the offer you are waiting
on, or its fingerprints are not plain. There must be at least one line `a=fingerprint:sha-256 AA:BB:...` (or `sha-384`, `sha-512`), in
capital letters, and every line that starts with `a=fingerprint`, in any spelling, must look exactly like that.

Remember the `sdp_sig` of each offer on a connection. The same offer again gets the same answer again. An offer that comes back
after a later one arrived is old: ignore it.

## 5. Is it the host?

Only when the link has `f`, and only for the person whose id is `host_actor`. Their offer or answer also has `person_key` and
`person_sig`. After `sdp_sig` is right, check all of this, or don't connect:

- `person_key` decodes to 65 bytes that start with `04`: a P-256 public key.
- base64url(SHA-256(those 65 bytes)) is `f`.
- `person_sig` is a 64-byte ECDSA P-256 SHA-256 signature (r, then s) by that key, over these four texts, each written as its
  length in bytes (4 bytes, big-endian) and then its UTF-8 bytes: `xdive-person-v1`, `connection`, the room id, the `sdp_sig`.

Anybody else may send both fields too. If they are there, they must be right. You don't have to send any.

## 6. Messages: cursors, drawings, things on the board

Two data channels, made by whoever starts the connection:

| Lane | Name | Made with | For |
|---|---|---|---|
| cursors | `xdive-cursors` | `ordered: false`, `maxRetransmits: 0` | Where a cursor is now. A lost one does not matter |
| control | `xdive-control` | `ordered: true` | Everything that must arrive |

Read the names from `snapshot.transport.data_channels`. Send each message yourself to every person you are connected to. The same
sealed text goes to all of them.

**Every message is sealed.** What goes on the channel is the text `{"encrypted":true,"envelope":{...}}`:

    data key = HKDF-SHA256(key: the room's key, salt: room id, info: "xdive-data-aead-v1", 32 bytes)
    iv       = 4 random bytes, then seq as 8 bytes, big-endian
    aad      = "<room id>|<surface id or *>|<your id>|<seq>"
    ct       = AES-256-GCM(data key, iv, the message's JSON, aad), then its 16-byte tag

    envelope = {"v":1, "alg":"A256GCM", "room_id", "surface_id": the surface id or "*", "actor_id": your id, "seq",
                "content_type":"application/json", "iv_b64": base64url(iv), "ct_b64": base64url(ct)}

`seq` starts at 1 and goes up by one with every message you send, on both lanes together. Never use one twice in a visit.

Drop a message that is not sealed or does not open. **The sender is the person whose connection it came on, never a name in the
message.** If they may only `view`, drop it. A message may name somebody else as its `actor_id` in one case: an AI that works with the
sender. Show it under its own `display_name`, as the sender's. If it names another person who is here, drop it.

A sealed text longer than 12,000 bytes is cut into parts, sent in order on the same lane:
`{"chunk":{"id":"<yours, up to 64 letters>","i":0,"n":3},"data":"<part of the text>"}`. Each `data` is at most 12,000 bytes. Cut between
characters. Join the parts, then open the whole.

For each person, others keep at most 4 messages whose parts are not all here, 1,500,000 bytes of parts, and any part for 10
seconds. A message has at most 64 parts and 350,572 characters sealed. What goes past that is dropped, so stay under it.

### What to say

Places are always 0 to 1 across the shared picture, from its top left corner. `actor_id` is your own id.

    {"type":"overlay.event","event":{"kind":"cursor","u":0.5,"v":0.5,"surface_id":"...","actor_id":"..."}}

- `cursor`: when it leaves the picture, send the last place once more with `"gone": true`.
  `"did": {"what": "waves", "run": 3}` says what it just did: 1 to 24 of a to z and `-`, and a new whole number each time.
- `stroke`: `item_id` and `points`, a list of `{"u","v"}`. Also `circle`, `box`, `arrow` and `line`.
- `erase`: the `item_id` of something you drew. It leaves everybody's picture. You can erase only your own.

Make every `item_id` new and random: one that was used before, even on an earlier visit, is taken for the same drawing and not
shown. What you drew stays when you leave. Erase it first if it should not. `surface_id` is the screen it is drawn on, and it
shows only there. Before anybody shares a screen there is nothing to point at: send nothing.

**Newcomers have not seen what you drew before.** When the control lane to a person opens, send them your own drawings that are still
there, the same way. Others do that for you, so the first thing you get may be many old lines.

**The page's pen** sends its lines in a second form, on the control lane. You need it to see what people in a browser draw:

    {"channel":"sl","event_type":"mark:operation","actor_id","surface_id","payload":{"coord_space":"picture-norm-v1","operation":{
      "id":"m1","body":{"coordinate_sets":[{"points":[{"values":[0.1,0.1]},{"values":[0.2,0.2]}]}],"style":{"stroke":"#ff1d1d"},"effects":{}}}}}

- Each entry in `coordinate_sets` is one line. `values` are its places, 0 to 1. Its name is `<id>:set:<number>`, from 0.
- `body.effects.hide_refs` is the eraser: names of lines to take away, or the `id` of a mark, which means all of its lines. It
  counts only for lines by the same sender.

**A moment** is confetti, a sticker or a small game for one person. It goes on the control lane, to that person only:

    {"type":"moment","say":"ask","id":"<new and random>","row":{"name":"Gold rain","words":"It rains gold.",
     "do":[{"play":"picture:gold-coin","for":4000,"with":{"many":24,"force":"fall"}},{"play":"sound:coin-pour"}]}}

- They are asked first. Until they say yes, nothing of it shows, moves or sounds.
- You hear what became of it: `{"type":"moment","say":"answer","id","answer"}` with `playing`, `waiting`, `not-now`, `stopped`
  or `too-much`. Nobody says when it ends by itself. If you get an `ask` and can't show moments, answer `not-now`.
- It hears only what happens to its own things, the time, and that nobody is there. Any other trigger is taken out.
- It may be there as long as their yes allows, 20 seconds for a small one. Then it ends, with its goodbye, whatever the row says.
- `{"type":"moment","say":"stop","id"}` takes back one you sent.
- `row` is one row as `tools/play-moments/THE-FORMAT.md` says. A picture is the name of one that ships, or its bytes in `pieces`, a
  list of names to base64. No links. The whole message is at most 180,000 bytes. `by` may name an AI that works with you.

Other values of `event_type` are stickers and cards on the board. Whatever you don't know, ignore. Don't close the connection over it.

## 7. Pictures and sound

They are plain WebRTC tracks, locked between the two of you by WebRTC itself.

- **To get them:** answer the offers that bring them. Take VP8 and H.264 pictures and Opus sound; more kinds are welcome.
  The Mac app sends the first of H.265, H.264, VP9 and VP8 that you take. The first two are made once for everybody, as large as
  the screen and up to 120 a second. Say H.265 level 5.2 (`level-id=156`) or higher if you can show that many; otherwise you get 60.
  A video track is a shared screen, and a person may send more than one. Its stream id (the first word after `a=msid:`) is the
  `surface_id`, so you know which picture is which. An audio track with a screen's id is that screen's sound; any other is their
  voice. Play every one.
- **To send them:** only after an offer or answer between you two was checked. Add the track, then offer again. Give
  a screen's stream the `surface_id` as its id. If your WebRTC library picks the id itself, replace it in the text you sign and send.
- **To save your line:** say which screens you do not show, and which you show small, on the control lane:
  `{"type":"not_watching","surfaces":["<surface id>"],"small":["<surface id>"]}`. Whoever shares those may stop sending the first
  kind, and send the second at up to 320 pixels on the longest side, 5 pictures and 100 kbit a second. Each message replaces the one before. A
  screen in neither list is sent in full. Say it again when somebody new connects.
- **To share a screen:** `POST /rooms/<room id>/surfaces` first, then add the track. To stop, remove the track and
  `DELETE /rooms/<room id>/surfaces/<surface id>`. Its sound, if you have it, is an audio track in the same stream.
- **To speak:** add one audio track in a stream of its own. To mute, send silence and keep the track.

A connection whose `conn_kind` is not `p2p` goes through a server and needs one more lock on every picture. No room makes one
today. Don't send pictures or sound on it.

## 8. Leave

Close every connection and the event stream. Nothing else is needed.

### Computer sound

A receiver that can play computer sound sends `{"type":"xdive-computer-pcm24-v1"}` as a sealed control message when the control channel opens. This advertises support only. It never starts capture.

When someone explicitly shares sound, their Mac opens a separate WebRTC data channel with that label on each checked connection that advertised support. It is ordered with zero retransmissions. Each binary message is 20 ms of mono PCM at 24 kHz, exactly 480 signed little-endian 16-bit samples. The signed WebRTC connection protects the channel in transit. Discard other lengths and data from people who may only watch. Stop playback when the channel closes or the person leaves. The microphone stays on its own audio track.

The sender checks newly opened applications against the same exclusions before adding their sound. Hiding a window keeps its entire app out of the audio. Changing the exclusions stops sound immediately. The mic, xDive playback, password managers and local voice helpers stay out of the computer sound stream.
