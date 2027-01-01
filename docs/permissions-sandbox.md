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
`eval "$(curl ...)"`), is blocked; for an unterminated quote the message gives the line and column
where it opens. Any other here-document body is text: quotes in it mean nothing, and only the
`$(...)` and backtick commands of an unquoted one (`<<EOF`, not `<<'EOF'`) are checked. A variable that an
expansion assigns (`${d:=/}`), there or in a word, has no known value afterwards, so `rm -rf "$d"` is
blocked.

**Loops** (`for`, `while`, `until`, `select`): every command in a loop's body, condition and
header substitutions is checked like a top-level command, against your deny and allow rules and
the built-in destructive guards. A loop variable is an unknown value, treated like a top-level
`$VAR` argument, so `for d in *; do rm -rf "$d"; done` is blocked wherever `rm -rf "$D"` is. A
literal word list (`for d in a b c`, no globs or substitutions) is unrolled and each command is
checked with its real value. An allow rule can't cover a loop command whose words depend on a
run-time value: such a line still faces the built-in guards; this holds for a loop inside
`bash -c '...'` or `eval '...'` too. A deny rule blocks a loop command whose run-time words it could
match: `Bash(git push *)` blocks `for d in *; do git push "$d"; done` but not
`for f in *.log; do cat "$f"; done`, since no value turns `cat` into `git push`. File-writing
options (`sort -o`, `file -C`) are judged as they are at top level. A program computed at run time
(`$c` in command position or after any wrapper such as `env "$c"`, `eval "$CMD"`,
`bash -c "$CMD"`), a builtin that assigns a variable named at run time (`read "$v"`,
`printf -v "$v"`, `export "$v=1"`, `unset "$v"`), or an assignment to `PATH`, `LD_PRELOAD` and
similar is still blocked. Inside a loop, variables may be bound only by plain `NAME=value`
assignments, the loop variable, and `read`, `mapfile` or `readarray` with literal destination
names: `declare`, `typeset`, `local`, `readonly` or `export` with any option, `let`, `printf -v`,
`getopts`, `unset` and `eval` of run-time text are blocked. When a loop runs any builtin that can
bind a variable (or a nested script), every variable on that line counts as unknown to the
destructive-command guard, so `d=./build; while read x; do :; done < f; rm -rf "$d"` is blocked.
Every command found in a loop counts, unrolled or not, in its header
substitutions and in nested scripts it runs.

**Redirects.** With the OS write sandbox on, a redirect (in a loop or not) is never refused for
the shape of its target: the sandbox confines it. Only a redirect to a device (`/dev/sda`, ...)
stays blocked. Without the sandbox:

- A redirect or `dd of=` target holding a variable or `$(...)` whose value nano-coder can't
  determine (`F=$(mktemp); cat > "$F"` included) is blocked: use a literal path, or turn the
  sandbox on. A variable inherited from nano-coder's environment (`$TMPDIR`) counts as known,
  unless the line runs a builtin that can bind a variable without a plain assignment (`read`,
  `printf -v`, `export`, `eval`, ...).
- A write redirect inside a loop, or on the whole loop (`done > out`), is otherwise allowed only
  when its target is a literal absolute path that, with every symlink followed, lands inside the
  working directory or the temp dir: `for f in *.log; do cat "$f" >> /path/to/project/all.log; done`.
  Every other command on that line must then be one of `echo`, `printf`, `cat`, `true`, `false`,
  `test`, `[`, `[[`, `read`, `:` or `seq` (by its literal name), because any other program could
  create or replace a symlink before the write. Any other target is blocked: a relative path, a
  loop variable (`"$f.out"`), `~`, a glob or brace pattern, or a command substitution. The target
  is judged on its path alone only when the line has none of these: `cd`, `pushd` or `popd` in
  any form; an assignment, `export` or other write of `HOME`, `CDPATH`, `OLDPWD` or `PWD`;
  `eval`, `source` or `.`; a subshell, `$(...)` or backtick substitution, or a function
  definition. With any of them the guard asks instead. A loop with a write redirect inside a
  nested script (`bash -c '...'`) faces the same rules (with the sandbox on, it is allowed).

**Every block message says how to proceed.** It names the offending fragment and gives the
rewrite for its rule, then asks the model not to work around the block and to ask you instead:

