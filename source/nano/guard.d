/// The built-in destructive-command guard (port of `Guard` in
/// src/permissions.rs). It runs on every bash command regardless of the
/// user's rules and refuses operations whose damage would be catastrophic:
/// deleting `/`, home or system directories, writing raw devices, formatting
/// disks, force-pushing protected branches, dropping databases, and so on.
module nano.guard;

@safe:

import std.algorithm : canFind, any, startsWith, endsWith, all, count, splitter;
import std.array : join;
import std.format : format;
import std.regex : regex, matchFirst, ctRegex, replaceAll;
import std.string : strip, toLower, indexOf, lastIndexOf;
import nano.gitroot : gitRoot;
import std.uni : asLowerCase;
import nano.shell;
import nano.result : orThrow, toOption;
import nano.cmdexpand;
import nano.paths;

immutable string[] dbClients = ["psql", "pgcli", "mysql", "mariadb", "mycli", "sqlite3", "litecli", "duckdb", "sqlcmd",
    "mongosh", "mongo", "redis-cli", "valkey-cli", "cqlsh", "clickhouse-client", "clickhouse", "cockroach", "snowsql",
    "usql", "bq"];

/// Directories whose contents are the operating system.
immutable string[] systemDirs = ["/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/share",
    "/etc", "/private/etc", "/System", "/boot", "/lib", "/lib32", "/lib64", "/proc", "/sys", "/dev", "/var/lib",
    "/private/var/lib", "/private/var/db"];

/// Exact `var` roots (descendants such as `/var/folders` are allowed).
immutable string[] varRoots = ["/var", "/private/var"];

private auto destructiveSql() nothrow
{
    static re = ctRegex!(`\b(drop\s+(database|schema|table|user|role|owned\s+by)\b|truncate\s+(table\s+)?[\w"` ~ "`"
        ~ `\[]|delete\s+from\s+[\w."` ~ "`" ~ `\[\]]+\s*($|;|'|"|\))|delete\s+from\s+[\w."` ~ "`"
        ~ `\[\]]+[^;]*\b(where|or)\s+(not\s+)?(true\b|\d+\s*=\s*\d+|'[^']*'\s*=\s*'[^']*'|"[^"]*"\s*=\s*"[^"]*")|alter\s+table\s+\S+\s+drop\s|dropDatabase\s*\(|flushall\b|flushdb\b)`,
        "i");
    return re;
}

private auto forkBomb()
{
    static re = ctRegex!(`:\s*\(\s*\)\s*\{[^}]*:\s*\|\s*:`);
    return re;
}

/// `cmd` with redirection `r`, as a refusal names it (`echo x > $f`).
string redirectText(const Simple cmd, const Redirect r) pure
{
    auto c = commandText(cmd);
    return (c.length ? c ~ " " : "") ~ r.op ~ " " ~ r.target.text;
}

/// Refuse a redirection that writes directly to a raw device (`> /dev/sda`).
void deviceWriteAt(string target, string cwd)
{
    auto path = resolveTarget(target, cwd);
    bool dev = path.startsWith("/dev/") && !safeDevices.canFind(path) && !path.startsWith("/dev/fd/")
        && !path.startsWith("/dev/shm/") && !path.startsWith("/dev/pts/");
    if (dev) throw new Blocked(format("it writes directly to the device %s", target));
}

/// Split arguments into flags and operands (everything after `--` is an operand).
void splitFlags(const Word[] args, out string[] flags, out const(Word)[] operands) pure nothrow
{
    bool onlyOperands = false;
    foreach (arg; args)
    {
        if (!onlyOperands && arg.text == "--") onlyOperands = true;
        else if (!onlyOperands && arg.text.startsWith("-") && arg.text.length > 1) flags ~= arg.text;
        else operands ~= arg;
    }
}

/// The `mv`/`cp` destination given via `-t DIR`, `-tDIR` or `--target-directory[=]DIR`.
string mvTargetDir(const Word[] args) pure nothrow
{
    foreach (i, arg; args)
    {
        auto t = arg.text;
        if (t == "--") break;
        if (t.startsWith("--target-directory=")) return t["--target-directory=".length .. $];
        if (t == "--target-directory" || t == "-t") return i + 1 < args.length ? args[i + 1].text : null;
        if (t.length > 2 && t.startsWith("-t") && !t.startsWith("--")) return t[2 .. $];
    }
    return null;
}

/// The checked-out branch in `dir`, or null.
string currentBranch(string dir)
{
    import std.process : execute, Config;
    try
    {
        auto r = execute(["git", "symbolic-ref", "--short", "-q", "HEAD"], null, Config.stderrPassThrough & Config.none,
            size_t.max, dir);
        auto name = r.output.strip;
        return r.status == 0 && name.length ? name : null;
    }
    catch (Exception) return null; // git missing or not a repository: no branch
}

/// The index of the `)` closing the substitution whose `(` is at `open`,
/// skipping quoted text, escapes, comments and nested `$(` inside double
/// quotes; `raw.length` when unmatched, so a misparse only over-reaches
/// (fail closed).
private size_t substitutionEnd(string raw, size_t open) pure nothrow @nogc
{
    // Each level is a paren depth (> 0) or 0 for a double-quoted string.
    int[64] stack;
    size_t top = 0;
    stack[top++] = 1;
    for (size_t j = open + 1; j < raw.length; ++j)
    {
        immutable c = raw[j];
        if (c == '\\') { ++j; continue; }
        if (stack[top - 1] == 0)
        {
            if (c == '"') --top;
            else if (c == '$' && j + 1 < raw.length && raw[j + 1] == '(')
            {
                if (top == stack.length) return raw.length;
                stack[top++] = 1;
                ++j;
            }
            continue;
        }
        if (c == '\'')
        {
            while (++j < raw.length && raw[j] != '\'') {}
        }
        else if (c == '#' && (raw[j - 1] == ' ' || raw[j - 1] == '\t' || raw[j - 1] == '\n' || raw[j - 1] == '('))
        {
            while (j + 1 < raw.length && raw[j + 1] != '\n') ++j;
        }
        else if (c == '"')
        {
            if (top == stack.length) return raw.length;
            stack[top++] = 0;
        }
        else if (c == '(') ++stack[top - 1];
        else if (c == ')' && --stack[top - 1] == 0)
        {
            if (--top == 0) return j;
        }
    }
    return raw.length;
}

