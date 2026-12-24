# The bridge link, version 1

How an Arkab bridge and an Alnasl server talk. `Arkab.Protocol` is this
document in code. Both ends compile that module, so neither can read the
rules differently from the other. If this page and the module disagree,
the module is right and this page is the bug.

## Joining (HTTP, once)

The server shows a link, `https://<host>/join/<code>`, and a QR code of
that link. The code is short, works once, and expires after 15 minutes.
The bridge's page takes the link, pasted or scanned, and the bridge does
the rest. Nobody types a key.

```
POST /join/<code>
content-type: application/json

{"v": 1, "bridge": "<bridge id>", "name": "<bridge name>", "software": "arkab 0.1.0"}
```

| answer | meaning |
|---|---|
| `200 {"key", "socket", "server", "owner"}` | joined. `key` is this bridge's long secret for this server. `socket` is the path of the link (`/bridge/link`). `server` is the name to show. `owner` says whether this server may make the bridge forget boards and ports |
| `404`, `410` | the code is unknown, used up or expired |
| `409` | the server does not speak this version |

The socket URL keeps the join link's host and port. Its scheme is `ws`
for a link on `http` and `wss` for one on `https`, so TLS in production
needs nothing beyond an https link.

## The link (one WebSocket per server)

The bridge always dials out. A hall has no reason to accept connections
from the internet, and with this design it never has to. All frames are
JSON text frames, each an object with a `"type"`.

### Bridge to server

| type | fields | meaning |
|---|---|---|
| `hello` | `v`, `bridge`, `key`, `name`, `software` | always the first frame. The key goes here, not in the URL, because URLs end up in proxy logs |
| `events` | `events: [event]` | driver events, oldest first, numbered |
| `boards` | `boards`, `ports`, `recording` | what the bridge reads right now. Sent after `welcome` and again on every change |
| `reply` | `id`, `ok`, `error` | the answer to a command |
| `leave` | | this server was removed on the bridge |

### Server to bridge

| type | fields | meaning |
|---|---|---|
| `welcome` | `v`, `seen`, `server` | accepted. `seen` is the highest event number the server holds, and the bridge counts everything up to it as acknowledged |
| `refused` | `reason` | `version`; `key` (not a key the server knows); `revoked` (removed on the server, so the bridge forgets it too) |
| `ack` | `seq` | everything up to and including `seq` belongs to the server now |
| `command` | `id`, `cmd`, fields | see below |
| `leave` | | this bridge was removed on the server |

### An event

```json
{"s": 1042, "t": 1760600000123, "id": "COM3#12799", "e": {"k": "pos", "b": "rnbqkbnr..."}}
```

- `s`: the event's number in the bridge's queue. Numbers only go up and are never reused, even across restarts.
- `t`: when it happened, in milliseconds. For a real board this is the bridge's wall clock. For a played-back capture it is the recording's own clock, and the event also carries `"at": [speed, next]` (see `Arkab.Driver.Player`).
- `id`: the board, as returned by `Arkab.Protocol.board_id/2`. For a single board that is its port; on a loop it is `port#address`.
- `e`: the driver event (`Arkab.Driver`), in the capture file's words where the capture format has a word for it: positions, clock readings, connected and disconnected, what a board says about itself (only the names in `Arkab.Protocol`'s list, so the server never makes a new atom), and polls.

Raw serial bytes are never sent. They go to the bridge's own capture files
while recording is on, and stay there. Neither is a lost serial line
(`{:line_lost, _}`): the server hears `disconnected`, and the capture gets
a note saying why. Successful polls are thinned to one
a second; a missed poll is always sent. The answer that is sent carries `"n"`, how many answers it stands for (left out when 1), so a server can count answered against missed; a server that ignores `n` reads one per second, as before, and a bridge that never sends it reads as one.

A board's memory read back travels as one event, `{"k": "hist", "h": [...]}`:
what the board wrote down itself, oldest first, sent when the board is met,
comes back, or says it was switched on (`Arkab.Dgt.Bus.history/1`). Each
item is a square that changed (`{"f": 36, "p": "P"}`, `"."` for empty), a
clock time written when the lever went over (`{"c": "white", "ms":
5421000}`), or a mark (`{"m": "power_up"}`). A server that does not know
`hist` drops it and acknowledges it like any other event, which is what an
older Alnasl does; a server that does takes the whole history or none of it.

Who is playing travels as `{"k": "game", "g": {...}}`, from a source that
knows: a LiveChess export folder (`Arkab.LiveChess.facts/2`). It has the
source (`"livechess"`), the tournament's name, the source's round and game
number, `white` and `black` (each with what is known of `name`, `fide_id`,
`title`, `rating`, `federation`), the game file's `result`, and a `forfeit`
(`"white"`, `"black"` or `"both"`: who forfeited) when the round's index
says so, and `"no_game": true` while the source has no game on the board
yet (an empty LiveChess game file: the board shows the starting position
meanwhile). Keys with nothing known are left out. It is sent when the board is
met, again whenever it changes, and with `resend`. A DGT board never sends
it. A server that does not know `game` drops it, as with `hist`.

### Delivery

