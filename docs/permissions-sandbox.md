---
title: "Permissions and sandbox"
description: "Allow and deny rules, the built-in guards and the OS sandbox."
order: 6
section: "Using nano-coder"
---

# Permissions and sandbox

Every tool call passes deny rules, allow rules and built-in guards, and shell commands can run in an OS sandbox. This page explains the rules and how to configure them.

## Permissions and Sandbox

nano-coder never stops to ask for approval (it runs headless in agent fleets). Every tool call
is checked before it runs instead, and a blocked call returns an error telling the model to
stop and ask the user rather than work around the block.

**Order of checks:** `deny` rules, then `allow` rules, then the built-in guards. Deny always
wins. An allow rule approves a shell command only when *every* command in it matches, so
`Bash(git *)` does not approve `git status && rm -rf /`.

**Rules** name a tool and an optional pattern:

| Rule | Matches |
|---|---|
| `Bash(rm -rf *)` | a shell command; `*` matches anything, including spaces and `/` |
| `Bash(git push:*)` | `git push` alone or with any arguments |
| `Read(~/.ssh/**)` | `read_file` paths and files `grep`/`glob` may reveal; `**` crosses directories, `*` does not |
| `Edit(**/.env)` / `Write(...)` | `write_file` and `edit_file` paths, and every path an `apply_patch` touches (relative to the working directory, or absolute) |
| `write_file`, `bash`, any tool name | every call to that tool |

**Shell commands are parsed, not pattern-matched as text.** The command line is split on `;`,
`&&`, `||`, `|`, `&`, newlines and parentheses; quotes are removed; `$(...)`, backticks and
`<(...)` are parsed as further commands. The guards and rules then see through assignments
(`FOO=1 cmd`), wrappers (`sudo`, `env`, `timeout`, `nice`, `xargs`, `nohup`, `command`, ...),
`bash -c '...'`, `eval`, `ssh host cmd`, `find -exec`, and here-documents fed to a shell. A command
that cannot be parsed, or a script computed at run time (`bash -c "$CMD"`,
`eval "$(curl ...)"`), is blocked.

The same rules apply wherever a command appears:

- **Command substitutions.** `$(...)` is allowed when every command inside it would be allowed on
  its own. Its output is an opaque value. As the program, only a quoted lookup is allowed
  (`"$(which NAME)"`, `"$(command -v NAME)"`, `"$(type -P NAME)"`, `"$(rustup which NAME)"`, as in
  `"$(rustup which rustfmt)" --check src/main.rs`); the command is then checked as `NAME`, by the
  built-in guards and your rules alike. Any other computed program is blocked.
- **Loops.** A `for`/`while`/`until`/`select` body may run any command that would be allowed at
  top level, including writes (`for f in *.d; do sed -i s/x/y/ "$f"; done`). Interpreters, `eval`,
  programs taken from a variable (`$c`) and assignments to `PATH`-like variables stay blocked inside a loop, as does a
  write redirect on the whole loop (`done > out`).
- **Redirects.** A write redirect may only land inside the working directory, its git checkout,
  `$TMPDIR` or on a pseudo-device (`/dev/null`, `/dev/stderr`, `/dev/fd/N`), judged after `~`,
  `..` and symlinks are resolved (a workspace symlink to `~/.bashrc` counts as `~/.bashrc`). A
  target computed at run time is allowed only when nano-coder can resolve all of it, apart from a
  loop variable bound to relative words (`for f in *.d`), to a place inside the working directory,
  its git checkout or `$TMPDIR`: a relative path, `$PWD/...`, `$TMPDIR/...`, `$(pwd)/...`,
  `$(git rev-parse --show-toplevel)/...`, `$(mktemp)` (also through a variable,
  `t=$(mktemp -d); ... > "$t/x"`), or `"$f.out"`. `cd` and `pushd` commands before the redirect
  are followed; when the directory can't be known (a `cd` in a subshell, after `||` or `&`, to a
  computed path, `pushd +N`, `popd`, or a relative `cd` with `CDPATH` set) a relative redirect is
  blocked. Every symlink on the path is followed, including a dangling one, and a symlink inside
  the workspace that points outside it blocks the write even if `..` climbs back. `$TMPDIR` is
  the real temp directory at check time: a command that sets, exports or unsets `TMPDIR` is blocked,
  as is any variable write whose name is computed at run time (`export ${t}DIR=...`,
  `printf -v "$n"`, `unset $v`, `declare -n r=$v`), which could rebind `TMPDIR` or `CDPATH`.
  `alias`, `enable` and `shopt` can hide a `cd`, so after them the directory is unknown, as it is
  after a function that redefines `cd`. Without the OS sandbox only redirects are confined: a
  write made by the command itself (`tee`, `cp`, `sed -i`, `>(...)`) is not checked against these roots.
  Anything else, like `> "$name"` or `> "$TMPDIR/$(date).log"`, is blocked. A loop
  variable reassigned anywhere in the command (`f=...`, `read f`) no longer counts as relative.