/// Whether `raw` runs anything conditionally, in the background or in a
/// subshell, where a `cd` may not take effect for the next command.
/// Deliberately coarse (quoted text counts too): it only ever fails closed.
bool hasScopedFlow(string raw)
{
    static re = ctRegex!(`\|\||(^|[^|])\|($|[^|])|(^|[^&>])&($|[^&>])|(^|[^$<>])\(|(^|[\s;&|(])(if|elif|else|while|until|case|for|select|function)($|[\s;])`);
    if (!matchFirst(raw, re).empty) return true;
    if (redefinesCommands(raw)) return true;
    // A `cd` inside a command substitution runs in a subshell: the next
    // command's directory is not what a flattened walk would track.
    static cdRe = ctRegex!(`(^|[\s;&|(\x60])(cd|pushd|popd)($|[\s;&|)\x60])`);
    for (size_t i = 0; i < raw.length; ++i)
    {
        size_t end = raw.length;
        if (raw[i] == '`')
        {
            foreach (j; i + 1 .. raw.length)
                if (raw[j] == '`') { end = j; break; }
        }
        else if (raw[i] == '(' && i > 0 && (raw[i - 1] == '$' || raw[i - 1] == '<' || raw[i - 1] == '>'))
            end = substitutionEnd(raw, i);
        else continue;
        if (!matchFirst(raw[i + 1 .. end], cdRe).empty) return true;
        // A closing backtick must not be read as the next opening one.
        if (raw[i] == '`') i = end;
    }
    return false;
}

unittest
{
    assert(!hasScopedFlow("cd sub && echo hi > out; cd ..; echo $(pwd) 2>&1 >/dev/null &> x"));
    foreach (s; ["(cd x)", "cd x || true", "cd x | cat", "cd x &", "if cd x; then :; fi", "while :; do cd x; done"])
        assert(hasScopedFlow(s), s);
    assert(hasScopedFlow(`cd /dev; : "$(cd /)"; echo hi > "$(pwd)/sda"`));
    assert(hasScopedFlow("cd /dev; : `cd /`; echo hi"));
    assert(hasScopedFlow(`cd /dev; cat <(cd /); echo hi > "$(pwd)/sda"`));
    assert(hasScopedFlow(`cd /dev; tee >(cd /); echo hi > "$(pwd)/sda"`));
    assert(hasScopedFlow(`cd /dev; : "$(echo ')'; cd /)"; echo hi > "$(pwd)/sda"`));
    assert(!hasScopedFlow("cd sub; echo hi > \"$(pwd)/out\""));
    assert(!hasScopedFlow(`cd sub && echo hi > "$(pwd)/out.txt"`));
    assert(!hasScopedFlow("cd sub && echo hi > \"$(pwd)/out.txt\"\ncd sub\npwd"));
    assert(hasScopedFlow(`: "$(echo "$(echo ")")"; cd /)"`));
    assert(hasScopedFlow("cd /dev; : \"$(# )\ncd /)\"; echo hi"));
    assert(hasScopedFlow(`: $(echo \); cd /)`));
}

/// Whether `raw` both writes a variable at run time (`printf -v`, `read`,
/// `mapfile`/`readarray`, `getopts`, or a loop over a substitution) and
/// evaluates arithmetic (`$((..))`, `((..))`, `let`, `${a[..]}`), where bash
/// runs any `$(...)` the variable's value holds. Coarse: it only fails closed.
bool evaluatesRuntimeCode(string raw)
{
    static arithRe = ctRegex!(`\$\(\(|(^|[\s;&|(])\(\(|(^|[\s;&|(])let\s|\$\{[^}]*\[`);
    if (matchFirst(raw, arithRe).empty) return false;
    static writerRe = ctRegex!(`(^|[\s;&|(\x60])(printf\s+(--\s+)?-v|read|mapfile|readarray|getopts)($|[\s;&|)])`);
    if (!matchFirst(raw, writerRe).empty) return true;
    static loopRe = ctRegex!(`(^|[\s;&|(])(for|select)\s[^;]*\sin\s[^;]*(\$\(|\x60|\$\{|\$[A-Za-z_])`);
    return !matchFirst(raw, loopRe).empty;
}

unittest
{
    assert(evaluatesRuntimeCode(`printf -v x '%s' '$(reboot)'; echo $((x))`));
    assert(evaluatesRuntimeCode(`read x; echo $((x))`));
    assert(evaluatesRuntimeCode(`mapfile a < f; (( a[0] ))`));
    assert(evaluatesRuntimeCode(`readarray a < f; let y=a`));
    assert(evaluatesRuntimeCode(`printf -v i 1; echo ${arr[i]}`));
    assert(evaluatesRuntimeCode(`for x in $(cat f); do echo $((x)); done`));
    assert(!evaluatesRuntimeCode(`for i in 1 2 3; do echo $((i+1)); done`));
    assert(!evaluatesRuntimeCode(`read x; echo "$x"`));
    assert(!evaluatesRuntimeCode(`printf -v x '%s' 1; echo $x`));
}

/// Whether `raw` uses `alias`, `enable` or `shopt`, which can hide a `cd`
/// behind any command name: the directory then can't be followed (#420).
bool redefinesCommands(string raw)
{
    static re = ctRegex!(`(^|[\s;&|(\x60])(alias|enable|shopt)($|[\s;&|)\x60])`);
    return !matchFirst(raw, re).empty;
}

/// The first variable-writing word in `commands` whose target name is
/// computed at run time (`export ${t}DIR=x`, `printf -v "$n"`, `unset $v`,
/// `declare -n r=$v`), or null. Such a write may rebind `TMPDIR`, `CDPATH`
/// or anything else the redirect checks trust, so it fails closed (#420).
string computedNameWrite(const Simple[] commands)
{
    static bool computed(string t) pure
    {
        return t.canFind('$') || t.canFind('`') || t.canFind('*') || t.canFind('?') || t.canFind('[');
    }
    foreach (cmd; commands)
    {
        auto ws = cmd.words;
        size_t i = 0;
        while (i < ws.length && isAssignment(ws[i].text)) ++i;
        // Skip `builtin`/`command` and their option words (`command -p`, `--`),
        // so the wrapped builtin is still the one checked.
        while (i < ws.length && !ws[i].dynamic && ["builtin", "command"].canFind(ws[i].text))
        {
            ++i;
            while (i < ws.length && !ws[i].dynamic && ws[i].text.startsWith("-")) ++i;
        }
        if (i >= ws.length) continue;
        auto args = ws[i + 1 .. $];
        switch (ws[i].dynamic ? "" : basename(ws[i].text))
        {
        case "export", "declare", "typeset", "local", "readonly":
            bool nameref = args.any!(a => a.text.startsWith("-") && a.text.canFind('n'));
            foreach (a; args)
            {
                if (a.text.startsWith("-") || a.text.startsWith("+")) continue;
                auto eq = a.text.indexOf('=');
                if (computed(nameref ? a.text : a.text[0 .. eq < 0 ? $ : eq])) return a.text;
            }
            break;
        case "unset":
            foreach (a; args) if (!a.text.startsWith("-") && computed(a.text)) return a.text;
            break;
        case "printf":
            foreach (j, a; args)
            {
                if (a.text == "-v" && j + 1 < args.length && computed(args[j + 1].text)) return args[j + 1].text;
                if (a.text.startsWith("-v") && a.text.length > 2 && computed(a.text[2 .. $])) return a.text;
                if (!a.text.startsWith("-")) break;
            }
            break;
        case "read", "mapfile", "readarray", "getopts":
            // Fail closed: every word except an option's value may be a name.
            static immutable valued = ["-d", "-i", "-n", "-N", "-p", "-t", "-u", "-O", "-s", "-C", "-c"];
            foreach (j, a; args)
            {
                if (j > 0 && valued.canFind(args[j - 1].text)) continue;
                if (ws[i].text == "getopts" && j == 0) continue;
                if (computed(a.text)) return a.text;
            }
            break;
        default: break;
        }
    }
    return null;
}