- The bridge writes every event to its SQLite queue before it sends it anywhere. A power cut loses what the board had not said yet, and nothing it had.
- Each server has its own cursor. A server that is down holds up nobody else. The queue keeps an event until every server has acknowledged it, and then until it is ten minutes old: at least the latest 200, at most about 50,000 (above that the oldest go, clock readings before moves).
- `seen` in `welcome` may be lower than what the server acknowledged: it was restored from an older copy, or a spare took its place. The bridge sends everything it still has after `seen` again. A spare whose copy is less than ten minutes old therefore misses nothing.
- At most 1000 unacknowledged events are in flight to a server, sent in batches of 200.
- The server acknowledges by number after it has stored and processed the events, in that order. It ignores numbers it has already seen, so an event sent twice (the line went down after the server stored it but before the ack arrived) is processed once.
- A server added later starts at the end of the queue. It gets the boards' current state from `resend`, not from old history.
- Pings every 25 s. A link with no answer for 75 s is treated as dead. Reconnect waits 1 s and doubles up to 30 s; after a refusal it waits 60 s.

### Commands

Applied on the bridge one at a time, in arrival order across all servers.
When two servers disagree, both are obeyed and the later one wins.

| cmd | fields | |
|---|---|---|
| `resend` | `board` (optional) | the whole board again: status, what it says about itself, position, clock. The server sends this on every connect |
| `rescan` | `port` (optional) | read the port(s) again from scratch, which finds a loop again |
| `add_port` | `port` | read this port from now on, including after a restart |
| `add_folder` | `folder` | owner only: read this DGT LiveChess export folder on the bridge's machine from now on, a board per game of the round being played (`<name>#<game>`); it is listed with the ports under its name, `LiveChess` (then `LiveChess 2`...), the folder as its description. `no_such_folder` when it is not a folder there |
| `forget_port` | `port` | owner only: stop reading it |
| `forget_board` | `board` | owner only: stop reading this board until its port is added again |
| `record` | `on` | capture files on or off |

### Removing

Remove on either side ends the link for both. Removed on the bridge, the
bridge sends `leave` if it can reach the server. If it cannot, the bridge
forgets the server anyway and never dials it again, so the server's row
shows a bridge that stays away until someone removes it there too. Removed on the server, the
server sends `leave` to a connected bridge, or `refused "revoked"` the
next time a disconnected one dials in.

## Versions

`v` appears in the join request, `hello` and `welcome`. A server that does
not accept the bridge's version says `refused "version"` and does not try
to make sense of what follows. Version 1 is the only version so far.

## The contract

`priv/contracts/bridge-protocol-v1/` is this page as JSON Schema
(draft-07): one `<message>.schema.json` per frame in either direction,
shared definitions in `common.schema.json`, at least one example per
schema in `examples/`, and `index.json` listing every file. Besides the
WebSocket frames it covers the join request and answer, and
`dgt-serial-opening`: the exact bytes, as hex, that `Arkab.Driver.DgtSerial`
writes to a board's serial line when it opens it. Those bytes are not on
the link, but Alnasl reads its boards with this driver and its tests take
them apart, so they are pinned with the rest. There are no binary
WebSocket frames; the only non-JSON frames are pings with an empty payload.

`test/arkab/contract_test.exs` holds the contract to the code: every frame
a live bridge sends must fit its schema, every server example must go
through `Arkab.Protocol`'s decoder, every event example must decode and
encode back to itself, and the serial opening must match byte for byte.

The rules:

- A change to the link, to `Arkab.Protocol`, or to the bytes the serial
  driver opens with updates the schema and the examples **in the same pull
  request**. The tests fail until it does.
- Adding something the other side may ignore edits `-v1` in place.
  Anything that breaks a reader that knows only v1 (a removed or renamed
  field, a new required one, a changed meaning or unit) is a new directory,
  `bridge-protocol-v2/`, and v1 stays until Alnasl no longer uses it.
- Alnasl keeps a byte-identical copy in its own repository and checks it
  against this one every day, so a change here that it has not taken in
  turns its CI red rather than its hall.

## Why mint_web_socket

The bridge is a WebSocket *client*: one outgoing socket per server, with
pings, backoff, and a cursor that must not move until an ack arrives.
Options considered:

- **mint_web_socket** (chosen). From the Mint maintainers. Mint is already in the tree through Req and Finch, so this adds one small package and no new HTTP stack. It is process-less: the socket is data inside `Arkab.Bridge.Link`'s own GenServer, so connect, reconnect, ack bookkeeping and backpressure all live in one process with one mailbox and no second process to keep in step. It passes the Autobahn suite, speaks TLS through Mint's transport, and is maintained (1.0.x).
- **gun**: capable, but it brings cowlib and its own process model. That is a second supervision story for one socket, and a large dependency for a bridge on a Raspberry Pi.
- **websockex**: a process per socket with its own callbacks. Coordinating its reconnects with the queue cursor would mean messages between two processes about state only one of them should own. It has also seen little maintenance.
- **Phoenix channels client** (slipstream and similar): would make the link speak Phoenix channel framing. The server end is a bare `Phoenix.Socket.Transport` so that the protocol stays this page, not channel topics and refs.
