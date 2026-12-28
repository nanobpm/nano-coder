---
title: "Session handles and messages"
description: "Name sessions and let them send each other messages."
order: 13
section: "Using nano-coder"
---

# Session handles and messages

Sessions can be named with a handle and, when enabled, send each other messages.

## Session handles

Session ids and model-written titles change or collide, so a session can take a stable,
user-chosen **handle**: `/name perf` at the prompt, or `nano-coder --name perf` at launch
(with `--resume`, `--name` renames the resumed session). `/name` alone shows it and
`/name --clear` removes it. A handle is lowercase letters, digits and `-`, at most 32
characters, and can't start with `sess-` (so it never looks like an id). A handle needs
a saved session: with `--no-session` or `persist_sessions = false` it is refused.

- **Stored with the session.** The handle is a `name` record in the session log (the last
  one wins) and is kept in the session index, so it survives `/resume`, `/relaunch` and
  `/update`; ACP clients set it with `session/set_name` (`{"name": "perf"}`, `null`
  clears) and see it as `name` in the `_meta` of `session/new` and `session/load`
  (a `--name` another running session holds fails either request). A named
  session is kept by `session_retention_days`, like a titled one.
- **Unique among running sessions.** Setting a handle a running session holds is refused,
  naming that session; a stopped session's handle can be reused. Running holders are
  recorded in the peer registry (`<peers dir>/<handle>.name`, with the holder's session
  directory, so sessions with different `session_dir`s still can't share a handle).
- **Resolution order.** `session_send`'s `to`, the history tools' `session`, `--resume` and
  `/resume` try, in order: an exact session id, a handle (a running holder first, then
  the newest stopped one), a unique id prefix, then a title. A handle always beats a title
  that happens to be the same word, and a handle can't look like a session id (`sess-…`
  is refused), so an id and a handle never compete.
- **Visible.** The status bar shows `@perf`, `/session` and the exit message show it (the
  exit message suggests `--resume=perf` when no other saved session used the handle), a
  sent message is labelled `[from perf · …]`, `sessions_list` marks it `[name: perf]`, the
  system prompt tells the agent its own handle, and a Herdr pane label shows it.

Two agents that talk by name, in two terminals (both with `session_messages = true`):

```
nano-coder --name nano-engine     # works on the engine
nano-coder --name perf            # runs the benchmarks
```

In `perf`: *"send the regression numbers to nano-engine"* — the agent calls
`session_send(to: "nano-engine", …)`, and `nano-engine` sees `[from perf · …] …`. Both
keep the names across restarts: `nano-coder --resume perf`.

## Inter-session messages

Cross-session history lets an agent *read* another session's log; inter-session messages
let it *talk* to a running one. With `session_messages = true` (default `false`) a session
listens on a Unix socket in a peer registry (`<data dir>/peers/<session-id>.sock`, the
directory created mode 0700; `NANO_CODER_PEERS` overrides the directory) and the agent
gets a fourth cross-session tool:

- `session_send(to, text, confirm?, new_thread?)` - deliver a message to another running session,
  on this machine or a [linked one](#sessions-on-other-machines).
  `to` resolves like the history tools' `session` argument (a handle, an id, a unique id
  prefix, or a title from `sessions_list`, which marks reachable sessions `[messages]`). The
  result is one of `delivered`, `queued` (the target is mid-turn; the message sits in its
  `/queue`, visible, editable and withdrawable like a typed steer), `awaiting
  confirmation` (the target's user is being asked), `refused` (the target has messages
  off or declined, or is busy: its socket refused the connection but its process is still
  running), or `not running` (no live socket; a stale socket file from a dead session is
  removed by the sender that finds it). Each listener records its process next to its
  socket (`<session-id>.pid`: pid and start time), so a socket is only removed once that
  process is gone, and the directory of its log (`<session-id>.dir`), so linked machines
  find it whatever its `session_dir`. A session closes any peer listener it inherited across a `/relaunch`
  before listening, so `/messages on` can rebind. The send goes through the sender's
  permission policy as a `session_send(...)` rule.