/// A resolved path operand.
private struct Resolved
{
    string path;
    bool glob;
}

/// Whether `raw` may change `TMPDIR`: any mention of the name other than a
/// plain `$TMPDIR` or `${TMPDIR}` read (an assignment, `export`, `unset`,
/// `read`, `printf -v`, `${TMPDIR:=...}`). Redirects trust `$TMPDIR` to be
/// the real temp directory, so a rebinding fails closed (issue #420).
bool rebindsTempDir(string raw)
{
    raw = unquotedNames(raw);
    static re = ctRegex!(`\$TMPDIR(?![A-Za-z0-9_])|\$\{TMPDIR\}`);
    auto rest = replaceAll(raw, re, "");
    static word = ctRegex!(`(^|[^A-Za-z0-9_])TMPDIR($|[^A-Za-z0-9_])`);
    return !matchFirst(rest, word).empty;
}

/// `raw` with every quote and backslash removed, so a name split by quoting
/// (`TMP''DIR`, `CDP\\ATH`), which bash joins by quote removal, reads as one
/// word when scanning for it.
string unquotedNames(string raw)
{
    static q = ctRegex!(`['"\\]`);
    return replaceAll(raw, q, "");
}

unittest
{
    assert(!rebindsTempDir(`echo hi > "$TMPDIR/x" "${TMPDIR}/y" $TMPDIR_X`));
    foreach (s; [`TMPDIR=/etc; :`, `export TMPDIR`, `unset TMPDIR`, `: ${TMPDIR:=/etc}`, `read TMPDIR`,
            `printf -v TMPDIR x`, `env TMPDIR=/ x`, `: ${TMPDIR:-/etc}`,
            `export TMP''DIR=/etc; echo hi > "$TMPDIR/x"`, `export TMP""DIR=/etc`, `export TMP\\DIR=/etc`,
            `declare -x TMP''DIR=/etc`, `printf -v TMP''DIR /etc`])
        assert(rebindsTempDir(s), s);
}

/// Result of `resolve`: undeterminable, empty (expands to nothing), or a path.
private enum Res { err, none, some }

/// Marks where `Guard.redirectWrite` left an unresolved expansion in a path
/// (a NUL, which no shell word contains).
private enum string unresolvedMark = "\0";

struct Guard
{
    /// Working directory, symlink-resolved.
    string cwd;
    string home;
    const(string)[] protectedBranches;
    Known[string] assigned;
    bool[string] loopBound;
    /// Directory relative paths resolve against; null once unknown.
    string base;
    size_t depth;
    /// Loop variables bound only to relative literal words (issue #420).
    bool[string] relativeLoopVars;
    /// Set once a `cd`/`pushd`/`popd` ran: a variable assigned `$(pwd)` may
    /// then hold another directory than the current one.
    bool dirChanged;
    /// The command line runs commands conditionally or in subshells (`||`,
    /// `|`, `&`, `( )`, `if`/`while`/...): a `cd` then cannot be followed in
    /// order, so it makes the directory unknown.
    bool scopedFlow;
    /// Variables whose `NAME=$(...)` assignment has already been checked in
    /// order: only these may use the substitution's known value.
    bool[string] sourceReady;
    /// The command line has an `&&`: an assignment may be skipped.
    bool andChained;
    /// The command line mentions `CDPATH`: a relative `cd` may go anywhere.
    bool cdPathSet;

    void check(string raw, const Simple[] commands)
    {
        if (!matchFirst(raw, forkBomb()).empty) throw new Blocked("this looks like a fork bomb");
        // `${x@P}` expands `x` as a prompt string, running any `$(...)` in
        // its value: code nano-coder never sees.
        static promptRe = ctRegex!(`\$\{[^}]*@P`);
        if (!matchFirst(raw, promptRe).empty)
            throw new Blocked("`${...@P}` expands a value as a prompt string, which runs command substitutions in it");
        // A variable holding shell code runs it when re-evaluated (`$((x))`,
        // `${a[$x]}`, `${x@P}`): refuse to store it at all.
        foreach (name, a; assigned)
            if (a.known && (a.value.canFind("$(") || a.value.canFind('`')))
                throw new Blocked(format("`%s` holds shell code (`%s`) that arithmetic or prompt expansion would run; "
                    ~ "don't store commands in variables", name, a.value));
        if (evaluatesRuntimeCode(raw))
            throw new Blocked("arithmetic here may evaluate a variable written at run time (`printf -v`, `read`, "
                ~ "`mapfile`, a substituted loop list), which would run any shell code it holds");
        if (rebindsTempDir(raw))
            throw new Blocked("it sets or unsets TMPDIR; nano-coder lets writes into $TMPDIR only as the real temp "
                ~ "directory, so use it as is");
        if (auto w = computedNameWrite(commands))
            throw new Blocked(format("`%s` writes a variable whose name is computed at run time, which could rebind "
                ~ "TMPDIR, CDPATH or PATH; name the variable literally", w));
        if (redefinesCommands(raw)) { base = null; dirChanged = true; }
        bool scanSql = false;
        scopedFlow |= hasScopedFlow(raw);
        andChained |= raw.canFind("&&");
        cdPathSet |= unquotedNames(raw).canFind("CDPATH");
        foreach (cmd; commands)
        {
            scope (success) noteAssignments(cmd);
            foreach (r; cmd.redirects)
                if (isWriteRedirect(r.op)) redirectWrite(r.target, redirectText(cmd, r));
            if (!cmd.words.length || (cmd.words.all!(w => isAssignment(w.text))
                && cmd.words.any!(w => isSubstitutionAssignment(w)))) continue;
            auto first = cmd.words[0];
            if (first.dynamic && !first.glob)
            {
                bool known, varsKnown;
                auto resolved = substituteWord(first, known, varsKnown).strip;
                if (!known)
                    throw new Blocked(format("`%s` runs a command computed at run time (in `%s`); name the program, or "
                        ~ "look it up with a quoted `\"$(which NAME)\"`", first.text, commandText(cmd)));
                if (resolved != first.text)
                {
                    if (depth >= maxExpandDepth) throw new Blocked("commands nest too deeply to inspect");
                    auto line = resolved;
                    foreach (w; cmd.words[1 .. $]) line ~= " " ~ w.text;
                    Simple[] reparsed;
                    try reparsed = expandAll(parse(line).orThrow!(m => new Exception(m)));
                    catch (Exception e) throw new Blocked(format("could not inspect `%s` (%s)", line, e.msg));
                    ++depth;
                    scope (exit) --depth;
                    check(line, reparsed);
                    continue;
                }
            }
            auto program = basename(first.text);
            auto args = cmd.words[1 .. $];
            bool isInterp = interpreters.any!(p => program.startsWith(p));
            Word script;
            if (isInterp && interpreterInlineScript(args, script)) scriptText([script]);
            bool interpEval = isInterp && args.any!((a) {
                auto t = a.text;
                return ["-c", "-e", "-E", "-r", "--eval", "eval"].canFind(t)
                    || ((t.startsWith("-c") || t.startsWith("-e") || t.startsWith("-E") || t.startsWith("-r")) && t.length > 2)
                    || t.startsWith("--eval=");
            });
            scanSql |= cmd.words.any!(w => dbClients.canFind(basename(w.text))) || interpEval;
            switch (program)
            {
            case "cd", "pushd", "popd": trackDirectory(cmd); break;
            default: command(program, args);
            }
        }
        if (scanSql)
        {
            auto m = matchFirst(raw, destructiveSql());
            if (!m.empty) throw new Blocked(format("it runs destructive database statements (`%s`)", m.hit.strip));
        }
    }

