# Persistent Chat Host — lifecycle and transport contract

Status: protocol 1, Python Host + gateway service + ordered replay cursor +
durable command receipts + macOS Swift attach implemented and tested on macOS
([chat_host.py](../Source/chat_host.py),
[gateway_service.py](../Source/gateway_service.py),
[ChatModel.swift](../Source/ChatModel.swift),
[MistralBridge.swift](../Source/MistralBridge.swift)). The stdio worker remains
available as an automatic fallback when the socket path exceeds 103 bytes or
`PROVIDER_HUB_STDIO_WORKER=1` is set (see
[the handoff](reconnectable-host-handoff.md)).

## What lives how long

Four owners, each with its own lifetime. None of them is the lifetime authority
for another, so a freeze, crash or restart of one does not stop the others.

| Owner | Process | Lives until | Ends with it |
| --- | --- | --- | --- |
| Gateway | `gateway.py serve --detach` | an authenticated `POST /_bridge/shutdown` (or SIGTERM) | nothing else: desktop sessions and Chat lose their endpoint until it is started again |
| Chat Host | `chat_host.py serve` | an explicit `shutdown` command (or SIGTERM) | its runs, approvals, questions and background processes |
| Chat window | the Mac UI (today: inside the hub app) | the user closes it, or it crashes or freezes | nothing: it detaches and can reattach |
| Hub UI | the Mac app | the user quits it | nothing in this list, once the app attaches instead of owning |

Consequences:

- Closing, reloading or crashing the Chat window is a **detach**. Runs,
  approvals, questions and background processes continue in the Host.
- Restarting the Chat Host ends its own work (it cannot recover threads), but
  does not restart the gateway, so the hub's desktop sessions keep their
  in-flight requests.
- There is no idle timeout. The last client leaving is not a stop.
- **UI reconnect and Host crash recovery are different guarantees.** A Host
  that dies is restarted from saved state; the existing startup recovery marks
  interrupted work and never replays a provider request or tool action.

## Files

All under `<state root>/host/`, a directory that must be owned by the user,
mode `0700`, and not a symbolic link.

| File | Purpose |
| --- | --- |
| `host.lock` | `flock` held for the Host's whole life. This is ownership. A PID is never evidence of ownership. |
| `host.sock` | `AF_UNIX` stream socket, mode `0600`. Removed at orderly shutdown. A stale socket is replaced only by the process holding the lock; any other file at that path stops startup. |
| `credential` | 32 random bytes (hex), mode `0600`, rewritten at every Host start and removed at shutdown. |
| `receipts.json` | Bounded durable command receipt ledger (512 entries, 7-day TTL), mode `0600`, written atomically with `fsync`. Any `accepted` record left from a prior Host generation is marked `uncertain` on startup and never auto-replayed. |

The socket path must fit in 103 bytes (the macOS `sun_path` limit); a longer
state root fails startup with a clear message.

## Starting and attaching

```text
connect(host.sock) ── ok ──────────────────────────────▶ handshake
      │ ENOENT / ECONNREFUSED
      ▼
spawn `chat_host.py serve --detach [--ensure-gateway]`, read one stdout line:
  {"ready": true, "protocol": 1, "generation": …, "pid": …, "socket": …}
  {"ready": false, "reason": "running"}  → another Host owns this root: connect again
  {"ready": false, "reason": "error", "message": …}
```

`--detach` puts the Host in its own session; it ignores SIGHUP and redirects
stdout to `/dev/null` after the readiness line, so a launcher may close its
pipe. Two concurrent launches resolve on the lock: exactly one serves; the
other exits with status 3 after announcing `running`. `chat_host.ensure()` is
the reference implementation of connect-or-launch.

The Host and the stdio worker (`chat_runtime.py`) are mutually exclusive on a
state root: both hold `chats/.lock`.

The stdio worker also serves `host.sock` for peer messaging and local enrollment.
Its `StdioPeerSocket` shares the existing serial command owner and does not own
the UI or worker lifetime. It refuses desktop attachments and control shutdown
commands. Closing the stdio pipe still shuts down that worker. See
[peer mailboxes](peer-messaging.md) for enrollment and adapter setup.

