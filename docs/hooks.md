---
title: "Lifecycle hooks"
description: "Claude Code\u2013compatible user hooks and the internal agent events."
order: 14
section: "Using nano-coder"
---

# Lifecycle hooks

Hooks run your commands at points in the agent's lifecycle: before and after tool calls, at the end of a turn, and more.

## Lifecycle Hooks

nano-coder has two hook systems.

### Internal events (observe-only)

The agent loop reports what it does through the `AgentEvents` interface
(`nano/agent.d`): streamed text and reasoning, each tool call's start and end, token
usage, steering messages and complete replies. The CLI and ACP front ends implement it
to render output; an implementation can also log or collect metrics. These are
**observe-only**: they cannot block, modify or redirect the agent. (The Rust version's
six named internal hook events are replaced by this interface.)

### External user hooks (Claude Code–compatible)

nano-coder also runs **external user hooks** that follow the
[Claude Code hooks protocol](https://docs.claude.com/en/docs/claude-code/hooks),
so existing Claude Code hook configurations work unchanged. These are loaded,
in order, from:

1. `[hooks]` in nano-coder's own user config (`config.toml`), in Claude's structure
2. `~/.claude/settings.json` (your Claude Code user settings; disable with `claude_user_hooks = false`)
3. `<project>/.claude/settings.json` (project settings, committed)
4. `<project>/.claude/settings.local.json` (project-local, git-ignored)

Each hook is a `command` that nano-coder runs as a subprocess, passing the
event payload as JSON on stdin and interpreting its exit code and (optional)
JSON stdout per Claude's protocol. Hooks can **block** a tool call or prompt,
**modify** a tool's input, or **inject additional context**. nano-coder
translates its tool names (`bash`→`Bash`, `read_file`→`Read`, `write_file`→
`Write`, `edit_file`→`Edit`, `grep`→`Grep`, `glob`→`Glob`) and the `file_path`/
`path` argument so Claude-authored matchers and scripts match correctly.

Supported events:

| Event | When | Matcher selects on | Can it block? |
|---|---|---|---|
| `SessionStart` | the first prompt of a session (new or resumed) | `startup` / `resume` | no; output adds context |
| `UserPromptSubmit` | before a prompt is added | – | yes: the prompt is rejected |
| `PreToolUse` | after the permission check, before a tool runs | tool name | yes: deny, ask (blocks), rewrite the input |
| `PostToolUse` | after a tool call that succeeded | tool name | no; the reason and context go to the model |
| `PostToolUseFailure` | after a tool call that failed (instead of `PostToolUse`) | tool name | no; the reason and context go to the model |
| `PostToolBatch` | after every call of one model reply ran, before the next request | – | no; the reason and context go to the model |
| `Stop` | the agent is about to end its turn | – | yes: it keeps going (at most 3 times a turn) |
| `PreCompact` | before a compaction | `manual` / `auto` | yes: the compaction is skipped (except when the context overflowed) |
| `SessionEnd` | the session ends: exit, `/restart`, `/resume`, ACP `session/load` | `prompt_input_exit` / `clear` / `resume` / `other` | no |

`PostToolUseFailure` gets the call's output as `error` (plus `is_interrupt`).
`PostToolBatch` gets `tool_calls`, a list of `{tool_name, tool_input,
tool_use_id, tool_response, is_error}`. `PreCompact` gets `trigger` and
`custom_instructions` (the `/compact` focus); `SessionEnd` gets `reason`.

A `PreToolUse` hook that fails (crashes, times out, or exits non-zero)
**fails closed** and blocks the tool call; failures in other events are
non-blocking.

#### Handler types

- `command` runs a shell command (or, with `args`, an executable directly).
- `http` POSTs the event's JSON to `url` and reads the response body as the
  hook's JSON output (a 2xx response counts as exit code 0). Any other status,
  a connection failure or a timeout counts as a failed hook, so it blocks a
  `PreToolUse` call. `headers` adds request headers; `$VAR` and `${VAR}` in a
  header value expand only for variables listed in `allowedEnvVars` (others
  expand to nothing). Only `http://` and `https://` URLs load. A project
  `http` hook doesn't run while the sandbox has the network off.

```json
{ "type": "http", "url": "https://hooks.example.com/check", "timeout": 10,
  "headers": { "Authorization": "Bearer $HOOK_TOKEN" }, "allowedEnvVars": ["HOOK_TOKEN"] }
```

`mcp_tool`, `prompt` and `agent` handlers are skipped and listed by `/hooks`.

#### Async hooks

A hook with `"async": true` starts in the background: the agent doesn't wait
for it, and its output and exit code are ignored, so it can't block or add
context. Use it for notifications and logging. At most 16 async hooks run at
once; more are dropped.

Run `/hooks` at the prompt to list the loaded hooks, which files they came
from, and any that were skipped (e.g. unsupported events reserved for later
phases). Disable them with `--no-hooks`, or granularly via the
`disable_hooks`, `disable_project_hooks`, and `claude_user_hooks` settings.

#### Project hooks and repository trust

Project hooks (items 3 and 4 above) load only from a repository you trust.
The first interactive start in a repository that carries skills or hooks asks
`Trust this repo?`; a yes is remembered in `~/.config/nano-coder/trusted-projects`
(or `$NANO_CODER_TRUST_FILE`).

The yes covers the hooks as they were when you gave it: nano-coder stores a
hash of the project's hook entries next to the trust record (in a
`trusted-hooks/` directory beside the trust file). When the hooks differ at a
later start (a pulled commit, a branch switch or an agent edited
`.claude/settings.json` or `.claude/settings.local.json`), nano-coder asks
again and lists which hooks were added (`+`), removed (`-`) or changed (`~`):

```
The hooks of /home/me/repo changed since you trusted it:
  ~ settings.json PreToolUse[Bash]#0
Run its hooks? [y = this session only, a = always (remember this version), N = no]
```

`y` runs the hooks for this session only: nothing is stored, so the next
start or `/restart` asks again. `a` also stores the new hash, so later
sessions load these exact hooks without asking (any further change asks
again). A no (or an empty answer) runs no project hooks this session. In the
full-screen interface the question is a menu with the same three choices. Edits to other settings in those files
(permissions, env, ...) don't count as a change. A repository trusted by an
older nano-coder has no stored hash, so it is asked once more.

- With no terminal to ask (`-p`, piped stdio) project hooks of a trusted
  repository still load as before, and nano-coder reports on stderr that they
  changed since approval and which entries differ.
- `--yolo` and `--acp` trust without asking, as before: they never re-prompt
  and never warn about changed hooks.