    /// Record the `NAME=$(...)` assignments `cmd` makes (see `sourceReady`).
    /// Under `scopedFlow`, or after an `&&`, the assignment may run in a
    /// subshell or not at all, so none is recorded.
    void noteAssignments(const Simple cmd)
    {
        if (scopedFlow || andChained) return;
        foreach (w; cmd.words)
        {
            if (!isAssignment(w.text)) break;
            auto name = w.text[0 .. w.text.indexOf('=')];
            while (name.endsWith("+")) name = name[0 .. $ - 1];
            sourceReady[name] = true;
        }
    }

    /// Follow a `cd`/`pushd`/`popd` in `cmd`, so later relative paths and
    /// `$(pwd)` resolve where the shell will be.
    void trackDirectory(const Simple cmd)
    {
        if (!cmd.words.length || cmd.words[0].dynamic) return;
        switch (basename(cmd.words[0].text))
        {
        case "cd": changeDir(cmd.words[1 .. $]); break;
        case "pushd":
            // Bare `pushd` swaps with the stack and `pushd +N`/`-N` rotates
            // it: a directory nano-coder doesn't track.
            if (cmd.words.length == 1 || cmd.words[1 .. $].any!(w => w.text.length > 1
                    && (w.text[0] == '+' || (w.text[0] == '-' && w.text[1] >= '0' && w.text[1] <= '9'))))
            {
                base = null;
                dirChanged = true;
            }
            else changeDir(cmd.words[1 .. $]);
            break;
        case "popd": base = null; dirChanged = true; break;
        default: break;
        }
    }

    void changeDir(const Word[] args)
    {
        ptrdiff_t ti = -1;
        foreach (i, a; args)
            if (!(a.text.startsWith("-") && a.text.length > 1 && !a.quoted)) { ti = i; break; }
        string next;
        if (ti < 0) next = home;
        else if (args[ti].text == "-") next = null;
        // With `CDPATH` set (here or inherited), a relative `cd` may land
        // under any of its entries rather than the current directory.
        else if (!args[ti].text.isAbsolute && !args[ti].text.startsWith("~") && !args[ti].text.startsWith("./")
                && !args[ti].text.startsWith("../") && args[ti].text != "." && args[ti].text != ".."
                && (cdPathSet || envGet("CDPATH").length)) next = null;
        else next = resolveDir(args[ti]);
        base = (scopedFlow || (next !is null && !isDir(next))) ? null : next;
        dirChanged = true;
    }

    string resolveDir(const Word word)
    {
        bool known = true, varsKnown;
        string text = word.dynamic ? substituteWord(word, known, varsKnown) : word.text;
        if (!known || word.glob) return null;
        text = expandHome(text);
        if (text is null || base is null) return null;
        return resolveSymlinks(joinPath(base, text));
    }

    string expandHome(string text) pure
    {
        if (text == "~" || text.startsWith("~/"))
        {
            if (home is null) return null;
            return home ~ text[1 .. $];
        }
        return text;
    }