## Framing

JSON objects, one per line (`\n`), UTF-8, in both directions: the same commands
and events as the stdio worker. A hello line may be at most 64,000 bytes; any
later line at most 12,000,000 bytes (`native_result`) or 2,000,000 bytes
(everything else). An over-long line ends the attachment with
`host_detached` / `frame_too_large`.

## Handshake

The first line from the client:

```json
{"hello": {"protocol": 1, "role": "desktop", "client": "Provider Hub 0.5.6", "credential": "<hex>"}}
```

The Host checks, in order: the peer's user ID from the kernel (`SO_PEERCRED`,
or `LOCAL_PEERCRED` on macOS) equals its own; a complete hello within 5
seconds; a valid role and client label (≤128 characters); the credential
(constant-time comparison); for `desktop`, `protocol == 1`.

Accepted:

```json
{"event": "host", "protocol": 1, "generation": "<per-start id>", "attachment": "<id>",
 "role": "desktop", "pid": 123, "started": "<iso8601>", "build": {"version": "…", "build": "…"},
 "superseded": null}
```

Refused, then closed:

```json
{"event": "host_rejected", "reason": "credential|protocol|invalid_hello|peer|closing",
 "message": "…", "protocol": 1, "build": {…}}
```

A protocol mismatch is reported, never resolved by restarting the Host: live
runs are not silently ended to match a newly opened UI.

## Roles

- **desktop**: the Chat window. At most one is attached at a time; a newer
  desktop attachment supersedes the older one, which receives
  `{"event": "host_detached", "reason": "superseded", "by": "<id>"}`. One window
  therefore never steers another's selection or browser surface. Subscriptions
  are keyed by attachment and dropped when it detaches. The phone keeps its
  own separate `remote` subscription and pairing boundary.
- **control**: status, lifetime and explicit local peer enrollment. It accepts any integer protocol, so an
  updated app can retire an older Host. It may send `host_status`, `detach`
  and `shutdown`, plus `peer_enroll`, `peer_enroll_chat` and `peer_revoke`;
  anything else is answered with `host_error`. It receives no chat events.
  The stdio worker permits status, detach and peer enrollment only.
- **peer**: one enrolled logical thread, authenticated with its own endpoint
  token instead of the Host credential. Protocol must equal 1. It may send
  only `peer_call` and `detach`, never replaces the desktop attachment, and
  receives no chat events. Sender identity comes from the bound principal.
  Its hello adds `thread_id` and `token`; its `client` label is not identity.

## Host commands

Handled by the transport on the same serial owner as chat commands; failures
are answered to the asking attachment as
`{"event": "host_error", "command": …, "message": …}`.

| Command | Effect |
| --- | --- |
| `detach` | Ends only this attachment (`host_detached` / `detached`). |
| `host_status` | Replies `host_status`: generation, pid, build, attachments, `overflows`, `cursor`, `replayFloor`, `receipts`, `activeChats`, `pendingApprovals`, `pendingQuestions`, running `processes`, last known `gateway`. |
| `command_status` | desktop or control: takes `commandId` or `commandIds` (up to 64) and replies `{"event": "command_status", "request", "receipts": {id: record|null}}`. |
| `shutdown` | Explicit stop: Stop every run, end background processes, close attachments with `host_detached` / `shutdown`, remove the socket and credential, release the lock. `{"ifIdle": true}` refuses while any chat, approval, question or process is active. |
| `gateway_status` | desktop only: replies `{"event": "gateway", "state": "ready"|"stopped", "pid", "active"}`. |
| `gateway_start` | desktop only: ensures a gateway is serving, then refreshes the model catalogue. |
| `peer_enroll` | Explicit local enrollment of an external endpoint, returning its public thread and one secret token only to the requesting attachment. Fields: `app`, `native_thread_id`, `workspace`, optional `label`, `model`, `provider`. External identities are marked enrolled, never native-verified. |
| `peer_enroll_chat` | Enables peer tools for the existing top-level Hub `chat` UUID, bound to its current workspace. |
| `peer_revoke` | Revokes a `thread_id`, its credentials and existing live principals. |
| `peer_call` | Peer role only: `{name, arguments, request}` invokes the scoped mailbox API. Responds privately with `{event:"peer_result",request,result}` or `host_error`. |

