---
title: "Sessions and updates"
description: "Session logs, resuming, titles, updating nano-coder and what changed after an update."
order: 7
section: "Using nano-coder"
---

# Sessions and updates

Every session is logged, so you can resume it later, here or from another directory. This page also covers updating nano-coder.

## Sessions

When `persist_sessions` is on, each conversation is written to `<session_dir>/<id>.jsonl`.
The file is an append-only log whose first record is a versioned header, followed by
`input`, `message`, `turn_end` and `replace` (compaction / system-prompt reset) records.
Resume a session with `--resume <id>` or ACP `session/load`.
Record times and each message's `timestamp` are RFC 3339 with the local UTC offset
(for example `2026-09-24T13:02:12.44+12:00`). Older logs with UTC times still load.

- Truncated tool output is kept whole in `<session_dir>/<id>.spill/`, so the paths in the
  log stay valid after the process exits (temporary directory when sessions are not persisted).
- When a turn ends (successfully or with an error), nano-coder runs a garbage collection
  and returns free memory to the OS, so a long-running session shrinks back after a busy
  moment. It does so at most every 30 s across the whole process (sub-agents included),
  and only once the heap grew by 4 MB since the last collection or 10 minutes passed.
  The `turn_end` record's `gc` field holds the heap's `used` (live or not yet collected)
  and `free` (held, unused) bytes when the turn ended, before that collection.
  `scripts/measure-footprint.py BINARY` drives a real process over ACP (offline, with the
  `mock` model) through many turns, a large tool output and a resume, and prints its
  resident footprint and GC heap after each step. Run it on two builds to compare.
- An unsupported format version is an explicit error on resume.
- Only records ending in a newline count as committed. A half-written last line from a
  crash is discarded and truncated before the next write.
- Tool calls left without results by a crash get a synthetic error result when the session
  is loaded, so the conversation stays valid for providers.
- Input IDs are remembered. Redelivering a completed input returns its recorded response.
  Redelivering an input whose turn was interrupted resumes that turn without duplicating
  the user message.
- To keep the log small, a compaction records only the user requests it adds to the
  pinned block (a `pinned_base` delta, not the whole stash), and plan changes are logged
  as deltas with a full snapshot every 20 changes.
- At startup, logs idle for `session_compress_after_days` (default 14) are gzipped in
  place (`<id>.jsonl.gz`); `--resume`, the picker, `--list-sessions`, `--trajectory` and
  the history tools read them transparently, and resuming one decompresses it back.
  `session_retention_days` (default 0 = keep forever) deletes logs untouched that long,
  except named sessions (a title or a handle). The tidy-up runs at most once a day and never touches a log a
  running session holds open.

## Resuming a session

For example:

```bash
nano-coder --model anthropic/claude-sonnet-4-5
nano-coder --model ollama/qwen2.5:1.5b
nano-coder --resume sess-20260923T012518-7e7923f8
nano-coder --resume        # pick a session
nano-coder --resume last   # the most recent session in this directory
```

**Resuming.** `--resume` without an ID opens a picker of this directory's saved sessions, most
recently used first. Each row shows when the session was last used, its project (the last part of
its directory), how many prompts it has, and its last prompt. When the last prompt says little
("do it"), the row also shows the more telling prompt before it. Type to filter, Enter to resume,
Esc to cancel. The last entry shows sessions from every directory. At the prompt, `/resume` does the same without restarting. Sessions with no prompts are
left out. Sessions from before this feature don't record their directory: they are shown in every
directory, with `?` as the project. Without a terminal, `--resume` prints the list and exits.
`--list-sessions [--all] [--json]` prints the list for scripts (`--all`: every directory).

