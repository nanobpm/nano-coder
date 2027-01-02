/// OS sandbox for shell commands: Seatbelt (`sandbox-exec`) on macOS and
/// Landlock (`nano/landlock.d`) on Linux (port of `sandbox.rs`).
///
/// Commands write only to the working directory (in `workspace` mode), its
/// git directories, temp directories, package-manager caches and any extra
/// `writable` paths. `read-only` mode allows only temp directories.
/// `network = false` blocks outbound connections except to localhost.
///
/// Reads are confined too (issue #333): `read_confine = "secrets"` (the
/// default) hides credentials and home secrets (`defaultDenyRead` plus
/// `deny_read`); `"workspace"` allows reads only of the workspace, system and
/// toolchain directories, caches and `readable` paths. On macOS the Seatbelt
/// profile denies the paths; Landlock is allow-list only, so on Linux the
/// denied paths are left out of the read rules (`landlockReadRoots`).
///
/// The sandbox fails closed: when it is enabled but can't be applied (no
/// `sandbox-exec`, or a kernel without Landlock ABI 3, or ABI 4 when the
/// network is blocked), the command does not run.
module nano.sandbox;

import std.algorithm : canFind, any, filter, count;
import std.array : join;
import std.format : format;
import std.json;
import std.string : startsWith, endsWith, replace, strip, splitLines, lastIndexOf;

import nano.paths : canonicalize, homeDir, isDir, isSymlink, joinPath, normalize;

version (OSX) version = HasOsSandbox;
version (linux) version = HasOsSandbox;

@safe:
import nano.safeio : jsonText, jsonPretty, utf8Text, Locked;

enum SandboxMode { off, workspace, readOnly }

string modeName(SandboxMode m) pure nothrow
{
    final switch (m)
    {
        case SandboxMode.off: return "off";
        case SandboxMode.workspace: return "workspace";
        case SandboxMode.readOnly: return "read-only";
    }
}

/// Parse a mode name; throws with the Rust message on anything else.
SandboxMode parseMode(string s) pure
{
    switch (s)
    {
        case "off", "none": return SandboxMode.off;
        case "workspace", "workspace-write": return SandboxMode.workspace;
        case "read-only", "readonly": return SandboxMode.readOnly;
        default:
            throw new Exception(format("unknown sandbox mode %s (expected off, workspace or read-only)", JSONValue(s).jsonText));
    }
}

/// Where the effective sandbox mode came from, for startup diagnostics and
/// `/settings` (issue #118).
enum SandboxSource { interactiveDefault, headlessDefault, config, env, flag }

/// The source's name as shown to users.
string sourceName(SandboxSource s) pure nothrow
{
    final switch (s)
    {
        case SandboxSource.interactiveDefault: return "default";
        case SandboxSource.headlessDefault: return "default-headless";
        case SandboxSource.config: return "config";
        case SandboxSource.env: return "env NANO_CODER_SANDBOX";
        case SandboxSource.flag: return "flag --sandbox";
    }
}

/// The effective sandbox mode and where it was set.
struct ResolvedMode
{
    /// The mode commands run under.
    SandboxMode mode;
    /// Which setting decided it.
    SandboxSource source;
}

/// Resolve the sandbox mode: `--sandbox` flag > `NANO_CODER_SANDBOX` > the
/// config's `[sandbox] mode` > a default that depends on how nano-coder runs:
/// `workspace` for headless runs (ACP, `-p`, piped stdin), where nobody
/// approves commands, and `off` interactively. An explicit `off` at any level
/// wins. Empty `flag`/`env` mean unset; throws on an unknown mode name.
ResolvedMode resolveMode(string flag, string env, bool configSet, SandboxMode configMode, bool headless) pure
{
    if (flag.length) return ResolvedMode(parseMode(flag), SandboxSource.flag);
    if (env.length) return ResolvedMode(parseMode(env), SandboxSource.env);
    if (configSet) return ResolvedMode(configMode, SandboxSource.config);
    return headless ? ResolvedMode(SandboxMode.workspace, SandboxSource.headlessDefault)
        : ResolvedMode(SandboxMode.off, SandboxSource.interactiveDefault);
}

/// Why the OS sandbox can't be applied on this machine, or null when it can.
/// Checked at startup by headless runs so a sandboxed worker fails loudly
/// instead of failing every command.
string unavailableReason(bool network)
{
    version (OSX)
    {
        import std.file : exists;
        return exists("/usr/bin/sandbox-exec") ? null : "sandbox unavailable: /usr/bin/sandbox-exec not found";
    }
    else version (linux)
    {
        import nano.landlock : check;
        return check(network);
    }
    else
        return "sandbox unavailable on this platform";
}

/// Linux: why sandboxed commands can't get a private, writable `/dev/shm`
/// here (user namespaces restricted), or null when they can or the platform
/// needs none (macOS allows POSIX semaphores and shared memory already).
string shmNote()
{
    version (linux)
    {
        import nano.landlock : shmProbe;
        return shmProbe();
    }
    else
        return null;
}

/// Linux: why sandboxed commands can still signal processes outside the
/// sandbox (Landlock ABI < 6), or null when signals are scoped or the
/// platform confines them already (issue #446).
string signalNote()
{
    version (linux)
    {
        import nano.landlock : signalNote;
        return signalNote();
    }
    else
        return null;
}

/// Why a probe of the sandbox launcher failed, or null when it succeeded:
/// a non-zero exit, with the launcher's first output line for the reason.
string probeFailure(int status, string output) pure
{
    import std.string : lineSplitter, strip;
    if (status == 0) return null;
    foreach (line; output.lineSplitter)
        if (line.strip.length) return format("sandbox probe failed (exit %s): %s", status, line.strip);
    return format("sandbox probe failed (exit %s)", status);
}

unittest
{
    assert(probeFailure(0, "anything") is null);
    assert(probeFailure(71, "\nsandbox-exec: sandbox_apply: Operation not permitted\n")
        == "sandbox probe failed (exit 71): sandbox-exec: sandbox_apply: Operation not permitted");
    assert(probeFailure(1, "") == "sandbox probe failed (exit 1)");
}

/// Why `c` can't actually be applied in `cwd`, or null when it can: checks the
/// backend, then runs a harmless command through the real launcher, since an
/// already-sandboxed process has the backend yet can't apply it (#118).
string applyFailure(const SandboxConfig c, string cwd)
{
    if (auto why = unavailableReason(c.networkOpen)) return why;
    import std.process : execute, Config;
    // A denied path inside a writable root makes command() refuse: report it.
    if (auto why = c.overlapRefusal(cwd)) return why;
    // Otherwise command() only throws when the backend is missing, ruled out above.
    auto r = execute(c.command("/bin/sh", "exit 0", cwd), null, Config.none, 4096, cwd);
    return probeFailure(r.status, r.output);
}

/// Cache directories under `$HOME` that build tools write to.
immutable string[] toolCacheDirs = [
    ".cargo/registry", ".cargo/git", ".rustup/tmp", ".rustup/downloads", ".npm", ".cache", "Library/Caches",
    ".gradle", ".m2/repository", "go/pkg/mod", ".bun/install/cache", ".pnpm-store", "Library/pnpm",
    ".local/share/pnpm", ".yarn/berry/cache", ".deno", ".dub",
];

/// Toolchain caches a sandboxed command is pointed at through its environment
/// rather than granted under `$HOME` (issue #434): NuGet, uv and goose write
/// to `~/.nuget`, `~/.local/share/uv` and `~/.goose`, and the dotnet CLI
/// keeps its first-run, telemetry and workload state in `~/.dotnet` (issue
/// #696), all of which the sandbox denies. Each entry is a variable and the
/// subdirectory of the per-run cache root it names; a variable the user
/// already set is left alone.
immutable string[2][] redirectedCaches = [
    ["NUGET_PACKAGES", "nuget/packages"], ["NUGET_HTTP_CACHE_PATH", "nuget/http-cache"],
    ["UV_CACHE_DIR", "uv/cache"], ["GOOSE_HOME", "goose"],
    ["DOTNET_CLI_HOME", "dotnet"],
];

/// Fixed settings added to a sandboxed command's environment unless the user
/// set them: uv uses the host Python instead of downloading one into `$HOME`,
/// and dotnet skips its first-run experience and banner (issue #696).
immutable string[2][] sandboxToolSettings = [
    ["UV_PYTHON_DOWNLOADS", "never"],
    ["DOTNET_SKIP_FIRST_TIME_EXPERIENCE", "1"], ["DOTNET_NOLOGO", "1"],
];

/// The variables to add to a sandboxed command's environment so toolchain
/// caches land under `root` (a writable per-run directory): each
/// `redirectedCaches` entry not already in `current`, plus each
/// `sandboxToolSettings` entry not already in `current`. Pure: nothing is created.
/// With `home`, `DOTNET_CLI_HOME` gets a subdirectory keyed by it: the root
/// is shared by every session of the user with the same temp directory, and
/// the NuGet links `nugetConfigSetup` makes there must not hand one `HOME`'s
/// feeds and credentials to a session running with another.
string[string] toolCacheEnv(string root, const string[string] current, string home = null) pure nothrow
{
    string[string] env;
    foreach (e; redirectedCaches)
        if (e[0] !in current) env[e[0]] = joinPath(root, e[1]);
    if (home.length)
        if (auto d = "DOTNET_CLI_HOME" in env) *d = joinPath(*d, homeKey(home));
    foreach (e; sandboxToolSettings)
        if (e[0] !in current) env[e[0]] = e[1];
    return env;
}

/// A short, stable, path-safe key for `home` (hex of its SHA-256 prefix).
string homeKey(string home) pure nothrow
{
    import std.digest.sha : sha256Of;
    import std.ascii : lowerHexDigits;
    auto h = sha256Of(home);
    char[16] k;
    foreach (i; 0 .. 8) { k[2 * i] = lowerHexDigits[h[i] >> 4]; k[2 * i + 1] = lowerHexDigits[h[i] & 15]; }
    return k.idup;
}

/// `toolCacheEnv` for the current process, rooted in a private per-user
/// directory under the temp directory (writable in the sandbox; a worker's
/// TMPDIR sits inside its run directory). Only the root is created here, by
/// the unsandboxed parent, and only trusted when `privateDir` confirms it is a
/// real 0700 directory we own: a shared `/tmp` can't hand us another user's
/// cache or a symlink (#434). The subdirectories are left to the tools, which
/// create them inside the sandboxed child, so a symlink planted under the root
/// never makes the parent write outside the sandbox's grants. When the root
/// can't be trusted, the caches are not redirected (only uv downloads stay off).
string[string] sandboxCacheEnv()
{
    import std.process : environment;
    import core.sys.posix.unistd : getuid;
    import std.conv : to;
    string[string] current;
    foreach (e; redirectedCaches)
        if (auto v = environment.get(e[0])) current[e[0]] = v;
    foreach (e; sandboxToolSettings)
        if (auto v = environment.get(e[0])) current[e[0]] = v;
    immutable uid = getuid();
    import std.path : absolutePath, isAbsolute;
    import nano.safeio : realPath;
    auto tmp = tempDirectory();
    // A relative TMPDIR would follow the child's cwd: anchor it now (#434).
    if (!tmp.isAbsolute) tmp = tmp.absolutePath;
    // Resolve system symlinks (macOS /tmp, /var) once per process, on the
    // first call, before any sandboxed command has run: re-resolving later
    // would follow a symlink a command swapped in for a writable TMPDIR and
    // let the unsandboxed parent create the root wherever it points. With
    // the path pinned, privateDir refuses any later symlink in it (#434).
    tmp = pinnedTempDir(tmp, (string t) => realPath(t));
    auto root = joinPath(tmp, "nano-toolcache-" ~ uid.to!string);
    if (!privateDir(root, uid))
        foreach (e; redirectedCaches) current[e[0]] = ""; // keep them unset: no trusted root
    auto env = toolCacheEnv(root, current, homeDir());
    return env;
}

/// What `nugetConfigSetup` puts before the command: makes the links from its
/// three arguments in a subshell, then execs the rest. It runs as `bash -p`,
/// which neither runs `BASH_ENV` nor imports functions or shell options, yet
/// leaves them in the environment: the command's own `bash` gets exactly what
/// the launcher gave, and a value withheld as a secret is never read here.
/// Not `/bin/sh`: dash drops every variable whose name is no shell identifier,
/// exported functions included.
private enum nugetSetupScript = `(` ~ nugetLinkScript ~ `) >/dev/null 2>&1 || :; shift 3; exec "$@"`;

/// The variables one more `bash` before the command would change for it, even
/// with `-p`: it replaces the shell options with its own, warns on stderr
/// about a bad locale, compatibility level, trace descriptor or shell level,
/// and exports its own `_`, `SHLVL` and `BASH_ARGV0`. The setup's `bash` runs
/// without them and the command gets them back (see `shellHandover`). Found
/// by comparing the command's environment with and without an extra `bash`
/// for every variable bash knows; the others it resets the same way each time.
private immutable string[] shellStartupVars = ["SHELLOPTS", "BASHOPTS", "LC_ALL", "BASH_COMPAT", "BASH_XTRACEFD",
    "SHLVL", "BASH_ARGV0", "_"];

/// The `env` prefix that gives the command its own `shellStartupVars`: the
/// value in `env` (what the launcher sets), else the one in `inherited` unless
/// `strip` names it, since a launcher withholds those (issue #491). Any other
/// is unset.
private string[] shellHandover(const string[string] env, const string[string] inherited, const string[] strip) pure
{
    import std.algorithm : canFind;
    string[] unset, set;
    foreach (k; shellStartupVars)
    {
        auto v = k in env;
        if (v is null && !strip.canFind(k)) v = k in inherited;
        if (v is null) unset ~= ["-u", k];
        else set ~= k ~ "=" ~ *v;
    }
    return ["/usr/bin/env"] ~ unset ~ set;
}

unittest // issue #696: a withheld variable is never handed back to the command
{
    string[string] none;
    auto inherited = ["SHELLOPTS": "xtrace", "LC_ALL": "C", "BASH_ENV": "/secret"];
    assert(shellHandover(none, inherited, ["SHELLOPTS"]) == ["/usr/bin/env", "-u", "SHELLOPTS", "-u", "BASHOPTS",
        "-u", "BASH_COMPAT", "-u", "BASH_XTRACEFD", "-u", "SHLVL", "-u", "BASH_ARGV0", "-u", "_", "LC_ALL=C"]);
    // What the launcher sets itself wins over both.
    assert(shellHandover(["SHELLOPTS": ""], inherited, ["SHELLOPTS"])[$ - 2 .. $] == ["SHELLOPTS=", "LC_ALL=C"]);
}

/// The script that makes the links in the sandboxed child. `$1` is the
/// user's `~/.nuget`, `$2` the relocated `.nuget`, `$3` what the parent found:
/// `main` (a `NuGet.Config`) or `extra` (only a `config` directory of
/// additional user-wide configs). The `NuGet` entry is linked by name, never
/// found by listing `$1`, so a child that may not read `~/.nuget` still gets
/// the link and NuGet fails on it instead of silently using the public feed.
/// In `extra` mode `NuGet` is a real directory, so dotnet can write its
/// default config there, with `NuGet/config` linked by name and then the
/// entries next to it, except a `NuGet.Config` added since the parent looked.
/// The other entries of `~/.nuget` (`plugins`, `offline`, …) are linked too.
/// Linking siblings keeps relative config paths (`../offline` in
/// `NuGet.Config`, `../feed` in a file below `config`) resolving where they
/// did, since NuGet normalises `..` before following links.
///
/// The script only ever adds what is missing and never replaces or removes
/// anything: each mode has its own home, so there is no transition that a
/// concurrent command could see half done. When two commands race, `mkdir`
/// and `ln` let one win, and the loser finds the same entry in place. `ln -n`
/// keeps the winner's link from being followed into the user's directory.
/// Every failure is ignored and silent, so the command always runs.
///
/// Silent is also why `mkdir` and `ln` come from the system directories first:
/// a toolchain `PATH` may lack them or have its own, and the config would be
/// lost without a word. The user's `PATH` stays as the fallback for systems
/// that keep them elsewhere (NixOS). Only the setup's subshell sees this.
private enum nugetLinkScript = `PATH=/usr/bin:/bin${PATH:+:$PATH}; from=$1 into=$2 mode=$3; n=$into/NuGet; `
    // add <source> <destination>: links it unless something is there.
    ~ `add() { [ -e "$2" ] || [ -L "$2" ] || ln -s -n "$1" "$2"; }; `
    // all <source directory> <destination directory> <name to skip>: every entry, dotfiles included.
    ~ `all() { for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do `
    ~ `[ -e "$e" ] || [ -L "$e" ] || continue; m=${e##*/}; [ "$m" = "$3" ] || add "$e" "$2/$m"; done; }; `
    ~ `mkdir -p "$into" && { if [ "$mode" = main ]; then add "$from/NuGet" "$n"; `
    ~ `else `
    ~ `[ -e "$n" ] || [ -L "$n" ] || mkdir "$n"; `
    ~ `[ ! -L "$n" ] && [ -d "$n" ] && { add "$from/NuGet/config" "$n/config"; all "$from/NuGet" "$n" NuGet.Config; }; `
    ~ `fi; all "$from" "$into" NuGet; }`;

/// The argv prefix (for `SandboxConfig.command`'s `setup`) that keeps the
/// user's NuGet configuration in effect under a redirected `DOTNET_CLI_HOME`,
/// or null when there is nothing to do. NuGet looks for its user config below
/// that variable too, so without this a command would silently lose the
/// user's private feeds, source restrictions and package source mapping.
///
/// The links are made by the sandboxed child, never here in the unsandboxed
/// parent, which a planted symlink could make write elsewhere (#434). They
/// are links, not copies, because the config can hold feed credentials, and
/// they grant nothing: when reads of `~/.nuget` are denied, NuGet fails as it
/// would without the redirect instead of falling back to the public feed.
///
/// `env` is what `sandboxCacheEnv` returned: it has no `DOTNET_CLI_HOME` when
/// the user set one. With a user config, its `DOTNET_CLI_HOME` is changed to a
/// sibling for the layout found (`…-main` or `…-extra`), so a `NuGet`
/// directory dotnet filled with defaults before the user added a config is
/// never in the way of the link, and no command has to swap one for the other
/// while another is using it. `strip` names the variables the launcher
/// withholds from the command.
string[] nugetConfigSetup(ref string[string] env, string home, const string[] strip = null)
{
    import std.file : exists;
    import std.process : environment;
    auto cliHome = "DOTNET_CLI_HOME" in env;
    if (cliHome is null || !home.length) return null;
    auto from = joinPath(home, ".nuget");
    // No user config (main or additional): nothing to keep.
    // The parent can read what the child may not, so it names the mode.
    string mode = exists(joinPath(from, "NuGet/NuGet.Config")) ? "main"
        : exists(joinPath(from, "NuGet/config")) ? "extra" : null;
    if (mode is null) return null;
    *cliHome ~= "-" ~ mode;
    auto into = joinPath(*cliHome, ".nuget");
    string[string] inherited;
    string[] unset;
    foreach (k; shellStartupVars)
    {
        unset ~= ["-u", k];
        // By presence: a variable set to nothing is handed over too.
        if (k in environment) inherited[k] = environment.get(k, "");
    }
    // `LC_ALL=C` also keeps `bash` from trying (and warning about) LC_CTYPE and LANG.
    return ["/usr/bin/env"] ~ unset ~ ["LC_ALL=C", "bash", "-p", "-c", nugetSetupScript, "bash", from, into, mode]
        ~ shellHandover(env, inherited, strip);
}

private struct PinnedTmp { string raw; string canon; }

private shared Locked!PinnedTmp pinnedTmpCell;

shared static this() { pinnedTmpCell = new shared Locked!PinnedTmp; }

/// `tmp` canonicalised by `resolve` the first time it is seen in this
/// process, and the same answer for it ever after, so a symlink planted in
/// the temp path later is never followed (#434). Falls back to `tmp` itself
/// when it can't be resolved.
string pinnedTempDir(string tmp, scope string delegate(string) @safe resolve)
{
    return pinnedTmpCell.update((ref PinnedTmp p) {
        if (p.raw != tmp || p.canon is null)
        {
            auto c = resolve(tmp);
            p = PinnedTmp(tmp, c.length ? c : tmp);
        }
        return p.canon;
    });
}

unittest // issue #434: TMPDIR is canonicalised once, not on every call
{
    int calls;
    auto first = pinnedTempDir("/pin-test-tmp", (string t) { ++calls; return "/real/tmp"; });
    assert(first == "/real/tmp");
    // A command then swaps the directory for a symlink to ~/.ssh: re-resolving
    // would return the attacker's target; the pinned answer must stand.
    auto again = pinnedTempDir("/pin-test-tmp", (string t) { ++calls; return "/home/u/.ssh"; });
    assert(again == "/real/tmp" && calls == 1);
}

/// Create `dir` (absolute) as a 0700 directory if absent, then whether it
/// is a private directory owned by `uid` (rwx for its owner, no group/other
/// access) reached with no symlink in any component (#434).
bool privateDir(string dir, uint uid) nothrow
{
    import nano.safeio : makePrivateDirNoFollow;
    return makePrivateDirNoFollow(dir, uid);
}