    void command(string program, const Word[] args)
    {
        bool has(string flag) { return args.any!(a => a.text == flag); }
        bool anyWord(const string[] names) { return args.any!(a => names.canFind(a.text)); }
        string[] flags;
        const(Word)[] targets;
        switch (program)
        {
        case "rm":
            splitFlags(args, flags, targets);
            bool recursive = flags.any!(f => f == "--recursive" || (!f.startsWith("--") && (f.canFind('r') || f.canFind('R'))));
            if (flags.canFind("--no-preserve-root"))
                throw new Blocked("`rm --no-preserve-root` can delete the whole filesystem");
            if (recursive) foreach (t; targets) protect(t, true, "rm -r");
            break;
        case "mv":
            splitFlags(args, flags, targets);
            auto dir = mvTargetDir(args);
            if (dir !is null)
            {
                foreach (s; targets) protect(s, true, "mv");
                Word dest;
                dest.text = dir;
                protect(followSymlink(dest), false, "mv");
            }
            else if (targets.length)
            {
                foreach (s; targets[0 .. $ - 1]) protect(s, true, "mv");
                protect(followSymlink(targets[$ - 1]), false, "mv");
            }
            break;
        case "chmod", "chown", "chgrp":
            splitFlags(args, flags, targets);
            bool recursive = flags.any!(f => f == "--recursive" || (!f.startsWith("--") && f.canFind('R')));
            if (recursive)
            {
                size_t skip = flags.any!(f => f.startsWith("--reference")) ? 0 : 1;
                foreach (i, t; targets)
                    if (i >= skip) protect(t, false, program);
            }
            break;
        case "find":
            if (has("-delete")) findDelete(args, anyWord(["-name", "-iname", "-path", "-ipath", "-regex", "-iregex",
                "-wholename"]));
            break;
        case "dd":
            foreach (a; args)
                if (a.text.startsWith("of=")) deviceWrite(a.text[3 .. $]);
            break;
        case "shred", "blkdiscard":
            splitFlags(args, flags, targets);
            foreach (t; targets) deviceWrite(t.text);
            break;
        case "mke2fs", "mkswap", "wipefs", "fdisk", "sfdisk", "gdisk", "sgdisk", "cfdisk", "parted":
            throw new Blocked(format("`%s` rewrites disk partitions or filesystems", program));
        case "diskutil":
            bool destructive = args.any!((a) {
                auto t = a.text.toLower;
                return t.startsWith("erase") || ["zerodisk", "randomdisk", "secureerase", "partitiondisk", "reformat",
                    "deletevolume", "deletecontainer", "splitpartition", "mergepartitions"].canFind(t);
            });
            if (destructive) throw new Blocked("`diskutil` would erase or repartition a disk");
            break;
        case "shutdown", "reboot", "halt", "poweroff":
            throw new Blocked(format("`%s` stops the machine", program));
        case "dropdb", "dropuser":
            throw new Blocked(format("`%s` deletes a database or role", program));
        case "git":
            git(args);
            break;
        default:
            if (program.startsWith("mkfs") || program.startsWith("newfs"))
                throw new Blocked(format("`%s` formats a disk", program));
            if (program == "mysqladmin" && has("drop")) throw new Blocked("`mysqladmin drop` deletes a database");
            if ((program == "terraform" || program == "tofu") && (has("destroy") || (has("apply") && has("-destroy"))))
                throw new Blocked("it destroys infrastructure");
            if (program == "pulumi" && has("destroy")) throw new Blocked("it destroys infrastructure");
            if ((program == "kubectl" || program == "oc") && has("delete")
                && (anyWord(["namespace", "namespaces", "ns", "--all", "--all-namespaces", "-A"])
                    || args.any!(a => a.text.startsWith("ns/") || a.text.startsWith("namespace/")
                        || a.text.startsWith("namespaces/"))))
                throw new Blocked("it deletes Kubernetes namespaces or every resource of a kind");
            if (program == "aws" && has("s3") && (has("rb") || (has("rm") && has("--recursive"))))
                throw new Blocked("it deletes S3 buckets or their contents");
            string[] words = [program];
            foreach (a; args) words ~= a.text;
            bool contains(string w) { return words.canFind(w); }
            bool migrateReset = false;
            foreach (i; 1 .. words.length)
                if (words[i - 1] == "migrate" && words[i] == "reset") migrateReset = true;
            bool prisma = contains("prisma") && (migrateReset || contains("--force-reset") || contains("--accept-data-loss"));
            bool rails = ["rails", "rake", "bundle", "npm", "pnpm", "yarn", "bun"].canFind(program)
                && (contains("db:drop") || contains("db:reset") || contains("db:purge"));
            bool django = words.any!(w => basename(w) == "manage.py") && (contains("flush") || contains("reset_db"));
            if (prisma || rails || django) throw new Blocked("it drops or resets a database");
        }
    }

    private void findDelete(const Word[] args, bool narrowed)
    {
        bool follow = false;
        size_t s = 0;
        while (s < args.length)
        {
            auto t = args[s].text;
            if (t == "-H" || t == "-L") { follow = true; ++s; }
            else if (t == "-P") { follow = false; ++s; }
            else if (t == "-D") s += 2;
            else if (t.startsWith("-O")) ++s;
            else break;
        }
        if (s > args.length) s = args.length;
        Word[] starts;
        foreach (a; args[s .. $])
        {
            if (a.text.startsWith("-") || a.text == "(" || a.text == "!") break;
            starts ~= follow ? followSymlink(a) : Word(a.text, a.dynamic, a.glob, a.quoted, a.splits, a.assigns);
        }
        Word implicit;
        implicit.text = ".";
        if (!starts.length) starts = [follow ? followSymlink(implicit) : implicit];
        Word[] kept;
        foreach (w; starts)
        {
            Resolved r;
            if (resolve(w, r) != Res.none) kept ~= w;
        }
        if (!kept.length) kept = [implicit];
        if (narrowed)
        {
            foreach (st; kept)
            {
                Resolved r;
                if (resolve(st, r) == Res.err)
                    throw new Blocked(format("`find -delete` start path `%s` expands a loop variable whose value cannot be "
                        ~ "determined; rewrite it as explicit commands", st.text));
            }
            foreach (st; kept)
            {
                Resolved r;
                if (resolve(st, r) == Res.some)
                {
                    auto what = catastrophicRoot(r.path);
                    if (what !is null)
                        throw new Blocked(format("`find -delete` under %s (%s) can remove protected files", what, r.path));
                }
            }
            if (findPredicateReachesGit(args))
                foreach (st; kept)
                {
                    Resolved r;
                    if (resolve(st, r) == Res.some && containsGitDir(r.path))
                        throw new Blocked(format("`find -delete` under %s can recurse into a git repository's .git directory",
                            r.path));
                }
        }
        else
            foreach (st; kept) protect(st, true, "find -delete");
    }

    /// Check a write redirection of `rendered` (the command, named in the
    /// refusal so the agent can rewrite just that part). A target known
    /// statically may be anything but a raw device; one computed at run
    /// time is allowed only when the part nano-coder can resolve places it
    /// inside the workspace or `$TMPDIR` (issue #420).
    void redirectWrite(const Word target, string rendered)
    {
        if (target.text.canFind('`'))
            throw new Blocked(format("`%s` redirects to a target computed at run time", rendered));
        if (!target.dynamic)
        {
            deviceWriteNamed(target.text, rendered);
            confineWrite(target.text, rendered);
            return;
        }
        bool known, varsKnown;
        auto t = substituteWord(target, known, varsKnown, unresolvedMark);
        if (known)
        {
            deviceWriteNamed(t, rendered);
            confineWrite(t, rendered);
            return;
        }
        auto outside = format("`%s` redirects to `%s`, a target computed at run time that nano-coder can't place "
            ~ "inside the workspace or $TMPDIR; write to a path under the working directory or $TMPDIR", rendered,
            target.text);
        if (t.indexOf(unresolvedMark) < 0)
        {
            // A default expansion (`${UNSET:-out.txt}`) reports unknown yet
            // leaves no unresolved part: the literal default is the target.
            deviceWriteNamed(t, rendered);
            confineWrite(t, rendered);
            return;
        }
        // Only a loop variable bound to relative literal words may stay
        // unresolved: its values hold no `..` and no leading `/`. Any other
        // unknown part (`$(cat f)`, `$name`) could climb anywhere.
        auto saved = assigned;
        auto withLoopValues = assigned.dup;
        foreach (name, _; relativeLoopVars) withLoopValues[name] = Known(true, "nano-loop-value");
        assigned = withLoopValues;
        scope (exit) assigned = saved;
        t = substituteWord(target, known, varsKnown, unresolvedMark);
        if (!known || t.indexOf(unresolvedMark) >= 0) throw new Blocked(outside);
        auto path = expandHome(t);
        if (path is null || path.startsWith("~")) throw new Blocked(outside);
        if (!path.isAbsolute)
        {
            if (base is null)
                throw new Blocked(format("`%s` redirects relative to a directory nano-coder can't determine; use an "
                    ~ "absolute path", rendered));
            path = joinPath(base, path);
        }
        auto norm = normalize(path);
        if (!insideWritableRoot(norm[0 .. norm.lastIndexOf('/') + 1])) throw new Blocked(outside);
        confineWrite(path, rendered);
    }

