# Security model: shell command safety

nano-coder runs shell commands on the user's behalf. Two independent layers
guard that execution. They are **not** equivalent, and it is important to
understand which one is the actual security boundary.

## The two layers

### 1. Static command-safety guard (`src/permissions.rs`) — best-effort advisory

Before a command runs, a static analyzer parses it and blocks obvious footguns
(`rm -rf /`, tautological SQL deletes, force-pushes to protected branches,
writes that escape the workspace, and so on). It exists to catch mistakes early
and surface a clear, high-signal warning **before** anything executes.

It is **not** a containment boundary. Deciding whether an arbitrary string in a
Turing-complete shell will perform a dangerous effect reduces to the halting
problem, so a static parser over that language has an **unbounded** population of
bypass vectors. Every additional parser rule is itself fresh attack surface and
maintenance cost, and the encodings that dodge the parser are exactly the
effects the OS sandbox exists to contain. We therefore treat this layer as a
**best-effort, high-signal advisory** and do **not** try to make it complete.

The guard does fail **closed** on bounded cases it can recognise as
uninspectable: a command whose body is computed at run time and cannot be parsed
at all (e.g. `bash -c "$CMD"`). That is a genuine "cannot inspect" signal, not a
gap in an option grammar.

Shell loops are classified by **effect** rather than rejected merely because a
loop variable's values are unknown. A `for`/`select`/`while`/`until` loop may
run when every condition and body command is a known read-only utility or
builtin, the program is not computed at run time or supplied to an interpreter
or shell, and the loop has no file-writing redirection (fd duplication and safe
sinks such as `/dev/null` aside). A destructive, dynamic, interpreter-running,
or otherwise unclassified loop body still fails closed, with the error naming
the offending command. This widens the accepted syntax only for provably
read-only bodies; it does not weaken the destructive-command rules or make the
static guard a containment boundary.

#### Known, accepted static-bypass classes

These are documented limitations of static analysis, **not** bugs. They are
intentionally **out of scope** for the static guard and are contained by the OS
sandbox instead:

- Incomplete option grammars for wrapper commands — e.g. `docker`/`podman`
  run/exec flags such as `--ip`, `ssh -o ProxyCommand=…` executing a local
  command, or GNU `time -f/-o` value-taking options.
- Host-writing subcommands outside the inspected set — e.g.
  `docker cp container:/f /etc/hosts`, bind-mounting `$PWD` or `/` into a
  container.
- Payloads hidden by shell encoding — e.g. an ANSI-C-quoted fork bomb
  (`bash -c $'\x3a(){ \x3a|\x26 };\x3a'`).
- Git refspec forms the parser does not fully model — e.g. a matching refspec
  `git push --force origin :` / `+:`.
- Dynamic / run-time-computed / externally-sourced command text and dynamic
  SQL in general.

Blocking these at the static layer would either be ineffective (the same class
of encoding simply re-hides the payload) or would break ubiquitous legitimate
workflows (`docker cp`, mounting `$PWD`, build scripts, `ProxyCommand`, GNU
`time`, dynamic SQL) for only illusory safety. A static parse-miss is a missed
early warning, **not** a containment failure.

### 2. OS sandbox (`src/sandbox.rs`) — the containment boundary

The real boundary is the operating-system sandbox: **Landlock** on Linux
(ABI 3, Linux 6.2+) and **Seatbelt** (`sandbox-exec`) on macOS. It confines what
a command can actually *do* regardless of how the command is spelled:

- writes are limited to the workspace (plus temp dirs, git dirs, and explicitly
  granted `writable` paths); `read-only` mode allows writes only to temp dirs;
- reads are confined (`read_confine`): by default credentials and home secrets
  (`~/.ssh`, `~/.aws`, `~/.config/gh`, keychains, browser profiles, shell history,
  nano-coder's own config with its API keys, plus `deny_read`) are unreadable;
  `read_confine = "workspace"` allows reads only of the workspace, system and
  toolchain directories, caches and `readable` paths. Seatbelt denies the paths;
  Landlock (allow-list only) omits them from the read rules. `read_file`, `grep`
  and `glob` refuse the same paths. A denied path (and every directory above
  it) also can't be renamed, unlinked or hard-linked by a sandboxed command, so
  it can't be moved out from under the deny. **Read confinement applies only
  when the sandbox is on**: with `mode = "off"` nothing is confined. It is
  path-based, so a hard link to a secret that already exists elsewhere, outside
  the denied paths, is readable through that other name. The file tools check
  a path (with symlinks resolved) and then open it by name, so a symlink swapped
  in between the check and the open is a known race (TOCTOU); the OS sandbox,
  which checks at access time, has no such gap. The nano-coder process itself is **not**
  confined — it needs its API key — only the commands, hooks and file tools it
  runs for the model;
- `network = false` blocks outbound connections; `allow_hosts` instead limits
  them to listed hosts: the OS sandbox lets commands connect only to a
  localhost HTTP proxy run by nano-coder, which refuses every other host (see
  docs/permissions-sandbox.md). Known gaps: on Linux, Landlock does not cover
  UDP (DNS to a resolver can carry data out) and its connect rule is
  port-scoped, so any host listening on the proxy's port number is reachable;
  on every platform the rules cover IP traffic only, not Unix-domain sockets
  (a local daemon reached through one can connect on a command's behalf);
  and an allowed host (e.g. github.com) can still receive what a command sends;
- it **fails closed**: if the sandbox is enabled but cannot be applied, the
  command does not run.

Because the sandbox mediates effects, not syntax, the encoded fork bomb, the
`docker cp` write escape, and the `$PWD`-mount escape above are all contained by
it even though the static guard cannot see through them.

## Posture and recommendation

The OS sandbox defaults to **`workspace` for headless runs** (`--acp`, `-p`,
piped stdin), where nobody approves commands, and stays **off by default for
interactive terminal runs**. Explicit settings (`--sandbox`,
`NANO_CODER_SANDBOX`, `[sandbox] mode`) always win, including an explicit `off`.
If a headless run's sandbox cannot be applied, nano-coder exits at startup
rather than running unsandboxed. Running with the sandbox off is a
**documented, user-accepted best-effort posture**: only the advisory static
guard is active, with the known limitations above. The effective mode and its
source are printed to stderr in ACP mode and shown in `/settings`.

**For untrusted or prompt-injectable model use, enable the sandbox**
(`workspace` or `read-only` mode, and `network = false` or an `allow_hosts`
list where possible). That is
the recommended posture and the layer you should rely on for containment. The
static guard remains a helpful early-warning footgun filter on top of it, not a
substitute for it.

## Invariants under test

`src/sandbox.rs` and `src/permissions.rs` carry defect-**class** tests that pin
the boundary rather than the parser's completeness:

- a command the static guard cannot see through (an encoded write escaping the
  workspace) is still contained by the OS sandbox (write-root boundary);
- with the sandbox on, a sandboxed command cannot read a denied path by its
  name or rename/link it to another name, and the generated Seatbelt rules and
  Landlock read roots never cover a denied path (read boundary; a hard link
  made before the run, outside the denied paths, is not covered);
- uninspectable / run-time-computed input still fails closed in the static guard.