| Blocked because | The message suggests |
|---|---|
| `$(cmd)` used where its value can't be checked | run `cmd` first in its own call, then pass the literal value |
| `$VAR` in command position | use the literal path of the program |
| a loop command the guard can't check (a computed program, a loop variable in a destructive argument) | write the loop out as explicit commands chained with `;` |
| a redirect to a computed or relative path (sandbox off) | redirect to an absolute literal path under the workspace or the temp dir, or turn the sandbox on |
| a deny rule | nothing to rewrite: the rule forbids it |
| a destructive command (`mkfs`, `rm -rf /`, ...) | nothing to rewrite: nano-coder never runs it on its own |

The two rules agents trip over most are also stated up front, in the `bash` tool's description:
write program paths literally, and don't pipe or redirect a script into `bash`/`sh`. The text is
left out when `builtin_rules = false`.

**Without the sandbox, write confinement is best effort.** The loop redirect rule above checks the
redirect target, not what the other commands on the line resolve to. Two gaps remain when the
sandbox is off:

- *Command lookup*: external commands among the allowed names, such as `cat` and `seq`, are
  looked up on the inherited `PATH`, so a script placed earlier on `PATH` (for example a
  writable `./bin`) can run in their place and write anywhere. Shell builtins and syntax
  (`echo`, `printf`, `test`, `[`, `[[`, `read`, `:`) are not affected.
- *Symlinks and timing*: the loop rule rejects a line that also runs `ln`, and rejects writes
  through a link that already escapes the workspace, even one made by an earlier tool call.
  Ordinary writes outside a loop (`cmd > file`, `tee`, `cp`) get no such confinement. And every
  check runs before the command starts, so it cannot stop a link or file created after
  validation (by a background process, or a program the command runs) from redirecting a
  later write.

Only the OS sandbox enforces write limits against these. Keep it on (`--sandbox workspace`)
whenever confinement matters.

**Built-in guards** (`builtin_rules = true`) block:

- recursive `rm` (and `mv`, `find -delete`, `chmod -R`/`chown -R`) on `/`, your home directory
  or its top-level folders, the working directory or its parents, top-level and system
  directories, and `.git`. `rm -rf *` counts as the working directory. An unset variable counts
  as empty, so `rm -rf "$DIR/"*` is blocked unless written `"${DIR:?}/"*`. Paths follow a `cd` and
  variable assignments earlier in the same command (`cd .. && rm -rf project` is blocked). After a
  `cd` to a directory nano-coder can't determine (`cd "$UNSET"`, `cd "$(cmd)"`, `cd -`, `popd`, or
  one that doesn't exist yet), a relative path or any path using `$PWD` is blocked, as is one using a
  variable set from `$PWD` there (`d=$PWD; e=$d`): use a literal absolute path. Assigning `PWD`
  yourself doesn't make it known again. In a loop, this also covers what a later round would do. An
  expansion that doesn't name the variable it reads (`${!r}`, `${r@P}`, or `$r` after `declare -n r`)
  may read any, so a path using one there is blocked too. If the options or names of a declaration are
  themselves computed (`declare "$flags" r=d`, `export "$v=$PWD"`), it may make any variable such a
  reference, or set any from `$PWD`: a path using any variable there is then blocked.
  Two checks run, and either can block. The first reads the line simply: a variable assigned once
  has that value, one assigned again (even to the same value) is unknown, and quotes don't end a
  variable's name (`"$d"etc` reads as `$detc`). So `d=a; d=b; rm -rf "$d/.."` is blocked and,
  without the sandbox, so are `d=a; d=b; echo y > "$d"` and `d=x; echo y > "$d"out`. Write
  `"${d}out"`, or use a second variable name.
  The second check looks at every literal value the command gives a variable, in a branch or a child
  shell (`bash -c 'd=x'`) too, whichever comes last: both `d=x; d=/; rm -rf "$d"` and
  `d=/; d=x; rm -rf "$d"` are blocked, as is `d=/; rm -rf "$d"etc`.
  An assignment that may not reach the rest of the line (`coproc d=x`, or one after `time`) only adds
  a value: what is blocked without it stays blocked.
  An array gives its variable its first element, or the one at subscript 0: `d=x; d=(/etc); rm -rf "$d"`
  and `d=x; d[ 0 ]=/etc; rm -rf "$d"` are blocked. That element may also be missing or empty, so
  `d=(build); rm -rf "$d"/etc` is blocked too. Uses of an array's elements (`"${d[@]}"`,
  `"${d[0]}"`) are not checked against the values it holds.
  Without quotes, a value is also split into words and its wildcards count: `d=./*; rm -rf $d` and
  `d="build /"; rm -rf $d` are blocked, `rm -rf "$d"` is not. The value is split at spaces and at
  each value the command gives `IFS`; if `IFS` is computed or read, an unquoted variable is refused
  unless its value is an ordinary path (letters, digits, `._-/~` and wildcards). Restoring a saved
  `IFS` (`OLDIFS=$IFS; ...; IFS=$OLDIFS`) is fine, and an `IFS` set only for a `read`
  (`IFS=, read -r a b`) doesn't count.
  A value computed at run time (`d=$(mktemp -d)`) is not checked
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