- **Parameter expansion.** A `$(...)` inside `${...}` (`${x:-$(cmd)}`) is checked like any other.
  An indirect `${!x}` is a value known only at run time, so it can't be the program or a redirect
  target. `${x@P}` and variables holding shell code (`x='$(cmd)'`) are blocked: arithmetic and
  prompt expansion would run that code.
- **Deny rules** match the command as it runs: `/usr/bin/git push`, `\git push`, `x=git; $x push`
  and `"$(which git)" push` all meet `Bash(git push:*)`. A command a deny rule names that has a
  word known only at run time (`git "$p" origin`) is blocked, since the rule may match it.

When something is blocked, the message names the exact sub-command (`echo hi > $name`), so the
agent can rewrite only that part.

**Built-in guards** (`builtin_rules = true`) block:

- recursive `rm` (and `mv`, `find -delete`, `chmod -R`/`chown -R`) on `/`, your home directory
  or its top-level folders, the working directory or its parents, top-level and system
  directories, and `.git`. `rm -rf *` counts as the working directory. An unset variable counts
  as empty, so `rm -rf "$DIR/"*` is blocked unless written `"${DIR:?}/"*`. Paths follow a `cd` and
  variable assignments earlier in the same command (`cd .. && rm -rf project` is blocked)
- `mkfs`, `fdisk`, `wipefs`, destructive `diskutil`, `dd of=/dev/...` and redirects to
  devices, fork bombs, `shutdown`/`reboot`
- destructive SQL (`DROP DATABASE|SCHEMA|TABLE`, `TRUNCATE`, `DELETE FROM` without `WHERE`,
  `ALTER TABLE ... DROP`, `FLUSHALL`, `dropDatabase()`) in a command that uses a database client
  (`psql`, `mysql`, `sqlite3`, `mongosh`, `redis-cli`, also via `docker exec`) or inline
  interpreter code (`python -c`), plus `dropdb`, `rails db:drop`, `prisma migrate reset`,
  `manage.py flush`
- `terraform destroy`, `pulumi destroy`, `kubectl delete namespace|--all`, `aws s3 rb`
- `git push --force` (or `+refspec`, `--all`, wildcard refspecs) to, or deleting, a protected
  branch, and `git push --mirror`

Add an allow rule for anything legitimate they block, e.g.
`allow = ["Bash(sqlite3 test.db *)"]`, or set `builtin_rules = false`.

**These checks catch mistakes, not adversaries.** A model can write a script and run it, and
nothing inspects that. The boundary is the OS sandbox, plus credentials: don't give the agent
production database URLs or broadly scoped tokens.

**Sandbox** (`--sandbox workspace`; on by default for headless runs, off interactively) runs each shell command under Seatbelt
(`sandbox-exec`) on macOS or Landlock on Linux (6.2+). Writes are limited to:

- `workspace`: the working directory, its git directories (including a worktree's shared
  one), temp directories, package-manager caches (`~/.cargo/registry`, `~/.npm`, `~/.cache`,
  `~/Library/Caches`, `~/.gradle`, `~/go/pkg/mod`, ...) and `writable` paths
- `read-only`: temp directories and `writable` paths

Temp directories are `$TMPDIR`, `/tmp`, `/var/tmp` and, on macOS, the per-user
`/var/folders/…` temp and cache directories even when `TMPDIR` points elsewhere: Apple tools
such as `sips` and the `/usr/bin/git` shim write there regardless.