unittest // issue #434: the cache root must be a private real directory we own
{
    import std.file : tempDir, rmdirRecurse, symlink, exists, mkdir;
    import nano.safeio : chmodPath;
    import core.sys.posix.unistd : getuid, getpid;
    import std.conv : to, octal;
    import nano.safeio : realPath;
    auto base = joinPath(realPath(tempDir), "nano-privdir-" ~ getpid().to!string);
    scope (exit) if (exists(base)) rmdirRecurse(base);
    mkdir(base);
    auto d = joinPath(base, "root");
    assert(privateDir(d, getuid()));            // created 0700
    assert(privateDir(d, getuid()));            // reused
    assert(!privateDir(d, getuid() + 1));       // someone else's
    auto open = joinPath(base, "open");
    mkdir(open);
    chmodPath(open, octal!777);
    assert(!privateDir(open, getuid()));        // group/other can plant files
    auto ro = joinPath(base, "ro");
    mkdir(ro);
    chmodPath(ro, octal!500);
    scope (exit) chmodPath(ro, octal!700);
    assert(!privateDir(ro, getuid()));          // ours but unwritable
    auto link = joinPath(base, "link");
    symlink(d, link);
    assert(!privateDir(link, getuid()));        // a symlink is never trusted
    // A symlinked ancestor (a TMPDIR a command replaced) is refused and
    // nothing is created at its target.
    auto target = joinPath(base, "target");
    mkdir(target);
    auto anc = joinPath(base, "anc");
    symlink(target, anc);
    assert(!privateDir(joinPath(anc, "root"), getuid()));
    assert(!exists(joinPath(target, "root")));
    assert(!privateDir("relative/root", getuid()));
    assert(!privateDir(joinPath(base, "../x"), getuid()));
}

unittest // issue #434: caches are redirected under the run's root, user settings win
{
    auto env = toolCacheEnv("/run/x/tmp/nano-toolcache", ["UV_CACHE_DIR": "/mine"]);
    assert(env["NUGET_PACKAGES"] == "/run/x/tmp/nano-toolcache/nuget/packages");
    assert(env["NUGET_HTTP_CACHE_PATH"] == "/run/x/tmp/nano-toolcache/nuget/http-cache");
    assert(env["GOOSE_HOME"] == "/run/x/tmp/nano-toolcache/goose");
    assert(env["UV_PYTHON_DOWNLOADS"] == "never");
    assert("UV_CACHE_DIR" !in env);
    foreach (k, v; env)
        if (k == "NUGET_PACKAGES" || k == "NUGET_HTTP_CACHE_PATH" || k == "GOOSE_HOME") assert(within(v, "/run/x/tmp/nano-toolcache"));
    assert("UV_PYTHON_DOWNLOADS" !in toolCacheEnv("/r", ["UV_PYTHON_DOWNLOADS": "automatic"]));
}

unittest // issue #696: the dotnet CLI home is redirected, user settings win
{
    string[string] none;
    auto env = toolCacheEnv("/run/x/tmp/nano-toolcache", none);
    assert(env["DOTNET_CLI_HOME"] == "/run/x/tmp/nano-toolcache/dotnet");
    assert(env["DOTNET_SKIP_FIRST_TIME_EXPERIENCE"] == "1");
    assert(env["DOTNET_NOLOGO"] == "1");
    auto mine = toolCacheEnv("/r", ["DOTNET_CLI_HOME": "/home/me", "DOTNET_NOLOGO": "0"]);
    assert("DOTNET_CLI_HOME" !in mine);
    assert("DOTNET_NOLOGO" !in mine);
    assert(mine["DOTNET_SKIP_FIRST_TIME_EXPERIENCE"] == "1");
}

/// Cache *files* under `$HOME` that build tools write to: cargo's lock files.
/// They are granted as files and created empty when absent, never as
/// directories: a directory there breaks every cargo registry command (#416).
immutable string[] toolCacheFiles = [
    ".cargo/.package-cache", ".cargo/.package-cache-mutate", ".cargo/.global-cache",
];

/// Whether `path` names a known tool cache file (`toolCacheFiles`), which
/// `ensureDir` must never create as a directory.
bool isKnownCacheFile(string path) pure nothrow @nogc
{
    import std.path : baseName;
    foreach (f; toolCacheFiles)
        if (baseName(path) == baseName(f)) return true;
    return false;
}

/// How far the sandbox confines reads (issue #333).
enum ReadConfine
{
    /// Reads anywhere except credentials and secrets (`deniedReads`).
    secrets,
    /// Reads only the workspace, system/toolchain dirs, caches, temp dirs and
    /// `readable` paths; secrets stay denied inside those.
    workspace,
    /// No read confinement (reads everywhere, as before #333).
    off,
}

/// The `read_confine` name of `c`.
string readConfineName(ReadConfine c) pure nothrow
{
    final switch (c)
    {
        case ReadConfine.secrets: return "secrets";
        case ReadConfine.workspace: return "workspace";
        case ReadConfine.off: return "off";
    }
}

/// Parse a `read_confine` value; throws on anything else.
ReadConfine parseReadConfine(string s) pure
{
    switch (s)
    {
        case "secrets": return ReadConfine.secrets;
        case "workspace": return ReadConfine.workspace;
        case "off", "none": return ReadConfine.off;
        default:
            throw new Exception(format("unknown read_confine %s (expected secrets, workspace or off)", JSONValue(s).jsonText));
    }
}

/// Paths under `$HOME` that sandboxed commands and the file tools may never
/// read: credentials, keychains, browser profiles, shell history and
/// nano-coder's own config (API keys, `api_key_command`).
immutable string[] defaultDenyRead = [
    ".ssh", ".gnupg", ".aws", ".azure", ".config/gcloud", ".config/gh", ".config/hub", ".netrc", ".git-credentials",
    ".config/git/credentials",
    ".docker/config.json", ".kube", ".password-store", ".pypirc", ".cargo/credentials", ".cargo/credentials.toml",
    ".local/share/keyrings", "Library/Keychains", "Library/Cookies", "Library/Safari",
    "Library/Application Support/Google/Chrome", "Library/Application Support/Firefox",
    "Library/Application Support/BraveSoftware", "Library/Application Support/Microsoft Edge", ".mozilla",
    ".config/google-chrome", ".config/chromium", ".config/BraveSoftware", ".config/microsoft-edge",
    ".config/nano-coder", ".bash_history", ".zsh_history", ".zhistory", ".local/share/fish/fish_history",
    ".python_history", ".node_repl_history", ".psql_history", ".mysql_history", ".sqlite_history", ".lesshst",
];

/// Paths of `git credential-store` files named by `credential.helper =
/// store --file <path>` in the git config text `text` (issue #333): a store
/// file outside `~/.git-credentials` must be hidden too. `~/` expands to
/// `home`; relative paths are ignored (git resolves them against the
/// unknowable cwd of the caller, so they can't be pinned down here).
/// git runs the helper through the shell, so `$VAR` and `${VAR}` expand
/// from `env` (an unset name expands to nothing) and a leading `~`
/// expands to `home` (issue #412); `credentialStoreVarNames` lists the
/// names to put in `env`. Tokenising keeps each `$` and `~`'s quote state
/// (`literalDollar`/`literalTilde`), so only the references the shell would
/// expand are expanded: `'/vault/$A'/$B` names `/vault/$A/<B>`.
string[] credentialStoreFiles(string text, string home, const string[string] env = null) pure
{
    string[] files;
    foreach (raw; credentialStoreRawFiles(text))
    {
        auto file = expandStorePath(raw, home, env);
        if (file.startsWith("/") && !files.canFind(file)) files ~= file;
    }
    return files;
}

/// Stand-ins `splitWords` puts for a quoted or escaped `$` and `~`, which
/// the shell leaves literal; `expandStorePath` turns them back unexpanded.
private enum char literalDollar = '\x01', literalTilde = '\x02';
/// Marker `splitWords` puts where a quote or backslash sits inside a
/// `${...}`: the shell's quoting there makes pattern characters literal,
/// which `removePattern` can't express, so a pattern holding it fails closed.
private enum char quotedInBrace = '\x03';

/// The environment variable names the store paths in git config `text`
/// refer to (`$NAME` or `${NAME}`), so the caller can look them up.
string[] credentialStoreVarNames(string text) pure
{
    string[] names;
    foreach (raw; credentialStoreRawFiles(text))
        foreach (n; shellVarRefs(raw)) if (!names.canFind(n)) names ~= n;
    return names;
}