A resumed session carries on with the runtime settings it stopped with, not the config defaults:
the model (`/model`), the mode (`/mode`), verbosity (`/verbosity`), the output style
(`/output-style`; interactive sessions only), the thinking level
(`/thinking`), the sub-agents switch (`/subagents on|off`) and the context settings (compaction
mode, auto-compact on/off and its threshold, and the context-window override, as changed in the
`/settings` panel's Context section) and inter-session messages (`/messages on|off` and
`/messages confirm on|off`, or the `/settings` panel). Each change is logged when it happens and the latest value
wins; a session logged before this feature starts from the model its header recorded. Precedence:
an explicit `-m`/`--model`, `--verbosity`, `--output-style` or `--plan` on the resume command line wins, then the session's
last value, then the config default. Explicit startup flags are recorded too, so a later resume
without them keeps them. If the session's provider or model is no longer available
(the provider was removed or disabled), the resume falls back to the config default with a
one-line notice instead of failing. The startup banner's `Model:` line shows the model the
resumed session runs. `/relaunch` and the relaunch after `/update` keep the settings through the
same path: the relaunch passes the session's current model, verbosity and mode in place of the
original `-m`, `--verbosity`/`-v` and `--plan` flags, so a switch made mid-session is not undone.
An ACP `session/load` restores the same settings and re-renders the system prompt for the
restored mode.

**One live owner per session.** Only one nano-coder writes a session's log at a time: it holds
a lock on the log while the session is open. A second `--resume` of a session that is open
elsewhere (another terminal or Herdr pane) waits about a second, then exits with an error saying
the session is already open in another nano-coder, with that process's pid (Linux, read from
`/proc/locks`) and its handle when it has one. Retrying won't help: switch to that nano-coder, or
close it and resume again. Resuming an archived (`.jsonl.gz`) log that the daily tidy-up is
compressing at that moment reports the tidy-up instead; that one clears up, so try again.

The picker reads `.index.jsonl` in the session directory: one summary per session, updated at the
end of each turn. It is only a cache. A session that is missing from it, or whose log changed
since it was indexed, is summarized from its log again, and deleting the file rebuilds it.

## Forking a session

To try an alternative without disturbing a session, or to explore something while a long-running
session carries on, fork it into a new copy:

```bash
nano-coder --fork steward            # a copy of the session with that handle, up to now
nano-coder --fork last --at 42       # a copy of this directory's latest session, up to message #42
```

`--fork` takes what `--resume` takes (a handle, an ID, a unique ID prefix, a title or `last`) and
starts a **new** session whose log is a copy of the source's records, up to its latest committed
record or, with `--at N` (or `--at '#N'`), up to log line `#N` (the IDs `/trajectory`,
`history_read` and compaction summaries show). It then runs that copy as `--resume` would, so the
other startup flags (`-m`, `-p`, `--name`, ...) work as usual. It can't be combined with `--acp`,
`--no-session` or `persist_sessions = false`. The source may be live: it is only
read, never locked, and its owner keeps running. Records are copied rather than referenced, so the
tidy-up of the source can't break the fork, and every copied record keeps its `#N`. The copy is
streamed through a fixed buffer however large the session is, written to a temporary file, read
back and checked (length and checksum), synced, and only then put in place: an interrupted fork
leaves no session behind for `--resume` or recovery to pick up.

At the prompt, `/fork [#N]` forks the current session the same way. Under [Herdr](herdr.md) the
copy opens in a new pane split off this one; elsewhere `/fork` prints the `nano-coder --resume`
command that continues it.

What the fork inherits and what it doesn't:

- **Inherited:** the conversation, the plan, the compaction state and the session settings.
- **Not inherited:** the **timers** (they stay with the original, so nothing fires twice), the
  **handle** (peers keep messaging the original; name the fork with `--name` or `/name`), and any
  **live background work** such as sub-agents.
- Memory is shared as for any session in the same directory; nothing about memory changes.

The fork's header records `forked_from: {id, at}`, and the first thing its model reads is a note
saying it is a fork of that session at `#N` and that the original continues separately. The note is shown once: the log records it as a `fork_noted`
record, so neither a resume nor a compaction that folds the note into a summary shows it again.

## Titles