There is deliberately no gateway stop through the Chat Host. Stopping or
restarting the gateway is the hub's decision (`gateway_service.stop`).

Every other command goes to `ChatHost.handle` unchanged. Input a window
sent before it departed (a send, an approval, an answer) still runs; its view
requests (`select`, `subscribe`) do not, so it cannot steer its replacement. The transport rewrites
`subscribe.client` to the attachment ID and stamps `native_result` with the
attachment that sent it; clients cannot choose either.

## Remote access

`remote_start` takes `hosts`, the addresses to listen on in the order pairings
should list them, and `port` (8765). A Mac app from before remote access could
listen on several sends one address as `host`, which still works. Every
address must be loopback, a LAN range (`10/8`, `172.16/12`, `192.168/16`) or
Tailscale (`100.64/10`, `fd7a:115c:a1e0::/48`); wildcard, public, multicast
and link-local addresses are refused before any socket exists. There is one
listening socket per address, all on the same port. If any address cannot be
bound, the ones already bound are closed and the refusal (the Devices notice)
names that address.

The `remote` event's `status` carries `listening`, `hosts`, `port`, the
paired devices and, while listening, `bootstrap`: `{host, hosts, port,
sessionId, macIdentityPubKey}`, where `host` is the first of `hosts` for
companions that read one address. Every `session.snapshot` sent to a device
carries `hosts` too, so a device paired before an address was added learns it
on its next connection. Companions dial every address, the first at once and
each next one 300 ms later, keep the first that connects and run the pinned
handshake on it; the address that last worked is dialled first.

## Delivery and reconnect

- Events are serialised under one delivery lock (the stdio worker's ordering)
  and queued for the attached desktop. No emitter ever waits for a reader.
- Each attachment's queue is bounded: 64 MiB and 20,000 frames by default
  (`--client-queue-bytes`, `--client-queue-frames`). A single frame is always
  admitted into an empty queue. A client over its bound is disconnected and
  counted in `overflows`; it must reconnect for a fresh snapshot rather than
  continue with silently missing events. An unexplained end of stream means
  the same thing.
- Live events emitted by `PersistentHost` carry a strictly monotonic `seq`
  and are retained in a bounded in-memory replay ring (default 4,000 frames /
  8 MiB, `--replay-frames`, `--replay-bytes`).
- A reconnecting desktop may include `"resume": {"generation": ..., "afterSeq": ...}`
  in `hello`. When the generation matches and `afterSeq` is still within the
  replay window (`replayFloor - 1 <= afterSeq <= cursor`), the `host` reply
  sets `"resumed": true` and the Host immediately replays every event with
  `seq > afterSeq` followed by `{"event": "ready", "resumed": true}` without
  sending a redundant `welcome()` snapshot. On a generation mismatch or evicted
  cursor (`"resumed": false`), the Host sends an authoritative `welcome()`
  snapshot instead.
- Mutating commands (`send`, `steer`, `retry`, `approve`, `answer_question`,
  `stop`, `stop_all`, `schedule*`, `create`, `delete`) may carry a stable
  `commandId` (1–128 chars). The Host persists `accepted` in `receipts.json`
  before dispatch and `completed` or `rejected` afterward, emitting
  `command_receipt` frames. Replaying the same `commandId` with identical
  arguments returns the stored receipt (`duplicate: true`) without re-executing;
  reusing the same `commandId` with different arguments is rejected with
  `status: "conflict"`.
- Pending approvals and question cards are untouched by detach. They wait for
  an answer from whichever window attaches next.

## Tasks board

The board's commands (`tasks_subscribe`, `task_*`, `team_create`,
`team_folders`, `board_*`, `tasks_archive`, `archive_clear`) and its
`tasks_board` event are described in [chat-tasks.md](chat-tasks.md). They go
to `ChatHost.handle` like any chat command; the board never limits a send the
user types.