private bool isVarStart(char c) pure nothrow @nogc { return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
private bool isVarChar(char c) pure nothrow @nogc { return isVarStart(c) || (c >= '0' && c <= '9'); }

/// The variable names `s` refers to (`$NAME`, `${NAME}` and the names in
/// `${NAME:-word}`-style defaults), in order.
private string[] shellVarRefs(string s) pure
{
    string[] names;
    for (size_t i = 0; i < s.length; i++)
    {
        if (s[i] != '$' || i + 1 >= s.length) continue;
        if (s[i + 1] == '{')
        {
            const j = closingBrace(s, i + 2);
            if (j >= s.length) continue;
            auto body = s[i + 2 .. j];
            if (body.length > 1 && body[0] == '#') body = body[1 .. $]; // `${#NAME}`
            size_t k;
            while (k < body.length && isVarChar(body[k])) k++;
            if (k) names ~= body[0 .. k];
            names ~= shellVarRefs(body[k .. $]);
            i = j;
        }
        else if (isVarStart(s[i + 1]))
        {
            size_t j = i + 1;
            while (j < s.length && isVarChar(s[j])) j++;
            names ~= s[i + 1 .. j];
            i = j - 1;
        }
    }
    return names;
}

/// Index of the `}` closing a `${` whose body starts at `from`, counting
/// nested `${...}`; `s.length` when unclosed.
private size_t closingBrace(string s, size_t from) pure nothrow @nogc
{
    size_t depth = 1;
    for (size_t j = from; j < s.length; j++)
    {
        if (s[j] == '$' && j + 1 < s.length && s[j + 1] == '{') { depth++; j++; }
        else if (s[j] == '}' && --depth == 0) return j;
    }
    return s.length;
}

/// Expand `$NAME`, `${NAME}`, `${#NAME}`, the default/alternative forms
/// `${NAME:-w}`, `${NAME-w}`, `${NAME:=w}`, `${NAME=w}`, `${NAME:+w}`,
/// `${NAME+w}` and the pattern removals `${NAME#p}`, `${NAME##p}`,
/// `${NAME%p}`, `${NAME%%p}` in `s` from `env`, as the shell does (issue
/// #412). `=`/`:=` assign into `env`, so a later reference in the same
/// helper sees the default; a leading unquoted `~` of a selected word
/// expands to `home`. Any other form sets `unsupported`: its result could
/// be anything (even `..`), so the caller must fail closed.
private string expandShellVars(string s, ref string[string] env, string home, ref bool unsupported) pure
{
    string r;
    for (size_t i = 0; i < s.length && !unsupported; i++)
    {
        if (s[i] == '$' && i + 1 < s.length && s[i + 1] == '{')
        {
            const j = closingBrace(s, i + 2);
            if (j < s.length)
            {
                r ~= expandBraced(s[i + 2 .. j], env, home, unsupported);
                i = j;
                continue;
            }
        }
        else if (s[i] == '$' && i + 1 < s.length && isVarStart(s[i + 1]))
        {
            size_t j = i + 1;
            while (j < s.length && isVarChar(s[j])) j++;
            if (auto v = s[i + 1 .. j] in env) r ~= *v;
            i = j - 1;
            continue;
        }
        if (s[i] == quotedInBrace) continue;
        r ~= s[i] == literalDollar ? '$' : s[i] == literalTilde ? '~' : s[i];
    }
    return r;
}

/// Expand the body of one `${...}` (see `expandShellVars`).
private string expandBraced(string body, ref string[string] env, string home, ref bool unsupported) pure
{
    import std.conv : to;
    if (body.length > 1 && body[0] == '#' && isVarStart(body[1]))
    {
        size_t k = 1;
        while (k < body.length && isVarChar(body[k])) k++;
        if (k != body.length) { unsupported = true; return null; }
        auto v = body[1 .. $] in env;
        return (v ? (*v).length : 0).to!string;
    }
    size_t k;
    while (k < body.length && isVarChar(body[k])) k++;
    if (!k || !isVarStart(body[0])) { unsupported = true; return null; }
    auto name = body[0 .. k], op = body[k .. $];
    auto v = name in env;
    if (!op.length) return v ? *v : null;
    const colon = op[0] == ':';
    auto o = colon ? op[1 .. $] : op;
    const set = v !is null && (!colon || (*v).length);
    if (o.length && (o[0] == '-' || o[0] == '='))
    {
        if (set) return *v;
        auto w = expandWord(o[1 .. $], env, home, unsupported);
        if (o[0] == '=') env[name] = w;
        return w;
    }
    if (o.length && o[0] == '+') return set ? expandWord(o[1 .. $], env, home, unsupported) : null;
    if (!colon && o.length && (o[0] == '#' || o[0] == '%'))
    {
        const longest = o.length > 1 && o[1] == o[0];
        import std.algorithm.searching : canFind;
        // Quoting inside the pattern makes `*`, `?`, `[` literal; globMatch
        // has no escape for that, so fail closed instead of over-matching.
        if (o.canFind(quotedInBrace)) { unsupported = true; return null; }
        auto pat = expandShellVars(o[longest ? 2 : 1 .. $], env, home, unsupported);
        // std.path.globMatch knows `{a,b}`, which a shell pattern does not.
        if (unsupported || pat.canFind('{') || pat.canFind('\\')) { unsupported = true; return null; }
        return removePattern(v ? *v : null, pat, o[0] == '#', longest);
    }
    unsupported = true;
    return null;
}

/// A default/alternative word: a leading unquoted `~` (alone or before
/// `/`) is `home`, as the shell expands it; `~user` is unsupported.
private string expandWord(string w, ref string[string] env, string home, ref bool unsupported) pure
{
    if (w.length && w[0] == '~')
    {
        if (w.length > 1 && w[1] != '/') { unsupported = true; return null; }
        auto h = ("HOME" in env) ? env["HOME"] : home;
        return h ~ expandShellVars(w[1 .. $], env, home, unsupported);
    }
    return expandShellVars(w, env, home, unsupported);
}

/// `value` with the shortest (or `longest`) prefix (`front`) or suffix
/// matching the shell pattern `pat` removed.
private string removePattern(string value, string pat, bool front, bool longest) pure
{
    import std.path : globMatch;
    // An empty pattern removes nothing; globMatch rejects it.
    if (!pat.length) return value;
    foreach (step; 0 .. value.length + 1)
    {
        const n = longest ? value.length - step : step;
        auto part = front ? value[0 .. n] : value[$ - n .. $];
        if ((part.length || pat == "*") && globMatch(part, pat))
            return front ? value[n .. $] : value[0 .. $ - n];
    }
    return value;
}

/// Expand a store path as the shell git runs the helper with would: a
/// leading `~` or `~/` becomes `home` (`$HOME` from `env` when given), and
/// the `expandShellVars` forms become their value. A form it can't evaluate
/// names an unknowable path, which `..` could move anywhere, so it fails
/// closed to `/` (deny all reads). Quoted `$`/`~` (`literalDollar`/
/// `literalTilde`) stay literal.
private string expandStorePath(string file, string home, const string[string] env) pure
{
    string[string] vars; // the helper's own copy: `${X:=w}` assigns into it
    foreach (k, v; env) vars[k] = v;
    auto h = ("HOME" in vars) ? vars["HOME"] : home;
    // HOME's value is inserted after the variable loop: the shell does not
    // re-expand a `$` that came from a substitution.
    bool tilde;
    if (file == "~") { tilde = true; file = null; }
    else if (file.startsWith("~/")) { if (!h.length) return null; tilde = true; file = file[2 .. $]; }
    bool unsupported;
    auto r = expandShellVars(file, vars, home, unsupported);
    if (unsupported) return "/";
    if (!tilde) return r;
    // Concatenate, not joinPath: `~/$X` with X=/etc stays under HOME.
    if (!r.length) return h;
    return h ~ (h[$ - 1] == '/' ? "" : "/") ~ r;
}

/// The unexpanded `--file` arguments of the credential-store helpers in `text`.
private string[] credentialStoreRawFiles(string text) pure
{
    import std.string : toLower, indexOf;
    string[] files;
    bool inCredential;
    foreach (raw; gitLogicalLines(text))
    {
        auto line = raw.strip;
        if (line.startsWith("["))
        {
            auto name = line[1 .. $].strip.toLower;
            inCredential = name.startsWith("credential") && (name.length == 10 || name[10] == ' ' || name[10] == '"' || name[10] == '.' || name[10] == ']');
            continue;
        }
        auto eq = line.indexOf('=');
        if (eq < 0) continue;
        auto key = line[0 .. eq].strip.toLower;
        if (!inCredential || key != "helper") continue;
        auto value = gitConfigValue(line[eq + 1 .. $]);
        auto words = value.splitWords;
        // git also runs an absolute helper path, e.g. `/usr/lib/git-core/git-credential-store`.
        if (!words.length || (words[0] != "store" && words[0] != "git-credential-store"
                && !(words[0].startsWith("/") && words[0].endsWith("/git-credential-store")))) continue;
        string file;
        foreach (i, w; words)
        {
            if (w.startsWith("--file=")) file = w["--file=".length .. $];
            else if (w == "--file" && i + 1 < words.length) file = words[i + 1];
        }
        if (file.length) files ~= file;
    }
    return files;
}

/// Decode a git config value as git does: `"` toggles quoting, `\\`
/// escapes (`\"`, `\\`, `\n`, `\t`, `\b`) are decoded, and an
/// unquoted `#` or `;` starts a comment. Without this an escaped quoted
/// path keeps its backslashes and is missed (issue #333).
private string gitConfigValue(string s) pure
{
    string v;
    size_t keep; // v[0 .. keep] ends at the last significant character
    bool quoted;
    for (size_t i = 0; i < s.length; i++)
    {
        const c = s[i];
        if (c == '\\' && i + 1 < s.length)
        {
            const n = s[++i];
            v ~= n == 'n' ? '\n' : n == 't' ? '\t' : n == 'b' ? '\b' : n;
            keep = v.length;
        }
        else if (c == '"') quoted = !quoted;
        else if (!quoted && (c == '#' || c == ';')) break;
        else if (!quoted && (c == ' ' || c == '\t'))
        {
            if (v.length) v ~= c; // unquoted whitespace: kept only if followed by significant text
        }
        else { v ~= c; keep = v.length; }
    }
    return v[0 .. keep];
}

/// The logical lines of git config `text`: a line ending in an unescaped
/// backslash continues on the next one, as git reads it (issue #412).
private string[] gitLogicalLines(string text) pure
{
    string[] lines;
    string cur;
    bool continuing;
    bool quoted; // quoting carries across a continuation, as in git
    foreach (raw; text.splitLines)
    {
        if (!continuing) quoted = false;
        // A trailing backslash continues the line only outside a comment:
        // git stops reading at an unquoted `#`/`;` (fail closed otherwise).
        bool cont;
        for (size_t i = 0; i < raw.length; i++)
        {
            const c = raw[i];
            if (c == '\\')
            {
                if (i + 1 == raw.length) { cont = true; break; }
                i++;
            }
            else if (c == '"') quoted = !quoted;
            else if (!quoted && (c == '#' || c == ';')) break;
        }
        auto part = cont ? raw[0 .. $ - 1] : raw;
        cur = continuing ? cur ~ part : part;
        continuing = cont;
        if (!cont) { lines ~= cur; cur = null; }
    }
    if (continuing) lines ~= cur;
    return lines;
}

/// Split a helper command into words as `sh` would: single and double
/// quotes group, and a backslash escapes the next character (inside double
/// quotes only before `"`, `\\`, `$` or a backtick). A `$` the shell
/// would not expand (single-quoted or escaped) becomes `literalDollar`, and
/// a quoted or escaped `~` becomes `literalTilde`, so expansion later
/// follows each segment's own quoting. A quote or backslash inside `${...}`
/// leaves a `quotedInBrace` marker.
private string[] splitWords(string s) pure
{
    string[] words;
    string cur;
    bool inWord;
    char quote = 0;
    size_t depth; // open `${` count
    for (size_t i = 0; i < s.length; i++)
    {
        const c = s[i];
        if (quote != '\'' && c == '$' && i + 1 < s.length && s[i + 1] == '{') depth++;
        else if (quote != '\'' && c == '}' && depth) depth--;
        if (depth && (c == '\\' || c == '"' || c == '\''))
            cur ~= quotedInBrace;
        if (c == '\\' && quote != '\'' && i + 1 < s.length
            && (!quote || s[i + 1] == '"' || s[i + 1] == '\\' || s[i + 1] == '$' || s[i + 1] == '`'))
        {
            const n = s[++i];
            cur ~= n == '$' ? literalDollar : n == '~' ? literalTilde : n;
            inWord = true;
            continue;
        }
        if (quote)
        {
            if (c == quote) quote = 0;
            else cur ~= (c == '$' && quote == '\'') ? literalDollar : c == '~' ? literalTilde : c;
        }
        else if (c == '\'' || c == '"') { quote = c; inWord = true; }
        else if (c == ' ' || c == '\t') { if (inWord) words ~= cur; cur = null; inWord = false; }
        else { cur ~= c; inWord = true; }
    }
    if (inWord) words ~= cur;
    return words;
}

/// `path` (absolute, uncollapsed) with symlinks resolved before `..` is
/// collapsed, as the kernel does: the longest existing prefix goes through
/// `realpath`, and only the missing tail is normalized lexically (a missing
/// component cannot be a symlink). Collapsing first would turn
/// `link/../gh` into the wrong directory and leave the real one readable.
private string resolveExisting(string path)
{
    import nano.safeio : realPath;
    for (auto base = path;;)
    {
        if (auto r = realPath(base))
        {
            auto rest = path[base.length .. $];
            while (rest.startsWith("/")) rest = rest[1 .. $];
            return rest.length ? normalize(joinPath(r, rest)) : r;
        }
        auto cut = base.lastIndexOf('/');
        if (cut <= 0) return normalize(path);
        base = base[0 .. cut];
    }
}

/// Credential paths that the environment the sandbox launches with moves
/// away from their `$HOME` defaults (issue #333): `GH_CONFIG_DIR`,
/// `XDG_CONFIG_HOME/gh`, `XDG_CONFIG_HOME/git/credentials`, and every
/// `credential.helper = store --file` file named in the global git config
/// (`GIT_CONFIG_GLOBAL`, `~/.gitconfig`, `XDG_CONFIG_HOME/git/config`).
/// `getEnv` returns null for an unset variable. A relative value is
/// resolved against `launchCwd`, the directory nano-coder was started in
/// (issue #412): gh and git started from there read it, so skipping it
/// would leave the token readable.
string[] relocatedCredentialPaths(string home, string launchCwd, scope string delegate(string) @safe getEnv)
{
    import std.exception : collectException;
    import std.file : readText;
    string[] paths;
    string absolute(string v)
    {
        if (!v.length) return null;
        if (v.startsWith("/")) return resolveExisting(v);
        return launchCwd.startsWith("/") ? resolveExisting(joinPath(launchCwd, v)) : null;
    }
    void add(string p) { if (p.length && p.startsWith("/") && !paths.canFind(p)) paths ~= p; }
    add(absolute(getEnv("GH_CONFIG_DIR")));
    auto xdg = absolute(getEnv("XDG_CONFIG_HOME"));
    if (!xdg.length) xdg = home.length ? joinPath(home, ".config") : null;
    if (xdg.length)
    {
        add(joinPath(xdg, "gh"));
        add(joinPath(xdg, "git/credentials"));
    }
    string[] configs;
    auto global = absolute(getEnv("GIT_CONFIG_GLOBAL"));
    if (global.length) configs ~= global;
    else
    {
        if (home.length) configs ~= joinPath(home, ".gitconfig");
        if (xdg.length) configs ~= joinPath(xdg, "git/config");
    }
    foreach (cfg; configs)
    {
        string text;
        if (collectException(readText(cfg), text) is null) // a missing or unreadable config names no store file
        {
            string[string] env;
            foreach (n; credentialStoreVarNames(text))
            {
                auto v = getEnv(n);
                if (v !is null) env[n] = v;
            }
            if ("HOME" !in env && home.length) env["HOME"] = home;
            foreach (f; credentialStoreFiles(text, home, env)) add(resolveExisting(f));
        }
    }
    return paths;
}

/// `paths` without the ones that do not exist. A relocated credential path
/// that is absent holds no secret, and denying it anyway would make Linux
/// refuse every command when it sits inside a writable root (e.g. an
/// `XDG_CONFIG_HOME` under `/tmp` in CI).
string[] existingPaths(const string[] paths)
{
    import std.file : exists;
    string[] result;
    foreach (p; paths) if (exists(p)) result ~= p;
    return result;
}

/// The directory nano-coder was started in, captured once before anything
/// can change it; relative credential locations resolve against it.
immutable string launchCwd;

shared static this()
{
    import std.exception : collectException;
    import std.file : getcwd;
    string d;
    // No cwd (deleted directory): relative credential paths then can't be pinned and stay unresolved.
    if (collectException(getcwd(), d) is null) launchCwd = d;
}

/// Absolute system paths never readable (root-only on most systems anyway).
immutable string[] systemDenyRead = ["/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/etc/master.passwd"];

/// System and toolchain directories `read_confine = "workspace"` still reads.
/// `/var` and `/private` are granted only in parts: homes live under
/// `/var/home` on ostree/bootc distros, and a whole-`/var` grant would make
/// the home readable. macOS needs `/private/var/db` (timezone),
/// `/private/var/select` (`sh`) and `/private/var/folders` (per-user temp).
immutable string[] systemReadDirs = ["/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32", "/etc", "/opt",
    "/nix", "/snap", "/proc", "/sys", "/dev", "/run", "/var/lib", "/var/cache", "/var/tmp", "/var/run", "/var/db",
    "/var/select", "/var/folders", "/private/etc", "/private/tmp", "/private/var/db", "/private/var/select",
    "/private/var/folders", "/System", "/Library", "/Applications", "/Developer", "/Library/Developer", "/tmp"];

/// `roots` without any root that contains one of `homes` (as given and
/// canonical), so a system grant can never re-open the home directory.
string[] withoutHomeAncestors(const string[] roots, const string[] homes) pure nothrow
{
    string[] result;
    foreach (r; roots)
        if (!homes.any!(h => h.length && within(h, r))) result ~= r;
    return result;
}

/// Toolchain installs and config under `$HOME` that `read_confine =
/// "workspace"` still reads (on top of `toolCacheDirs`).
immutable string[] homeReadDirs = [".cargo", ".rustup", ".local/bin", ".local/lib", ".local/share/mise",
    ".local/share/pnpm", ".config/mise", ".nvm", ".volta", ".bun", ".deno", ".dub", ".m2", ".gradle", ".npm",
    ".npmrc", ".cache", "go", ".sdkman", ".pyenv", ".rbenv", ".ghcup", ".gitconfig", ".config/git",
    ".gitignore_global", "Library/Caches", "Library/pnpm", ".yarnrc", ".yarnrc.yml", ".yarn"];

/// What a sandboxed command may read: the mode, the paths it never reads
/// (absolute; each also in canonical form when that differs) and, in
/// `workspace` mode, the roots it may read.
struct ReadPlan
{
    /// The confinement mode.
    ReadConfine confine = ReadConfine.off;
    /// Paths (and everything below) that are never readable.
    string[] denied;
    /// `workspace` mode: the only readable roots (before removing `denied`).
    string[] readable;
}

/// Single device nodes commands need for I/O (a file each, safe in every mode).
immutable string[] deviceNodes = ["/dev/null", "/dev/zero", "/dev/tty", "/dev/stdout", "/dev/stderr",
    "/dev/ptmx", "/dev/dtracehelper"];

/// The default byte cap of a command's private `/dev/shm` (1 GiB).
enum ulong defaultShmSize = 1UL << 30;

/// Device directories granted as a subtree. Only `/dev/fd`: its entries are the
/// process's own open descriptors. `/dev/pts` and `/dev/shm` are host-shared and
/// deliberately excluded; grant them through `writable` if really needed.
immutable string[] deviceDirs = ["/dev/fd"];

/// The read-deny paths given at launch (issue #620): `env` is a path list
/// separated like `PATH` (`:`, or `;` on Windows) from
/// `NANO_CODER_SANDBOX_DENY_READ`, `flags` the `--deny-read` values. Empty
/// entries are dropped. The result is appended to `[sandbox] deny_read`.
string[] launchDenyRead(string env, const string[] flags) pure nothrow
{
    version (Windows) enum sep = ';'; else enum sep = ':';
    // Split on the byte, not a decoded char, so this stays `nothrow`.
    string[] r;
    size_t start;
    foreach (i; 0 .. env.length + 1)
        if (i == env.length || env[i] == sep)
        {
            if (i > start) r ~= env[start .. i];
            start = i + 1;
        }
    foreach (f; flags) if (f.length) r ~= f;
    return r;
}

unittest // launchDenyRead: env list split like PATH, flags appended, empties dropped
{
    version (Windows) {} else
    {
        assert(launchDenyRead("", []).length == 0);
        assert(launchDenyRead("/a/s.env::~/k", ["/c.toml", ""]) == ["/a/s.env", "~/k", "/c.toml"]);
    }
}

struct SandboxConfig
{
    SandboxMode mode;
    /// Extra writable paths (`~/…`, absolute, or relative to the working directory).
    string[] writable;
    /// Allow outbound network connections.
    bool network = true;
    /// In workspace mode, also allow writes to package-manager caches.
    bool toolCaches = true;
    /// Whether the config file named a `mode` (so an explicit `off` can be
    /// told apart from no setting at all; issue #118).
    bool modeSet;
    /// How far reads are confined (`read_confine`; issue #333).
    ReadConfine readConfine = ReadConfine.secrets;
    /// Extra paths never readable, on top of `defaultDenyRead` (`deny_read`).
    string[] denyRead;
    /// Extra readable paths in `read_confine = "workspace"` (`readable`).
    string[] readable;
    /// Linux: the byte cap of each command's private `/dev/shm` tmpfs
    /// (`shm_size`; issue #437).
    ulong shmSize = defaultShmSize;
    /// Linux: whether the startup probe (`nano.landlock.shmProbe`) found a
    /// private `/dev/shm` possible; set by the caller, never from config.
    bool privateShm;
    /// The egress allowlist (`allow_hosts`, issue #334), `@default` expanded
    /// when the proxy starts. Set (even empty), it replaces `network`.
    string[] allowHosts;
    /// Whether the config named `allow_hosts`.
    bool allowHostsSet;
    /// The port of the running egress proxy (`nano.egress_proxy`), set by the
    /// caller once it started; 0 when it isn't running, which blocks the
    /// network (fail closed).
    ushort proxyPort;
    /// The per-session secret clients must present to the egress proxy
    /// (`Proxy-Authorization`), so a command in another session's sandbox
    /// can't borrow this session's allowlist through the shared loopback.
    string proxyToken;

    /// Whether sandboxed commands may connect anywhere: `network`, unless an
    /// `allow_hosts` list sends them through the egress proxy.
    bool networkOpen() const pure nothrow { return allowHostsSet ? false : network; }

    /// The egress proxy port commands may (only) connect to, or 0.
    ushort egressPort() const pure nothrow { return allowHostsSet && allowHosts.length ? proxyPort : 0; }

    /// Whether `allow_hosts` asks for the egress proxy (a non-empty list).
    bool wantsProxy() const pure nothrow { return active && allowHostsSet && allowHosts.length > 0; }

    /// The variables that point a sandboxed command at the egress proxy
    /// (`nano.egress.proxyEnv`), or none when it doesn't run.
    string[string] egressEnv() const
    {
        if (!active || !egressPort) return null;
        import std.process : environment;
        string[string] current;
        if (auto v = environment.get("GIT_CONFIG_COUNT")) current["GIT_CONFIG_COUNT"] = v;
        import nano.egress : proxyEnv;
        return proxyEnv(egressPort, current, proxyToken);
    }

    /// A copy with its own arrays (hooks keep one for the session).
    SandboxConfig dup() const pure
    {
        SandboxConfig c = { mode: mode, writable: writable.dup, network: network, toolCaches: toolCaches,
            modeSet: modeSet, readConfine: readConfine, denyRead: denyRead.dup, readable: readable.dup, shmSize: shmSize,
            privateShm: privateShm, allowHosts: allowHosts.dup, allowHostsSet: allowHostsSet, proxyPort: proxyPort,
            proxyToken: proxyToken };
        return c;
    }

    /// From the `[sandbox]` table; throws on a bad mode or type.
    static SandboxConfig fromJSON(JSONValue v) pure
    {
        SandboxConfig c;
        if (v.type != JSONType.object) return c;
        if (auto x = "mode" in v) { c.mode = parseMode(x.str); c.modeSet = true; }
        if (auto x = "writable" in v) foreach (w; x.arrayNoRef) c.writable ~= w.str;
        if (auto x = "network" in v) c.network = x.boolean;
        if (auto x = "tool_caches" in v) c.toolCaches = x.boolean;
        if (auto x = "read_confine" in v) c.readConfine = parseReadConfine(x.str);
        if (auto x = "deny_read" in v) foreach (w; x.arrayNoRef) c.denyRead ~= w.str;
        if (auto x = "readable" in v) foreach (w; x.arrayNoRef) c.readable ~= w.str;
        if (auto x = "allow_hosts" in v)
        {
            if (x.type != JSONType.array)
                throw new Exception("sandbox.allow_hosts must be a list of host names (e.g. [\"@default\", \"example.com\"])");
            foreach (w; x.arrayNoRef) c.allowHosts ~= w.str;
            c.allowHostsSet = true;
            import nano.egress : parsePatterns;
            import nano.result : errOption;
            import nano.option : orElse;
            if (auto e = parsePatterns(c.allowHosts).errOption.orElse(null)) throw new Exception("sandbox." ~ e);
        }
        if (auto x = "shm_size" in v)
        {
            if (x.type != JSONType.integer || x.integer < 0)
                throw new Exception("sandbox.shm_size must be a non-negative number of bytes "
                    ~ "(0 turns off the private /dev/shm)");
            c.shmSize = x.integer;
        }
        return c;
    }

    bool active() const pure nothrow { return mode != SandboxMode.off; }

    /// Canonical paths commands may write to when run in `cwd`.
    string[] writableRoots(string cwd) const
    {
        return writableRootsIn(cwd, homeDir());
    }

    /// `writableRoots` with `home` as the home directory (tests pass a temp one).
    string[] writableRootsIn(string cwd, string home) const
    {
        string[] roots;
        void add(string path)
        {
            // Never grant `/` (e.g. TMPDIR=/ or a symlink resolving there).
            auto r = canonicalize(path);
            if (r !is null && r != "/" && !roots.canFind(r)) roots ~= r;
        }
        auto cwdReal = canonicalize(cwd);
        if (cwdReal is null) cwdReal = cwd;
        if (mode == SandboxMode.workspace)
        {
            if (cwd != "/") add(cwd);
            foreach (d; trustedGitDirs(cwd)) add(d);
            if (toolCaches && home.length)
            {
                auto homeReal = canonicalize(home);
                foreach (cache; toolCacheDirs)
                {
                    auto path = joinPath(home, cache);
                    ensureDir(path);
                    // A cache symlinked outside home would widen the grant.
                    auto r = canonicalize(path);
                    if (r !is null && r != "/" && homeReal !is null && within(r, homeReal)) add(r);
                }
                foreach (cache; toolCacheFiles)
                {
                    auto path = joinPath(home, cache);
                    ensureFile(path);
                    auto r = canonicalize(path);
                    if (r !is null && r != "/" && homeReal !is null && within(r, homeReal)) add(r);
                }
            }
        }
        auto temp = tempDirectory();
        add(temp);
        // macOS per-user temp: $TMPDIR is .../T/; its sibling C/ holds caches.
        if (auto t = canonicalize(temp))
            if (t.endsWith("/T"))
                if (auto p = parentOf(t)) add(p);
        // Apple tools (sips, the xcrun shim behind /usr/bin/git) use the
        // per-user temp and cache dirs whatever TMPDIR says: grant them when
        // TMPDIR points elsewhere too (issue #406), or sips fails and every
        // git call pays an uncached xcrun lookup.
        {
            import nano.safeio : darwinUserTempDir;
            if (auto t = canonicalize(darwinUserTempDir()))
                if (t.endsWith("/T"))
                    if (auto p = parentOf(t)) add(p);
        }
        add("/tmp");
        add("/var/tmp");
        foreach (d; deviceNodes) add(d);
        if (mode == SandboxMode.workspace) foreach (d; deviceDirs) add(d);
        foreach (extra; writable)
        {
            bool tilde = extra.startsWith("~/") && home.length;
            bool relative = !tilde && !extra.startsWith("/");
            auto path = tilde ? joinPath(home, extra[2 .. $]) : joinPath(cwd, extra);
            ensureDir(path);
            if (relative)
            {
                // A relative extra names a workspace subdirectory; a symlink
                // escaping the workspace must not widen the grant.
                auto r = canonicalize(path);
                if (r !is null && r != "/" && within(r, cwdReal)) add(r);
            }
            else add(path);
        }
        return roots;
    }

    /// Whether the sandbox would let a command write `path` (for the file
    /// tools, which run in-process).
    bool allowsWrite(string path, string cwd) const
    {
        if (!active) return true;
        auto full = path.startsWith("/") ? path : joinPath(cwd, path);
        // Resolve the deepest existing ancestor, so symlinks can't escape.
        string[] rest;
        string existing = full;
        string resolved;
        while (true)
        {
            if (auto r = canonicalize(existing))
            {
                resolved = r;
                foreach_reverse (part; rest) resolved = joinPath(resolved, part);
                break;
            }
            auto parent = parentOf(existing);
            auto name = baseOf(existing);
            if (parent is null || name is null) return false;
            rest ~= name;
            existing = parent;
        }
        resolved = normalize(resolved);
        foreach (root; writableRoots(cwd))
            if (within(resolved, root)) return true;
        return false;
    }

    /// The repository's git dirs that may be granted for `cwd`, canonical.
    /// A poisoned `.git` file can point at an unrelated repository: only git
    /// dirs inside the workspace, whose repo contains it, or that git ties
    /// back to this worktree qualify. Used for both write and read grants.
    static string[] trustedGitDirs(string cwd)
    {
        auto cwdReal = canonicalize(cwd);
        if (cwdReal is null) cwdReal = cwd;
        string[] real_;
        foreach (d; gitDirs(cwd))
            if (auto r = canonicalize(d)) real_ ~= r;
        bool worktreeOfCwd;
        foreach (r; real_) worktreeOfCwd = worktreeOfCwd || worktreeBackpointerWithin(r, cwdReal);
        string[] result;
        foreach (r; real_)
        {
            auto parent = parentOf(r);
            if (within(r, cwdReal) || (parent !is null && within(cwdReal, parent)) || worktreeOfCwd)
                if (!result.canFind(r)) result ~= r;
        }
        return result;
    }

    /// Whether reads are confined at all.
    bool confinesReads() const pure nothrow { return active && readConfine != ReadConfine.off; }

    /// The read plan for commands run in `cwd` (issue #333).
    ReadPlan readPlan(string cwd) const
    {
        return readPlanWith(cwd, () => writableRoots(cwd));
    }

    /// `readPlan` with the writable roots supplied by `roots`, called only when
    /// the plan needs them, so one command computes them once (issue #410).
    ReadPlan readPlanWith(string cwd, scope string[] delegate() @safe roots, string execCwd = null) const
    {
        import std.process : environment;
        return readPlanWith(cwd, roots, (k) => environment.get(k), execCwd);
    }

    /// `readPlanWith` with the environment read through `getEnv`, so tests can
    /// supply relocated credential variables without touching the process.
    /// `execCwd`, when set, is the directory the command really runs in (a
    /// background process may run outside `cwd`): its relative credential
    /// variables resolve there, so they are denied there too (issue #490).
    ReadPlan readPlanWith(string cwd, scope string[] delegate() @safe roots,
        scope string delegate(string) @safe getEnv, string execCwd = null) const
    {
        ReadPlan p;
        if (!confinesReads) return p;
        p.confine = readConfine;
        auto home = homeDir();
        // `/` is never a readable grant, but it is a valid denial.
        void addTo(ref string[] list, string path, bool keepRoot = false)
        {
            auto n = normalize(path);
            if (n.length && (keepRoot || n != "/") && !list.canFind(n)) list ~= n;
            auto r = canonicalize(path);
            if (r !is null && (keepRoot || r != "/") && !list.canFind(r)) list ~= r;
        }
        string expand(string x)
        {
            if (x.startsWith("~/") && home.length) return joinPath(home, x[2 .. $]);
            return joinPath(cwd, x);
        }
        if (home.length) foreach (d; defaultDenyRead) addTo(p.denied, joinPath(home, d), true);
        {
            // Children inherit relative credential variables and resolve them
            // against their own cwd, which ACP can move away from the launch dir.
            auto bases = [launchCwd, cwd];
            if (execCwd.length) bases ~= execCwd;
            foreach (base; bases)
                foreach (d; existingPaths(relocatedCredentialPaths(home, base, getEnv)))
                    addTo(p.denied, d, true);
        }
        foreach (d; systemDenyRead) addTo(p.denied, d, true);
        foreach (d; denyRead) addTo(p.denied, expand(d), true);
        if (readConfine == ReadConfine.workspace)
        {
            string[] sys;
            foreach (d; systemReadDirs) addTo(sys, d);
            string[] homes = home.length ? [normalize(home)] : null;
            if (home.length) if (auto hc = canonicalize(home)) homes ~= hc;
            p.readable ~= withoutHomeAncestors(sys, homes);
            if (home.length)
            {
                foreach (d; homeReadDirs) addTo(p.readable, joinPath(home, d));
                foreach (d; toolCacheDirs) addTo(p.readable, joinPath(home, d));
                foreach (f; toolCacheFiles) addTo(p.readable, joinPath(home, f));
            }
            if (cwd != "/") addTo(p.readable, cwd);
            foreach (d; trustedGitDirs(cwd)) addTo(p.readable, d);
            foreach (r; roots()) addTo(p.readable, r);
            foreach (x; readable) addTo(p.readable, expand(x));
        }
        return p;
    }

    /// The literal denied paths hiding entries from `grep`/`glob` walks
    /// (the policy's per-entry filter), so a search of `~` skips `~/.ssh`
    /// the way the OS sandbox does. Literal paths, matched with
    /// `withinDenied`: never rule text, which would strip trailing spaces
    /// and read `*`/`[` as globs.
    string[] readDeniedPaths(string cwd) const
    {
        return readPlan(cwd).denied;
    }

    /// Why the sandbox would not let a command read `path`, or null (for the
    /// file tools, which run in-process). Checks the path as given and with
    /// symlinks resolved, so a link can't reach a denied target.
    string readRefusal(string path, string cwd) const
    {
        if (!confinesReads) return null;
        auto full = normalize(path.startsWith("/") ? path : joinPath(cwd, path));
        auto resolved = resolveDeepest(full);
        auto plan = readPlan(cwd);
        foreach (p; [full, resolved])
        {
            if (p is null) continue;
            foreach (d; plan.denied)
                if (withinDenied(p, d))
                    return format("%s is outside what the %s sandbox may read: credentials and secrets (%s) are "
                        ~ "never readable", path, mode.modeName, d);
            if (plan.confine == ReadConfine.workspace && !plan.readable.any!(r => within(p, r)))
                return format("%s is outside what the %s sandbox may read: only the workspace, system and toolchain "
                    ~ "directories, caches and `readable` paths are", path, mode.modeName);
        }
        return null;
    }

    /// A short description for messages to the model.
    string describe(string cwd) const
    {
        string[] shown;
        size_t total;
        foreach (r; writableRoots(cwd))
        {
            if (within(r, "/dev")) continue;
            ++total;
            if (shown.length < 6) shown ~= r;
        }
        auto more = total - shown.length;
        string reads;
        final switch (readConfine)
        {
            case ReadConfine.secrets: reads = "; they cannot read credentials or secrets (~/.ssh, ~/.aws, ~/.config/gh, ...)"; break;
            case ReadConfine.workspace: reads = "; they can read only the workspace, system and toolchain directories, caches and `readable` paths"; break;
            case ReadConfine.off: break;
        }
        return format("commands run in a %s sandbox: they can write only to %s%s%s%s", mode.modeName, shown.join(", "),
            more > 0 ? format(" and %s cache directories", more) : "",
            networkOpen ? "" : egressPort
                ? "; outbound network goes only to the hosts in [sandbox] allow_hosts, through a proxy"
                : "; outbound network is blocked", reads);
    }

    /// Why `command` refuses to run in `cwd` on Linux because a denied path
    /// sits inside a writable root (issue #333), or null. Shared with
    /// `applyFailure` so the startup probe reports it instead of throwing.
    string overlapRefusal(string cwd) const
    {
        version (linux)
        {
            auto roots = writableRoots(cwd);
            return overlapRefusalOf(roots, readPlanWith(cwd, () => roots));
        }
        else
            return null;
    }

    /// `overlapRefusal` for writable `roots` and read `plan` already computed.
    static string overlapRefusalOf(const string[] roots, const ReadPlan plan)
    {
        version (linux)
        {
            if (plan.confine == ReadConfine.off) return null;
            return deniedInsideWritable(roots, plan.denied);
        }
        else
            return null;
    }

    /// The argv that runs `shell -c script` inside the sandbox; throws when the
    /// sandbox can't be applied here (fail closed). Grants come from `cwd`;
    /// `execCwd` (when the command runs elsewhere) adds its credential denials.
    /// `setup` is an argv prefix that runs first, inside the sandbox, and execs
    /// the shell (see `nugetConfigSetup`).
    string[] command(string shell, string script, string cwd, string execCwd = null, const string[] setup = null) const
    {
        auto run = setup ~ [shell, "-c", script];
        version (OSX)
        {
            enum sandboxExec = "/usr/bin/sandbox-exec";
            import std.file : exists;
            if (!exists(sandboxExec)) throw new Exception("sandbox unavailable: " ~ sandboxExec ~ " not found");
            auto roots = writableRoots(cwd);
            return [sandboxExec, "-p", profile(roots, readPlanWith(cwd, () => roots, execCwd))] ~ run;
        }
        else version (linux)
        {
            import nano.landlock : check, argv;
            if (auto e = check(networkOpen)) throw new Exception(e);
            // Discover the writable roots once per command (issue #410): never
            // cached across commands, so no grant outlives the state it saw.
            auto roots = writableRoots(cwd);
            auto plan = readPlanWith(cwd, () => roots, execCwd);
            if (auto e = overlapRefusalOf(roots, plan)) throw new Exception(e);
            auto reads = plan.confine == ReadConfine.off ? null
                : landlockReadRoots(plan, (string d) => listDir(d), (string d) => isDir(d), roots,
                    (string d) => canonicalize(d));
            // A write root holding a denied path is split too, so the denied
            // path can't be renamed or linked out from under the read rules.
            auto writes = plan.confine == ReadConfine.off ? roots
                : landlockWriteRoots(roots, plan.denied, (string d) => listDir(d),
                    (string d) => isDir(d), (string d) => isSymlink(d));
            return argv(networkOpen, privateShm ? shmSize : 0, writes, plan.confine != ReadConfine.off, reads, run,
                egressPort);
        }
        else
            throw new Exception("sandbox unavailable on this platform");
    }

    /// The Seatbelt profile for writable `roots` and read `plan`.
    string profile(const string[] roots, const ReadPlan plan = ReadPlan.init) const
    {
        string allowed;
        foreach (root; roots)
            allowed ~= format(" (%s %s)", isDir(root) ? "subpath" : "literal", quote(root));
        // Roots are listed literally (including /dev/tty); no broad ^/dev/tty
        // regex, which would also grant serial/USB nodes.
        auto p = "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*" ~ allowed ~ ")\n";
        p ~= seatbeltNetRules(networkOpen, egressPort, wantsProxy);
        return p ~ seatbeltReadRules(plan);
    }
}

/// The Seatbelt network rules: none when the network is open; with the
/// egress proxy on `proxyPort`, outbound IP connections only to that port on
/// localhost (issue #334); with `allow_hosts` set but the proxy not running
/// (`proxyWanted`, no port), none at all (fail closed); otherwise only to
/// localhost.
string seatbeltNetRules(bool network, ushort proxyPort, bool proxyWanted = false) pure
{
    if (network) return null;
    if (proxyWanted && !proxyPort) return "(deny network-outbound (remote ip))\n";
    return format("(deny network-outbound (remote ip))\n(allow network-outbound (remote ip \"localhost:%s\"))\n",
        proxyPort ? format("%s", proxyPort) : "*");
}

unittest // issue #334: the proxy port is the only outbound IP destination
{
    assert(seatbeltNetRules(true, 4242) is null);
    assert(seatbeltNetRules(false, 0) == "(deny network-outbound (remote ip))\n(allow network-outbound (remote ip \"localhost:*\"))\n");
    assert(seatbeltNetRules(false, 4242) == "(deny network-outbound (remote ip))\n(allow network-outbound (remote ip \"localhost:4242\"))\n");
    // The proxy failed to start: no localhost exception either.
    assert(seatbeltNetRules(false, 0, true) == "(deny network-outbound (remote ip))\n");
    assert(seatbeltNetRules(false, 4242, true) == seatbeltNetRules(false, 4242));
}

unittest // issue #334: allow_hosts replaces network and fails closed without the proxy
{
    import nano.toml : parseToml;
    import nano.result : unwrap;
    auto c = SandboxConfig.fromJSON(parseToml("mode = \"workspace\"\nallow_hosts = [\"@default\", \"example.com:8443\"]").unwrap("valid TOML"));
    assert(c.allowHostsSet && c.allowHosts == ["@default", "example.com:8443"] && c.wantsProxy);
    assert(!c.networkOpen && c.egressPort == 0 && c.egressEnv() is null, "no proxy yet: blocked");
    assert(!c.profile(null).canFind("localhost"), "no proxy yet: no localhost exception");
    c.proxyPort = 4242;
    assert(c.dup.egressPort == 4242 && c.egressEnv()["HTTPS_PROXY"] == "http://127.0.0.1:4242");
    c.proxyToken = "t0k";
    assert(c.dup.egressEnv()["HTTPS_PROXY"] == "http://nano:t0k@127.0.0.1:4242", "the session token reaches commands");
    assert(c.describe("/").canFind("allow_hosts"));
    assert(c.profile(null).canFind(`(allow network-outbound (remote ip "localhost:4242"))`));
    auto empty = SandboxConfig.fromJSON(parseToml("allow_hosts = []").unwrap("valid TOML"));
    assert(!empty.networkOpen && !empty.wantsProxy && empty.egressPort == 0);
    import std.exception : collectExceptionMsg;
    assert(collectExceptionMsg(SandboxConfig.fromJSON(parseToml("allow_hosts = [\"bad host\"]").unwrap("valid TOML")))
        .canFind("bad host"));
    assert(SandboxConfig.fromJSON(parseToml("network = false").unwrap("valid TOML")).egressPort == 0);
}

/// The Seatbelt rules confining reads to `plan` (appended after the write
/// rules; later rules win). `workspace` mode denies every read, re-allows
/// `/` itself and the readable roots (and metadata
/// of their ancestors, for `getcwd`/`realpath`); every mode then denies the
/// secret paths. `subpath` covers a path itself, so files work too. Writes
/// to the denied paths and their ancestors' entries are denied as well, so a
/// command can't rename or link a secret out from under the read deny.
string seatbeltReadRules(const ReadPlan plan) pure
{
    import std.array : appender;
    auto o = appender!string;
    final switch (plan.confine)
    {
        case ReadConfine.off: return null;
        case ReadConfine.secrets: break;
        case ReadConfine.workspace:
            // Deny every read, then re-allow the planned roots: the profile
            // starts from (allow default), so a narrower deny would leave other
            // roots (e.g. a mount at /mnt) readable outside the allow-list.
            o ~= "(deny file-read* (subpath \"/\"))\n(allow file-read* (literal \"/\"))\n";
            string[] ancestors;
            foreach (r; plan.readable)
                for (auto a = parentOf(r); a !is null && a != "/"; a = parentOf(a))
                    if (!ancestors.canFind(a)) ancestors ~= a;
            if (ancestors.length)
            {
                o ~= "(allow file-read-metadata";
                foreach (a; ancestors) o ~= " (literal " ~ quote(a) ~ ")";
                o ~= ")
";
            }
            if (plan.readable.length)
            {
                o ~= "(allow file-read*";
                foreach (r; plan.readable) o ~= " (subpath " ~ quote(r) ~ ")";
                o ~= ")
";
            }
            break;
    }
    if (plan.denied.length)
    {
        o ~= "(deny file-read*";
        foreach (d; plan.denied) o ~= " (subpath " ~ quote(d) ~ ")";
        o ~= ")
";
        // A read deny is path-based: renaming or hard-linking a denied path
        // (or a directory above it) to another name would move the secret out
        // from under it. Deny writes to the denied paths themselves and to
        // their ancestors' own entries (`literal`: files can still be created
        // in those directories), so rename, unlink and link are refused.
        o ~= "(deny file-write*";
        foreach (d; plan.denied) o ~= " (subpath " ~ quote(d) ~ ")";
        string[] above;
        foreach (d; plan.denied)
            for (auto a = parentOf(d); a !is null && a != "/"; a = parentOf(a))
                if (!above.canFind(a)) above ~= a;
        foreach (a; above) o ~= " (literal " ~ quote(a) ~ ")";
        o ~= ")
";
    }
    return o.data;
}

/// The Landlock read roots for `plan`. Landlock only allows, so a denied path
/// is removed by splitting each readable root that contains one into its
/// children (from `list`) until no granted root contains a denied path; the
/// denied paths and their ancestors are then simply not granted. `secrets`
/// mode starts from `/`, `workspace` mode from `plan.readable` plus the
/// writable `roots` (which get no read rights of their own, so a write root
/// containing a denied path, e.g. cwd = $HOME, is split the same way).
string[] landlockReadRoots(const ReadPlan plan, scope string[] delegate(string) @safe list,
    scope bool delegate(string) @safe isDirectory, const string[] roots = null,
    scope string delegate(string) @safe resolve = null)
{
    string[] result;
    bool[string] expanded; // directories already split: symlink cycles stop here
    void grant(string root, size_t depth)
    {
        // The helper opens each rule's path following symlinks, so judge (and
        // grant) the resolved target: `alias -> private` must not grant `private`.
        if (resolve !is null)
        {
            auto real_ = resolve(root);
            // An unresolvable root (a dangling link `stale -> missing`, a
            // loop) can't be opened by the helper: granting it would fail
            // every sandboxed command, so it gets no rule (it holds nothing).
            if (real_ is null) return;
            // A symlink found while splitting (`/work/escape -> ~/other`)
            // was never approved: in workspace mode its target must lie in
            // an approved root. Approved roots (depth 0) keep their targets.
            if (depth > 0 && real_ != root && plan.confine == ReadConfine.workspace
                && !plan.readable.any!(r => within(real_, r)) && !roots.any!(r => within(real_, r)))
                return;
            root = real_;
        }
        if (plan.denied.any!(d => within(root, d))) return;
        if (!plan.denied.any!(d => within(d, root) && d != root))
        {
            if (!result.canFind(root)) result ~= root;
            return;
        }
        // A denied path lies strictly below: grant the children instead.
        if (depth > 64 || root in expanded || !isDirectory(root)) return;
        expanded[root] = true;
        foreach (child; list(root)) grant(joinPath(root, child), depth + 1);
    }
    final switch (plan.confine)
    {
        case ReadConfine.off: return null;
        case ReadConfine.secrets: grant("/", 0); break;
        case ReadConfine.workspace:
            foreach (r; plan.readable) grant(r, 0);
            foreach (r; roots) grant(r, 0);
            break;
    }
    return result;
}

/// Why Landlock can't confine reads with these roots, or null (issue #333).
/// Landlock denies reads by path, but a writable directory lets a command
/// hard-link a denied file to a new name in the same directory (MAKE_REG
/// suffices, REFER is not checked) and read it through the alias. A guarded
/// layout also breaks ordinary unlink/rename and create-then-read. So on Linux
/// a denied path inside a writable root (a workspace `deny_read`, or cwd =
/// $HOME or an ancestor of a default-denied path) fails closed.
string deniedInsideWritable(const string[] roots, const string[] denied) pure
{
    foreach (r; roots)
    {
        auto root = r.length > 1 && r[0] == '!' ? r[1 .. $] : r;
        foreach (d; denied)
            if (d != root && within(d, root))
                return format("sandbox refused: the denied read path %s lies inside the writable directory %s, "
                    ~ "and Landlock can't stop a command from linking it to a readable name there. Move the secret "
                    ~ "out of the workspace (or run from a directory that doesn't contain it), or set "
                    ~ "read_confine = \"off\"", d, root);
    }
    return null;
}

/// Marks a Landlock write root that holds a denied path: it keeps its create
/// and write rights but not REMOVE_*/REFER, so nothing in it (the denied
/// path or a directory above it) can be renamed, unlinked or linked away.
enum guardedRoot = "!";

/// The Landlock write roots for `roots`, split around `denied` (issue #333).
/// Read denial is path-based, so a writable root holding a denied path would
/// let a command `mv private pub` and read `pub/key`. Such a root (and every
/// directory between it and the denied path) is granted guarded
/// (`guardedRoot` prefix, see `nano.landlock.ruleSet`); its other children
/// keep full rights. The denied path itself gets no rule. Symlinks met while
/// splitting are skipped: a rule follows links, so `ws/l -> /etc` would grant
/// `/etc`. Fails closed: an unlistable directory grants none of its children.
string[] landlockWriteRoots(const string[] roots, const string[] denied, scope string[] delegate(string) @safe list,
    scope bool delegate(string) @safe isDirectory, scope bool delegate(string) @safe isLink)
{
    string[] result;
    void add(string r) { if (!result.canFind(r)) result ~= r; }
    void split(string root, size_t depth)
    {
        if (denied.any!(d => withinDenied(root, d))) return;
        if (!denied.any!(d => withinDenied(d, root) && d != root)) { add(root); return; }
        add(guardedRoot ~ root);
        if (depth > 64 || !isDirectory(root)) return;
        foreach (child; list(root))
        {
            auto c = joinPath(root, child);
            if (!isLink(c)) split(c, depth + 1);
        }
    }
    foreach (r; roots) split(r, 0);
    return result;
}

/// Entry names of directory `d` (none when it can't be listed).
string[] listDir(string d)
{
    import std.file : dirEntries, SpanMode;
    import std.exception : collectException;
    string[] names;
    // Unlistable: none of its children are granted, which fails closed.
    collectException({
        foreach (e; dirEntries(d, SpanMode.shallow, false))
            if (auto b = baseOf(e.name)) names ~= b;
    }());
    return names;
}

/// The most bytes of a result's head and of its tail `setuidBlockedPath`
/// scans: a spawn error is near either end, and a result can be megabytes.
enum size_t setuidScanBytes = 64 * 1024;

/// The anchor of the setuid hint `setuidHint` appends to a bash result
/// (also the `stats reminders` marker of kind `setuid_blocked`).
enum setuidHintPrefix = "note: macOS sandbox can't run setuid programs (";

/// The one-line hint for a sandboxed command whose exec of the setuid
/// program `path` was refused (issue #492): it tells the agent the failure
/// is the platform's, not its code's.
string setuidHint(string path) pure
{
    return setuidHintPrefix ~ path
        ~ "); this isn't a bug in your code — see docs/permissions-sandbox.md#macos-limits";
}

/// Where the setuid hint the bash tool generated starts in `result`, or -1.
/// Only a hint that is the last paragraph, right after the tool's own
/// `Exit code: N` trailer (and optional sandbox `Note:` line), counts, so
/// command output that merely quotes the hint is never tagged or cut.
ptrdiff_t generatedSetuidHintAt(string result) pure
{
    import std.string : lastIndexOf, indexOf;
    auto at = result.lastIndexOf("\n\n" ~ setuidHintPrefix);
    if (at < 0 || result.indexOf('\n', at + 2) >= 0) return -1;
    auto ec = result[0 .. at].lastIndexOf("\n\nExit code: ");
    if (ec < 0) return -1;
    auto trailer = result[ec + 2 .. at];
    auto nl = trailer.indexOf('\n');
    if (nl >= 0 && (!trailer[nl + 1 .. $].startsWith("Note: ") || trailer[nl + 1 .. $].indexOf('\n') >= 0))
        return -1;
    return at;
}

unittest // issue #492: only the generated hint is recognised
{
    auto h = setuidHint("/bin/ps");
    assert(generatedSetuidHintAt("x\n\nExit code: 1\n\n" ~ h) == 15);
    assert(generatedSetuidHintAt("x\n\nExit code: 1\nNote: sandbox.\n\n" ~ h) > 0);
    // Quoted in output: not last, or not after the trailer.
    assert(generatedSetuidHintAt("\n\n" ~ h ~ "\nmore\n\nExit code: 1") == -1);
    assert(generatedSetuidHintAt("cat log\n\n" ~ h) == -1);
    assert(generatedSetuidHintAt("x\n\nExit code: 1\nstuff\n\n" ~ h) == -1);
}

unittest // issue #492: invalid UTF-8 (raw output, split slices) doesn't throw
{
    auto bad = "\xff\xfe execvp() of '/bin/ps' failed: Operation not permitted \xc3";
    assert(setuidBlockedPath(bad, (string p) => p == "/bin/ps") == "/bin/ps");
}

/// The path of a program whose exec `output` reports refused, when
/// `isSetuid` says it is setuid/setgid; null otherwise. Recognises
/// `execvp() of '<path>' failed: Operation not permitted` (shells, env),
/// Node's `spawn[Sync] <path> EPERM` and Python's
/// `[Errno 1] Operation not permitted: '<path>'` and a shell's
/// `bash: [line N: ]<path>: Operation not permitted`. Only the first and last
/// `setuidScanBytes` of `output` are read, so the cost is bounded. Why:
/// macOS refuses setuid exec under any Seatbelt profile, and an agent that
/// isn't told so debugs its own code instead.
string setuidBlockedPath(string output, scope bool delegate(string) @safe isSetuid)
{
    if (output.length > 2 * setuidScanBytes)
    {
        if (auto p = setuidBlockedPath(output[0 .. setuidScanBytes], isSetuid)) return p;
        return setuidBlockedPath(output[$ - setuidScanBytes .. $], isSetuid);
    }
    // Raw bytes (and slices that split a character) would make std.regex
    // throw UTFException; decode lossily so a failure keeps its diagnostic.
    import std.string : representation;
    output = imported!"nano.safeio".lossyText(output.representation);
    import std.regex : ctRegex, matchAll;
    static immutable string[] forms = [
        `execvp\(\) of '([^'\n]+)' failed: Operation not permitted`,
        `spawn(?:Sync)? ([^\n]+?) EPERM`,
        `\[Errno 1\] Operation not permitted: '([^'\n]+)'`,
        `(?:^|\n)(?:[^\s:]*/)?(?:ba|z|k|da)?sh: (?:line \d+: )?(/[^:\n]+): Operation not permitted`,
    ];
    static foreach (f; forms)
        foreach (m; matchAll(output, ctRegex!f))
        {
            auto path = m[1];
            if (isSetuid(path)) return path;
        }
    return null;
}

/// Whether `name` (a path, or a bare name looked up in the system program
/// directories) is a regular file with the setuid or setgid bit.
bool isSetuidProgram(string name)
{
    import nano.safeio : statMode;
    import core.sys.posix.sys.stat : S_ISUID, S_ISGID, S_IFMT, S_IFREG;
    bool check(string p)
    {
        uint mode;
        return statMode(p, mode) && (mode & S_IFMT) == S_IFREG && (mode & (S_ISUID | S_ISGID)) != 0;
    }
    if (name.canFind('/')) return check(name);
    foreach (dir; ["/bin", "/usr/bin", "/sbin", "/usr/sbin"])
        if (check(dir ~ "/" ~ name)) return true;
    return false;
}

unittest // issue #492: the setuid-exec detector
{
    bool fake(string p) { return p == "/bin/ps" || p == "ps" || p == "/usr/bin/sudo"; }
    assert(setuidBlockedPath("bash: line 1: execvp() of '/bin/ps' failed: Operation not permitted\n", &fake) == "/bin/ps");
    assert(setuidBlockedPath("Error: spawnSync ps EPERM\n    at Object.spawnSync", &fake) == "ps");
    assert(setuidBlockedPath("Error: spawn /usr/bin/sudo EPERM", &fake) == "/usr/bin/sudo");
    assert(setuidBlockedPath("bash: /bin/ps: Operation not permitted\n", &fake) == "/bin/ps");
    assert(setuidBlockedPath("out\nbash: line 3: /bin/ps: Operation not permitted", &fake) == "/bin/ps");
    assert(setuidBlockedPath("/bin/sh: /usr/bin/sudo: Operation not permitted", &fake) == "/usr/bin/sudo");
    // Paths with spaces are kept whole, never split on whitespace.
    bool spaced(string p) { return p == "/opt/My Tools/ps"; }
    assert(setuidBlockedPath("Error: spawnSync /opt/My Tools/ps EPERM\n", &spaced) == "/opt/My Tools/ps");
    assert(setuidBlockedPath("Error: spawn /opt/My Tools/ps EPERM", &spaced) == "/opt/My Tools/ps");
    assert(setuidBlockedPath("execvp() of '/opt/My Tools/ps' failed: Operation not permitted", &spaced) == "/opt/My Tools/ps");
    assert(setuidBlockedPath("bash: /opt/My Tools/ps: Operation not permitted", &spaced) == "/opt/My Tools/ps");
    assert(setuidBlockedPath("[Errno 1] Operation not permitted: '/opt/My Tools/ps'", &spaced) == "/opt/My Tools/ps");
    assert(setuidBlockedPath("bash: /usr/bin/id: Operation not permitted", &fake) is null);
    assert(setuidBlockedPath("PermissionError: [Errno 1] Operation not permitted: '/bin/ps'", &fake) == "/bin/ps");
    // Unrelated EPERMs, and refused programs that aren't setuid.
    assert(setuidBlockedPath("rm: /etc/x: Operation not permitted", &fake) is null);
    assert(setuidBlockedPath("Error: EPERM: operation not permitted, open '/etc/x'", &fake) is null);
    assert(setuidBlockedPath("execvp() of '/usr/bin/id' failed: Operation not permitted", &fake) is null);
    // Only the head and tail of a huge output are read.
    import std.array : replicate;
    auto pad = "x".replicate(3 * setuidScanBytes);
    assert(setuidBlockedPath(pad ~ "spawn ps EPERM" ~ pad, &fake) is null);
    assert(setuidBlockedPath(pad ~ "spawn ps EPERM", &fake) == "ps");
    assert(setuidHint("/bin/ps").startsWith(setuidHintPrefix ~ "/bin/ps)"));
}

version (OSX) unittest // issue #492: macOS refuses setuid exec under the generated profile
{
    // If this fails because /bin/ps now runs, macOS lifted the limit:
    // update docs/permissions-sandbox.md#macos-limits and the hint.
    if (skipUnderTempRoot("setuid exec test") || skipInsideOsSandbox("setuid exec test")) return;
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    bool ok;
    string text;
    if (!run(c, ws, "/usr/bin/id -u", ok, text)) return;
    assert(ok, "/usr/bin/id failed under the sandbox: " ~ text);
    if (!run(c, ws, "/bin/ps -o comm= -p $$ 2>&1", ok, text)) return;
    assert(!ok, "/bin/ps ran under the sandbox; macOS lifted the setuid limit: " ~ text);
    assert(setuidBlockedPath(text, (string p) => isSetuidProgram(p)) == "/bin/ps", text);
}

/// Whether `output` of a failed sandboxed command looks like a sandbox denial.
bool looksDenied(scope const(char)[] output) pure nothrow @nogc
{
    static immutable phrases = ["Operation not permitted", "Read-only file system", "Permission denied"];
    foreach (d; phrases)
        if (output.canFind(d)) return true;
    return false;
}

private:

string quote(string path) pure nothrow
{
    return `"` ~ path.replace(`\`, `\\`).replace(`"`, `\"`) ~ `"`;
}

/// `path` equals `root` or lies below it (component-wise).
bool within(string path, string root) pure nothrow
{
    if (root == "/") return path.startsWith("/");
    return path == root || (path.startsWith(root) && path.length > root.length && path[root.length] == '/');
}

/// `within` for denials: on macOS the default filesystem is case-insensitive,
/// so `~/.SSH` names `~/.ssh`; compare case-insensitively there (fails closed).
public bool withinDenied(string path, string root) pure
{
    version (OSX)
    {
        import std.uni : toLower;
        return within(path.toLower, root.toLower);
    }
    else return within(path, root);
}

unittest // denial matching on macOS ignores case (issue #333 review)
{
    version (OSX) assert(withinDenied("/Users/a/.SSH/id", "/Users/a/.ssh"));
    else assert(!withinDenied("/home/a/.SSH/id", "/home/a/.ssh"));
    assert(withinDenied("/etc/x", "/"));
}

string parentOf(string p) pure nothrow
{
    while (p.length > 1 && p[$ - 1] == '/') p = p[0 .. $ - 1];
    if (p == "/" || !p.length) return null;
    foreach_reverse (i, c; p)
        if (c == '/') return i == 0 ? "/" : p[0 .. i];
    return null;
}

string baseOf(string p) pure nothrow
{
    while (p.length > 1 && p[$ - 1] == '/') p = p[0 .. $ - 1];
    if (p == "/" || !p.length) return null;
    foreach_reverse (i, c; p)
        if (c == '/') return p[i + 1 .. $];
    return p;
}

/// Absolute `full` with every symlink resolved, dangling ones included (a
/// link to a missing `~/.aws` still names `~/.aws`); at most 40 hops.
string resolveDeepest(string full)
{
    import nano.paths : components, readLink;
    string[] todo;
    foreach_reverse (c; components(full)) if (c != "/") todo ~= c;
    string cur = "/";
    size_t hops;
    while (todo.length)
    {
        auto name = todo[$ - 1];
        todo = todo[0 .. $ - 1];
        if (name == ".") continue;
        if (name == "..") { auto par = parentOf(cur); cur = par is null ? "/" : par; continue; }
        auto next = joinPath(cur, name);
        auto target = readLink(next);
        if (target !is null && ++hops <= 40)
        {
            foreach_reverse (c; components(target)) if (c != "/") todo ~= c;
            if (target.startsWith("/")) cur = "/";
            continue;
        }
        cur = next;
    }
    return cur;
}

void ensureDir(string path)
{
    // A lock file created as a directory breaks the tool for good (#416), so a
    // known cache file (even one named by an explicit `writable` grant) is
    // created as a file.
    ensurePath(path, isKnownCacheFile(path));
}

/// Create `path` as an empty file (and its parent dirs) when absent.
void ensureFile(string path) { ensurePath(path, true); }

void ensurePath(string path, bool file)
{
    import std.file : exists, mkdirRecurse;
    import std.path : dirName;
    import std.stdio : File;
    try
    {
        if (exists(path)) return;
        if (!file) return mkdirRecurse(path);
        mkdirRecurse(dirName(path));
        // "wx" fails if another process created it meanwhile: never truncate.
        File(path, "wx").close();
    }
    catch (Exception) {} // the sandbox profile still lists the path; a missing one just can't be written
}

string tempDirectory()
{
    import std.process : environment;
    auto t = environment.get("TMPDIR");
    return t.length ? t : "/tmp";
}

/// The repository's git directory and, for a worktree, the shared one.
string[] gitDirs(string cwd) nothrow
{
    import nano.safeio : readToEnd;
    import std.process : pipeProcess, wait, Redirect, Config;
    import std.array : appender;
    try
    {
        auto p = pipeProcess(["git", "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"],
            Redirect.stdout | Redirect.stderr, null, Config.none, cwd);
        auto raw = readToEnd(p.stdout);
        if (wait(p.pid) != 0) return null;
        // Strict decoding: a lossy one would rewrite a non-UTF-8 path into a
        // different directory and grant it write access. Throws into the catch.
        auto output = utf8Text(raw);
        string[] dirs;
        foreach (l; output.idup.splitLines)
            if (l.strip.length) dirs ~= joinPath(cwd, l.strip);
        return dirs;
    }
    catch (Exception) return null; // git missing or not a repository: no extra writable dirs
}

/// Whether `gitDir` is the per-worktree git directory of the worktree rooted
/// at `cwdReal` (its `gitdir` back-pointer resolves into it).
bool worktreeBackpointerWithin(string gitDir, string cwdReal) nothrow
{
    import std.file : readText;
    try
    {
        auto parent = parentOf(readText(joinPath(gitDir, "gitdir")).strip);
        return parent !is null && canonicalize(parent) == cwdReal;
    }
    catch (Exception) return false; // an unreadable gitdir file: not a linked worktree of this repo
}

version (unittest)
{
    /// Whether the checkout sits under a temp root the sandbox always
    /// grants (/tmp, /var/tmp): directories `outsideDir` makes there aren't
    /// outside the sandbox, so escape tests skip, saying why (#358).
    public bool skipUnderTempRoot(string test)
    {
        import std.file : getcwd;
        import nano.safeio : stdErr;
        import nano.safeio : darwinUserTempDir;
        auto cwd = canonicalize(getcwd);
        // The macOS per-user temp/cache root (.../T's parent) is granted
        // whatever TMPDIR says, so a checkout under it is writable too.
        string darwinRoot;
        if (auto t = canonicalize(darwinUserTempDir()))
            if (t.endsWith("/T"))
                if (auto p = parentOf(t)) darwinRoot = p;
        foreach (root; ["/tmp", "/var/tmp", tempDirectory(), darwinRoot])
        {
            if (root.length == 0) continue;
            auto r = canonicalize(root);
            if (r is null || cwd is null || !within(cwd, r)) continue;
            stdErr.writefln("note: skipped %s: the checkout (%s) is under %s, which the sandbox always grants",
                test, cwd, r);
            return true;
        }
        return false;
    }

    /// Whether this process already runs inside an OS sandbox (an agent's
    /// tool call, a Nano Workforce worker), where a nested one can't apply:
    /// tests that need one skip, saying why (#406).
    public bool skipInsideOsSandbox(string test)
    {
        import nano.safeio : processIsSandboxed, stdErr;
        if (!processIsSandboxed()) return false;
        stdErr.writefln("note: skipped %s: this process already runs inside an OS sandbox, which can't nest", test);
        return true;
    }

    /// A fresh directory outside the temp roots (which are always writable);
    /// check `skipUnderTempRoot` first.
    public string outsideDir()
    {
        import std.file : getcwd, mkdirRecurse;
        import std.process : thisProcessID;
        static int n;
        mkdirRecurse(getcwd ~ "/.dub");
        auto d = canonicalize(getcwd ~ "/.dub") ~ format("/sbx-test-%s-%s", thisProcessID, ++n);
        mkdirRecurse(d);
        return d;
    }

    /// Run `script` sandboxed in `cwd`: (success, stdout+stderr), or a skip when
    /// the sandbox can't apply (already inside one), announced unless opted in.
    bool run(const SandboxConfig c, string cwd, string script, out bool ok, out string text)
    {
        import std.process : execute, Config, environment;
        version (linux)
        {
            import nano.safeio : processIsSandboxed, stdErr;
            // An outer sandbox that hides `/` leaves a nested Landlock no
            // read rules, so every command would fail to exec (issue #543).
            // Workspace confinement builds its rules from explicit roots
            // without listing `/`, so it still runs.
            if (c.readConfine != ReadConfine.workspace && processIsSandboxed())
            {
                stdErr.writeln("SKIP sandbox test: this process already runs inside an OS sandbox that hides /, so a nested one can't apply");
                return false;
            }
        }
        auto r = execute(c.command("bash", script, cwd), null, Config.none, size_t.max, cwd);
        text = r.output;
        ok = r.status == 0;
        if (text.canFind("sandbox_apply: Operation not permitted"))
        {
            import nano.safeio : processIsSandboxed, stdErr;
            // Only a process the OS confirms is sandboxed (an agent's tool
            // call, a Nano Workforce worker) skips on its own (issue #406);
            // anywhere else a refused sandbox is a real failure.
            if (environment.get("NANO_SKIP_UNAVAILABLE_SANDBOX_TESTS") is null && !processIsSandboxed())
                assert(false, "OS sandbox cannot be applied inside an already-sandboxed process; containment assertions could not run");
            stdErr.writeln("SKIP sandbox test: this process already runs inside an OS sandbox, which can't nest");
            return false;
        }
        return true;
    }

    void rmTree(string d)
    {
        import std.file : rmdirRecurse, exists;
        if (exists(d)) rmdirRecurse(d);
    }
}

// rust: sandbox.rs::parses_modes
unittest
{
    assert(parseMode("workspace") == SandboxMode.workspace);
    assert(parseMode("read-only") == SandboxMode.readOnly);
    bool threw;
    try parseMode("nope"); catch (Exception) threw = true; // expected: an unknown mode must throw, which is what this test checks
    assert(threw);
    import nano.toml : parseToml;
    import nano.result : unwrap;
    auto c = SandboxConfig.fromJSON(parseToml("mode = \"read-only\"\nnetwork = false").unwrap("valid TOML"));
    assert(c.mode == SandboxMode.readOnly && !c.network && c.toolCaches);
}

// issue #118: precedence flag > env > config > mode-dependent default
unittest
{
    alias W = SandboxMode.workspace, O = SandboxMode.off, R = SandboxMode.readOnly;
    alias S = SandboxSource;
    // Nothing set: headless defaults to workspace, interactive stays off.
    assert(resolveMode("", "", false, O, true) == ResolvedMode(W, S.headlessDefault));
    assert(resolveMode("", "", false, O, false) == ResolvedMode(O, S.interactiveDefault));
    // Explicit off at each level is respected in headless mode.
    assert(resolveMode("off", "", false, O, true) == ResolvedMode(O, S.flag));
    assert(resolveMode("", "off", false, O, true) == ResolvedMode(O, S.env));
    assert(resolveMode("", "", true, O, true) == ResolvedMode(O, S.config));
    // Higher levels win over lower ones.
    assert(resolveMode("off", "read-only", true, W, true) == ResolvedMode(O, S.flag));
    assert(resolveMode("read-only", "off", true, O, false) == ResolvedMode(R, S.flag));
    assert(resolveMode("", "off", true, R, true) == ResolvedMode(O, S.env));
    assert(resolveMode("", "workspace", true, O, false) == ResolvedMode(W, S.env));
    assert(resolveMode("", "", true, R, false) == ResolvedMode(R, S.config));
    import std.exception : assertThrown;
    assertThrown(resolveMode("bogus", "", false, O, true));
    // The config file distinguishes an explicit off from no setting.
    import nano.toml : parseToml;
    import nano.result : unwrap;
    auto off = SandboxConfig.fromJSON(parseToml("mode = \"off\"").unwrap("valid TOML"));
    assert(off.modeSet && off.mode == O);
    assert(resolveMode("", "", off.modeSet, off.mode, true) == ResolvedMode(O, S.config));
    auto none = SandboxConfig.fromJSON(parseToml("network = true").unwrap("valid TOML"));
    assert(!none.modeSet);
    assert(resolveMode("", "", none.modeSet, none.mode, true).mode == W);
}

// issue #118: a headless run with no sandbox configuration confines shell writes
version (HasOsSandbox) unittest
{
    import std.file : exists;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), other = outsideDir();
    scope (exit) { rmTree(ws); rmTree(other); }
    SandboxConfig c;
    c.mode = resolveMode("", "", c.modeSet, c.mode, true).mode;
    c.toolCaches = false;
    assert(c.active);
    auto target = other ~ "/escape.txt";
    bool ok; string text;
    if (run(c, ws, format(`echo x > %s 2>/dev/null; echo done`, target), ok, text))
    {
        assert(text.canFind("done"), text);
        assert(!exists(target), "headless default sandbox let a write escape the workspace: " ~ text);
    }
}

// rust: sandbox.rs::workspace_mode_confines_writes
version (HasOsSandbox) unittest // workspace mode confines writes
{
    import std.file : write, exists;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), other = outsideDir();
    scope (exit) { rmTree(ws); rmTree(other); }
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    auto victim = other ~ "/keep.txt";
    write(victim, "data");
    auto script = format(`echo hi > inside.txt && mkdir -p sub && echo ok > "${TMPDIR:-/tmp}"/nano-sbx-$$ && rm -f "${TMPDIR:-/tmp}"/nano-sbx-$$ && echo x > /dev/null && echo wrote-inside; rm -f %s; echo x > %s/new.txt; true`, victim, other);
    bool ok; string text;
    if (run(c, ws, script, ok, text))
    {
        assert(text.canFind("wrote-inside"), text);
        assert(exists(ws ~ "/inside.txt"));
        assert(exists(victim), "sandboxed rm deleted a file outside the workspace: " ~ text);
        assert(!exists(other ~ "/new.txt"), text);
    }
    assert(c.allowsWrite("inside.txt", ws));
    assert(c.allowsWrite("new/dir/file", ws));
    assert(!c.allowsWrite(victim, ws));
    assert(!c.allowsWrite("../x", ws));
}

version (HasOsSandbox) unittest // redirected toolchain caches are writable in the sandbox (#434)
{
    import std.file : exists;
    import std.process : execute, Config;
    if (skipUnderTempRoot("sandbox cache test") || skipInsideOsSandbox("sandbox cache test")) return;
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    import core.sys.posix.unistd : getuid, getpid;
    import std.process : environment;
    import nano.safeio : processIsSandboxed;
    import std.conv : to;
    // A fresh private root and an empty inherited environment, so every
    // redirected cache is exercised whatever the host sets.
    import nano.safeio : realPath;
    auto root = joinPath(realPath(tempDirectory()), "nano-toolcache-test-" ~ getpid().to!string);
    scope (exit) rmTree(root);
    assert(privateDir(root, getuid()));
    string[string] none;
    auto env = toolCacheEnv(root, none);
    string script;
    foreach (e; redirectedCaches)
    {
        assert(e[0] in env, e[0]);
        script ~= format(`mkdir -p "$%s" && echo ok > "$%s"/nano-sbx-$$ && rm "$%s"/nano-sbx-$$ && `, e[0], e[0], e[0]);
    }
    script ~= "echo cache-writes-ok";
    auto r = execute(c.command("bash", script, ws), env, Config.none, size_t.max, ws);
    if (r.output.canFind("sandbox_apply: Operation not permitted"))
    {
        // Same rule as `run`: only a confirmed-sandboxed process or an explicit opt-out may skip.
        assert(environment.get("NANO_SKIP_UNAVAILABLE_SANDBOX_TESTS") !is null || processIsSandboxed(), r.output);
        return;
    }
    assert(r.status == 0 && r.output.canFind("cache-writes-ok"), r.output);
}

unittest // issue #696: the user's NuGet config stays in effect under a redirected DOTNET_CLI_HOME
{
    import std.algorithm : endsWith;
    import std.file : write, exists, mkdirRecurse, readLink, symlink, remove, dirEntries, SpanMode;
    import std.process : execute, Config;
    import core.sys.posix.unistd : getuid;
    auto base = outsideDir();
    scope (exit) rmTree(base);
    auto home = joinPath(base, "ho me"), root = joinPath(base, "cache");
    auto real_ = joinPath(home, ".nuget/NuGet");
    mkdirRecurse(real_);
    assert(privateDir(root, getuid()));
    string[string] none;
    auto env = toolCacheEnv(root, none);
    assert(nugetConfigSetup(env, home) is null, "no user config: nothing to link");
    write(joinPath(real_, "NuGet.Config"), "private-feed");
    auto mine = toolCacheEnv(root, ["DOTNET_CLI_HOME": "/mine"]);
    assert(nugetConfigSetup(mine, home) is null && "DOTNET_CLI_HOME" !in mine,
        "a DOTNET_CLI_HOME the user set is left alone");
    assert(nugetConfigSetup(env, null) is null);
    auto setup = nugetConfigSetup(env, home);
    assert(setup.length);

    enum show = `cat "$DOTNET_CLI_HOME/.nuget/NuGet/NuGet.Config"; echo "[$0]"; exit 3`;
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, writable: [root] };
    version (HasOsSandbox)
    {
        import nano.safeio : processIsSandboxed;
        if (unavailableReason(true) is null)
        {
            auto argv = c.command("bash", show, base, null, setup);
            assert(argv.endsWith(setup ~ ["bash", "-c", show]), "the link is made behind the sandbox launcher");
            assert(dirEntries(root, SpanMode.shallow).empty, "the parent creates nothing below the cache root");
            import std.process : environment;
            if (!processIsSandboxed() && environment.get("NANO_SKIP_UNAVAILABLE_SANDBOX_TESTS") is null)
            {
                auto r = execute(argv, env, Config.none, size_t.max, base);
                assert(r.status == 3 && r.output == "private-feed[bash]\n", r.output);
                rmTree(joinPath(root, "dotnet-main"));
            }
        }
    }
    // The same stage without the launcher, so it is covered where a sandbox can't nest.
    auto link = joinPath(root, "dotnet-main/.nuget/NuGet");
    auto stage(const string[] s) { return execute(s ~ ["bash", "-c", show], env, Config.none, size_t.max, base); }
    foreach (i; 0 .. 2) // the second run finds the link and leaves it
    {
        auto r = stage(setup);
        assert(r.status == 3 && r.output == "private-feed[bash]\n", r.output);
        assert(readLink(link) == real_);
    }
    assert(!exists(joinPath(real_, "NuGet")), "an existing link is not followed");
    // Anything already there stays: a directory, or a dangling link.
    remove(link);
    mkdirRecurse(link);
    write(joinPath(link, "NuGet.Config"), "own");
    assert(stage(setup).output == "own[bash]\n");
    rmTree(link);
    symlink("/nonexistent/nuget", link);
    assert(stage(setup).status == 3 && readLink(link) == "/nonexistent/nuget");
    // A link that can't be made neither fails the command nor adds output.
    remove(link);
    rmTree(joinPath(root, "dotnet-main"));
    write(joinPath(root, "dotnet-main"), "a file");
    auto blocked = execute(setup ~ ["bash", "-c", "echo ran"], env, Config.none, size_t.max, base);
    assert(blocked.status == 0 && blocked.output == "ran\n", blocked.output);
}

unittest // issue #696: the dotnet home is per HOME, so sessions never share NuGet links
{
    string[string] none;
    auto a = toolCacheEnv("/r", none, "/home/a"), b = toolCacheEnv("/r", none, "/home/b");
    assert(a["DOTNET_CLI_HOME"] == "/r/dotnet/" ~ homeKey("/home/a"));
    assert(a["DOTNET_CLI_HOME"] != b["DOTNET_CLI_HOME"]);
    assert(homeKey("/home/a") == homeKey("/home/a") && homeKey("/home/a").length == 16);
    assert(a["NUGET_PACKAGES"] == b["NUGET_PACKAGES"]);
    assert("DOTNET_CLI_HOME" !in toolCacheEnv("/r", ["DOTNET_CLI_HOME": "/mine"], "/home/a"));
}

unittest // issue #696: parent-relative config paths and additional user-wide configs survive the redirect
{
    import std.file : write, exists, mkdirRecurse, readLink, isDir, isSymlink, remove;
    import std.process : execute, Config;
    import core.sys.posix.unistd : getuid;
    auto base = outsideDir();
    scope (exit) rmTree(base);
    auto root = joinPath(base, "cache");
    assert(privateDir(root, getuid()));
    string[string] none;
    string cliHome; // of the last run
    auto run(string home, string script)
    {
        auto env = toolCacheEnv(root, none, home);
        auto setup = nugetConfigSetup(env, home);
        cliHome = env["DOTNET_CLI_HOME"];
        return execute(setup ~ ["bash", "-c", script], env, Config.none, size_t.max, base);
    }
    // `../offline` from NuGet.Config resolves to ~/.nuget/offline through the relocated home.
    auto homeA = joinPath(base, "a");
    mkdirRecurse(joinPath(homeA, ".nuget/NuGet"));
    mkdirRecurse(joinPath(homeA, ".nuget/offline"));
    write(joinPath(homeA, ".nuget/NuGet/NuGet.Config"), "feed-a");
    write(joinPath(homeA, ".nuget/offline/pkg"), "offline-pkg");
    auto r = run(homeA,
        `cat "$DOTNET_CLI_HOME/.nuget/NuGet/NuGet.Config" "$DOTNET_CLI_HOME/.nuget/NuGet/../offline/pkg"`);
    assert(r.status == 0 && r.output == "feed-aoffline-pkg", r.output);
    // A second HOME sharing the cache root sees its own config, not A's.
    auto homeB = joinPath(base, "b");
    mkdirRecurse(joinPath(homeB, ".nuget/NuGet"));
    write(joinPath(homeB, ".nuget/NuGet/NuGet.Config"), "feed-b");
    r = run(homeB, `cat "$DOTNET_CLI_HOME/.nuget/NuGet/NuGet.Config"`);
    assert(r.output == "feed-b", r.output);
    // No config yet: dotnet writes its defaults in the relocated home.
    auto homeC = joinPath(base, "c");
    auto userNuget = joinPath(homeC, ".nuget/NuGet");
    mkdirRecurse(userNuget);
    enum writeDefault = `mkdir -p "$DOTNET_CLI_HOME/.nuget/NuGet" && echo default > "$DOTNET_CLI_HOME/.nuget/NuGet/NuGet.Config"`;
    enum showMain = `cat "$DOTNET_CLI_HOME/.nuget/NuGet/NuGet.Config"`;
    enum showExtra = `cat "$DOTNET_CLI_HOME/.nuget/NuGet/config/company.config"`;
    r = run(homeC, writeDefault);
    assert(r.status == 0, r.output);
    // Only additional configs: they are linked and NuGet stays a writable directory.
    mkdirRecurse(joinPath(userNuget, "config"));
    write(joinPath(userNuget, "config/company.config"), "company");
    // The entries next to `config` are linked too: a config there can name them as `../feed`.
    mkdirRecurse(joinPath(userNuget, "feed"));
    write(joinPath(userNuget, "feed/pkg"), "-pkg");
    mkdirRecurse(joinPath(userNuget, ".feed"));
    write(joinPath(userNuget, ".feed/pkg"), "-hidden");
    r = run(homeC, showExtra ~ ` "$DOTNET_CLI_HOME/.nuget/NuGet/feed/pkg" "$DOTNET_CLI_HOME/.nuget/NuGet/.feed/pkg" && `
        ~ writeDefault);
    assert(r.status == 0 && r.output == "company-pkg-hidden", r.output);
    auto extraNuget = joinPath(cliHome, ".nuget/NuGet");
    assert(isDir(extraNuget) && !isSymlink(extraNuget));
    assert(!exists(joinPath(userNuget, "NuGet.Config")), "the default config lands in the relocated home");
    // The user adds a NuGet.Config: neither directory of defaults is in the way, and
    // commands that start together all see the new config, never the cached defaults.
    write(joinPath(userNuget, "NuGet.Config"), "feed-c");
    {
        import std.process : pipeProcess, Redirect, wait;
        auto env = toolCacheEnv(root, none, homeC);
        auto setup = nugetConfigSetup(env, homeC);
        typeof(pipeProcess("")) [8] ps;
        foreach (ref p; ps) p = pipeProcess(setup ~ ["bash", "-c", showMain], Redirect.stdout, env);
        foreach (ref p; ps)
        {
            string got;
            foreach (line; p.stdout.byLineCopy) got ~= line;
            assert(wait(p.pid) == 0 && got == "feed-c", got);
        }
        assert(readLink(joinPath(env["DOTNET_CLI_HOME"], ".nuget/NuGet")) == userNuget);
    }
    // A command still running with the earlier layout keeps its home untouched.
    assert(isDir(extraNuget) && !isSymlink(extraNuget) && exists(joinPath(extraNuget, "NuGet.Config")));
    assert(!exists(joinPath(userNuget, "NuGet")), "a racing link never lands in the user's directory");
    // And back: with the main config gone, the additional ones are still seen.
    remove(joinPath(userNuget, "NuGet.Config"));
    r = run(homeC, showExtra);
    assert(r.output == "company" && joinPath(cliHome, ".nuget/NuGet") == extraNuget, r.output);
}

unittest // issue #696: a child that can't list ~/.nuget still links NuGet, so it can't silently lose the config
{
    import std.file : write, mkdirRecurse, readLink, setAttributes;
    import std.conv : octal;
    import std.process : execute, Config;
    import core.sys.posix.unistd : getuid;
    auto base = outsideDir();
    auto root = joinPath(base, "cache"), home = joinPath(base, "h");
    auto dotNuget = joinPath(home, ".nuget");
    mkdirRecurse(joinPath(dotNuget, "NuGet"));
    write(joinPath(dotNuget, "NuGet/NuGet.Config"), "feed");
    scope (exit) { setAttributes(dotNuget, octal!755); rmTree(base); }
    assert(privateDir(root, getuid()));
    string[string] none;
    auto env = toolCacheEnv(root, none, home);
    auto setup = nugetConfigSetup(env, home);
    setAttributes(dotNuget, octal!311); // listing denied, as under read_confine
    auto r = execute(setup ~ ["bash", "-c", "echo ran"], env, Config.none, size_t.max, base);
    assert(r.status == 0 && r.output == "ran\n", r.output);
    assert(readLink(joinPath(env["DOTNET_CLI_HOME"], ".nuget/NuGet")) == joinPath(dotNuget, "NuGet"));
}

unittest // issue #696: the links don't depend on the command's PATH, which it still gets unchanged
{
    import std.file : write, mkdirRecurse, readLink, symlink, remove;
    import std.process : execute, Config;
    import std.string : strip;
    import core.sys.posix.unistd : getuid;
    import nano.safeio : chmodPath;
    import std.conv : octal;
    auto base = outsideDir();
    scope (exit) rmTree(base);
    auto root = joinPath(base, "cache"), home = joinPath(base, "h"), bin = joinPath(base, "bin");
    auto userNuget = joinPath(home, ".nuget/NuGet");
    mkdirRecurse(joinPath(userNuget, "config"));
    mkdirRecurse(bin);
    assert(privateDir(root, getuid()));
    auto bash = execute(["/usr/bin/env", "bash", "-c", "command -v bash"]).output.strip;
    symlink(bash, joinPath(bin, "bash"));
    string[string] none;
    void linked(string entry)
    {
        auto env = toolCacheEnv(root, none, home);
        env["PATH"] = bin;
        auto setup = nugetConfigSetup(env, home);
        auto r = execute(setup ~ ["bash", "-c", `echo "$PATH"`], env, Config.none, size_t.max, base);
        assert(r.status == 0 && r.output == bin ~ "\n", r.output);
        auto link = joinPath(env["DOTNET_CLI_HOME"], ".nuget/" ~ entry);
        assert(readLink(link) == joinPath(home, ".nuget/" ~ entry));
        rmTree(env["DOTNET_CLI_HOME"]);
    }
    void bothLayouts()
    {
        linked("NuGet/config");
        write(joinPath(userNuget, "NuGet.Config"), "feed");
        linked("NuGet");
        remove(joinPath(userNuget, "NuGet.Config"));
    }
    bothLayouts(); // a toolchain PATH without mkdir and ln
    foreach (tool; ["mkdir", "ln"]) // and one whose own versions do something else
    {
        write(joinPath(bin, tool), "#!/bin/sh\nexit 0\n");
        chmodPath(joinPath(bin, tool), octal!755);
    }
    bothLayouts();
}

unittest // issue #696: the setup passes the user's environment on unchanged and adds no output
{
    import std.algorithm : canFind, sort;
    import std.file : write, mkdirRecurse, readLink;
    import std.process : execute, Config, environment;
    import std.string : splitLines;
    import core.sys.posix.unistd : getuid;
    auto base = outsideDir();
    scope (exit) rmTree(base);
    auto root = joinPath(base, "cache"), home = joinPath(base, "h");
    mkdirRecurse(joinPath(home, ".nuget/NuGet"));
    write(joinPath(home, ".nuget/NuGet/NuGet.Config"), "feed");
    assert(privateDir(root, getuid()));
    auto startup = joinPath(base, "bash env");
    write(startup, "echo startup\n");
    string[string] none;
    enum show = `echo "$_ $from $into $mode $n $e $m $SHLVL"; fn; printf '%s\n' "$BASH_ENV"; exec /usr/bin/env`;
    // Runs `show` with and without the setup, given `extra` and nothing inherited.
    void same(string[string] extra, string expect = null)
    {
        // Names the link script uses, an exported bash function, a name that is no
        // shell identifier, and a startup file, which must run once.
        auto env = toolCacheEnv(root, none, home);
        foreach (k, v; ["from": "u1", "into": "u2", "mode": "u3", "n": "u4", "e": "u5", "m": "u6",
            "BASH_FUNC_fn%%": "() { echo function; }", "A-B": "dash", "BASH_ENV": startup,
            "PATH": environment.get("PATH", "/usr/bin:/bin")]) env[k] = v;
        foreach (k, v; extra) env[k] = v;
        auto setup = nugetConfigSetup(env, home, shellStartupVars);
        // By name, as the sandbox launcher does: bash's warnings start with its argv[0].
        auto plain = execute(["/usr/bin/env", "bash", "-c", show], env, Config.newEnv, size_t.max, base);
        auto r = execute(setup ~ ["bash", "-c", show], env, Config.newEnv, size_t.max, base);
        assert(plain.status == r.status, r.output);
        assert(plain.output.canFind(expect), plain.output);
        auto want = plain.output.splitLines, got = r.output.splitLines;
        sort(want);
        sort(got);
        assert(got == want, r.output ~ "\n--- without the setup:\n" ~ plain.output);
        // The links are there whatever the shell options say.
        assert(readLink(joinPath(env["DOTNET_CLI_HOME"], ".nuget/NuGet")) == joinPath(home, ".nuget/NuGet"));
        rmTree(joinPath(root, "dotnet"));
    }
    same(none, "startup");
    same(["SHELLOPTS": "xtrace"], "+ ");
    same(["SHELLOPTS": "verbose:noglob:noexec"]);
    same(["SHELLOPTS": "", "BASHOPTS": "failglob"]);
    same(["CDPATH": "/", "GLOBIGNORE": "*", "POSIXLY_CORRECT": "1"]);
    // Each bash may warn about these on stderr: only the command's own does.
    same(["LC_ALL": "xx_XX.bad"]);
    same(["LC_CTYPE": "xx_XX.bad", "LANG": "xx_XX.bad"]);
    same(["BASH_COMPAT": "bad", "BASH_XTRACEFD": "99"]);
    // What every bash rewrites for its children, even without a warning.
    same(["_": "/usr/bin/nano-coder", "SHLVL": "-1", "BASH_ARGV0": "mine"]);
    same(["_": "", "SHLVL": "", "BASH_ARGV0": "", "LC_ALL": ""]);
    // Not 999: at a level of exactly 1000 bash 3.2 (macOS) exports an uninitialised buffer.
    same(["SHLVL": "1000"]);
}

// rust: sandbox.rs::read_only_mode_blocks_workspace_writes
version (HasOsSandbox) unittest // read-only mode blocks workspace writes
{
    import std.file : exists;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig c = { mode: SandboxMode.readOnly };
    bool ok; string text;
    if (run(c, ws, "echo hi > inside.txt; ls >/dev/null && echo listed", ok, text))
    {
        assert(text.canFind("listed"), text);
        assert(!exists(ws ~ "/inside.txt"), text);
    }
    assert(!c.allowsWrite("inside.txt", ws));
}

// rust: sandbox.rs::os_sandbox_contains_static_guard_bypasses
version (HasOsSandbox) unittest // an encoded write the static guard can't see is still contained
{
    import std.file : exists;
    import std.array : replace;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), other = outsideDir();
    scope (exit) { rmTree(ws); rmTree(other); }
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    auto target = other ~ "/escape.txt";
    auto script = format(`printf pwned > $'%s' 2>/dev/null; echo done`, target.replace("/", `\x2f`));
    bool ok; string text;
    if (run(c, ws, script, ok, text))
    {
        assert(text.canFind("done"), text);
        assert(!exists(target), "OS sandbox let an encoded write escape the workspace: " ~ text);
    }
    assert(!c.allowsWrite(target, ws));
}

// rust: sandbox.rs::extra_writable_paths
version (HasOsSandbox) unittest // extra writable paths
{
    import std.file : exists;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), extra = outsideDir();
    scope (exit) { rmTree(ws); rmTree(extra); }
    SandboxConfig c = { mode: SandboxMode.readOnly, writable: [extra] };
    bool ok; string text;
    if (run(c, ws, format(`echo hi > "%s/f.txt"`, extra), ok, text))
    {
        assert(ok, text);
        assert(exists(extra ~ "/f.txt"));
    }
}

unittest // cargo lock files are granted as files, never created as directories (#416)
{
    import std.file : exists, isDir, isFile;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), home = outsideDir();
    scope (exit) { rmTree(ws); rmTree(home); }
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: true, writable: ["~/.cargo/.package-cache"] };
    auto roots = c.writableRootsIn(ws, home);
    foreach (f; toolCacheFiles)
    {
        auto p = home ~ "/" ~ f;
        assert(exists(p) && isFile(p) && !isDir(p), p);
        assert(roots.canFind(canonicalize(p)), p);
    }
    assert(isDir(home ~ "/.cargo/registry"));

    // An explicit grant with automatic caches off still gets a file root.
    auto home2 = outsideDir();
    scope (exit) rmTree(home2);
    SandboxConfig off = { mode: SandboxMode.workspace, toolCaches: false, writable: ["~/.cargo/.package-cache"] };
    auto p2 = home2 ~ "/.cargo/.package-cache";
    assert(off.writableRootsIn(ws, home2).canFind(canonicalize(p2)), p2);
    assert(isFile(p2));

    // An existing cache is never truncated.
    import std.file : readText, write;
    write(home2 ~ "/.cargo/.global-cache", "db");
    ensureFile(home2 ~ "/.cargo/.global-cache");
    assert(readText(home2 ~ "/.cargo/.global-cache") == "db");
}

// rust: sandbox.rs::read_only_mode_does_not_grant_device_directories
unittest // device directories only in workspace mode, never /dev/shm or /dev/pts
{
    import std.file : exists;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig ro = { mode: SandboxMode.readOnly };
    auto roots = ro.writableRoots(ws);
    foreach (d; deviceDirs) assert(!roots.canFind(d), d);
    assert(!ro.allowsWrite("/dev/shm/x", ws));
    assert(ro.allowsWrite("/dev/null", ws));
    SandboxConfig w = { mode: SandboxMode.workspace, toolCaches: false };
    auto wr = w.writableRoots(ws);
    if (exists("/dev/fd")) assert(wr.canFind(canonicalize("/dev/fd")), wr.join(" "));
    assert(!wr.canFind("/dev/shm") && !wr.canFind("/dev/pts"));
    assert(!w.allowsWrite("/dev/shm/x", ws));
}

/// Whether `python3` is on PATH (the multiprocessing tests need it).
version (unittest) bool hasPython3()
{
    import std.process : execute;
    return execute(["/bin/sh", "-c", "command -v python3"]).status == 0;
}

unittest // issue #437: POSIX semaphores work in the sandbox; /dev/shm stays private
{
    import std.file : exists, getcwd;
    import nano.safeio : stdErr;
    if (skipUnderTempRoot("sandbox shm test") || skipInsideOsSandbox("sandbox shm test")) return;
    version (OSX) {} else version (linux)
    {
        import nano.landlock : check;
        if (check(true) !is null) return; // no usable Landlock: command() fails closed anyway
    }
    else return;
    auto why = shmNote();
    // The fallback: no private /dev/shm, which stays denied (never unsandboxed).
    version (linux)
    {
        import nano.landlock : shmUnavailable;
        assert(why is null || why.startsWith(shmUnavailable), why);
        auto fbWs = outsideDir();
        scope (exit) rmTree(fbWs);
        SandboxConfig fb = { mode: SandboxMode.workspace, toolCaches: false };
        bool fbOk;
        string fbText;
        if (!run(fb, fbWs, "echo x > /dev/shm/nano-fallback-$$", fbOk, fbText)) return;
        assert(!fbOk, "fallback sandbox wrote /dev/shm: " ~ fbText);
    }
    if (why !is null)
    {
        stdErr.writefln("note: skipped private /dev/shm assertions: %s", why);
        return;
    }
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, privateShm: true };
    bool ok;
    string text;
    if (hasPython3())
    {
        if (!run(c, ws, "python3 -c 'import multiprocessing as m; m.Lock()'", ok, text)) return;
        assert(ok, "multiprocessing.Lock failed in the sandbox: " ~ text);
    }
    version (linux)
    {
        import std.process : thisProcessID;
        auto name = format("/dev/shm/nano-437-%s", thisProcessID);
        if (!run(c, ws, "echo x > " ~ name ~ " && test -f " ~ name, ok, text)) return;
        assert(ok, "private /dev/shm not writable: " ~ text);
        assert(!exists(name), "a sandboxed /dev/shm write reached the host");
        // Gone with the command: a second command sees a fresh tmpfs.
        if (!run(c, ws, "test ! -e " ~ name, ok, text)) return;
        assert(ok, "private /dev/shm outlived its command: " ~ text);
        // Writes elsewhere outside the workspace stay denied.
        auto other = outsideDir();
        scope (exit) rmTree(other);
        if (!run(c, ws, "echo x > " ~ other ~ "/f", ok, text)) return;
        assert(!ok && !exists(other ~ "/f"), "wrote outside the workspace: " ~ text);
    }
}

unittest // issue #446: a sandboxed command can kill its own child, but not a process outside the sandbox
{
    import std.process : spawnProcess, wait, tryWait;
    import nano.safeio : stdErr, killProcess;
    if (skipUnderTempRoot("sandbox signal test") || skipInsideOsSandbox("sandbox signal test")) return;
    version (linux)
    {
        import nano.landlock : check;
        if (check(true) !is null) return;
    }
    else return;
    if (auto why = signalNote())
    {
        stdErr.writefln("note: skipped signal scoping assertions: %s", why);
        return;
    }
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    bool ok;
    string text;
    if (!run(c, ws, "sleep 30 & p=$!; kill -9 $p && wait $p; test $? -eq 137", ok, text)) return;
    assert(ok, "sandboxed command could not SIGKILL its own child: " ~ text);
    auto outside = spawnProcess(["sleep", "30"]);
    scope (exit) { if (!tryWait(outside).terminated) { killProcess(outside); wait(outside); } }
    if (!run(c, ws, format("kill -9 %s 2>&1; echo rc=$?", outside.processID), ok, text)) return;
    assert(text.canFind("rc=1") && text.canFind("not permitted"), "kill outside the sandbox: " ~ text);
    assert(!tryWait(outside).terminated, "a sandboxed command killed a process outside the sandbox");
}

unittest // issue #437: shm_size parses as a positive byte count and survives dup
{
    import std.exception : collectExceptionMsg;
    assert(SandboxConfig.fromJSON(parseJSON(`{}`)).shmSize == defaultShmSize);
    auto c = SandboxConfig.fromJSON(parseJSON(`{"shm_size": 4096}`));
    assert(c.shmSize == 4096 && c.dup.shmSize == 4096);
    // 0 is the documented opt-out (issue #443): accepted, negatives are not.
    assert(SandboxConfig.fromJSON(parseJSON(`{"shm_size": 0}`)).shmSize == 0);
    assert(collectExceptionMsg(SandboxConfig.fromJSON(parseJSON(`{"shm_size": -1}`))).length);
    assert(collectExceptionMsg(SandboxConfig.fromJSON(parseJSON(`{"shm_size": "1G"}`))).length);
}

// rust: sandbox.rs::external_git_dir_is_not_granted
unittest // a poisoned .git pointer to an external repo isn't granted
{
    import std.file : write, mkdirRecurse;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), outsider = outsideDir();
    scope (exit) { rmTree(ws); rmTree(outsider); }
    auto fake = outsider ~ "/.git";
    mkdirRecurse(fake);
    write(ws ~ "/.git", "gitdir: " ~ fake ~ "\n");
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    foreach (r; c.writableRoots(ws)) assert(!within(r, canonicalize(fake)), r);
    // Nor made readable in workspace read mode, in either sandbox mode (#333).
    foreach (m; [SandboxMode.workspace, SandboxMode.readOnly])
    {
        SandboxConfig rc = { mode: m, toolCaches: false, readConfine: ReadConfine.workspace };
        foreach (r; rc.readPlan(ws).readable) assert(!within(r, canonicalize(fake)), r);
    }
}

// rust: sandbox.rs::linked_worktree_git_dirs_are_granted
unittest // a linked worktree's git dirs are granted
{
    import std.file : write, mkdirRecurse;
    import std.process : execute, Config;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto base = outsideDir();
    scope (exit) rmTree(base);
    auto main = base ~ "/main", wt = base ~ "/wt";
    mkdirRecurse(main);
    void git(string[] args, string dir)
    {
        auto r = execute(["git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] ~ args,
            null, Config.none, size_t.max, dir);
        assert(r.status == 0, r.output);
    }
    git(["init", "-q", "-b", "main"], main);
    write(main ~ "/seed", "x");
    git(["add", "-A"], main);
    git(["commit", "-qm", "seed", "--no-verify"], main);
    git(["worktree", "add", "-q", wt], main);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    auto common = canonicalize(main ~ "/.git");
    assert(c.writableRoots(wt).any!(r => within(r, common)), c.writableRoots(wt).join(" "));
}

version (HasOsSandbox) unittest // the OS sandbox contains what the static guard can't see
{
    import std.file : exists;
    if (skipUnderTempRoot("sandbox escape test")) return;
    auto ws = outsideDir(), other = outsideDir();
    scope (exit) { rmTree(ws); rmTree(other); }
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    auto target = other ~ "/escape.txt";
    auto script = format("printf pwned > $'%s' 2>/dev/null; echo done", target.replace("/", `\x2f`));
    bool ok; string text;
    if (run(c, ws, script, ok, text))
    {
        assert(text.canFind("done"), text);
        assert(!exists(target), "OS sandbox let an encoded write escape the workspace: " ~ text);
    }
    assert(!c.allowsWrite(target, ws));
}

// rust: sandbox.rs::root_cwd_is_not_a_writable_root
unittest // a root cwd is never a writable root
{
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    assert(!c.writableRoots("/").canFind("/"));
    assert(!c.allowsWrite("/etc/hosts", "/"));
}

unittest // macOS's per-user temp dir is granted even when TMPDIR points elsewhere (#406)
{
    import nano.safeio : darwinUserTempDir;
    auto t = canonicalize(darwinUserTempDir());
    if (t is null || !t.endsWith("/T")) return; // not macOS
    SandboxConfig c = { mode: SandboxMode.readOnly };
    assert(c.allowsWrite(t ~ "/sips-scratch", "/"), c.writableRoots("/").join(" "));
    assert(c.allowsWrite(parentOf(t) ~ "/C/xcrun_db", "/"), c.writableRoots("/").join(" "));
}

unittest // network = false denies outbound except localhost
{
    SandboxConfig c = { mode: SandboxMode.readOnly, network: false };
    auto p = c.profile(["/tmp"]);
    assert(p.canFind("(deny file-write*)") && p.canFind(`(allow network-outbound (remote ip "localhost:*"))`));
    assert(c.describe("/").canFind("outbound network is blocked"));
}

// issue #333: read_confine, deny_read and readable parse; secrets is the default
unittest
{
    import nano.toml : parseToml;
    import nano.result : unwrap;
    import std.exception : assertThrown;
    SandboxConfig d;
    assert(d.readConfine == ReadConfine.secrets);
    auto c = SandboxConfig.fromJSON(parseToml("mode = \"workspace\"\nread_confine = \"workspace\"\n"
        ~ "deny_read = [\"~/secret\"]\nreadable = [\"~/src/lib\"]").unwrap("valid TOML"));
    assert(c.readConfine == ReadConfine.workspace && c.denyRead == ["~/secret"] && c.readable == ["~/src/lib"]);
    assert(c.dup.readable == ["~/src/lib"] && c.dup.readConfine == ReadConfine.workspace);
    assertThrown(parseReadConfine("everything"));
    assert(parseReadConfine("off") == ReadConfine.off);
    SandboxConfig off = { mode: SandboxMode.off };
    assert(off.readPlan("/w").confine == ReadConfine.off, "no sandbox: reads are not confined");
}

// issue #333: the read plan denies home secrets and nano-coder's own config
unittest
{
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    auto home = homeDir();
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, denyRead: ["private"] };
    auto plan = c.readPlan(ws);
    assert(plan.confine == ReadConfine.secrets && !plan.readable.length);
    foreach (d; [".ssh", ".aws", ".config/gh", ".git-credentials", ".config/git/credentials", ".netrc", ".config/nano-coder", "Library/Keychains", ".bash_history"])
        assert(plan.denied.canFind(normalize(joinPath(home, d))), d);
    assert(plan.denied.canFind(ws ~ "/private"), "a relative deny_read names a workspace path");
    assert(c.readRefusal(joinPath(home, ".ssh/id_ed25519"), ws).canFind("outside what the workspace sandbox may read"));
    assert(c.readRefusal("~/.ssh".replace("~", home), ws) !is null);
    assert(c.readRefusal(ws ~ "/private/x", ws) !is null);
    assert(c.readRefusal(ws ~ "/src.d", ws) is null);
    assert(c.readRefusal("/usr/bin/env", ws) is null);
    auto denied = c.readDeniedPaths(ws);
    assert(denied.canFind(normalize(joinPath(home, ".ssh"))), denied.join(" "));
    SandboxConfig w = { mode: SandboxMode.workspace, toolCaches: false, readConfine: ReadConfine.workspace };
    assert(w.readRefusal(ws ~ "/a/b.txt", ws) is null);
    assert(w.readRefusal("/usr/lib", ws) is null);
    assert(w.readRefusal(joinPath(home, "Documents/x"), ws).canFind("only the workspace"));
    assert(w.readRefusal(joinPath(home, ".cargo/bin/cargo"), ws) is null, "toolchains stay readable");
    assert(w.readRefusal(joinPath(home, ".ssh/config"), ws) !is null);
    // A symlink inside the workspace can't reach a denied target.
    import std.file : symlink, mkdirRecurse;
    mkdirRecurse(ws ~ "/private");
    symlink(ws ~ "/private", ws ~ "/link");
    assert(c.readRefusal(ws ~ "/link/key", ws) !is null);
}

// issue #333: credential store files named by git config are found
unittest
{
    auto cfg = "[user]\n\tname = x\n\thelper = store --file /no\n[credential]\n\thelper = store --file /a/creds\n"
        ~ "[Credential \"https://h\"]\n\thelper = \"store --file=~/b\"\n[credential]\n\thelper = osxkeychain\n"
        ~ "\thelper = store --file rel\n";
    assert(credentialStoreFiles(cfg, "/home/u") == ["/a/creds", "/home/u/b"]);
    // An absolute path to the store helper is the same helper.
    assert(credentialStoreFiles("[credential]\n\thelper = /usr/lib/git-core/git-credential-store --file /srv/token\n", "/h")
        == ["/srv/token"]);
    assert(credentialStoreFiles("[credential]\n\thelper = /bin/not-git-credential-store --file /n\n", "/h") is null);
    // Git escapes inside a quoted value, shell quoting/escaping inside the helper, comments.
    auto esc = "[credential]\n\thelper = \"store --file=\\\"/srv/private creds\\\"\"\n"
        ~ "\thelper = store --file /x\\\\ y # note\n\thelper = store --file='/q r' ; c\n";
    assert(credentialStoreFiles(esc, "/h") == ["/srv/private creds", "/x y", "/q r"]);
    // issue #412: continued lines and quoted trailing whitespace
    assert(credentialStoreFiles("[credential]\n\thelper = store \\\n--file /srv/creds\n", "/h") == ["/srv/creds"]);
    assert(credentialStoreFiles("[credential]\n\thelper = \"store --file=/vault/creds\\\\ \"  \n", "/h") == ["/vault/creds "]);
    assert(credentialStoreFiles("[credential]\n\thelper = store --file=/a  # c\n", "/h") == ["/a"]);
    // issue #412: shell expansion of $VAR, ${VAR} and ~ as git's helper shell does
    auto envCfg = "[credential]\n\thelper = store --file=$HOME/a\n\thelper = store --file ${XDG_CONFIG_HOME}/b\n"
        ~ "\thelper = store --file=~/c\n\thelper = store --file $UNSET/d\n\thelper = store --file=$REL/e\n";
    assert(credentialStoreVarNames(envCfg) == ["HOME", "XDG_CONFIG_HOME", "UNSET", "REL"]);
    assert(credentialStoreFiles(envCfg, "/h", ["HOME": "/e/home", "XDG_CONFIG_HOME": "/x", "REL": "r"])
        == ["/e/home/a", "/x/b", "/e/home/c", "/d"]);
    assert(credentialStoreFiles("[credential]\n\thelper = store --file=~/c\n", "/h") == ["/h/c"]);
    // A backslash ending a comment does not continue the line (git stops at the comment).
    assert(credentialStoreFiles("[credential]\n# note \\\n\thelper = store --file /secret\n", "/h") == ["/secret"]);
    assert(credentialStoreFiles("[credential]\n\thelper = store --file /a ; c \\\n\thelper = store --file /secret\n", "/h") == ["/a", "/secret"]);
}

// issue #333: relocated gh and git credentials are denied in secrets mode
unittest
{
    import std.file : write, mkdirRecurse;
    auto dir = outsideDir();
    scope (exit) rmTree(dir);
    auto home = dir ~ "/home";
    mkdirRecurse(home ~ "/.config/git");
    mkdirRecurse(dir ~ "/xdg/git");
    write(home ~ "/.gitconfig", "[credential]\n\thelper = store --file /s/home\n");
    write(home ~ "/.config/git/config", "[credential]\n\thelper = store --file=/s/xdgdefault\n");
    write(dir ~ "/xdg/git/config", "[credential]\n\thelper = store --file /s/xdg\n");
    write(dir ~ "/global", "[credential]\n\thelper = store --file ~/s/global\n");
    string[string] env;
    auto get = (string k) @safe => env.get(k, null);
    auto none = relocatedCredentialPaths(home, "/launch", get);
    foreach (p; [home ~ "/.config/gh", home ~ "/.config/git/credentials", "/s/home", "/s/xdgdefault"])
        assert(none.canFind(p), p);
    env["GH_CONFIG_DIR"] = dir ~ "/ghc";
    env["XDG_CONFIG_HOME"] = dir ~ "/xdg";
    auto xdg = relocatedCredentialPaths(home, "/launch", get);
    foreach (p; [dir ~ "/ghc", dir ~ "/xdg/gh", dir ~ "/xdg/git/credentials", "/s/home", "/s/xdg"])
        assert(xdg.canFind(p), p);
    assert(!xdg.canFind("/s/xdgdefault"), "XDG_CONFIG_HOME replaces ~/.config");
    env["GIT_CONFIG_GLOBAL"] = dir ~ "/global";
    auto global = relocatedCredentialPaths(home, "/launch", get);
    assert(global.canFind(home ~ "/s/global"));
    assert(!global.canFind("/s/home") && !global.canFind("/s/xdg"), "GIT_CONFIG_GLOBAL replaces the global files");
    env["XDG_CONFIG_HOME"] = "relative";
    auto rel = relocatedCredentialPaths(home, "/launch", get);
    assert(rel.canFind("/launch/relative/gh") && rel.canFind("/launch/relative/git/credentials"),
        "a relative XDG_CONFIG_HOME resolves against the launch cwd (issue #412)");
    // An absent relocated path (XDG_CONFIG_HOME inside a writable root) is not denied,
    // so the Linux overlap check does not refuse every command.
    env["XDG_CONFIG_HOME"] = dir ~ "/xdg";
    auto kept = existingPaths(relocatedCredentialPaths(home, "/launch", get));
    assert(!kept.canFind(dir ~ "/xdg/gh") && !kept.canFind(dir ~ "/ghc"));
    assert(deniedInsideWritable([dir], kept) is null);
    mkdirRecurse(dir ~ "/ghc");
    assert(existingPaths(relocatedCredentialPaths(home, "/launch", get)).canFind(dir ~ "/ghc"), "an existing one stays denied");
}

// issue #412: each relocation variable with a relative value resolves against the launch cwd
unittest
{
    string[string] env;
    auto get = (string k) @safe => env.get(k, null);
    env["GH_CONFIG_DIR"] = "cfg/../ghdir";
    assert(relocatedCredentialPaths("/h", "/start", get).canFind("/start/ghdir"));
    env.remove("GH_CONFIG_DIR");
    env["XDG_CONFIG_HOME"] = "./x";
    auto x = relocatedCredentialPaths("/h", "/start", get);
    assert(x.canFind("/start/x/gh") && x.canFind("/start/x/git/credentials"));
    assert(!x.canFind("/h/.config/gh"));
    env.remove("XDG_CONFIG_HOME");
    import std.file : mkdirRecurse, write;
    auto dir = outsideDir();
    scope (exit) rmTree(dir);
    mkdirRecurse(dir ~ "/sub");
    write(dir ~ "/sub/gc", "[credential]\n\thelper = store --file /s/rel\n");
    env["GIT_CONFIG_GLOBAL"] = "sub/gc";
    assert(relocatedCredentialPaths("/h", dir, get).canFind("/s/rel"), "a relative GIT_CONFIG_GLOBAL is read");
    // issue #412: store paths expand $VAR, ${VAR} and ~ from the launch environment
    write(dir ~ "/sub/ge", "[credential]\n\thelper = store --file=$VAULT/a\n\thelper = store --file ${VAULT}/b\n"
        ~ "\thelper = store --file ~/c\n\thelper = store --file=$HOME/d\n");
    env["GIT_CONFIG_GLOBAL"] = "sub/ge";
    env["VAULT"] = "/v";
    auto ex = relocatedCredentialPaths("/h", dir, get);
    foreach (p; ["/v/a", "/v/b", "/h/c", "/h/d"]) assert(ex.canFind(p), p);
    env.remove("VAULT");
    // No usable launch cwd: a relative value can't be pinned and adds nothing.
    env["GH_CONFIG_DIR"] = "ghdir";
    assert(!relocatedCredentialPaths("/h", null, get).any!(p => !p.startsWith("/")));
}

// A symlink followed by `..` resolves through the link, as gh and git do,
// for both a relative and an absolute value and for GIT_CONFIG_GLOBAL.
unittest
{
    import std.file : mkdirRecurse, write, symlink;
    import std.conv : to;
    import nano.safeio : realPath;
    alias canonicalize = realPath;
    string[string] env;
    auto get = (string k) @safe => env.get(k, null);
    auto dir = outsideDir();
    scope (exit) rmTree(dir);
    mkdirRecurse(dir ~ "/launch");
    mkdirRecurse(dir ~ "/srv/nested");
    mkdirRecurse(dir ~ "/srv/gh");
    symlink(dir ~ "/srv/nested", dir ~ "/launch/link");
    auto real_ = canonicalize(dir);
    env["GH_CONFIG_DIR"] = "link/../gh";
    auto rel = relocatedCredentialPaths("/h", dir ~ "/launch", get);
    assert(rel.canFind(real_ ~ "/srv/gh") && !rel.canFind(dir ~ "/launch/gh"));
    env["GH_CONFIG_DIR"] = dir ~ "/launch/link/../gh";
    assert(relocatedCredentialPaths("/h", null, get).canFind(real_ ~ "/srv/gh"));
    env.remove("GH_CONFIG_DIR");
    write(dir ~ "/srv/gc", "[credential]\n\thelper = store --file /s/viaLink\n");
    write(dir ~ "/launch/gc", "[credential]\n\thelper = store --file /s/wrong\n");
    env["GIT_CONFIG_GLOBAL"] = "link/../gc";
    auto g = relocatedCredentialPaths("/h", dir ~ "/launch", get);
    assert(g.canFind("/s/viaLink") && !g.canFind("/s/wrong"));
    // a store --file path through a symlink then `..` (absolute and `~/`)
    mkdirRecurse(dir ~ "/home");
    symlink(dir ~ "/srv/nested", dir ~ "/home/hl");
    write(dir ~ "/srv/sc", "[credential]\n\thelper = store --file " ~ dir ~ "/launch/link/../creds\n"
        ~ "[credential \"x\"]\n\thelper = store --file ~/hl/../hcreds\n");
    env["GIT_CONFIG_GLOBAL"] = dir ~ "/srv/sc";
    auto st = relocatedCredentialPaths(dir ~ "/home", null, get);
    assert(st.canFind(real_ ~ "/srv/creds") && !st.canFind(dir ~ "/launch/creds"), st.to!string);
    assert(st.canFind(real_ ~ "/srv/hcreds"), st.to!string);
}

// A relative credential variable is also resolved against the current cwd,
// which ACP can move away from the launch directory.
unittest
{
    import std.file : mkdirRecurse;
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, readConfine: ReadConfine.secrets };
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    mkdirRecurse(ws ~ "/gh");
    string getEnv(string k) { return k == "GH_CONFIG_DIR" ? "gh" : null; }
    auto plan = c.readPlanWith(ws, () => c.writableRoots(ws), &getEnv);
    assert(plan.denied.canFind(ws ~ "/gh") || plan.denied.canFind(canonicalize(ws ~ "/gh")), plan.denied.join(" "));
}

// A command run outside the workspace (a background process's `cwd`) resolves
// a relative credential variable there: it is denied there too, while the
// writable roots still come from the workspace (issue #490).
unittest
{
    import std.file : mkdirRecurse;
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, readConfine: ReadConfine.secrets };
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    auto ex = outsideDir();
    scope (exit) rmTree(ex);
    mkdirRecurse(ex ~ "/auth");
    string getEnv(string k) { return k == "GH_CONFIG_DIR" ? "auth" : null; }
    bool deniedIn(const ReadPlan plan) { return plan.denied.canFind(ex ~ "/auth") || plan.denied.canFind(canonicalize(ex ~ "/auth")); }
    assert(!deniedIn(c.readPlanWith(ws, () => c.writableRoots(ws), &getEnv)), "precondition: not found from ws");
    assert(deniedIn(c.readPlanWith(ws, () => c.writableRoots(ws), &getEnv, ex)));
}

// issue #333: system read grants never contain the home, e.g. /var/home/u
unittest
{
    string[] sys;
    foreach (d; systemReadDirs) sys ~= d;
    foreach (r; sys) assert(r != "/var" && r != "/private" && r != "/", r);
    auto kept = withoutHomeAncestors(sys ~ ["/var", "/var/home"], ["/var/home/u"]);
    foreach (r; kept) assert(!within("/var/home/u", r), r);
    assert(kept.canFind("/var/lib") && kept.canFind("/usr"));
    // macOS: timezone, sh and the per-user temp dir stay readable.
    foreach (d; ["/private/var/db", "/private/var/select", "/private/var/folders", "/private/tmp", "/private/etc"])
        assert(sys.canFind(d), d);
    SandboxConfig w = { mode: SandboxMode.workspace, toolCaches: false, readConfine: ReadConfine.workspace };
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    auto home = homeDir();
    auto plan = w.readPlan(ws);
    foreach (r; plan.readable)
        if (!within(ws, r) && !within(canonicalize(ws), r))
            assert(!within(normalize(home), r) || within(r, normalize(home)), "grants an ancestor of HOME: " ~ r);
    version (OSX) assert(plan.readable.canFind("/private/var/db"), plan.readable.join(" "));
}

// issue #333: the generated Seatbelt read rules
unittest
{
    ReadPlan secrets = { confine: ReadConfine.secrets, denied: ["/h/.ssh", "/h/.netrc"] };
    assert(seatbeltReadRules(secrets) == "(deny file-read* (subpath \"/h/.ssh\") (subpath \"/h/.netrc\"))\n"
        ~ "(deny file-write* (subpath \"/h/.ssh\") (subpath \"/h/.netrc\") (literal \"/h\"))\n", seatbeltReadRules(secrets));
    assert(seatbeltReadRules(ReadPlan.init) is null);
    ReadPlan ws = { confine: ReadConfine.workspace, denied: ["/Users/u/.ssh"], readable: ["/usr", "/Users/u/src/p"] };
    auto r = seatbeltReadRules(ws);
    // Every read is denied, not only under /Users: a mount elsewhere (/mnt)
    // stays unreadable unless planned. The secret denial comes last so it wins.
    assert(r == "(deny file-read* (subpath \"/\"))\n(allow file-read* (literal \"/\"))\n"
        ~ "(allow file-read-metadata (literal \"/Users/u/src\") (literal \"/Users/u\") (literal \"/Users\"))\n"
        ~ "(allow file-read* (subpath \"/usr\") (subpath \"/Users/u/src/p\"))\n"
        ~ "(deny file-read* (subpath \"/Users/u/.ssh\"))\n"
        ~ "(deny file-write* (subpath \"/Users/u/.ssh\") (literal \"/Users/u\") (literal \"/Users\"))\n", r);
    // Both the lexical and the canonical form of a denied path are guarded
    // against rename/link (the plan lists both).
    ReadPlan both = { confine: ReadConfine.secrets, denied: ["/tmp/w/private", "/private/tmp/w/private"] };
    auto b = seatbeltReadRules(both);
    assert(b.canFind(`(deny file-write* (subpath "/tmp/w/private") (subpath "/private/tmp/w/private")`), b);
    assert(b.canFind(`(literal "/tmp/w")`) && b.canFind(`(literal "/private/tmp/w")`), b);
    // The full profile appends the read rules after the write rules.
    SandboxConfig c = { mode: SandboxMode.workspace };
    auto p = c.profile(["/w"], secrets);
    assert(p.canFind("(allow file-write* (literal \"/w\"))\n(deny file-read*"), p);
    // Paths are quoted.
    ReadPlan q = { confine: ReadConfine.secrets, denied: [`/h/a "b"`] };
    assert(seatbeltReadRules(q).canFind(`(subpath "/h/a \"b\"")`));
    // A root denial is emitted, not dropped.
    ReadPlan rootDeny = { confine: ReadConfine.secrets, denied: ["/"] };
    assert(seatbeltReadRules(rootDeny).canFind(`(deny file-read* (subpath "/"))`));
}

// issue #333: Landlock read roots leave denied paths (and their ancestors) out
unittest
{
    string[][string] tree = [
        "/": ["usr", "etc", "home", "tmp"],
        "/home": ["u", "v"],
        "/home/u": [".ssh", ".config", "src", ".netrc"],
        "/home/u/.config": ["gh", "git"],
        "/etc": ["hosts", "shadow"],
    ];
    string[] list(string d) { return d in tree ? tree[d] : null; }
    bool dir(string d) { return (d in tree) !is null || d == "/home/u/src" || d == "/usr"; }
    ReadPlan s = { confine: ReadConfine.secrets,
        denied: ["/home/u/.ssh", "/home/u/.netrc", "/home/u/.config/gh", "/etc/shadow"] };
    auto roots = landlockReadRoots(s, &list, &dir);
    assert(roots == ["/usr", "/etc/hosts", "/home/u/.config/git", "/home/u/src", "/home/v", "/tmp"], roots.join(" "));
    foreach (r; roots)
        foreach (d; s.denied) assert(!within(d, r) && !within(r, d), r ~ " exposes " ~ d);
    ReadPlan w = { confine: ReadConfine.workspace, denied: ["/home/u/.ssh"], readable: ["/usr", "/home/u/src", "/home/u"] };
    assert(landlockReadRoots(w, &list, &dir) == ["/usr", "/home/u/src", "/home/u/.config", "/home/u/.netrc"]);
    assert(landlockReadRoots(ReadPlan.init, &list, &dir) is null);
    // A writable root containing a denied path (cwd = $HOME, writable ~/.config)
    // is split too, in both modes, so writing there doesn't re-expose secrets.
    ReadPlan w2 = { confine: ReadConfine.workspace, denied: ["/home/u/.ssh", "/home/u/.config/gh"], readable: ["/usr"] };
    auto wr = landlockReadRoots(w2, &list, &dir, ["/home/u", "/home/u/.config"]);
    assert(wr == ["/usr", "/home/u/.config/git", "/home/u/src", "/home/u/.netrc"], wr.join(" "));
    foreach (r; wr)
        foreach (d; w2.denied) assert(!within(d, r) && !within(r, d), r ~ " exposes " ~ d);
    ReadPlan s2 = { confine: ReadConfine.secrets, denied: ["/home/u/.ssh"] };
    foreach (r; landlockReadRoots(s2, &list, &dir, ["/home/u"])) assert(!within("/home/u/.ssh", r), r);
    // A symlink to a denied path (or to a directory holding one) is judged by
    // its target: `alias -> .ssh` is not granted, `cfg -> .config` is split.
    string res(string p)
    {
        if (p == "/home/u/src/alias") return "/home/u/.ssh";
        if (p == "/home/u/src/cfg") return "/home/u/.config";
        return p;
    }
    tree["/home/u/src"] = ["alias", "cfg", "main.d"];
    ReadPlan w3 = { confine: ReadConfine.workspace, denied: ["/home/u/.ssh", "/home/u/.config/gh"],
        readable: ["/home/u/src/alias", "/home/u/src/cfg", "/home/u/src/main.d"] };
    auto sr = landlockReadRoots(w3, &list, &dir, null, &res);
    assert(sr == ["/home/u/.config/git", "/home/u/src/main.d"], sr.join(" "));
    ReadPlan s3 = { confine: ReadConfine.secrets, denied: ["/home/u/.ssh"] };
    foreach (r; landlockReadRoots(s3, &list, &dir, null, &res)) assert(!within(r, "/home/u/.ssh"), r);
    // A symlink discovered while splitting can't reach an unapproved root;
    // one inside an approved root (or a split of `secrets` mode) still works.
    string res2(string p)
    {
        if (p == "/work/escape") return "/home/u/other";
        if (p == "/work/inside") return "/work/lib";
        if (p == "/approved") return "/home/u/other2";
        return p;
    }
    tree["/work"] = ["escape", "inside", "lib", "private"];
    ReadPlan w4 = { confine: ReadConfine.workspace, denied: ["/work/private"], readable: ["/work", "/approved"] };
    auto er = landlockReadRoots(w4, &list, &dir, null, &res2);
    assert(er == ["/work/lib", "/home/u/other2"], er.join(" "));
    ReadPlan s4 = { confine: ReadConfine.secrets, denied: ["/work/private"] };
    tree["/"] = ["work"];
    assert(landlockReadRoots(s4, &list, &dir, null, &res2).canFind("/home/u/other"));
    // A dangling link found while splitting (`resolve` fails) gets no rule,
    // in both modes, so it can't make the helper reject the whole rule set.
    string resDangling(string p) => p == "/work/stale" ? null : p;
    tree["/work"] = ["stale", "lib", "private"];
    foreach (m; [w4, s4])
        assert(!landlockReadRoots(m, &list, &dir, null, &resDangling).canFind("/work/stale"));
    assert(landlockReadRoots(w4, &list, &dir, null, &resDangling).canFind("/work/lib"));
    // Cyclic links (`a -> .`, `b -> .`) split each directory once, not 2^64 times.
    size_t listed;
    string[] countList(string d) { ++listed; return list(d); }
    string res3(string p) { return p == "/cyc/a" || p == "/cyc/b" ? "/cyc" : p; }
    tree["/cyc"] = ["a", "b", "private", "ok"];
    ReadPlan w5 = { confine: ReadConfine.workspace, denied: ["/cyc/private"], readable: ["/cyc"] };
    assert(landlockReadRoots(w5, &countList, &dir, null, &res3) == ["/cyc/ok"]);
    import std.conv : to;
    assert(listed == 1, listed.to!string);
    // Denying `/` grants nothing.
    ReadPlan s5 = { confine: ReadConfine.secrets, denied: ["/"] };
    assert(landlockReadRoots(s5, &list, &dir).length == 0);
}

// issue #333: sandboxed commands can't read denied paths; normal work still runs
version (HasOsSandbox) unittest
{
    import std.file : write, mkdirRecurse;
    auto ws = outsideDir(), secret = outsideDir();
    scope (exit) { rmTree(ws); rmTree(secret); }
    write(secret ~ "/id_key", "PRIVATE");
    write(ws ~ "/a.txt", "workspace-data");
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, denyRead: [secret] };
    bool ok; string text;
    if (run(c, ws, format(`cat "%s/id_key"; ls "%s"; cat a.txt; ls /usr/bin >/dev/null && echo listed; true`, secret,
        secret), ok, text))
    {
        assert(!text.canFind("PRIVATE"), "a sandboxed command read a denied file: " ~ text);
        assert(looksDenied(text), text);
        assert(text.canFind("workspace-data") && text.canFind("listed"), text);
    }
    // The real home secrets are denied by default.
    auto gh = joinPath(homeDir(), ".config/gh");
    if (isDir(gh) && run(c, ws, format(`ls "%s" && echo LISTED`, gh), ok, text))
        assert(!text.canFind("LISTED"), "ls ~/.config/gh succeeded under the sandbox: " ~ text);
    // Workspace confinement: only the workspace (and toolchains) are readable.
    auto other = outsideDir();
    scope (exit) rmTree(other);
    write(other ~ "/sibling.txt", "SIBLING");
    SandboxConfig w = { mode: SandboxMode.workspace, toolCaches: false, readConfine: ReadConfine.workspace };
    if (run(w, ws, format(`cat a.txt; cat "%s/sibling.txt"; /bin/sh -c 'echo shell-ok'; true`, other), ok, text))
    {
        assert(text.canFind("workspace-data") && text.canFind("shell-ok"), text);
        assert(!text.canFind("SIBLING"), "read_confine = workspace let a command read a sibling directory: " ~ text);
    }
}

// issue #333 review: a write root holding a denied path is split so the denied
// path (or a directory above it) can't be renamed or linked out of the deny
unittest
{
    string[][string] tree = [
        "/w": ["a.txt", ".sbt", "src", "lnk"],
        "/w/.sbt": ["private", "other"],
    ];
    string[] list(string d) { return d in tree ? tree[d] : null; }
    bool dir(string d) { return (d in tree) !is null || d == "/w/src" || d == "/w/.sbt/private"; }
    bool link(string d) { return d == "/w/lnk"; }
    auto r = landlockWriteRoots(["/w", "/tmp"], ["/w/.sbt/private"], &list, &dir, &link);
    assert(r == ["!/w", "/w/a.txt", "!/w/.sbt", "/w/.sbt/other", "/w/src", "/tmp"], r.join(" "));
    // No root covering the denied path keeps REMOVE/REFER; the denied path gets no rule.
    foreach (x; r)
        if (!x.startsWith(guardedRoot)) assert(!within("/w/.sbt/private", x), x);
    // A symlink met while splitting is never granted (a rule would follow it).
    assert(!r.canFind("/w/lnk"));
    // A root without a denied path is untouched; a root inside one gets nothing.
    assert(landlockWriteRoots(["/w/src"], ["/w/.sbt/private"], &list, &dir, &link) == ["/w/src"]);
    assert(landlockWriteRoots(["/w/.sbt/private"], ["/w/.sbt/private"], &list, &dir, &link).length == 0);
}

// issue #333 review: a denied path inside a writable root fails closed on
// Linux, since `ln secret alias` in the same directory needs only MAKE_REG
unittest
{
    assert(deniedInsideWritable(["/w", "/tmp"], ["/h/.ssh"]) is null);
    auto e = deniedInsideWritable(["/tmp", "/w"], ["/h/.ssh", "/w/.sbt/private"]);
    assert(e.canFind("/w/.sbt/private") && e.canFind("read_confine") && e.canFind("Move the secret"), e);
    // cwd = $HOME (or an ancestor of a default-denied path) is refused too.
    assert(deniedInsideWritable(["/h"], ["/h/.config/gh"]) !is null);
    // A root that is itself denied, or inside a denied path, is not an overlap.
    assert(deniedInsideWritable(["/w/.sbt/private"], ["/w/.sbt/private"]) is null);
    assert(deniedInsideWritable(["/w/.sbt/private/x"], ["/w/.sbt/private"]) is null);
}

version (linux) unittest // the refusal reaches the command, so the ln alias never runs
{
    import std.exception : collectExceptionMsg;
    import std.file : write;
    import nano.landlock : check;
    if (check(true) !is null) return; // no usable Landlock: command() fails closed anyway
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    write(ws ~ "/secret", "PRIVATE");
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, denyRead: ["secret"] };
    auto msg = collectExceptionMsg(c.command("bash", "ln secret public; cat public", ws));
    assert(msg !is null && msg.canFind("sandbox refused") && msg.canFind("secret"), msg);
    // read_confine = off runs it (reads aren't confined at all then).
    SandboxConfig off = { mode: SandboxMode.workspace, toolCaches: false, denyRead: ["secret"],
        readConfine: ReadConfine.off };
    assert(off.command("bash", "true", ws).length);
    // Without the overlap the command is built as before.
    SandboxConfig plain = { mode: SandboxMode.workspace, toolCaches: false };
    assert(plain.command("bash", "true", ws).length);
    // The startup probe returns the refusal instead of throwing (review of #339).
    auto why = applyFailure(c, ws);
    assert(why !is null && why.canFind("sandbox refused"), why);
    assert(off.overlapRefusal(ws) is null && plain.overlapRefusal(ws) is null);
}

unittest // one command discovers its writable roots once and reuses them (issue #410)
{
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, readConfine: ReadConfine.workspace };
    size_t calls;
    auto plan = c.readPlanWith("/w", () { ++calls; return ["/w/out"]; });
    assert(calls <= 1);
    if (c.confinesReads) assert(plan.readable.canFind("/w/out"));
    ReadPlan off;
    assert(SandboxConfig.overlapRefusalOf(["/"], off) is null, "unconfined reads never refuse");
}

// issue #412: a single-quoted or escaped `$` stays literal in the shell,
// per segment: only the references the shell expands are expanded.
unittest
{
    import std.conv : to;
    import std.range : empty;
    auto env = ["TOKEN": "expanded", "A": "expanded", "B": "token"];
    auto q = credentialStoreFiles("[credential]\n\thelper = store --file='/vault/$TOKEN'\n", "/h", env);
    assert(q == ["/vault/$TOKEN"], q.to!string);
    auto e = credentialStoreFiles("[credential]\n\thelper = store --file=/vault/\\\\$TOKEN\n", "/h", env);
    assert(e == ["/vault/$TOKEN"], e.to!string);
    auto m = credentialStoreFiles("[credential]\n\thelper = store --file='/vault/$A'/$B\n", "/h", env);
    assert(m == ["/vault/$A/token"], m.to!string);
    auto d = credentialStoreFiles("[credential]\n\thelper = store --file=\"/vault/$A\"/'$B'\n", "/h", env);
    assert(d == ["/vault/expanded/$B"], d.to!string);
    auto t = credentialStoreFiles("[credential]\n\thelper = store --file='~/x'\n", "/h", env);
    assert(t.empty, "a quoted ~ is a relative path, not home");
}

// issue #412: the shell does not re-expand a `$` that came from HOME, so a
// HOME holding a literal `$` must reach the deny path unchanged.
unittest
{
    auto env = ["HOME": "/home/$vault", "vault": "x"];
    assert(credentialStoreFiles("[credential]\n\thelper = store --file ~/token-store\n", "/h", env)
        .canFind("/home/$vault/token-store"));
    assert(credentialStoreFiles("[credential]\n\thelper = store --file ~\n", "/h", ["HOME": "/h/${v}"])
        .canFind("/h/${v}"));
    assert(credentialStoreFiles("[credential]\n\thelper = store --file ~/$S/c\n", "/h", ["HOME": "/h$", "S": "s"])
        .canFind("/h$/s/c"));
    // A variable with an absolute value stays under HOME (`~/$X` -> $HOME//etc/creds).
    assert(credentialStoreFiles("[credential]\n\thelper = store --file ~/$X\n", "/h", ["HOME": "/h", "X": "/etc/creds"])
        .canFind("/h//etc/creds"));
}

// issue #412: `${NAME:-word}`-style defaults expand as the shell does, and an
// unsupported `${...}` form fails closed by denying `/`.
unittest
{
    string[] f(string v, string[string] env = null)
    {
        return credentialStoreFiles("[credential]\n\thelper = store --file=" ~ v ~ "\n", "/h", env);
    }
    assert(f("${VAULT:-/srv/private}/token") == ["/srv/private/token"]);
    assert(f("${VAULT:-/srv/private}/token", ["VAULT": "/v"]) == ["/v/token"]);
    assert(f("${VAULT:-/srv/private}/token", ["VAULT": ""]) == ["/srv/private/token"]);
    assert(f("${VAULT-/srv/private}/token", ["VAULT": ""]) == ["/token"]);
    assert(f("${VAULT:=/srv/x}/t") == ["/srv/x/t"]);
    assert(f("${VAULT=/srv/x}/t") == ["/srv/x/t"]);
    assert(f("/a${VAULT:+/set}/t", ["VAULT": "y"]) == ["/a/set/t"]);
    assert(f("/a${VAULT+/set}/t") == ["/a/t"]);
    assert(f("${VAULT:-${ALT:-/d}}/t", ["ALT": "/alt"]) == ["/alt/t"]);
    assert(credentialStoreVarNames("[credential]\n\thelper = store --file=${VAULT:-$ALT}/t\n") == ["VAULT", "ALT"]);
    // Pattern removal and length are evaluated, so `..` can't hide in them.
    assert(f("/srv/keys/${VAULT%x}/token", ["VAULT": "../privatex"]) == ["/srv/keys/../private/token"]);
    assert(f("/s/${V%%/*}/t", ["V": "a/b/c"]) == ["/s/a/t"]);
    assert(f("/s/${V%/*}/t", ["V": "a/b/c"]) == ["/s/a/b/t"]);
    assert(f(`"/s/${V#*/}/t"`, ["V": "a/b/c"]) == ["/s/b/c/t"]);
    assert(f(`"/s/${V##*/}/t"`, ["V": "a/b/c"]) == ["/s/c/t"]);
    assert(f("/s/${V%z}/t", ["V": "a"]) == ["/s/a/t"]);
    // A quoted or escaped pattern character is literal to the shell: fail closed.
    assert(f("/srv/${V%%'*'}/token", ["V": "private"]) == ["/"]);
    assert(f(`"/srv/${V%%'*'}/token"`, ["V": "private"]) == ["/"]);
    assert(f(`\"/srv/${V%%\"*\"}/token\"`, ["V": "private"]) == ["/"]);
    assert(f(`/srv/${V%%\\*}/token`, ["V": "private"]) == ["/"]);
    // Quotes inside a default word still expand.
    assert(f(`${V:-'/srv/a'}/t`) == ["/srv/a/t"]);
    assert(f(`"/srv/${#VAULT}/t"`, ["VAULT": "abc"]) == ["/srv/3/t"]);
    assert(credentialStoreVarNames("[credential]\n\thelper = store --file=\"/${#VAULT}\"\n") == ["VAULT"]);
    // Any other form could name anything: fail closed by denying `/`.
    assert(f("/srv/keys/${V/a/..}/t") == ["/"]);
    assert(f("$D/keys/${X:1}/t", ["D": "/srv"]) == ["/"]);
    assert(f("~/${X^}/t") == ["/"]);
    assert(f("${V:-/a/${X,}}/t") == ["/"]);
    // `=`/`:=` assign the default for later references in the same helper.
    assert(f("/vault${V:=/team}${V}/token") == ["/vault/team/team/token"]);
    assert(f("/vault${V=/team}$V/token", ["V": ""]) == ["/vault/token"]);
    // An unquoted `~` leading a default/alternative word is HOME.
    assert(f("${VAULT:-~/private}/token") == ["/h/private/token"]);
    assert(f("${VAULT:-~}/token", ["HOME": "/e"]) == ["/e/token"]);
    assert(f("/a${VAULT:+~/p}", ["VAULT": "y"]) == ["/a/h/p"]);
    assert(f("${VAULT:-'~'/private}/token") == null, "a quoted tilde stays literal (relative)");
    assert(f("${VAULT:-~bob/x}/t") == ["/"]);
}

// issue #334: the OS, not only the generated rules, lets a sandboxed command
// reach the egress proxy's port and refuses every other local TCP port. Two
// local listeners stand in for the proxy and for a host outside the
// allowlist, so no public service is involved.
version (HasOsSandbox) unittest
{
    import std.socket : TcpSocket, InternetAddress;
    import nano.safeio : stdErr;
    if (skipUnderTempRoot("egress port enforcement test")) return;
    TcpSocket listen()
    {
        auto s = new TcpSocket;
        s.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        s.listen(4);
        return s;
    }
    auto proxy = listen(), other = listen();
    scope (exit) { proxy.close(); other.close(); }
    ushort port(TcpSocket s) { import std.conv : to; return s.localAddress.toPortString.to!ushort; }
    auto ws = outsideDir();
    scope (exit) rmTree(ws);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false, allowHosts: ["example.com"],
        allowHostsSet: true, proxyPort: port(proxy) };
    assert(c.egressPort == port(proxy) && !c.networkOpen);
    // A connect completes against the listen backlog, so nothing needs to accept.
    auto script = format(`(exec 3<>/dev/tcp/127.0.0.1/%s) 2>/dev/null && echo proxy-ok || echo proxy-refused; `
        ~ `(exec 3<>/dev/tcp/127.0.0.1/%s) 2>/dev/null && echo other-ok || echo other-refused`, port(proxy), port(other));
    version (linux)
    {
        // `command()` refuses to build a network-blocking sandbox without
        // Landlock ABI 4, so check before running rather than after.
        import nano.landlock : check;
        if (auto why = check(false))
        {
            stdErr.writeln("note: skipped egress port enforcement test: " ~ why);
            return;
        }
    }
    bool ok; string text;
    if (!run(c, ws, script, ok, text)) return;
    assert(text.canFind("proxy-ok"), "the sandbox refused the egress proxy port: " ~ text);
    assert(text.canFind("other-refused") && !text.canFind("other-ok"),
        "the sandbox let a command reach a local port other than the proxy: " ~ text);
}