**Titles.** With `session_titles = true`, once a session has a prompt that says something (not
just "hi"), nano-coder asks the model for a title of at most six words in the background. It uses
`title_model` (a cheap one is enough) or the session's model. The request is a few hundred tokens
(counted in the status line's token and AI Credit totals once it finishes),
tried at most once per session per run (so a failed or deleted title is retried after a restart,
not on the next turn). The picker then shows `title · last prompt`. Titles live only in the index,
so older nano-coders can still read the logs. Deleting `.index.jsonl` loses them; a new run then
asks again on the session's next turn.

## Updating

`/update` updates the installation the running binary came from. For npm it reads the install
prefix from the executable's path (`<prefix>/lib/node_modules/@nanobpm/…`, following the global
`bin/nano-coder` link) and runs `npm install -g --prefix <prefix> @nanobpm/nano-coder@latest`, so
a copy installed with `--prefix ~/.local`, under nvm or volta, is updated in place even when
`npm config get prefix` points elsewhere. For Homebrew it reads the prefix from the keg
(`<prefix>/Cellar/nano-coder/…`) and runs that prefix's own `<prefix>/bin/brew` (the `brew` on
PATH only when the prefix has none). A release tarball or a local build is never changed.

Before running anything, `/update` checks that the current user can write the install location
(npm: `<prefix>/lib/node_modules` and `<prefix>/bin`; Homebrew: `<prefix>/Cellar` and the tap
checkout). If it can't, for example a root-owned `/usr/lib/node_modules`, it runs nothing and
prints the folder and the exact command to run by hand (`sudo npm install -g --prefix /usr
@nanobpm/nano-coder@latest`, or for Homebrew the command to run as the user that owns the
installation). The running session is unchanged.

## What Changed After an Update

After an update (`/update` and `/relaunch`, `brew upgrade` or an npm update), the next
interactive start shows **"Updated X → Y"** with the changes of every release in between,
grouped as Features, Fixes and Performance, with each PR as a full link. It comes after
a resumed session's transcript, so it is the last thing on screen, and is never written
to the session log (a later resume doesn't show it again). At most 15 changes are listed,
then "…and N more" with a compare link.

- The version that ran last is kept in `<platform data dir>/nano-coder/last_version`. The
  first run ever only records it; a downgrade records the running version and shows nothing.
- The notes are compiled in. When they don't cover the range (a very old record, a local
  build), the releases are fetched from the GitHub API in the background (short timeouts,
  bounded size) and shown at the prompt; if that fails, a compare link
  (`https://github.com/nanobpm/nano-coder/compare/vX...vY`) is shown instead.
- Over ACP the notice is sent once, after the first `session/new` or `session/load`, as a
  `_nano/notice` notification (`{"sessionId", "level": "info", "text"}`); it never fetches.
  Headless prompts (`-p`, piped stdin) show nothing and leave the record alone.
- `show_release_notes = false` turns the notice off (the record is still kept).
- `/changes` shows the changes of this release again; `/changes 1.8.0` shows everything
  since 1.8.0. It never fetches: versions the build's notes lack give a compare link.
- A fetched start-up notice is recorded only once shown: quitting before it arrives shows it
  again at the next start.

## Tool usage statistics

`nano-coder stats tools` (or `--stats tools`) reads the saved session logs and reports how
agents use each tool and where they hit friction. It streams each log a record at a time, so
memory stays bounded over gigabytes of logs; sub-agent logs below a session are included.

```sh
nano-coder stats tools                                   # the configured session directory
nano-coder stats tools --since 2026-12-01                # sessions created on or after a date
nano-coder stats tools --sessions ~/a/sessions ~/b/sessions --json
```

Per tool it prints calls, the sessions that used it (and the % of sessions), calls per 100
turns (a turn is one model reply), the error rate (results marked as errors), permission
refusals (results starting `Blocked by …`, from the guard or the sandbox), the bytes each
result added to the context (median and p95, to within a factor of two), and hung calls (no
result before the session ended or was killed). The table is printed for all sessions, then
for **interactive** and **headless** sessions separately, then per model.