## Scheduled messages

A chat can bank up to 20 messages, each with a due time
([chat_schedule.py](../Source/chat_schedule.py)). Banking, changing or
cancelling one never touches the running turn, the composer draft or the
transcript. At its due time the Host sends it exactly as the composer's Send
would at that moment: `send` when the chat is idle (a new turn), `steer` when
it is busy (a solo turn is interrupted with it as the update; a Team takes it
at a member boundary). Whether the chat is selected, subscribed, loaded, or
watched by any client does not matter.

Only the user (cancel, change, send now) or deleting the chat removes a banked
message. Sends and updates before or after it, Stop, Retry, a model, workspace
or Team change, a detaching client and a Host restart leave it as it is. No
Host operation copies a saved chat into a new one: Side Chats and helpers are
built fresh, and a workspace change that opens a new chat leaves banked
messages with the original chat. An unused chat that holds banked messages is
changed in place instead of being replaced, so they keep their chat.

### Commands

Each names its chat with `chat` (or `id`) and may carry `request`, which the
answering `scheduled` event echoes.

| Command | Fields | Effect |
| --- | --- | --- |
| `schedule` | `text`, `attachments`, `mentions` exactly as `send`; `due` (epoch seconds) or `after` (see "Waiting on work") | Banks a message, checked by Send's own rules now and again at delivery. Attachments are copied into the chat now, under their own names, so the originals may change or disappear. Returns `{"scheduled": <id>}` to an in-process caller (the companion's ack). |
| `schedule_edit` | `scheduled` (item ID); `due` or `after`, and/or `text`, `mentions` | Changes the time (`due` drops a condition, `after` replaces the time or the earlier condition) and/or text. Any change returns a `waiting` or `failed` message to `scheduled`; one whose due time has passed goes at the next pass. New text without `mentions` is for the whole Team, as with Send. Attachments are kept. |
| `schedule_cancel` | `scheduled` | Removes it and its copied files. |
| `schedule_send` | `scheduled` | Sends it now as an ordinary Send (no `scheduledFor`). It is refused exactly as Send would be (the previous update still interrupting, the running-chat limit, a branch operation, a model that left the catalogue) and then stays banked unchanged. This is also how a `failed` message is retried. |

Refusals, all as `ValueError` messages: `due` must be later than now and at
most 366 days ahead; text at most 100,000 characters and empty only with
attachments; at most 20 banked per chat, failed ones included; attachments as
`send` (up to 8 files, 8 MiB each, 20 MiB in all, images only for models that
take them); `@` tags drawn from the current Team roster; an unknown
`scheduled` ID is "already sent or cancelled". A refusal is answered with a
`scheduled` event carrying `notice` and `request`, plus the current list when
the chat is loaded, so the composer keeps its draft.

### Event, items and states

`{"event": "scheduled", "chat", "scheduled": [item, …], "request"?, "notice"?}`
is the chat's whole banked list in delivery order; a client replaces its copy.
It follows every change (bank, edit, cancel, send now, delivery, a message
starting or stopping to wait) and every first picture of a chat, even an empty
list: after `selected` (select, welcome, startup, the selection after a
delete), inside `subscribe` after the chat's `snapshot`, and in
`remote_inspect`.

| Item field | Value |
| --- | --- |
| `id` | 32 hex characters |
| `text` | the message text |
| `attachments` | `[{id, name, path, kind, size}]`, the banked copies (`path` is private to this Mac) |
| `mentions` | `[{id, name, route, start, length}]` as `send` carries them (UTF-16 offsets) |
| `due`, `created` | epoch seconds |
| `after` | present only on a message that waits on work: `{kind, label, id?, on?, name?, route?, met?}` (see "Waiting on work") |
| `state` | `scheduled`, `waiting` or `failed` |
| `reason` | empty while `scheduled`; otherwise why it waits or failed, ready to show |