The delivered message joins the target's input labelled with its origin, e.g.
`[from session 1234abcd · ts-performance-matrix] …` (or `[from perf · ts-performance-matrix] …`
when the sender has a [handle](#session-handles)), and is logged like any input with
the sender's full session id in the record (`from_session` on the input and message). Mid-turn it is steered into the running turn; idle it starts
a turn. With `session_messages_confirm = true` (the default) the target first shows the
message and waits for its user to accept or decline; with it off, a message (including a
reply from a turn a peer message started) is delivered at once. `confirm: true` on
`session_send` asks the target's user whatever their confirm setting.

**Loop guard.** The cost risk of two agents replying to each other is bounded two ways:

- *Hop limit.* Every message carries a hop count and a thread id (the originating
  message's context, kept by replies in both directions). A send from a turn you started
  is hop 1; a send from a turn started by a hop-N message is hop N+1. Above
  `session_messages_max_hops` (default 6) the send is refused; the refusal tells the
  agent it may resend with `new_thread: true` if the exchange is still making progress
  toward your goal, or stop. A `new_thread: true` send starts a new thread at hop 1.
  Anything you say in the sending session during the turn — a prompt, a steering
  message, an answer to the `question` tool or an approval — also resets the count:
  the turn's next send starts a new thread at hop 1. A message from an older
  nano-coder without a hop counts as hop 1, and so does an interrupted peer turn after
  a resume.
- *Per-pair rate cap.* One session sends another at most
  `session_messages_max_per_hour` messages (default 10; 0 = no cap) in any hour, so loops
  that keep starting fresh threads (including `new_thread: true` sends) stop too. This
  refusal says to stop or ask the user.

On the wire each message is one A2A-shaped JSON object per line (`role`,
`parts` with `text`, `messageId`, `contextId` = the sender's session id, and
`metadata.nano.hop` / `metadata.nano.thread`), so a later A2A
bridge can map it directly. The receiver serves only a peer with its own uid
(`SO_PEERCRED`/`getpeereid`) and drops any other, and the 0700 registry directory keeps
other users from planting or reaching a socket. `/messages on|off` and `/messages confirm
on|off` switch the settings for the current session (`--save` writes them to the config
file); `/messages` alone shows the state. The state is restored on resume (`--resume`,
`/resume`, `/relaunch`, ACP `session/load`): a session that had messages on listens again
under its id; if the socket can't be opened the resume goes on with messages off and says why. With the Herdr integration active a received
message shows as activity on the target's pane.

A session served over ACP (`--acp`, typically an unattended worker) does **not** inherit
`session_messages`: it joins the registry and offers `session_send` only when opted in for
ACP, with `--session-messages` or `acp_session_messages = true` in the config (a session
loaded with `session/load` that had messages on stays off without the opt-in). Opted in,
it receives messages as user input with the label, sent to the client as a
`user_message_chunk` whose `_meta.peer.fromSession` is the sender's session id so the
client can tell them from its own input. ACP has no question channel, so a message that
would need confirmation is declined with a note asking the sender to re-send with confirm
off.

## Sessions on other machines

Sessions on two machines can message each other over SSH. There is no server, port or
credential to add: one machine runs `ssh <destination> nano-coder peers bridge`, keeps it
open, and both machines' sessions use that one link in both directions.

### Setup

1. Install nano-coder on both machines. On the one that is dialled it must be on the `PATH`
   of a non-interactive shell: `ssh build-server nano-coder --version` has to print a version.
2. Make sure `ssh build-server` logs in without a prompt (a key in an agent, or one without
   a passphrase). The host key must be known already: connect once by hand and check it.
   nano-coder runs `ssh` with `BatchMode=yes` and never weakens host key checking.
3. On the machine that can reach the other, add to your config file:

```toml
session_messages = true

[[session_remotes]]
name = "build-server"        # used in addresses: perf@build-server
ssh = "build-server"         # an ssh destination or a Host alias
trust = false                # true: its messages follow your confirm setting
```

4. On the other machine set `session_messages = true` (sessions served over ACP need their
   [own opt-in](#inter-session-messages)). It needs no entry unless you want to
   [trust](#trust) the first machine.

A machine is known by its short host name; `session_machine_name = "desk"` sets another.
Names follow the handle rules (lowercase letters, digits and `-`), and both ends must have
different ones. `name` in `[[session_remotes]]` must be the name the other machine goes by;
only `ssh` can be an alias. Otherwise the machine is not linked, and the error gives its
real name. These keys are read only from your own config file: a repository can't add
a machine or grant trust. Both machines must speak the same version of the link protocol;
if they don't, the error names both nano-coder versions.

### Addresses and listing

- `session_send(to: "perf@build-server", …)` sends to a session on that machine. The part
  before the last `@` resolves there by the [usual rules](#session-handles), among the
  sessions that have messages on. An address without a machine name stays on this machine and
  never falls through to another. A `session_send(...)` permission rule sees the full
  address, so it can allow or deny a machine.
- `sessions_list` adds the linked machines' reachable sessions as `id@machine`, marked
  `[machine: build-server]`; its `machine` argument keeps one machine's. All machines are
  asked at once, for at most 3 seconds; one that doesn't answer gets a line saying why
  (`unreachable`), and so does one that answers without its sessions, for example because it
  is busy (`linked, but didn't list its sessions`).
  `limit` counts the sessions of all machines together, this one's first.
  `/messages` shows each machine's state.
- A received message is labelled `[from perf@laptop · title]`, a reply to that address
  works, and the session log records the sender as `<session id>@laptop`.
- A message for a machine that can't be reached now is [kept and delivered
  later](#when-a-machine-is-offline); the result is then `queued: machine offline`. It is
  `unreachable`, with the cause, for a machine that isn't configured and with the queue off
  (then, if the link is lost before the answer comes, the result says that the message may
  or may not have arrived).

### Trust

A message from another machine is input to an agent that can run tools, so the machine that
receives it decides.

- By default it **asks for confirmation, even with `session_messages_confirm = false`**. A
  session that can't ask (ACP) refuses it. `trust = true` for that machine makes its messages
  follow the local setting.
- Trust and the machine name in the label come from the receiver's config and from the link
  the message came in on, never from the message.
- The other machine can only list the sessions that have messages on (id, handle and title)
  and send to them. It can't read history or files or run anything over the link, and
  messages are not relayed to a third machine. (The SSH key itself allows whatever your
  `authorized_keys` allows; see the forced command below.)

On a link this machine dialled, SSH has authenticated the other end. On a link the *other*
machine dialled, SSH only shows that the caller may log in to your account, so the bridge
tells callers apart like this:

1. **Forced command.** If the caller's line in `~/.ssh/authorized_keys` is
   `command="nano-coder peers bridge --from laptop",restrict ssh-ed25519 …`, the caller is
   `laptop`, and that key can do nothing else. This is the way to trust a machine you can't
   dial: add a `[[session_remotes]]` entry named `laptop` with `trust = true` and no `ssh`.
2. **Its key.** Each machine keeps a random secret per machine it dials
   (`<peers dir>/remotes/<name>.key`, mode 0600). When your machine has dialled `laptop`, it
   has learned the hash of the secret `laptop` shows, and recognizes it on later calls. This
   needs an entry with `ssh` on both sides and one successful dial from yours.
3. **Otherwise** the caller is unknown and never trusted. It goes by the name it claims; if
   that is a name in your config or your machine's own, it becomes `laptop-unverified`
   (`laptop-unverified-2` if that is taken too).

Anyone who can already log in to your account can read those files, so this protects against
mix-ups between machines and against a machine posing as another, not against someone who
holds your account.

### When a machine is offline

Laptops sleep and change networks. A message for a machine that isn't linked right now
waits on the sender's disk and is delivered when the link is back, also if the session that
sent it, or every session here, has ended in between (some session with messages on must
be running to hold the link).

- **The result** is `queued: machine offline`, with the time until which the message is kept.
  The session it is for can't be checked before the machine is back, and the result says so.
  While earlier messages wait, new ones line up behind them.
- **How long.** `session_messages_queue_hours` (default 24, at most 720); 0 turns the queue
  off, and such a send fails.
- **How much.** At most 100 messages and 256 KiB for each machine. A send beyond that is
  refused with the reason; what was accepted stays.
- **Arrival.** Ids and handles are resolved when the message arrives, and trust and
  confirmation are the receiver's, as for a live message. What waits for one session
  arrives together, in order, and starts one turn. The label of a message that is at least a
  minute old says when it was sent: `[from perf@laptop · title · sent 2026-01-31 06:00, 3 hours ago]`.
- **Once.** If the link breaks before the answer comes, the message is sent again under the
  same id. The receiving machine remembers the ids it took, across restarts and for longer
  than a message can wait, so it runs once. A message that a session took but hasn't read
  is kept on that machine too (in `<peers dir>/remotes/`, mode 0600): if the session
  ends first, it gets the message when it is resumed, in the order they came and with your
  `/queue edit` applied. The session's log says which it has read, so none comes back
  after a crash. If it isn't resumed while the sender
  could still send the message again, that is added to `undelivered.log` there.
- **If it doesn't arrive**, because it expired, was refused or discarded, or its session isn't
  running there, the sending session is told once, by an input that starts with
  `[undelivered]`. If that session has ended, or accepts no messages, the outcome is added to
  `<peers dir>/remotes/undelivered.log`, and so are the oldest outcomes when more than 200, or
  512 KiB, are unread for a machine. There is one input for each machine, and more for a long
  list. If the session ends before it reads one, it gets it when it is resumed; after a day
  that is added to `undelivered.log` instead.
- **If it may have arrived.** When a try to deliver a message had no answer, the other machine may
  have it, for example waiting for its user to accept it. If the message then expires, is
  discarded, or is refused at a later try, the report says that it may have arrived all the same.
- **Reports are confirmed like messages.** They come from files that a sandboxed command of some
  session may be able to write, so they follow `session_messages_confirm`. A session that can't
  ask (ACP) is, while that is on, only told that there is a report; the report itself is added to
  `undelivered.log`.
- **`/messages`** shows how many messages wait for each machine. `/messages discard build-server`
  throws them away, whichever session sent them, except those being delivered at
  that moment, or sent within the last three minutes with no answer yet: they may still arrive.
  For the same reason such a message expires only after those three minutes.
- **Loop guard.** The hop count and thread are kept, and the hourly cap counts a message when
  it is sent.

A session that isn't running on a machine that *is* linked stays `not running`: nothing is
kept for it. The queue is `<peers dir>/remotes/<name>.queue`, mode 0600.

### The link

There is one link per pair of machines, shared by all sessions.

- **Who owns it.** Every session with messages on is ready to dial each configured machine;
  the one that holds a lock file does, and `ssh` is its child. When it exits, crashes,
  relaunches or updates, the lock is released, its `ssh` and the far end stop, and another session
  takes over within about a second. When the last one ends, or turns messages off, no
  process is left on either machine.
- **Both sides configured.** Both may dial; one link stays in use and the other is dropped,
  so messages arrive once.
- **Lost links.** A heartbeat every 15 seconds notices a dead link within 45 seconds (sleep, a
  changed network). It is dialled again within a second, then after longer waits, up to a minute.
  A machine that can't be reached is reported once per cause: an unknown host key, failed
  authentication, `nano-coder` not found, and so on. Local messages and listings never
  wait for a link.
- **Limits.** The hop limit and the hourly cap count across machines, and the size limits for
  messages apply to everything read from a link.