Toolchains whose caches live elsewhere under `$HOME` are pointed into a writable per-run
directory, `$TMPDIR/nano-toolcache-<uid>` (created 0700, and not used unless it is a real directory you own), instead: a sandboxed command gets `NUGET_PACKAGES`,
`NUGET_HTTP_CACHE_PATH`, `UV_CACHE_DIR`, `GOOSE_HOME` and `DOTNET_CLI_HOME` set there,
`UV_PYTHON_DOWNLOADS=never` so uv uses the host Python, and `DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1`
and `DOTNET_NOLOGO=1` so dotnet doesn't fail writing `~/.dotnet`. A variable you already set is kept.
Global tools already installed under `~/.dotnet/tools` still run from `PATH`, while a
`dotnet tool install -g` inside the sandbox lands in the per-run directory.

NuGet looks for its user files below `DOTNET_CLI_HOME` too. So that restores (`dotnet build`,
`dotnet tool restore`) keep your private feeds, source restrictions and package source mapping,
the sandboxed command first links each entry of your `~/.nuget` (`NuGet`, `plugins`, …) into
`.nuget` in the relocated home, skipping any path where something already exists. This happens
when `~/.nuget/NuGet` holds a `NuGet.Config` or a `config` directory of additional user-wide
configs. If there is only a `config` directory, it and the entries next to it are linked one by
one instead of `NuGet` itself, so dotnet can still write its default `NuGet.Config` in the
relocated home. Each of these layouts (no config,
`config` only, `NuGet.Config`) has its own relocated home, so a config you add or remove applies
from the next command and never disturbs one that is running; tools installed with
`dotnet tool install -g` inside the sandbox stay with the layout they were installed under.
`NuGet` is linked by name, so it is linked even when the sandbox can't list `~/.nuget`. Linking the entries keeps config
paths that leave the config's own directory, such as `../offline-packages`, pointing where they did. The
relocated home has its own subdirectory per `HOME`, so sessions run with a different `HOME`
never see each other's config. The config is never copied, and the links grant no access:
changing the config (`dotnet nuget add source`) is still denied, and where the sandbox denies
reading it (`read_confine = "workspace"`, or a `deny_read` entry), dotnet fails with an access
error rather than using the public feed. Allow it with `readable = ["~/.nuget"]` in `workspace`
mode, or set `DOTNET_CLI_HOME` yourself to a directory the sandbox can write.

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

To add read-deny paths for one run without editing the config (for example a supervisor
hiding its own secret files from an unattended job), list them in
`NANO_CODER_SANDBOX_DENY_READ` (separated like `PATH`: `:`, or `;` on Windows) or pass
`--deny-read PATH` (repeatable). These add to `deny_read`, never replace it, and are
enforced the same way for file tools and sandboxed commands.

On Linux, Landlock denies reads by path and can't stop a command from hard-linking a
denied file to a new name in the same writable directory. So when a denied path lies
inside a writable directory (a `deny_read` entry inside the workspace, or running from
`$HOME` or another ancestor of a default-denied path such as `~/.ssh`), sandboxed commands
are refused with an error naming the path. Move the secret out of the workspace, run from
a directory that doesn't contain it, or set `read_confine = "off"`. macOS is not affected.

Also on Linux, in `secrets` mode the ancestors of denied paths are not listable: `ls ~`,
`ls ~/.config` or `ls /etc` fail and shell globs can't enumerate those directories, though
their other children stay readable by full path.

**Network.** By default sandboxed commands can connect anywhere; `network = false` blocks
outbound connections (on macOS except to localhost; on Linux all TCP, which needs Landlock
ABI 4, Linux 6.7+). Most jobs need GitHub and package registries, so `allow_hosts` sets a
per-host allowlist instead:

```toml
[sandbox]
allow_hosts = ["@default", "example.com", "*.internal.example.com", "registry.example.com:8443"]
```