- `scheduled`: not due yet.
- `waiting`: due, but the chat cannot take it at this moment: the previous
  update is still interrupting the turn, the Host is at its running-chat
  limit, a branch operation holds the checkout, or the model list has not
  arrived from the gateway. It keeps its place (later messages of that chat
  wait behind it) and goes at the first moment it can.
- `failed`: a refusal that will not clear by itself (the chat's model left the
  catalogue, an invalid Team roster, tags for members who left, an attachment
  the model cannot take). It is not tried again until the user changes it or
  sends it now.

`chats` rows carry `scheduledCount` and `scheduledNext` (the earliest due time
of a message that has not failed and does not wait on work, or null when there
is none) while the chat holds banked messages; both are absent otherwise.
`scheduledAfter` counts the messages still waiting on work, and is absent when
none do.

### Usage-limit resumes

The same thread starts a Team again when a usage limit has reset
([chat-team.md](chat-team.md), "Failed requests"). A chat whose Team ended with
members parked at a limit, and whose run settings resume at resets, saves
`limitResumeAt` in its header: the wall-clock time those members are next tried.
`chats` rows carry it while it applies. At that time the serial owner starts a
run for those members alone, on the same models and accounts
(`Scheduler._resume`, `chat_team.resume_ended`). No client command does this.

- A Team that is running resumes its own members; the Host looks again every
  30 seconds until that run ends.
- The Host waits, without loading the transcript, while the model list is still
  loading, sixteen chats are running, or the checkout has a branch operation in
  progress.
- A time more than a day past is ignored, and the Team waits for the user.
- A Team that cannot start (a model that left the catalogue, a folder that is
  not mounted) is not tried again for that reset; a `notice` event says why.

### Waiting on work

Instead of `due`, `schedule` and `schedule_edit` can carry `after`, and the
message goes when that work is done rather than at a time
([chat_schedule.py](../Source/chat_schedule.py), `condition` and `settle`):

| `after` | Goes when | Refused when |
| --- | --- | --- |
| `{"kind": "turn"}` | the chat's running turn (a Team's whole run) ends, however it ends | nothing is running |
| `{"kind": "member", "id", "on": [...]}` | that Team member stops in one of the ways in `on`: `done` (finished, or standing by), `failed` (error, stopped, interrupted), `limit` (limit reached), `input` (needs input) | the member is not on the chat's enabled Team |
| `{"kind": "task", "id", "on": [...]}` | that Team task reaches one of the statuses in `on`: `in_progress`, `blocked`, `paused`, `completed` | the task is not on the list, or is already in one of them |

A member wait is armed when the member is seen at work (working, queued,
continuing or waiting) or has begun a contribution since the message was
banked, so waiting on an idle member waits for its next piece of work, never
its earlier finish. The Host checks banked conditions on the serial owner
after each `state`, `team` or `team_tasks` event of the chat, and once at
start for chats whose saved header has `scheduledAfter` (recovery may have
ended the turn or member). When the condition holds, the message's `due` and
`after.met` become that moment and it is delivered like any due message: a
new turn if the chat is idle, an update if it still runs (a Team takes it at a
member boundary), or `waiting` while Send would be held back. If the member
leaves the Team, the Team is switched off, or the task is removed, the message
`failed` with that reason.

Until then `due` keeps the time it was banked, so every client can still read
a number, `state` is `scheduled`, and it is listed after the timed messages.
The published `after` adds `label`, ready to show under the names the chat uses
now ("When Lead finishes", "When “Fix the build” is blocked or completed",
"When the current turn ends"), a member's `name` and `route` for its mark, and
`met` once it held. The phone's scheduled panel carries `kind`, `label`,
`route` and `met`.

The delivered user entry records `scheduledFor` (the due time, epoch seconds)
beside `time` (when it arrived), so a client can show "Scheduled 18:00" and
notice lateness. Its `clientRequest` is the banked item's ID, also on a
message sent now, which has no `scheduledFor`. Both are optional fields: older
clients decode the entry unchanged.