A session's audience comes from the `origin` field of its log header: `interactive` (the
REPL), `prompt` (`-p`), `acp` (ACP clients such as nwf workers) or `subagent`; the last three
count as headless. Logs written before the field existed are headless when their working
directory is inside an `agent-runs/` workspace (an nwf run), and `unknown` otherwise.

### Outcomes

| Section | Counters |
|---|---|
| `timer_set` | `set`, `fired`, `done` (`timer_done` calls), `cancelled`, `never_handled` (timers set that never fired, were never marked done and never cancelled; each timer counts once); value `timer_set.delay_s` |
| `process` | calls by `action` (`start`, `stop`, …); `unowned_background_starts` (bash commands with `nohup` or a trailing `&`, outside heredoc bodies, in sessions with no `process` call; schema 3, called `orphans` before and also counting any `&`), `sessions_with_unowned_background_starts`, `background_bash_with_process` |
| `secrets` | `secrets_used` (names passed in a `secrets` argument), `masked` (every masker hit: each is a leak), `declared_secret_masked` (the exact value of a secret nano-coder knows by name, `known_value/…`); `secrets_by_kind` by `detector/kind`. Every copy counts: a result that masks one value 1,000 times records one tag with its count (`redaction_counts` in the log), so totals don't undercount noisy output |
| `memory` | `saves`, `searches`, `search_hits`, `recalls` (recall notes), `recalls_acted_on` (the next 2 replies or calls use the recalled memory's id or one of its distinctive strings — a backticked span, a path or a URL from the note — that the recalling call did not already contain; schema 2. Before, only the id counted) |
| `history` | `searches_`/`reads_` `before_compaction`/`after_compaction`, `reads_acted_on` (a non-history call within 2 calls of a read) |
| `agent` | `foreground`, `background`, `timeouts` (runs ended by their time limit); value `agent.tokens` (tokens each finished sub-agent used, from `subagent_usage` records) |
| `plan` | `plans_created`, `items_done`, `items_dropped`, `sessions_never_updated` (a plan was made but never updated) |
| `web` | `web_search_refused`, `web_fetch_refused` (refused URLs such as private addresses); calls and bytes are in the tool table |

Sections for tools a log never used are absent. The counters for `process` and
secrets by name read what those tools log; run the scanner on the logs from before they ship
for a baseline, then compare with `--since`.

### Friction signals

**Guard refusals by reason** group refusals by their reason, with the command text removed
(`a loop body (…)`, `a here-doc`, …), and say what the agent did in the next step:
`retried` (called the same tool again), `asked` (`question`), `gave_up` (`report_outcome`),
`other_tool`, `stopped` (ended its turn in text) or `session_ended`. **Hung tools** are the
`hung` column of the tool table.

### JSON and merging a fleet

`--json` prints one object (schema version `3` in `schema`, since the `process` counters were renamed and recounted with the live detector; `2` changed `recalls_acted_on`; fields are added without a bump,
changed or removed ones bump it):

```text
{schema, unreadable, skipped, filtered,
 all: GROUP, by_audience: {name: GROUP}, by_model: {name: GROUP},
 outcomes: {section: {counter: n}},
 values: {name: {count, median, p95, hist}},
 refusals: {reason: {next_action: n}}}
GROUP = {sessions, turns, tools: {name: {calls, sessions, errors, refusals, hung,
                                         bytes_median, bytes_p95, bytes_hist}}}
```

`hist` and `bytes_hist` map each power-of-two bucket's upper bound (`"1023"`) to a count, so
reports merge exactly. Worker sessions live on several hosts; nano-coder collects nothing over
the network. Run the report on each host and merge the files:

```sh
for h in jwulf-mac agents-vm agents-vm-syd macbook omarchy; do
  ssh "$h" nano-coder stats tools --json --since 2026-12-01 > "stats-$h.json"
done
scripts/stats-merge.py stats-*.json > fleet.json
```

`scripts/stats-merge.py` sums the counts and histograms and recomputes the medians and p95s.