nano-coder then starts an HTTP proxy on `127.0.0.1` (an ephemeral port) and the OS sandbox
lets commands connect only to that port (Seatbelt: `localhost:<port>`; Landlock: TCP connect to
that port only, Linux 6.7+). Commands get `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` (and their
lowercase forms), npm's proxy settings and git's `http.proxy` pointing at it, and an empty
`NO_PROXY`. The proxy URL carries a random per-session secret (`http://nano:<secret>@127.0.0.1:<port>`)
that clients send as `Proxy-Authorization`; a client without it, such as a command in another
nano-coder session's sandbox, gets `407` (with a `Basic` challenge), so it can't use this session's allow list. The secret is
masked like other known secrets if a command prints it. The proxy accepts `CONNECT host:port` tunnels (HTTPS, git, `gh`) and refuses
any host not in the list with `403` and a message saying how to allow it. Plain-HTTP requests
(`http://` URLs) are refused with `501`: use HTTPS. The bash tool adds a note naming the hosts
the proxy blocked while the command ran, so the model knows what happened; the proxy can't tell
which process asked, so the note can include a background process's or hook's refusals. `curl`, `git`, `gh`, `npm`, `cargo`, `dub`, `go` and `pip` all honour these
variables; a tool that ignores proxy variables gets no network at all.

Entries:

- `example.com` matches that host; `*.example.com` its subdomains (not `example.com` itself);
  `*` any host.
- Without a port an entry allows ports 80 and 443; `host:8443` that port; `host:*` any port.
- IP addresses (`192.0.2.10`, `[2001:db8::1]`) match only an exact entry; no wildcard,
  not even `*`, matches an IP.
- Names are case-insensitive, and international names match in either their Unicode or
  `xn--` (punycode) spelling.
- `@default` stands for GitHub (`github.com`, `*.github.com`, `*.githubusercontent.com`,
  `ghcr.io`) and the common package registries (npm, yarn, crates.io, the Go module proxy,
  code.dlang.org, PyPI, Maven Central, Gradle, RubyGems, NuGet).
- `allow_hosts = []` blocks the network like `network = false`. When `allow_hosts` is set it
  replaces `network`; unset, `network` decides as before.

SSH can't go through an HTTP proxy, so git is told to fetch and push GitHub SSH remotes
(`git@github.com:` and `ssh://git@github.com/`) over HTTPS instead
(`url.https://github.com/.insteadOf`); pushing then uses HTTPS credentials. SSH to other hosts
is blocked.

Limits: the proxy resolves names itself, so commands need no DNS; but on Linux Landlock covers
only TCP, so UDP (including DNS queries to a resolver) is not blocked and could carry data out.
Landlock's connect rule is port-scoped, not address-scoped: a command can also reach a service
on any other host listening on the proxy's port number. A host in the list can still receive
whatever a command sends it (for example a gist or a fork on github.com). If the proxy can't
start, sandboxed commands get no network (fail closed) and nano-coder prints a note.
The proxy port is chosen at each start, so a background process that outlives nano-coder
(`/relaunch`, or started with `keep: true`) keeps the old port in its environment and sandbox
rules and loses network access once the old proxy is gone: restart it to regain access. An
unreachable upstream is given up on after 15 seconds of connecting (`502`); a slow DNS answer
is bounded only by the system resolver's own timeout.
The OS rules cover IP (TCP) connections only: Unix-domain sockets (for example a local Docker
or SSH agent socket) stay reachable as with `network = false`, so a local daemon reachable that
way can make connections the proxy never sees.

**Signal isolation** (Linux 6.12+, Landlock ABI 6): a sandboxed command can signal only
processes inside its own sandbox, its children and their process trees, so a test that kills
its own child keeps working, but `kill` on any other process of your user (your shell, the
nano-coder session, `systemd --user`) fails with "Operation not permitted". The same scope
stops sandboxed commands from connecting to abstract Unix sockets (names starting with
`@`, such as an X11 display's or some D-Bus sessions') created outside the sandbox;
filesystem-path Unix sockets and TCP are unaffected. Build tools such as cargo, npm and
gradle don't need either. On older kernels the sandbox runs as before, without signal
isolation, and nano-coder prints once at startup:

```
nano-coder: note: signal isolation unavailable: Landlock ABI 5 < 6 (needs Linux 6.12+), ...
```

On macOS the Seatbelt sandbox does not restrict signals.