### Delivery rules

- Due times are wall clock. The Mac can sleep through one, and a monotonic wait
  does not advance during sleep, so the scheduler compares `time.time()` after
  waits of at most 30 seconds. A message that fell due during sleep or while
  no Host ran goes at the first opportunity after wake or start. One pass
  sends every due message in due order across all chats (ties by creation).
- A waiting message is tried again when a state change can clear its refusal
  (a chat's `state`, `branch_state`, a catalogue load or `refresh`), and at
  least every 30 seconds. It is never retried in a loop.
- The scheduler thread never changes a chat. It hands one delivery pass at a
  time to the serial command owner (`dispatch_event`), and the pass delivers
  through `ChatHost.handle(command, scheduled=due)`, a Python keyword no wire
  command can carry. A command with a `_scheduled` field is refused: "Only
  Chat's scheduler can deliver a scheduled message."
- Banked messages are rows of their own in the chat's file
  (`{"type": "scheduled", "value": item}`); its metadata line keeps only
  `scheduledCount` and `scheduledNext`. That line is what a starting Host
  reads, so it knows every due time without loading a transcript. The send's
  own save drops the delivered message in the same write, so a crash can
  neither lose nor repeat it.
- While the Host shuts down nothing is delivered; banked messages stay saved
  and the next Host sends what fell due in the meantime. The stdio worker and
  the persistent Host both run the scheduler.

### Companion

Extension 6 (`controls.extensionVersion`) adds `remote_schedule` (`text`,
`uploads`, `mentions`, `due`; staged uploads are copied when the message is
banked, and the ack result is `{"scheduled": <id>}`), `schedule_edit`,
`schedule_cancel` and `schedule_send` (fields as above, `scheduled` exactly 32
hex characters), and the `scheduled` panel: the item list without `path`,
each item within its own share of a 16,000-byte panel, with `truncated: true`
when its text was cut. A shortened text must not be saved back over the
original. Chat rows also carry `updated` (last activity, whole epoch seconds)
and the two scheduling fields; projected entries carry `scheduledFor`. Rows
also carry `lastUserMessage` (whole epoch seconds): the user's last send,
steer or answer, which only a user message moves. Lists order by it, and a
row's age counts from it, then from `updated` for a Host that sends none;
ties keep the Host's order. Older
companions keep working: they store an unknown panel without showing it and
ignore unknown row and entry fields.

Extension 11 adds `retry`, which sends a solo chat's failed message again, and
says more about what waits on the user. An approval carries its member
(`memberID`, `memberName`) and up to 4,000 characters of the action, with
`truncated: true` when its words were cut, so nobody allows a command from a
phone without knowing they have not read it all. It also follows the
`selected` or `snapshot` event of a chat that is already waiting: before, a
device that opened the chat after the approval was raised never saw it. A
device that leaves such a chat is told that its approval is gone. Rows of
the `agents` panel name the member a helper works for (`memberID`) and its
`task`.

## Native browser surface

A browser action needs an attached desktop. With none attached it fails before
dispatch: "The Chat window that runs browser actions is not connected. This
action was not executed." An action dispatched to a window that then detaches
or is superseded settles as an **unknown outcome** and is never replayed
against another window. A result from a different attachment than the one the
action was sent to is rejected. The stdio worker, whose parent is its only
window, is unchanged.

## Gateway service

`gateway_service.py ensure|status|stop [--if-idle]` (also importable):

- `ensure` attaches to the state root's gateway if its lock is held and it
  answers an authenticated `/_bridge/status` with a matching release `build`
  identity (when the caller itself is a release build), and otherwise starts
  `gateway.py serve --detach` in its own session. When an older release build
  is running and idle, `ensure` retires it with `stop(if_idle=True)` before
  starting the current build; when it is busy, `ensure` reports
  `build_mismatch: true` without interrupting active requests. Concurrent
  callers end with one gateway; `started` says whether this call started it.
- `stop` sends the authenticated `POST /_bridge/shutdown`
  (`{"ifIdle": bool}`; `409` while requests are active and `ifIdle` is set) and
  waits until the gateway's lock is released. An accepted stop closes
  admission in the same critical section as the idle check: a request that
  arrives afterwards gets `503` before any upstream call, instead of being cut
  off mid-flight.
- `gateway.py serve --parent-pipe`, the app's current mode, keeps its parent
  pipe and also accepts the authenticated stop.
- The stop is authorised by the gateway token, the same credential desktop
  sessions use for requests. That grants no more than a same-user process
  already has (it can read the token file or signal the gateway); it is not a
  boundary against code running as the user.

## Updates and version changes

Desktop launches refresh changed model routing with authenticated
`POST /_bridge/refresh`, passing the prepared catalogue fingerprint or Codex
digest. The gateway validates the complete replacement before atomically
installing it. Each HTTP request pins its routing snapshot, including over
streaming and retry cleanup; new requests use the refreshed selection. The
listener, provider admission limits, response ownership, replay keys and
usage counters remain shared. Chat activity and in-flight requests do not
block this refresh or require a restart confirmation.

Saving settings in Provider Hub also leaves the gateway running. It sends
`{"reload": true}` to the same endpoint, which loads whatever is saved, and
then tells Chat to ask for its model list again, so open pickers update. A new
port is the exception: Save restarts an idle gateway on it. Save waits only
for a live desktop app whose own selection or connections would change, or for
a Chat turn running on a provider whose connection changed.

A pending port edit remains pending while a gateway is already listening, so
launching another app keeps the endpoint used by existing sessions. It can be
saved after the gateway is stopped, or used at the next fresh start. Editing
the model profile of an already-open target desktop app remains guarded.

- The Host preloads the worker's lazily imported Python modules right after
  announcing readiness as a backstop, though a running daemon still spawns
  helper scripts from the bundle (`host_tools_mcp.py`, `codex_token.py`, accent
  helpers) and imports Python standard-library modules from `Resources/python`.
  Stopping daemons before replacing the bundle is therefore the real guard.
- An app must not replace its bundle while a Host or gateway from it holds
  active work. Use a control connection (`chat_host.py stop --if-idle`) and
  `gateway_service.py stop --if-idle`, verify both release their locks before
  launching the installer, or defer the update. Before a manual `ditto` install
  into `/Applications`, run
  `bash scripts/stop_daemons.sh --app '/Applications/Provider Hub.app'` (reads
  `BridgeStateName` and `BridgeDefaultPort` from `Contents/Info.plist`,
  defaults to `--if-idle`, and exits non-zero if either daemon is busy). On
  attach, release builds check the running Host and gateway `build` identities,
  automatically retiring an idle stale-build daemon and warning without
  interrupting work if it is busy.
- Normal Quit stops idle daemons via `--if-idle` so an idle quit leaves no
  background processes; when active work is running, Quit prompts the user to
  either keep Provider Hub open or quit and keep chats running in the background.

## Verification

`Source/test_chat_host.py` runs real Host processes against a scripted loopback
Messages endpoint on macOS: a killed window process while a run streams and a
background process runs; detach and reconnect around a pending question and a
pending approval; ordered cursor replay across detached streaming and fallback
to `welcome()` on replay-ring eviction; durable `commandId` receipts
(deduplication, argument-conflict rejection, `command_status`, restart
`uncertain` recovery, and corrupt-file resilience); a reader that stops reading
under a deliberately small frame bound; duplicate launches, wrong credentials
and protocols, malformed and oversized hellos, superseding windows, the stdio
worker exclusion; stale and unexpected socket files and a symlinked Host
directory; and the gateway outliving a killed, restarted and shut-down Host.
`Source/test_chat_model.py` exercises real Swift `ChatHostSocket` cold launch,
detach, and warm reattach against `chat_host.py`. `Source/test_gateway_service.py`
covers the shared detached gateway, the authenticated stop and the idle refusal.
`Source/test_chat_schedule.py` drives scheduled messages with an injected clock.