    /// Refuse a write redirection to `target` (resolved text) unless it lands
    /// in the workspace, its git checkout or `$TMPDIR` once `~`, the current
    /// directory, `..` and symlinks are resolved, or on a pseudo-device
    /// `deviceWrite` accepts (`/dev/null`, `/dev/stderr`, ...). A symlink in
    /// the workspace that points elsewhere (`ln -s ~/.bashrc x; echo > x`)
    /// is judged by where it points (issue #420).
    void confineWrite(string target, string rendered)
    {
        auto outside = format("`%s` writes to `%s`, outside the workspace and $TMPDIR; write to a path under the "
            ~ "working directory or $TMPDIR", rendered, target);
        auto path = expandHome(target);
        if (path is null || path.startsWith("~")) throw new Blocked(outside);
        if (!path.isAbsolute)
        {
            if (base is null)
                throw new Blocked(format("`%s` redirects relative to a directory nano-coder can't determine; use an "
                    ~ "absolute path", rendered));
            path = joinPath(base, path);
        }
        // Raw devices were refused by `deviceWrite`; the rest of /dev
        // (null, stdout, fd/N, shm, pts) is safe to write.
        if (startsWithPath(normalize(path), "/dev") && startsWithPath(resolveSymlinks(path), "/dev")) return;
        if (!insideWritableRoot(path)) throw new Blocked(outside);
    }

    /// Whether `dir` lies inside the working directory, its git checkout or
    /// the temp directory (lexically and after resolving symlinks).
    bool insideWritableRoot(string dir)
    {
        // `$TMPDIR` as spelled (what `$TMPDIR/x` expands to) and canonical.
        auto roots = [cwd, tempRoot(), envGet("TMPDIR")];
        if (auto g = gitRoot(cwd)) roots ~= g;
        foreach (r; roots.dup) if (r.length) roots ~= resolveSymlinks(r);
        bool inside(string p) { return roots.any!(r => r.length && !samePath(r, "/") && startsWithPath(p, r)); }
        // Every symlink on the way is followed, dangling ones and the last
        // component included, and `link/..` climbs from where the link
        // points, as the kernel does. A link inside a root must also point
        // inside one, even when `..` would climb back (issue #420); links
        // above the roots (macOS `/var` -> `/private/var`) are the roots'
        // own spelling.
        if (!dir.isAbsolute) return false;
        bool linkEscapes;
        auto real_ = resolveFully(dir, (string link, string target) {
            if (inside(link) && !inside(target)) linkEscapes = true;
        });
        if (real_ is null || linkEscapes) return false;
        foreach (p; [normalize(dir), real_])
            if (!inside(p)) return false;
        return true;
    }

    /// `$TMPDIR` without a trailing slash, or `/tmp`.
    string tempRoot()
    {
        auto t = envGet("TMPDIR");
        while (t.length > 1 && t.endsWith("/")) t = t[0 .. $ - 1];
        if (!t.length || !t.isAbsolute) t = "/tmp";
        // The canonical directory, read at check time, so a link swapped
        // in later or a `..` in the variable can't widen the root.
        auto real_ = canonicalize(t);
        return real_ is null ? t : real_;
    }

    /// The directory a command substitution prints, when nano-coder knows
    /// it: `pwd`, `git rev-parse --show-toplevel` or a `mktemp` under
    /// `$TMPDIR` (a placeholder name below it). Null otherwise.
    string substitutionValue(string source)
    {
        Simple[] parsed;
        foreach (p; parse(source).toOption) parsed = p;
        if (parsed.length != 1 || parsed[0].redirects.length || parsed[0].heredocs.length) return null;
        auto words = parsed[0].words;
        if (!words.length || words.any!(w => w.dynamic || w.glob)) return null;
        string[] t;
        foreach (w; words) t ~= w.text;
        switch (t[0])
        {
        case "pwd":
            return t[1 .. $].all!(a => a == "-L" || a == "-P") ? base : null;
        case "git":
            return t[1 .. $] == ["rev-parse", "--show-toplevel"] && base !is null ? gitRoot(base) : null;
        case "mktemp":
            // A template without `-t` names a file in the current directory.
            if (t[1 .. $].any!(a => !a.startsWith("-")) && !t[1 .. $].canFind("-t")) return null;
            foreach (a; t[1 .. $])
            {
                if (a.startsWith("-"))
                {
                    if (!["-d", "-q", "-u", "-t", "--directory", "--quiet", "--dry-run"].canFind(a)) return null;
                }
                else if (a.canFind('/')) return null;
            }
            return tempRoot() ~ "/nano-mktemp.XXXXXX";
        default:
            return null;
        }
    }

    /// Refuse a write to a raw device, naming the command.
    void deviceWriteNamed(string target, string rendered)
    {
        try deviceWrite(target);
        catch (Blocked refused) throw new Blocked(format("`%s`: %s", rendered, refused.msg));
    }

    void deviceWrite(string target)
    {
        if (target.canFind('`')) throw new Blocked("it redirects to a target computed at run time");
        bool known = true;
        auto t = target.canFind('$') ? substitute(target, known) : target;
        if (!known) throw new Blocked("it redirects to a target computed at run time");
        string b;
        if (expandTilde(t).isAbsolute) b = cwd;
        else
        {
            if (base is null)
                throw new Blocked("it redirects relative to a directory nano-coder can't determine; use an absolute path");
            b = base;
        }
        deviceWriteAt(t, b);
    }

    /// Refuse to delete, move or recursively re-permission a catastrophic path.
    void protect(const Word word, bool protectCwd, string action)
    {
        Resolved r;
        final switch (resolve(word, r))
        {
        case Res.none: return;
        case Res.err:
            if (word.dynamic && referencesVars(word.text, loopBound))
                throw new Blocked(format("cannot allow a loop: `%s %s` depends on a loop variable whose value nano-coder "
                    ~ "cannot determine after the loop (the shell leaves it holding the last iterated value); rewrite it "
                    ~ "as explicit commands",
                    action, word.text));
            throw new Blocked(format("`%s %s` runs after a `cd` to a directory nano-coder can't determine; use an "
                ~ "absolute path", action, word.text));
        case Res.some:
            auto what = danger(r.path, protectCwd);
            if (what !is null)
                throw new Blocked(format("`%s %s` would affect %s (%s%s)", action, word.text, what, r.path, r.glob ? "/*" : ""));
        }
    }