**POSIX semaphores and shared memory** (`sem_open`, `shm_open`: Python `multiprocessing`
locks and queues, `gnatprove`'s `why3server`) live in `/dev/shm`. That directory is shared with
the whole host, so the sandbox never grants it. Instead, on Linux each sandboxed command gets a
private, writable `/dev/shm`: a fresh tmpfs (at most `shm_size` bytes, default 1 GiB) in its own
user and mount namespace, seen only by that command and its children and removed when its last
process exits, so leaked semaphores are cleaned up too. Your uid and gid are mapped to
themselves, so file ownership is unchanged. If that setup fails for one command after the
startup check passed (for example `user.max_user_namespaces` is reached while many commands
run in parallel, or writing `uid_map` fails), the command is not run rather than run in a
half-set-up namespace: it exits with status 126 and a message naming the cause and the
opt-out, `shm_size = 0` under `[sandbox]`. That only skips the private mount: commands then
see the host's `/dev/shm` under the usual sandbox rules (no write access; reads follow your
read confinement), and startup skips the private `/dev/shm` probe and its note.

The refusal looks like this (the cause varies):

```
sandbox: command not run (exit 126): private /dev/shm unavailable for this command although the startup check passed: unshare: No space left on device. Cause: a namespace limit is reached (...)
```

To recover, by cause:

- **A namespace limit is reached** (`unshare: No space left on device`): too many namespaces
  exist at once, usually from many parallel commands. Retry once fewer commands run, or raise
  the limits: check them with `sysctl user.max_user_namespaces user.max_mnt_namespaces` and
  raise them, for example `sudo sysctl -w user.max_user_namespaces=65536` (persist it in a file
  under `/etc/sysctl.d/`).
- **Creating the user and mount namespaces failed** (`unshare: Operation not permitted`): user
  namespaces became unavailable after startup, for example a sysctl or AppArmor policy changed,
  or nano-coder runs inside a container or namespace that forbids nesting them. Restart
  nano-coder so the startup check sees the new state (commands then run without a private
  `/dev/shm`, as described below), or apply the AppArmor fix below.
- **Mapping the user namespace IDs failed** (`uid_map`, `gid_map` or `setgroups`): a security
  policy blocks writing the ID maps. Apply the AppArmor fix below or set `shm_size = 0`.
- **Making the mount namespace private or mounting the tmpfs failed** (`mount: …`): mounts in
  the namespace are blocked (for example by a seccomp or LSM policy), or `/dev/shm` is missing.
  Set `shm_size = 0`.

In every case `shm_size = 0` under `[sandbox]` is the opt-out that always works; restart
nano-coder after changing the config. The refusal never runs the command unsandboxed.

Inside the namespace, files owned by other users show as owned by 65534 (`nobody`), and your
supplementary groups show as `nogroup`, because only your own uid and gid are mapped. This is
display only: the kernel still checks access with your real IDs, so what you can read and
write is unchanged (verified on Ubuntu 24.04 with an AppArmor `userns` profile). On macOS semaphores aren't files and the Seatbelt
profile already allows them.

This needs unprivileged user namespaces. Ubuntu 23.10 and later (including GitHub's Ubuntu
24.04 runners) restrict them through AppArmor (`kernel.apparmor_restrict_unprivileged_userns = 1`).
There, commands keep the plain sandbox (`/dev/shm` stays denied, so `sem_open` fails with
"Permission denied"; commands never run unsandboxed) and nano-coder prints once at startup:

```
nano-coder: note: private /dev/shm unavailable: user namespaces restricted (e.g. by AppArmor, ...)
```

To fix it, give the nano-coder binary the `userns` permission with an AppArmor profile, for
example `/etc/apparmor.d/nano-coder`:

```
abi <abi/4.0>,
include <tunables/global>

profile nano-coder /usr/local/bin/nano-coder flags=(unconfined) {
  userns,
}
```

Use the path of the native binary. For `~/.local/bin/nano-coder` write the full
`/home/<you>/.local/bin/nano-coder`; for Homebrew it is
`/home/linuxbrew/.linuxbrew/bin/nano-coder` (follow symlinks with `readlink -f`). For an npm
install (`@nanobpm/nano-coder`), `command -v nano-coder` may point at a JS launcher that runs
a separate native binary from the platform package (when the launcher could not replace
itself, e.g. a read-only global prefix). Profile that native binary, which you find with
`ls "$(npm prefix -g)"/lib/node_modules/@nanobpm/nano-coder*/bin/nano-coder` (pick the
`@nanobpm/nano-coder-linux-<arch>` one, possibly nested under
`@nanobpm/nano-coder/node_modules/`). List several paths as
`profile nano-coder /{path1,path2} ...`. Then load it with
`sudo apparmor_parser -r /etc/apparmor.d/nano-coder`. An allow rule does not help here:
allowed commands still run under the sandbox. If you can't add the profile, turn the
sandbox off for that session (`--sandbox off`, `NANO_CODER_SANDBOX=off` or
`[sandbox] mode = "off"`) or run the command outside nano-coder.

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