`read_confine` (default `secrets`, whenever the sandbox is on) also limits reads.
`secrets` denies credentials and home secrets (`~/.ssh`, `~/.aws`, `~/.config/gh`,
`~/.netrc`, `~/.git-credentials`, `~/.config/git/credentials`, `~/.cargo/credentials`, nano-coder's own config, shell
history, browser profiles, …) plus `deny_read`. It follows credentials the environment
moves: `$GH_CONFIG_DIR`, `$XDG_CONFIG_HOME/gh`, `$XDG_CONFIG_HOME/git/credentials`, and any
`credential.helper = store --file <path>` file named in the global git config
(`$GIT_CONFIG_GLOBAL`, or `~/.gitconfig` and `$XDG_CONFIG_HOME/git/config`). The store path's `~`, `$VAR`,
`${VAR}`, `${#VAR}`, `${VAR:-default}`-style (including `:=` assignment and a leading `~` in
the default) and `${VAR%pattern}`/`${VAR#pattern}`-style references expand as git's shell would.
A pattern with quotes or backslashes, or any other `${...}` form, could name any path, so the sandbox then denies reads of `/`
(fails closed); name the store with a plain path to avoid that. A relative value of these variables is resolved against the
directory nano-coder was started in. A relocated path is denied only when it
exists when the command starts. Files pulled in through git's `[include]` and `[includeIf]`
are not followed: name a store file kept there in `deny_read`. `workspace` allows reads only of the
workspace, system and toolchain directories, caches and `readable` paths. `off` restores
the old "read everywhere" behaviour. File tools (`read_file`, `grep`, `glob`, and the
read side of `apply_patch`) are held to the same deny list. The agent process itself is
not confined: only sandboxed commands and those tools are.

On Linux, Landlock denies reads by path and can't stop a command from hard-linking a
denied file to a new name in the same writable directory. So when a denied path lies
inside a writable directory (a `deny_read` entry inside the workspace, or running from
`$HOME` or another ancestor of a default-denied path such as `~/.ssh`), sandboxed commands
are refused with an error naming the path. Move the secret out of the workspace, run from
a directory that doesn't contain it, or set `read_confine = "off"`. macOS is not affected.

Also on Linux, in `secrets` mode the ancestors of denied paths are not listable: `ls ~`,
`ls ~/.config` or `ls /etc` fail and shell globs can't enumerate those directories, though
their other children stay readable by full path.

`write_file`, `edit_file` and `apply_patch` are held to the same write directories. `network = false` blocks
outbound connections (macOS: except to localhost; Linux: all TCP, which needs Linux 6.7+).
If the sandbox is enabled but cannot be applied, commands fail instead of running
unsandboxed. When a sandboxed command fails with a permission error, the result tells the
model where it may write.

**Default mode.** The mode comes from, in order: `--sandbox`, `NANO_CODER_SANDBOX`, the
config's `[sandbox] mode`, and otherwise a default that depends on how nano-coder runs.
Headless runs (`--acp`, `-p`, piped stdin), where no one approves commands, default to
`workspace`; interactive terminal runs default to `off`. An explicit `off` at any level
restores unsandboxed behaviour. `/settings` shows the effective mode and its source
(`flag --sandbox`, `env NANO_CODER_SANDBOX`, `config`, `default-headless` or `default`).
A headless run whose sandbox can't be applied (e.g. Linux older than 6.2) exits at
startup with the opt-out spelled out rather than running unsandboxed.

**Breaking change for fleet operators:** headless workers that write outside the
workspace (other repositories, `~/.config/...`) now need `[sandbox] writable` grants or an
explicit opt-out (`--sandbox off`, `NANO_CODER_SANDBOX=off` or `[sandbox] mode = "off"`).
With the default `read_confine = "secrets"`, a headless worker also cannot read
`~/.config/gh`, `~/.ssh` or `~/.git-credentials` from a sandboxed command, so `gh` and
git-over-ssh fail when they need those files. `readable` and `writable` grants don't
override these denials, so either authenticate without reading the files (e.g. git over
HTTPS with `GH_TOKEN` in the environment) or set `read_confine = "off"`. An ssh agent
alone is not enough: ssh also reads `~/.ssh/known_hosts` and `~/.ssh/config`, which are
denied, so host-key verification fails unless you also point ssh at a known_hosts file
outside `~/.ssh` (e.g. `GIT_SSH_COMMAND='ssh -o UserKnownHostsFile=/path/known_hosts'`). The harness
process itself can still read those files.