    /// Why deleting/moving/re-permissioning `p` would be catastrophic, or null.
    string danger(string p, bool protectCwd) pure
    {
        if (samePath(p, "/")) return "the filesystem root";
        if (protectCwd && samePath(p, cwd)) return "the working directory";
        if (protectCwd && startsWithPath(cwd, p)) return "a parent of the working directory";
        if (home !is null)
        {
            if (startsWithPath(home, p)) return "your home directory";
            auto par = parent(p);
            if (par !is null && samePath(par, home))
            {
                auto name = fileName(p);
                if (name is null) return null;
                return format("a top-level folder of your home directory (~/%s)", name);
            }
        }
        bool rootWorkspace = samePath(cwd, "/");
        bool inWorkspace = !rootWorkspace && startsWithPath(p, cwd) && !samePath(p, cwd);
        if (!inWorkspace && componentCount(p) <= 2) return "a top-level system directory";
        if (!inWorkspace && systemDirs.any!(d => startsWithPath(p, d))) return "a system directory";
        if (!inWorkspace && varRoots.canFind(p)) return "a system directory";
        if (inGitDir(p)) return "a git repository's .git directory";
        return null;
    }

    /// Whether `p` passes through a `.git` directory. Inside the workspace only
    /// the part below the working directory counts: a workspace that itself
    /// sits under some `.git` (a worker's temp directory does, issue #374)
    /// still guards its own repositories' `.git`, but is not wholly off limits.
    bool inGitDir(string p) pure
    {
        auto parts = components(p);
        if (!samePath(cwd, "/") && startsWithPath(p, cwd) && !cwdIsGitMetadata())
            parts = parts[components(cwd).length .. $];
        return parts.canFind(".git");
    }

    /// Whether the working directory is itself git metadata: a `.git`
    /// directory, or anything below it other than a scratch directory
    /// (`.git/tmp`, `.git/nano-tmp`: worker workspaces and test temp dirs). The check is an allowlist so any
    /// unknown git state dir (rebase-merge, sequencer, ...) stays guarded.
    bool cwdIsGitMetadata() pure
    {
        static immutable scratchDirs = ["tmp", "nano-tmp"];
        auto parts = components(cwd);
        foreach_reverse (i, part; parts)
        {
            if (part != ".git") continue;
            return i + 1 == parts.length || !scratchDirs.canFind(parts[i + 1]);
        }
        return false;
    }

    /// Like `danger`, but only catastrophic roots outside the workspace.
    string catastrophicRoot(string p) pure
    {
        if (inGitDir(p)) return "a git repository's .git directory";
        if (!samePath(cwd, "/") && startsWithPath(p, cwd)) return null;
        if (samePath(p, "/")) return "the filesystem root";
        if (home !is null)
        {
            if (startsWithPath(home, p)) return "your home directory";
            auto par = parent(p);
            if (par !is null && samePath(par, home)) return "a top-level folder of your home directory";
        }
        if (componentCount(p) <= 1) return "a top-level system directory";
        if (systemDirs.any!(d => startsWithPath(p, d))) return "a system directory";
        if (varRoots.canFind(p)) return "a system directory";
        return null;
    }

    /// Follow a command-line symlink operand to its real path.
    Word followSymlink(const Word word)
    {
        Resolved r;
        if (resolve(word, r) == Res.some && !r.glob && isSymlink(r.path))
        {
            auto canon = canonicalize(r.path);
            if (canon !is null)
            {
                Word w;
                w.text = canon;
                return w;
            }
        }
        return Word(word.text, word.dynamic, word.glob, word.quoted, word.splits, word.assigns);
    }

    /// Resolve a path word: known variables and `~` substituted, unknown ones
    /// empty; a trailing all-wildcard component is a glob over its parent.
    private Res resolve(const Word word, out Resolved r)
    {
        if (word.dynamic && referencesVars(word.text, loopBound)) return Res.err;
        bool known = true;
        string text = word.dynamic ? substitute(word.text, known) : word.text;
        text = expandHome(text);
        if (text is null || !text.length) return Res.none;
        string b = base;
        if (b is null)
        {
            if (text.startsWith("/")) b = "/";
            else return Res.err;
        }
        auto raw = joinPath(b, text);
        auto path = text.endsWith("/") ? resolveSymlinks(raw) : resolveParent(raw);
        if (word.glob)
        {
            string[] prefix;
            foreach (part; components(text))
            {
                if (part.canFind('*') || part.canFind('?') || part.canFind('['))
                {
                    bool all_ = part.all!(c => c == '*' || c == '?' || c == '.');
                    auto par = resolveSymlinks(joinPath(b, fromComponents(prefix)));
                    r = all_ ? Resolved(par, true) : Resolved(path, false);
                    return Res.some;
                }
                prefix ~= part;
            }
        }
        r = Resolved(path, false);
        return Res.some;
    }

    /// Substitute variables; `known` is false when a value is not known
    /// (unset ones become empty, as the shell would make them).
    /// `substitute` for a parsed word: command substitutions whose output
    /// nano-coder knows (`substitutionValue`) are replaced too. `varsKnown`
    /// is false when a parameter (not a command substitution) is unknown.
    /// Unknown parts become `mark`.
    string substituteWord(const Word word, out bool known, out bool varsKnown, string mark = "")
    {
        return substituteWith(word.text, word.substitutions, mark, true, known, varsKnown);
    }

    /// Substitute variables; `known` is false when a value is not known
    /// (unset ones become empty, as the shell would make them).
    string substitute(string text, out bool known)
    {
        bool varsKnown;
        return substituteWith(text, null, "", false, known, varsKnown);
    }