### macOS limits

Sandboxed commands on macOS can't run setuid or setgid programs (`ps`, `sudo`, `top`,
`login`, …). macOS refuses to exec them inside `sandbox-exec` whatever the profile says,
even `(allow default)`, so there is no setting for it. The command fails with
`execvp() of '/bin/ps' failed: Operation not permitted` (or `spawn ps EPERM` from Node).
Non-setuid programs (`id`, `sysctl`) and `kill` work. When a failed bash result shows this
for a setuid program, nano-coder adds a line saying so (`note: macOS sandbox can't run
setuid programs (/bin/ps); …`), so the agent doesn't debug its own code; `nano-coder stats
reminders` counts it as `setuid_blocked`, and `[reminders] setuid_blocked = false` turns
it off. Linux is unaffected: its `ps` isn't setuid and reads `/proc`.

Tools that need process information should read it without `ps`, e.g. with
`proc_pidinfo` or `sysctl kern.proc.pid.<pid>`, or run outside the sandbox. For a trusted
interactive session you can turn the sandbox off (`--sandbox off` or
`NANO_CODER_SANDBOX=off`), at the cost of all its write and read limits: commands can then
write anywhere and read your credentials.

## Secrets

Anything a tool prints is sent to the model provider and written to the session log, which
lives for months, can be read by other sessions and is copied by a fork. So nano-coder masks
likely secrets in every tool result (bash, read_file, grep, web_fetch, sub-agent reports and
every other tool), interactive and over ACP, before the model, the screen and the session log
see it. Each masked value becomes `[redacted:<kind>]`. The same masking applies to what the
agent writes to stores that outlive the turn: plan items, memories and `session_send`
messages. It does not depend on the sandbox, and it works on remote output (`ssh host cat
config.json`) too.

Masking is best-effort, not a guarantee: it recognises common formats and token shapes, so
a secret in an unusual layout (for example split across lines or encoded) can get through.
Don't rely on it to keep a secret out of a session; report a gap as an
[issue](https://github.com/nanobpm/nano-coder/issues).

Where a long output is cut, the kept tail starts after any orphaned value: indented block
lines (diff `+`/`-` lines included), and an unindented TOML multi-line string or PEM key body
whose opening line was cut off, are dropped (the full output stays in the spill file). A JSON
string value whose key was cut off is masked as `[redacted:truncated_value]`, also behind a
bare `grep` line number (`20:`) or diff-marked blank lines. Where a tail or page starts inside
an unindented TOML multi-line string (up to its first closing triple quote) or a PEM private
key body (up to its `-----END … PRIVATE KEY-----` line), the body's lines are masked too. A
sub-agent's reply is masked before its own session log stores it, not only in the report the
parent gets. An unquoted
value containing `(` is treated as code only when it reads as a call (`os.getenv("X")`);
other values with `(` are masked like any other.

Three detectors find secrets:

| Detector | Masks | Example |
|---|---|---|
| `key_name` | the value of a key that names a secret, whatever the value looks like: `token`, `secret`, `password`/`passwd`/`pwd`, `api_key`/`apiKey`, `auth`/`authorization`, `credential(s)`, `private_key`, `client_secret`, `access_key`, `session_key`, and UPPER_CASE names ending in `_KEY`. In JSON (nested or minified), YAML (including `key: |` block scalars, whose indented lines are masked; a `read_file` page or a `grep` hit that starts inside such a block shows the block's key line first, so its lines are masked too; likewise a JSON value on the line after its `"token":` key, and `grep` shows the line that closes such a block), `.env`/INI/TOML (including inline tables, `db = { password = "…" }`)/shell (`export X=…`, `X=… cmd` for a common program such as `gh` or `git`, `--password=…`; a shell, `.env` or flag value is masked whatever it looks like, unless it is a `$VAR`/`${…}` reference or a call), HTTP headers (`Authorization: Bearer …`, `Cookie:`) and URLs (`https://user:pass@host`) | `"token": "[redacted:token]"` |
| `known_value` | the exact values of secret-named environment variables in nano-coder's environment and of the provider keys nano-coder uses (`api_key`, `api_key_env`, and keys from `api_key_command`, including those of a provider switched to later or used only by a sub-agent), the `[web]` search key (`api_key`, `api_key_env`, or `api_key_command` once it resolves on the first search), the secret values in credential files (see below), and every value `key_name` or `token_shape` masked earlier in the session; and their base64 and URL-encoded forms; values shorter than 8 characters are skipped | `[redacted:GITHUB_TOKEN]` |
| `token_shape` | credentials with a recognisable shape: GitHub (`ghp_…`, `github_pat_…`), GitLab, AWS key ids, Slack, Stripe, `sk-…` API keys, Google API keys, JWTs and PEM private-key blocks (the same patterns the memory guard refuses) | `[redacted:github_token]` |

To keep false positives low, ordinary values are left alone: values shorter than 6 characters,
`null`, booleans, numbers and versions (`^4.0.0`), placeholders (`<token>`, `changeme`,
`xxxx`), references (`$VAR`, `${VAR}`, `${{ secrets.X }}`), and, when unquoted, structures and
code expressions (`os.getenv("X")`, `self.token`); a quoted string such as `"!Secret.99"` is a
literal and is masked. Keys that name something *about* a secret are left alone too
(`token_url`, `password_file`, `max_tokens`, `SSH_AUTH_SOCK`). Typical `package.json`,
`Cargo.toml`, docker-compose, GitHub Actions and kubeconfig files read unchanged.

### Known values from credential files

A command that reshapes a secret, such as
`jq -r '.env.USER + ":" + .env.PASSWORD' config.json`, strips its key name and its shape. To
catch it anyway, nano-coder itself (outside the sandbox, without putting anything in context)
reads these files at startup and adds the secret values in them to the known values:

- the credential stores hidden by `read_confine = "secrets"` that it can parse:
  `~/.config/gh/hosts.yml`, `~/.netrc`, `~/.git-credentials`, `~/.config/git/credentials`,
  `~/.aws/credentials`, `~/.docker/config.json` (including the user and password in each
  `auths` entry), `~/.pypirc` and `~/.cargo/credentials(.toml)`;
- the files listed in `[sandbox] deny_read`;
- c8ctl and d8ctl profiles (`profiles.json`) and the `c8ctl-nano` `config.json`, under
  `~/.config` or `~/Library/Application Support`;
- the `.env*` files in the workspace root;
- the files listed in `[secrets] files`.

JSON is parsed as JSON; other files line by line as YAML, TOML, INI, `.env` or `netrc`. The
values under secret-named keys (the `key_name` rules, plus `mask_keys`) and URL passwords are
taken; where a scope holds a username and a password (`user`/`password`,
`X_USERNAME`/`X_PASSWORD`, `clientId`/`clientSecret`), `user:pass` is added too, so its Basic
auth (base64) form is masked as well. They are reported as `[redacted:file:<file name>]`.
Unreadable or unparseable files are skipped silently; a file larger than 1 MiB is skipped,
and at most 512 values (256 KiB) are taken from all the files together. Double-quoted values
have their escapes decoded (`"a\"b"` is `a"b`), and a URL's user and password are taken
decoded too. nano-coder checks the files' size and modification time before masking each tool
result (in sub-agents and before `web_fetch` pages a document as well) and re-reads one that
changed.

A value that `key_name` or `token_shape` masks is remembered for the rest of the session (in
memory only, up to 64 KiB, never written to the log, passed to sub-agents and back from them),
including values masked across lines (YAML block scalars, TOML multi-line strings, split JSON,
PEM key lines) and the decoded form of an escaped literal, so a later bare
copy of it (after `cut`, `jq` or string concatenation) is masked as `[redacted:seen:secret]`.

With `[secrets] fragments = true`, each half of a known value of 24 or more characters is
masked too, to catch a value split by a cut. It is off by default because the halves are
shorter and so more likely to match ordinary text.

When long output is cut to fit the output limit, the cut lands on a line break, or in output
without one (minified JSON) on a `,`, `;`, `{`, `[` or space; a fragment with neither is
dropped (the full output is still in the spill file), so a cut never leaves part of a credential
without the key that marks it.

When a result was masked, the model is told so it doesn't keep trying to read the values:

```
[nano-coder: 2 values redacted from this output as likely secrets (password, token). This is deliberate: don't try to read them another way. If one is not a secret, the user can list it in [secrets] allow.]
```

The session log records each masked value's detector and kind on the tool result
(`"redactions": ["key_name/token"]`), never the value. `nano-coder stats reminders` ends
with a `secrets` section counting masked values by detector and by tool (a bash call by the
program it ran, e.g. `bash: ssh`); `--json` has them under `secrets`.

Configure it under `[secrets]`:

```toml
[secrets]
mask = true                       # default; false turns masking off
mask_keys = ["webhook_sig"]       # more key names whose values are secrets
allow = ["public-demo-token-1"]   # known-safe values never masked
files = ["~/.config/myapp/creds.json"]  # more credential files whose values are masked
fragments = false                 # default; true also masks halves of long known values
```

When bash output is too long and spilled to a file, the spill file is masked too, so the full
output is not left on disk with the secrets in it.

Masking is a safety net, not a guarantee: a secret with no telling key name, shape or known
value still gets through. Avoid printing secrets in the first place. Known limits, tracked in
https://github.com/nanobpm/nano-coder/issues/476:

- a JSON string value whose key was cut off by the output limit or a page boundary;
- an unquoted value containing `(`, which is taken for a code expression and left alone;
- blank `+`/`-` diff lines inside a block body at the start of a cut tail;
- a YAML plain scalar that starts on the key's line and continues on indented lines
  (`password: first` then `  second`): only the first line is masked;
- unindented TOML multi-line string or PEM bodies whose opening line was cut off, or that a
  paged or filtered read starts inside;
- a known secret value that itself spans lines, split by bash's head/tail cut of long output
  (the spill file is still masked in full).

### Using secrets without seeing them

Masking cleans up after a secret reaches tool output. When the agent **needs** a credential
to do its job (call an API, log in, rotate a key), give it the secret by name instead, so
its value never enters the context. Declare each one in your user config (a project can't
declare secrets):

```toml
[secrets.nwf_gateway]
command = "ssh agents-vm cat ~/.config/nano-gateway/basic-auth.password"  # or file = "…", or env = "…"
allow = ["curl *agents-vm*", "d8ctl *"]   # command globs that may receive it (optional)
purpose = "the nwf gateway's basic-auth password"  # shown to the agent (optional)
```

Each `[secrets.<name>]` table has exactly one source:

- `command`: nano-coder runs it with `bash -c` itself, outside the sandbox and the agent's
  bash, and takes its stdout (stderr is discarded; it must finish within 30 s, and
  cancelling the turn stops it; any process it starts is killed when it ends);
- `file`: the file's contents. The path must be absolute or start with `~/`. It is added to `[sandbox] deny_read`, so with
  `read_confine` on, `read_file`, the search tools and sandboxed commands (`cat`) can't read it;
- `env`: a variable of nano-coder's environment. It is removed from the environment of every
  `bash` command, so a command gets it only as `SECRET_<NAME>`, through `allow`.

One trailing newline is dropped; a value may be at most 64 KiB.

The `bash` tool description lists the declared names and purposes (never values), and
`bash` gains a `secrets` argument. A call such as
`{"command": "curl -u me:\"$SECRET_NWF_GATEWAY\" https://agents-vm/…", "secrets": ["nwf_gateway"]}`
gets the value as `SECRET_NWF_GATEWAY` (`SECRET_` and the name in upper case) in that
command's environment only; the agent's other commands never see it. The secret is resolved
on every use and isn't cached by the tool. Its value becomes a known value of the masker for
the rest of the session, so if the command prints it, it shows as
`[redacted:declared:nwf_gateway]` in the result, the screen and the session log (values
shorter than 8 characters can't be masked, and with `[secrets] mask = false` nothing is).
The command's output is masked before `max_output_length` cuts it, so a cut can't leave part
of a value. A session keeps at most 1 MiB of distinct declared values; past that a call naming
a secret with a new value (a rotating credential) fails until nano-coder restarts. The
result names its secrets (`secrets_used`) only when its command started.

- When `allow` is set, the whole command line must match one of its globs (`*` matches
  anything, including spaces); any other command naming the secret is refused before it
  runs. `allow` is a guard against mistakes, not a sandbox: `d8ctl *` also matches
  `d8ctl x; env`.
- An unknown name is refused with the list of declared ones.
- When a secret can't be resolved (the command fails or times out, the file or variable is
  missing), the call fails with the secret's name and the failing step, never the value or
  the source's output.

The session log records the names a call used on its tool result
(`"secrets_used": ["nwf_gateway"]`), and how many masked values on it were a declared
secret's (`"declared_secret_masked": 1`): each one is a leak this feature should have
prevented, so stats count them apart from other masker hits.

Headless and ACP workers read the same config. Passing secrets this way from the nwf plugin
(jwulf/c8ctl-plugin-nano), so workers stop needing credentials in prompts or readable files,
is a follow-up there.