    /// `useSources`: resolve variables assigned from a known substitution
    /// (`t=$(mktemp)`); off for destructive operands, which keep treating
    /// them as unknown.
    private string substituteWith(string text, const(string)[] subs, string mark, bool useSources, out bool known,
        out bool varsKnown)
    {
        import std.process : environment;
        static re = ctRegex!(`\$\{([A-Za-z_][A-Za-z0-9_]*)(:?[?\-=+][^}]*)?\}|\$([A-Za-z_][A-Za-z0-9_]*)|\$\([^)]*\)|\$\(\.\.\.\)|\$\{[^}]*\}`);
        bool k = true, vk = true;
        // Placeholders line up with `subs` only when the counts agree (a
        // loop value could itself spell `$(...)`).
        size_t subIndex = 0;
        immutable useSubs = subs.length && text.count("$(...)") == subs.length;
        string replace(Captures)(Captures caps)
        {
            string name = caps[1].length ? caps[1] : caps[3];
            if (!name.length)
            {
                string v;
                if (caps.hit == "$(...)" && useSubs && subIndex < subs.length) v = substitutionValue(subs[subIndex]);
                if (caps.hit == "$(...)") ++subIndex;
                if (v.length) return v;
                k = false;
                return mark;
            }
            string value;
            bool have = false;
            if (auto a = name in assigned)
            {
                if (a.known) { value = a.value; have = true; }
                else if (useSources && a.source.length && (name in sourceReady) && substitutionValue(a.source).length
                    && (!dirChanged || a.source.strip.startsWith("mktemp")))
                {
                    value = substitutionValue(a.source);
                    have = true;
                }
                else { k = false; vk = false; value = mark.length ? mark : "__" ~ name ~ "__"; have = true; }
            }
            else if (name == "PWD") { if (base !is null) { value = base; have = true; } }
            else if (name == "HOME") { if (home !is null) { value = home; have = true; } }
            else
            {
                value = envGet(name);
                have = value !is null;
            }
            if (have && !value.length) have = false;
            if (!have) { k = false; vk = false; }
            string m = caps[2];
            string mm = m.startsWith(":") ? m[1 .. $] : m;
            if (have)
            {
                if (mm.startsWith("+")) return mm[1 .. $];
                return value;
            }
            if (mm.startsWith("?")) return mark.length ? mark : "__" ~ name ~ "__";
            if (mm.startsWith("-") || mm.startsWith("=")) return mm[1 .. $];
            return mark;
        }
        import std.regex : matchAll;
        string out_;
        size_t pos = 0;
        foreach (m; matchAll(text, re))
        {
            auto start = m.pre.length;
            out_ ~= text[pos .. start] ~ replace(m);
            pos = start + m.hit.length;
        }
        out_ ~= text[pos .. $];
        known = k;
        varsKnown = vk;
        return out_;
    }

    void git(const Word[] args)
    {
        string dir = base !is null ? base : cwd;
        size_t i = 0;
        while (i < args.length)
        {
            auto t = args[i].text;
            if (t == "-C")
            {
                if (i + 1 < args.length) dir = joinPath(dir, args[i + 1].text);
                i += 2;
            }
            else if (t == "-c" || t == "--git-dir" || t == "--work-tree" || t == "--namespace") i += 2;
            else if (t.startsWith("-")) ++i;
            else break;
        }
        if (i >= args.length || args[i].text != "push") return;
        bool force, delete_, all_;
        string[] positional;
        auto j = i + 1;
        while (j < args.length)
        {
            auto t = args[j].text;
            if (t == "--mirror") throw new Blocked("`git push --mirror` overwrites every ref on the remote");
            else if (t == "--force" || t == "--force-if-includes") force = true;
            else if (t == "--delete") delete_ = true;
            else if (t == "--all" || t == "--branches") all_ = true;
            else if (["-o", "--push-option", "--repo", "--receive-pack", "--exec"].canFind(t)) ++j;
            else if (t.startsWith("--force-with-lease")) force = true;
            else if (t.startsWith("--")) {}
            else if (t.startsWith("-") && t.length > 1)
            {
                force |= t.canFind('f');
                delete_ |= t.canFind('d');
            }
            else positional ~= t;
            ++j;
        }
        static struct Target { string dst; bool plus; bool emptySrc; }
        Target[] targets;
        if (all_) foreach (b; protectedBranches) targets ~= Target(b, false, false);
        foreach (spec; positional.length > 1 ? positional[1 .. $] : [])
        {
            bool plus = spec.startsWith("+");
            while (spec.startsWith("+")) spec = spec[1 .. $];
            auto colon = spec.indexOf(':');
            string src = colon >= 0 ? spec[0 .. colon] : spec;
            string dst = colon >= 0 ? spec[colon + 1 .. $] : spec;
            if (!dst.length) dst = src;
            if (dst.canFind('*'))
            {
                foreach (b; protectedBranches) targets ~= Target(b, plus, !src.length);
                continue;
            }
            if (dst == "HEAD")
            {
                auto cur = currentBranch(dir);
                dst = cur is null ? "" : cur;
            }
            else
                while (dst.startsWith("refs/heads/")) dst = dst["refs/heads/".length .. $];
            targets ~= Target(dst, plus, !src.length);
        }
        if (!targets.length && (force || delete_))
        {
            auto cur = currentBranch(dir);
            if (cur is null)
                throw new Blocked("it force-pushes without naming a branch, and the current branch is unknown");
            targets ~= Target(cur, false, false);
        }
        foreach (t; targets)
        {
            if (!protectedBranches.canFind(t.dst)) continue;
            if (delete_ || t.emptySrc) throw new Blocked(format("it deletes the protected branch `%s` on the remote", t.dst));
            if (force || t.plus) throw new Blocked(format("it force-pushes the protected branch `%s`", t.dst));
        }
    }
}

private string envGet(string name)
{
    import std.process : environment;
    return environment.get(name);
}

// issue #374: a workspace that sits under some `.git` (a worker's temp
// directory does) is not wholly off limits, but `.git` below it still is,
// and any `.git` outside it too.
unittest
{
    Guard g;
    g.cwd = "/w/.git/tmp/ws";
    assert(g.danger("/w/.git/tmp/ws/build", true) is null);
    assert(g.danger("/w/.git/tmp/ws/repo/.git", true) == "a git repository's .git directory");
    assert(g.catastrophicRoot("/w/.git/tmp/ws/.git/refs") == "a git repository's .git directory");
    assert(g.catastrophicRoot("/w/.git/objects") == "a git repository's .git directory");
    assert(g.catastrophicRoot("/w/.git/tmp/ws/build") is null);
    // A cwd that is git metadata itself gets no exemption.
    g.cwd = "/repo/.git";
    assert(g.danger("/repo/.git/objects", true) == "a git repository's .git directory");
    assert(g.catastrophicRoot("/repo/.git/objects") == "a git repository's .git directory");
    g.cwd = "/repo/.git/refs";
    assert(g.danger("/repo/.git/refs/heads", true) == "a git repository's .git directory");
    assert(g.catastrophicRoot("/repo/.git/refs/heads") == "a git repository's .git directory");
    foreach (dir; ["rebase-merge", "rebase-apply", "sequencer", "svn", "subtree-cache"])
    {
        g.cwd = "/repo/.git/" ~ dir;
        assert(g.catastrophicRoot("/repo/.git/" ~ dir ~ "/x") == "a git repository's .git directory");
    }
    g.cwd = "/w/.git/nano-tmp/ws";
    assert(g.catastrophicRoot("/w/.git/nano-tmp/ws/build") is null);
    g.cwd = "/repo/.git/objects/ab";
    assert(g.catastrophicRoot("/repo/.git/objects/ab/cd") == "a git repository's .git directory");
}
