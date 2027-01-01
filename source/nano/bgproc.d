/// Session-owned background processes: the `process` tool (issue #490).
///
/// Agents start servers and watchers. A `bash` call kills everything it
/// started when it returns, and a `nohup … &` that escapes it belongs to
/// nobody, so it outlives the session. The `process` tool starts a command
/// in a session of its own (the same permission check and sandbox as
/// `bash`), sends its output to a byte-capped log file, and records it in a
/// registry the session owns: the registry is saved in the session log, the
/// session stops every process it owns when it ends (unless one was started
/// with `keep` in an interactive session), and a resumed session reports the
/// ones still alive, matched on pid *and* start time so a reused pid is
/// never signalled.
module nano.bgproc;

@safe:

import core.time : Duration, msecs, seconds;
import std.conv : octal, to;
import std.format : format;
import std.json;
import std.process : Pid, ProcessException, Config, spawnProcess, wait;
import std.stdio : File;

import nano.clock : monoNow, sleepFor, stdTimeNow;
import nano.arith : saturatingSub;
import std.exception : ErrnoException;
import std.file : FileException;
import nano.llm : ToolDefinition;
import nano.sandbox : SandboxConfig, nugetConfigSetup, sandboxCacheEnv;
import nano.tools : ToolError, requireString, optInt, lossyUtf8;

/// The tool's name.
enum toolName = "process";

/// A process log's byte cap: past it the log keeps its last half in
/// `<log>.1` and starts again, so one log never takes more than 1.5× this.
enum size_t defaultLogCap = 1 << 20;

/// The most a `tail` returns, and its default.
enum size_t maxTailBytes = 64 * 1024, defaultTailBytes = 4096;

/// The first output a `start` returns: what the command printed in its
/// first moments (a bind error, a "listening on" line).
enum size_t startPeekBytes = 2048;

/// How long `start` waits for that first output.
enum Duration startPeekWait = 300.msecs;

/// The registry's bound: at most this many entries, running or finished.
/// The oldest finished entries make room; a start beyond it with every
/// entry running is refused.
enum size_t maxEntries = 32;

/// The registry's byte bound: the text it keeps per entry (command, name,
/// cwd, log path) totals at most this. A session runs for days and a
/// command can be megabytes, so the entry count alone doesn't bound it;
/// the oldest finished entries make room, as for `maxEntries`.
enum size_t maxMetaBytes = 256 * 1024;

/// The bytes entry `p` keeps alive in the registry.
size_t metaBytes(const ref BgProcess p) pure nothrow @nogc
{
    return p.command.length + p.name.length + p.cwd.length + p.logPath.length + p.stoppedBy.length;
}

/// The bytes a restored running entry keeps of its name, command and cwd
/// when the registry is over its caps (see `ProcessTable.adopt`).
enum size_t restoredFieldBytes = 1024;

/// `s` cut to at most `n` bytes, on a UTF-8 character boundary.
string clipUtf8(string s, size_t n) pure nothrow @nogc
{
    if (s.length <= n) return s;
    while (n > 0 && (s[n] & 0xC0) == 0x80) --n;
    return s[0 .. n];
}

/// `clipUtf8`, but a shortened result is a fresh copy, so the oversized
/// original is not kept reachable through the slice.
string clipCopy(string s, size_t n) pure nothrow
{
    const c = clipUtf8(s, n);
    return c.length == s.length ? s : c.idup;
}

unittest // clipCopy releases the original when it shortens
{
    const s = "abcdef";
    assert(clipCopy(s, 10) is s);
    const c = clipCopy(s, 3);
    assert(c == "abc" && c.ptr !is s.ptr);
}

unittest // removeLogs ignores an empty base path
{
    import std.file : exists, write, remove;
    // Must not touch ".1"/".head" in the working directory.
    const had = exists(".head");
    if (!had) write(".head", "x");
    scope (exit) if (!had) remove(".head");
    removeLogs("");
    assert(exists(".head"));
}

unittest // clipUtf8 never splits a character
{
    assert(clipUtf8("abc", 5) == "abc");
    assert(clipUtf8("abc", 2) == "ab");
    assert(clipUtf8("a\u00e9", 2) == "a");
    assert(clipUtf8("", 0) == "");
}

/// How long `stop` waits after the first signal before SIGKILL.
enum Duration defaultGrace = 5.seconds;

/// One process's state.
enum ProcState
{
    running, /// alive (as far as the last check saw)
    exited, /// ended on its own
    stopped, /// stopped by the agent, the user or the session's end
}

/// The log name of a state.
string stateName(ProcState s) pure nothrow @nogc
{
    final switch (s)
    {
        case ProcState.running: return "running";
        case ProcState.exited: return "exited";
        case ProcState.stopped: return "stopped";
    }
}

/// The state a log name names; `running` for an unknown one.
ProcState parseState(string s) pure nothrow
{
    switch (s)
    {
        case "exited": return ProcState.exited;
        case "stopped": return ProcState.stopped;
        default: return ProcState.running;
    }
}

/// One registry entry. `pid` leads its own session and process group
/// (`setsid`), so `pid` is also the group the stop signals go to.
struct BgProcess
{
    uint id;
    string name;
    string command;
    string cwd;
    /// The output log (stdout and stderr); `<logPath>.1` holds the rotated half.
    string logPath;
    int pid;
    /// `nano.safeio.processStartTime(pid)` when it started: with the pid it
    /// tells this process from an unrelated one that reused the pid.
    long startTime;
    /// When it started, unix seconds.
    long startedAt;
    bool keep;
    ProcState state;
    /// The exit status once known (-N: killed by signal N); unknown is -1000.
    int exitCode = unknownExit;
    /// Who stopped it: `agent`, `user` or `session_end`.
    string stoppedBy;
    /// Found alive on resume: not a child of this nano-coder, so it can't be
    /// reaped, only signalled after its start time is checked again.
    bool adopted;
    /// An adopted entry's session members, by pid and start time, noted while
    /// its leader lives: once the leader is gone its session id may be reused,
    /// so the survivors are found from these. Saved, and rechecked by start
    /// time on restore.
    Member[] members;
}

/// `BgProcess.exitCode` before the exit is known.
enum int unknownExit = -1000;

/// What `endSession` did.
struct Cleanup
{
    size_t stopped;
    size_t kept;
    /// One line per kept process: id, name, pid and listening ports.
    string[] keptNotes;
}

/// The tool definition.
ToolDefinition definition(bool allowKeep) pure
{
    return ToolDefinition(toolName,
        "Run and manage background processes the session owns (servers, watchers). "
        ~ "Use this instead of `nohup`/`&` in bash: every process started here is stopped when the session ends"
        ~ (allowKeep ? " unless started with keep: true" : "")
        ~ ". Actions: start {command, name?, cwd?" ~ (allowKeep ? ", keep?" : "") ~ "} returns an id, the pid and the first output; "
        ~ "list; tail {id, bytes?} returns the last bytes of its output log; stop {id, signal?} sends SIGTERM "
        ~ "(or the signal given) to its process group, then SIGKILL after a grace period.",
        parseJSON(`{
            "type": "object",
            "properties": {
                "action": { "type": "string", "enum": ["start", "list", "tail", "stop"] },
                "command": { "type": "string", "description": "start: the shell command (run with bash -c)" },
                "name": { "type": "string", "description": "start: a short label" },
                "cwd": { "type": "string", "description": "start: the working directory (default: the session's)" },`
            ~ (allowKeep ? `
                "keep": { "type": "boolean", "description": "start: leave it running when the session ends (interactive sessions only)" },` : "")
            ~ `
                "id": { "type": "integer", "description": "tail/stop: the process id from start or list" },
                "bytes": { "type": "integer", "description": "tail: how many bytes (default 4096, max 65536)" },
                "signal": { "type": "string", "enum": ["TERM", "INT", "HUP", "KILL"], "description": "stop: the first signal (default TERM)" }
            },
            "required": ["action"]
        }`));
}

/// How a word in command position affects `nohup` detection.
enum CommandWord
{
    nohup,  /// the word is `nohup`: the command runs detached
    prefix, /// an assignment, keyword or wrapper: the next word is still in command position
    other,  /// any other command: the following words are its arguments
}

/// What the words already scanned in command position imply for the next one.
/// Reset it (`= CommandState.init`) whenever a new command starts.
struct CommandState
{
    /// The wrapper whose options are being read (`exec`, `sudo`, …), or empty.
    string wrapper;
    /// The next word is the operand of a wrapper option (`exec -a NAME`).
    bool operand;
    /// That operand is an `env -S` split string: it holds the command itself.
    bool split;
    /// The command word was already found (inside an `env -S` string): the
    /// remaining words are its arguments.
    bool args;
}

/// Whether `wrapper` lets `NAME=value` words through as assignments: the
/// shell itself, `env`, `sudo` and `time` do; `exec`, `command` and `builtin`
/// would try to run `NAME=value` as the command.
private bool acceptsAssignments(string wrapper) pure nothrow @nogc
{
    return wrapper.length == 0 || wrapper == "env" || wrapper == "sudo" || wrapper == "time";
}

/// Whether `w` starts with a valid `NAME=` assignment prefix.
private bool assignmentPrefix(string w) pure nothrow @nogc
{
    foreach (k, c; w)
    {
        if (c == '=') return k > 0;
        if (!(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (k > 0 && c >= '0' && c <= '9')))
            return false;
    }
    return false;
}

/// Classify the command an `env -S` split string runs: `nohup` if its
/// command word is `nohup`, else `other` (or `prefix` if it holds only
/// assignments and options, so the next outer word is still the command).
private CommandWord classifySplit(string inner) pure nothrow @nogc
{
    CommandState st;
    st.wrapper = "env";
    size_t i;
    while (i < inner.length)
    {
        immutable c = inner[i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') { i++; continue; }
        size_t end;
        final switch (classifyCommandWord(inner, i, end, st))
        {
            case CommandWord.nohup: return CommandWord.nohup;
            case CommandWord.other: return CommandWord.other;
            case CommandWord.prefix: break;
        }
        if (end <= i) return CommandWord.other;
        i = end;
    }
    return CommandWord.prefix;
}

/// Whether option `opt` of `wrapper` takes the following word as its operand.
private bool takesOperand(string wrapper, string opt) pure nothrow @nogc
{
    switch (wrapper)
    {
        case "exec": return opt == "-a";
        case "sudo": return opt == "-u" || opt == "-g" || opt == "-C" || opt == "-D" || opt == "-h"
            || opt == "-p" || opt == "-r" || opt == "-t" || opt == "-U" || opt == "-T";
        case "env": return opt == "-u" || opt == "-C" || opt == "-S" || opt == "--unset" || opt == "--chdir"
            || opt == "--split-string";
        case "time": return opt == "-f" || opt == "-o";
        default: return false;
    }
}

/// Classify the unquoted word starting at `command[i]` (a word in command
/// position) and set `end` to just past it. Assignments (`A=1`), keywords
/// (`then`, `do`, `!`, `{`, …) and wrappers (`sudo`, `env`, `time`, `exec`,
/// `command`, `builtin`) keep the next word in command position, so
/// `FOO=1 nohup x` and `then nohup x` are found while `grep nohup file` is
/// not. Options only count after a wrapper; an option that takes an operand
/// (`exec -a NAME`, `sudo -u USER`) skips that operand too, and `command -v`
/// / `-V` only looks a name up, so what follows is not run. `st` carries this
/// across the words of one command. Assignments only count where the shell
/// or wrapper accepts them (not after `exec`, `command` or `builtin`); their
/// value may be quoted. The `env -S` split string is classified as the
/// command it runs. Any other word with quotes or escapes is `other`.
CommandWord classifyCommandWord(string command, size_t i, out size_t end, ref CommandState st) pure nothrow @nogc
{
    if (st.args) { end = i; return CommandWord.other; }
    if (st.operand && st.split)
    {
        st.operand = false;
        st.split = false;
        skipWord(command, i, end);
        auto w = command[i .. end];
        if (w.length >= 2 && (w[0] == '\'' || w[0] == '"') && w[$ - 1] == w[0])
            w = w[1 .. $ - 1];
        immutable r = classifySplit(w);
        if (r == CommandWord.nohup) return r;
        if (r == CommandWord.other) st.args = true;
        return CommandWord.prefix;
    }
    size_t j = i;
    while (j < command.length)
    {
        immutable c = command[j];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ';' || c == '|' || c == '&'
            || c == '(' || c == ')' || c == '<' || c == '>')
            break;
        if (c == '\'' || c == '"' || c == '\\' || c == '`' || c == '$')
        {
            if (st.operand) // an option operand may be quoted: skip the word
            {
                st.operand = false;
                return skipWord(command, i, end);
            }
            if (acceptsAssignments(st.wrapper) && assignmentPrefix(command[i .. j]))
                return skipWord(command, i, end); // `FOO="a b"`: a quoted assignment value
            end = i;
            return CommandWord.other;
        }
        j++;
    }
    end = j;
    immutable w = command[i .. j];
    if (w.length == 0) return CommandWord.other;
    if (st.operand) { st.operand = false; return CommandWord.prefix; }
    if (st.wrapper.length && w[0] == '-' && w != "-")
    {
        if (st.wrapper == "command" && (w == "-v" || w == "-V" || w == "-pv" || w == "-pV"))
            return CommandWord.other;
        st.operand = takesOperand(st.wrapper, w);
        st.split = st.wrapper == "env" && (w == "-S" || w == "--split-string");
        return CommandWord.prefix;
    }
    if (w == "nohup") return CommandWord.nohup;
    switch (w)
    {
        case "sudo", "env", "time", "exec", "command", "builtin":
            st.wrapper = w;
            return CommandWord.prefix;
        case "then", "do", "else", "elif", "if", "while", "until", "!", "{":
            st = CommandState.init;
            return CommandWord.prefix;
        default:
            break;
    }
    if (acceptsAssignments(st.wrapper) && assignmentPrefix(w)) return CommandWord.prefix;
    return CommandWord.other;
}

/// Skip a (possibly quoted) word starting at `command[i]`; it is a prefix.
private CommandWord skipWord(string command, size_t i, out size_t end) pure nothrow @nogc
{
    char quote = 0;
    size_t j = i;
    for (; j < command.length; j++)
    {
        immutable c = command[j];
        if (quote)
        {
            if (c == '\\' && quote == '"' && j + 1 < command.length) j++;
            else if (c == quote) quote = 0;
            continue;
        }
        if (c == '\\') { j++; continue; }
        if (c == '\'' || c == '"') { quote = c; continue; }
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ';' || c == '|' || c == '&'
            || c == '(' || c == ')' || c == '<' || c == '>')
            break;
    }
    end = j > command.length ? command.length : j;
    return CommandWord.prefix;
}

unittest
{
    size_t e;
    CommandState st;
    assert(classifyCommandWord("nohup x", 0, e, st) == CommandWord.nohup && e == 5);
    assert(classifyCommandWord("FOO=1 x", 0, e, st) == CommandWord.prefix && e == 5);
    assert(classifyCommandWord("nohupx", 0, e, st) == CommandWord.other);
    assert(classifyCommandWord("=x", 0, e, st) == CommandWord.other);
    assert(classifyCommandWord("'nohup'", 0, e, st) == CommandWord.other && e == 0);
    assert(classifyCommandWord("grep nohup", 0, e, st) == CommandWord.other && e == 4);
    st = CommandState.init;
    assert(classifyCommandWord("-x", 0, e, st) == CommandWord.other); // no wrapper: not an option
}

/// A heredoc whose body starts after the current line: its terminator, and
/// whether leading tabs are stripped (`<<-`).
private struct Heredoc
{
    string tag;
    bool stripTabs;
    bool present; /// a delimiter word followed (it may be empty: `<<''`)
    bool quoted; /// any part of the delimiter was quoted: the body is literal (no line continuation)
}

/// Parses the heredoc operator at `command[i]` (`<<TAG`, `<<-TAG`,
/// `<<'TAG'`, `<<"TAG"`, `<<\TAG`), where `command[i .. i + 2]` is `<<` and
/// not `<<<`. Returns the index after its delimiter word and sets `doc`;
/// returns `i + 2` with an empty tag when no delimiter follows.
private size_t parseHeredoc(string command, size_t i, out Heredoc doc) pure nothrow
{
    size_t j = i + 2;
    if (j < command.length && command[j] == '-') { doc.stripTabs = true; ++j; }
    while (j < command.length && (command[j] == ' ' || command[j] == '\t')) ++j;
    string tag;
    while (j < command.length)
    {
        immutable c = command[j];
        if (c == '\'' || c == '"')
        {
            doc.present = true;
            doc.quoted = true;
            auto k = j + 1;
            while (k < command.length && command[k] != c) ++k;
            tag ~= command[j + 1 .. k];
            j = k < command.length ? k + 1 : k;
        }
        else if (c == '\\') { doc.present = true; doc.quoted = true; if (j + 1 < command.length) tag ~= command[j + 1]; j += 2; }
        else if (c == ' ' || c == '\t' || c == '\n' || c == ';' || c == '&' || c == '|'
            || c == '<' || c == '>' || c == '(' || c == ')') break;
        else { doc.present = true; tag ~= c; ++j; }
    }
    doc.tag = tag;
    return j < command.length ? j : command.length;
}

/// The index after the bodies of `docs`, whose first starts at `i` (just
/// after a newline): each body runs to its terminator line.
private size_t skipHeredocBodies(string command, size_t i, const Heredoc[] docs) pure nothrow @nogc
{
    foreach (d; docs)
        while (i < command.length)
        {
            size_t e = i;
            while (e < command.length && command[e] != '\n') ++e;
            // An unquoted body joins a line ending in an odd number of
            // backslashes with the next, so the terminator can't start there.
            if (!d.quoted && continued(command[i .. e]))
            {
                i = e < command.length ? e + 1 : e;
                while (i < command.length)
                {
                    e = i;
                    while (e < command.length && command[e] != '\n') ++e;
                    immutable more = continued(command[i .. e]);
                    i = e < command.length ? e + 1 : e;
                    if (!more) break;
                }
                continue;
            }
            auto line = command[i .. e];
            if (d.stripTabs) while (line.length && line[0] == '\t') line = line[1 .. $];
            if (line.length && line[$ - 1] == '\r') line = line[0 .. $ - 1];
            i = e < command.length ? e + 1 : e;
            if (line == d.tag) break;
        }
    return i;
}

/// Whether `line` ends in an odd number of backslashes (a line continuation).
private bool continued(string line) pure nothrow @nogc
{
    if (line.length && line[$ - 1] == '\r') line = line[0 .. $ - 1];
    size_t n;
    while (n < line.length && line[$ - 1 - n] == '\\') ++n;
    return n % 2 == 1;
}

/// Whether the `((` at `command[i]` is arithmetic: its inner group closes
/// immediately before the outer one (`((…))`), unlike nested subshells
/// such as `((cmd) )`.
private bool isArithmetic(string command, size_t i) pure nothrow @nogc
{
    size_t depth;
    for (size_t j = i; j < command.length; ++j)
    {
        immutable c = command[j];
        if (c == '(') ++depth;
        else if (c == ')')
        {
            if (--depth == 1) return j + 1 < command.length && command[j + 1] == ')';
            if (depth == 0) return false;
        }
    }
    return true; // unterminated: keep treating it as arithmetic
}

/// Whether a bash command backgrounds something the session won't own: a
/// lone trailing `&` or a `nohup`. Text inside quotes and heredoc bodies is
/// ignored; `&&` and redirections (`2>&1`, `&>`) are not backgrounding.
bool backgrounds(string command) pure nothrow
{
    char quote = 0;
    Heredoc[] pending; // heredocs whose bodies start after this line
    bool trailingAmp;
    bool lastWasAmp;
    bool cmdStart = true; // the next word is in command position
    CommandState st;
    size_t i;
    while (i < command.length)
    {
        immutable c = command[i];
        if (quote)
        {
            if (c == '\\' && quote == '"' && i + 1 < command.length) { i += 2; continue; }
            if (c == quote) quote = 0;
            i++;
            continue;
        }
        immutable operand = cmdStart && st.operand; // a quoted option operand is skipped below
        if (c == '\\' && !operand) { i += 2; trailingAmp = false; cmdStart = false; continue; }
        if ((c == '\'' || c == '"') && !operand) { quote = c; trailingAmp = false; cmdStart = false; i++; continue; }
        if (c == '#' && (i == 0 || command[i - 1] == ' ' || command[i - 1] == '\t' || command[i - 1] == '\n'))
        {
            while (i < command.length && command[i] != '\n') i++;
            continue;
        }
        if (c == '(' && i + 1 < command.length && command[i + 1] == '('
            && ((i > 0 && command[i - 1] == '$') || isArithmetic(command, i)))
        {
            // Arithmetic `((…))` / `$((…))`: `<<` inside is a shift, not a heredoc.
            size_t depth;
            while (i < command.length)
            {
                if (command[i] == '(') ++depth;
                else if (command[i] == ')' && --depth == 0) { ++i; break; }
                ++i;
            }
            trailingAmp = false;
            cmdStart = false;
            continue;
        }
        if (cmdStart && c != ' ' && c != '\t' && c != '\n' && c != '\r')
        {
            size_t end;
            final switch (classifyCommandWord(command, i, end, st))
            {
                case CommandWord.nohup: return true;
                case CommandWord.prefix: i = end; trailingAmp = false; continue;
                case CommandWord.other: break;
            }
        }
        if (c == '<' && i + 1 < command.length && command[i + 1] == '<')
        {
            if (i + 2 < command.length && command[i + 2] == '<') { i += 3; cmdStart = false; continue; } // here-string
            Heredoc doc;
            i = parseHeredoc(command, i, doc);
            if (doc.present) pending ~= doc;
            trailingAmp = false;
            cmdStart = false;
            continue;
        }
        if (c == '\n' && pending.length)
        {
            i = skipHeredocBodies(command, i + 1, pending);
            pending = null;
            cmdStart = true;
            st = CommandState.init;
            continue;
        }
        if (c == '&')
        {
            bool dbl = i + 1 < command.length && command[i + 1] == '&';
            bool redirect = (i > 0 && (command[i - 1] == '>' || command[i - 1] == '<'))
                || (i + 1 < command.length && command[i + 1] == '>');
            if (dbl) { i += 2; trailingAmp = false; cmdStart = true; st = CommandState.init; continue; }
            if (!redirect) { trailingAmp = true; lastWasAmp = true; cmdStart = true; st = CommandState.init; i++; continue; }
        }
        if (c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != ';')
            trailingAmp = false;
        if (c == ';' || c == '|' || c == '(' || c == '\n') { cmdStart = true; st = CommandState.init; }
        else if (c != ' ' && c != '\t' && c != '\r') cmdStart = false;
        i++;
    }
    return trailingAmp;
}

unittest
{
    assert(backgrounds("python -m http.server 8000 &"));
    // Nested subshells are not arithmetic.
    assert(backgrounds("((nohup ./server) )"));
    assert(!backgrounds("(( x << 2 ))\nnohupx"));
    assert(!backgrounds("echo $(( (1) ))"));
    // Unquoted heredoc bodies join continued lines; quoted ones don't.
    assert(!backgrounds("cat <<EOF\nprefix\\\nEOF\nnohup example &\nEOF\n"));
    assert(backgrounds("cat <<'EOF'\nprefix\\\nEOF\nnohup example &\nEOF\n"));
    assert(backgrounds("python -m http.server 8000 &  "));
    assert(backgrounds("nohup ./server > log 2>&1"));
    assert(backgrounds("cd x && nohup make serve"));
    assert(backgrounds("./server &\n"));
    assert(!backgrounds("make && make test"));
    assert(!backgrounds("echo nohup x") && !backgrounds("grep nohup script.sh"));
    assert(backgrounds("a; nohup b") && backgrounds("a | nohup b") && backgrounds("(nohup b)"));
    assert(!backgrounds("cmd 2>&1"));
    assert(!backgrounds("cmd &> out"));
    assert(!backgrounds("echo 'a &'"));
    assert(!backgrounds(`echo "nohup x &"`));
    assert(!backgrounds("grep nohupx file"));
    assert(!backgrounds("grep -r nohup src") && !backgrounds("rg 'nohup' .") && !backgrounds("git log --grep nohup"));
    assert(!backgrounds("FOO=nohup make") && !backgrounds("cat nohup.out"));
    assert(backgrounds("FOO=1 nohup ./s") && backgrounds("sudo nohup ./s") && backgrounds("env -i nohup ./s"));
    assert(backgrounds("if true; then nohup ./s; fi") && backgrounds("for f in a; do nohup ./s; done"));
    assert(backgrounds("{ nohup ./s; }") && backgrounds("x || nohup ./s"));
    // wrapper options: lookups and option operands (both consumers)
    assert(!backgrounds("command -v nohup") && !backgrounds("command -V nohup") && !backgrounds("exec -a nohup sleep 1"));
    assert(backgrounds("exec -a worker nohup ./s") && backgrounds("sudo -u bob nohup ./s") && backgrounds("exec -a 'my w' nohup ./s"));
    assert(backgrounds("command nohup ./s") && backgrounds("env -u X nohup ./s") && !backgrounds("env -u nohup ls"));
    // env long options, quoted assignments, env -S, assignment contexts (both consumers)
    assert(!backgrounds("env --unset nohup /bin/true") && backgrounds("env --unset X nohup /bin/true"));
    assert(backgrounds("env --chdir /tmp nohup ./s") && !backgrounds("env --chdir nohup ls"));
    assert(backgrounds(`FOO="a b" nohup ./s`) && backgrounds("FOO='a b' BAR=1 nohup ./s") && !backgrounds(`FOO="a b" ls nohup`));
    assert(backgrounds("env -S 'nohup ./server'") && backgrounds(`env -S "nohup ./server"`) && backgrounds("env -S nohup ./s"));
    assert(!backgrounds("env -S 'ls -l' nohup") && backgrounds("env -S 'A=1' nohup ./s"));
    assert(!backgrounds("command FOO=1 nohup true") && !backgrounds("exec FOO=1 nohup true") && backgrounds("env FOO=1 nohup true"));
    assert(!backgrounds("ls # run it with &"));
    assert(!backgrounds("sleep 1 & wait"));
    // heredoc bodies are data, not commands (issue #615)
    assert(!backgrounds("cat > a.rs <<'EOF'\nfn f(&self) -> u8 { a & b }\nnohup x &\ndon't\nEOF\necho ok"));
    assert(!backgrounds("cat <<EOF > a.py\nx = a & b\nEOF"));
    assert(!backgrounds("cat <<-EOF\n\tsleep 9 &\n\tEOF\nls"));
    assert(!backgrounds("git commit -F - <<\"MSG\"\nrun it in the background &\nMSG"));
    assert(backgrounds("cat <<EOF > f\na & b\nEOF\n./server &"));
    assert(backgrounds("cat <<A <<B\n1 &\nA\n2 &\nB\nnohup ./s"));
    assert(!backgrounds("cat <<<'a &' | wc"));
    assert(!backgrounds("echo '<<EOF'\nls"));
    // arithmetic shifts are not heredocs; an empty quoted delimiter is one
    assert(backgrounds("echo $((1 << 2))\n./server &") && backgrounds("(( x = 1 << 2 ))\n./server &"));
    assert(!backgrounds("cat <<''\nnohup example &\n\necho ok") && backgrounds("cat <<''\nx\n\n./s &"));
}

/// The one-line hint added to a bash result that backgrounds something.
enum backgroundHint = "Anything this command left running in the background was stopped when the call returned. "
    ~ "To keep a server or watcher running, start it with the process tool.";

extern (C) private int setsid() nothrow @nogc;

/// `argv` wrapped so that its process group is stopped when `owner` dies,
/// even by SIGKILL, which runs no cleanup in the owner (issue #500). A
/// watchdog in the group (outside any sandbox, which wraps `argv`) polls the
/// owner every `poll`; once it is gone (or a zombie its parent hasn't reaped
/// yet, which `kill -0` alone would count as alive; where `ps` can't run,
/// as under a macOS sandbox, it falls back to `kill -0`) it ignores SIGTERM itself,
/// sends the group SIGTERM, then SIGKILL after `grace`, so a command that
/// ignores SIGTERM is still stopped. It exits on its own when the command's
/// main process is gone, so a finished command leaves no watchdog behind.
/// Both signals also reach the command's descendants outside its group (a
/// `set -m` job, `timeout`'s child; issue #531): those found by walking the
/// parent links down from the main process, and on Linux every member of its
/// session (`ps -o sid`), never the watchdog or its own helpers. The list
/// is taken before each signal, so a child orphaned by the SIGTERM is still
/// killed by the SIGKILL; a pid from the first list gets the SIGKILL only
/// while its start time (`ps -o lstart`) is unchanged, never a reused pid.
/// The watchdog's own pid comes from `$PPID` of an exec'd child, as macOS's
/// bash 3.2 has no `BASHPID`.
/// The watchdog runs unconfined, so nothing in the inherited environment
/// may pick its code: `/bin/bash -p` skips `BASH_ENV`/`ENV` and exported
/// functions, and its subshell searches only `/usr/bin:/bin`. The command
/// itself still gets the unchanged environment.
string[] ownerWatchArgv(int owner, Duration poll, Duration grace, string[] argv) pure
{
    import std.conv : to;
    static string secs(Duration d)
    {
        immutable ms = d.total!"msecs";
        return format("%s.%03d", ms / 1000, ms % 1000);
    }
    enum script = `o=$1; p=$2; g=$3; shift 3; m=$$; `
        ~ `( PATH=/usr/bin:/bin; alive() { s=$(ps -o stat= -p "$1" 2>/dev/null) || { kill -0 "$1" 2>/dev/null; return; }; case $s in *Z*) return 1;; esac; }; `
        ~ `while alive "$o"; do kill -0 "$m" 2>/dev/null || exit 0; sleep "$p"; done; `
        ~ `d() { ps -A -o pid= -o ppid= 2>/dev/null | awk -v r="$m" -v w="$w" '{c[NR]=$1; q[NR]=$2} `
        ~ `END { s[r]=1; do { n=0; for (i=1; i<=NR; i++) if ((q[i] in s) && !(c[i] in s) && c[i]!=w) { s[c[i]]=1; n=1 } } while (n); `
        ~ `for (k in s) if (k!=r) print k }'; ps -A -o pid= -o ppid= -o sid= 2>/dev/null | awk -v r="$m" -v w="$w" '{c[NR]=$1; q[NR]=$2; e[NR]=$3} `
        ~ `END { x[w]=1; do { n=0; for (i=1; i<=NR; i++) if ((q[i] in x) && !(c[i] in x)) { x[c[i]]=1; n=1 } } while (n); `
        ~ `for (i=1; i<=NR; i++) if (e[i]==r && c[i]!=r && !(c[i] in x)) print c[i] }'; }; `
        ~ `t() { [ -n "$1" ] && ps -o pid= -o lstart= -p "$(echo $1 | tr ' ' ,)" 2>/dev/null; }; `
        ~ `w=$(exec /bin/sh -c 'echo $PPID'); trap '' TERM; a=$(d); ta=$(t "$a"); kill -TERM -- -"$m" $a 2>/dev/null; sleep "$g"; `
        ~ `a=$( { printf '%s\n' "$ta"; echo --; t "$a"; } | awk '$0=="--" {f=1; next} {k=$1; for (i=2; i<=NF; i++) k=k" "$i} !f {s[k]=1; next} (k in s) {print $1}'); `
        ~ `b=$(d); kill -KILL $a $b 2>/dev/null; kill -KILL -- -"$m" 2>/dev/null ) `
        ~ `</dev/null >/dev/null 2>&1 & exec "$@"`;
    return ["/bin/bash", "-p", "-c", script, "nano-owner-watch", owner.to!string, secs(poll), secs(grace)] ~ argv;
}

unittest
{
    import core.time : msecs;
    auto a = ownerWatchArgv(42, 250.msecs, 2.seconds, ["bash", "-c", "x"]);
    assert(a[0 .. 2] == ["/bin/bash", "-p"]);
    assert(a[4 .. $] == ["nano-owner-watch", "42", "0.250", "2.000", "bash", "-c", "x"]);
}

/// The session's background processes.
struct ProcessTable
{
    BgProcess[] items;
    uint lastId;
    /// Where logs go (the session's data dir); created on the first start.
    string logDir;
    size_t logCap = defaultLogCap;
    Duration grace = defaultGrace;
    /// How long `start` waits for first output (`startPeekWait`).
    Duration peek = startPeekWait;
    SandboxConfig sandbox;
    /// Processes found killed by the ACP shutdown reaper since the last
    /// `endSession`, which reports them as stopped (issue #535).
    size_t shutdownStopped;
    /// Whether `keep` is honoured: interactive sessions only. Headless and
    /// ACP workers stop everything when the job ends.
    bool allowKeep;
    /// The fields the last call logs with its result (`{action, id}`).
    JSONValue lastFields;
    /// Masks a whole command before `line` shortens it for display, so a
    /// cut can't leave an unmatched prefix of a secret (set by the agent).
    imported!"nano.option".Option!(string delegate(string) @safe) maskCommand;
    /// Environment variables a started command must not inherit: those of
    /// `env` secret sources, which a command sees only through `bash`'s
    /// `secrets` argument after its `allow` check (as `bash` strips them).
    string[] stripEnv;
    /// The session starting processes, as their `NANO_AGENT_ID` (issue #660);
    /// the agent sets it before each call.
    string agentId;
    /// The process whose death stops the non-kept processes (issue #500):
    /// this nano-coder, or 0 for "this process". A test points it at a
    /// stand-in it can SIGKILL.
    int owner;
    /// How often a non-kept process's watchdog checks that its owner lives.
    Duration ownerPoll = 1.seconds;
    /// How long a watchdog waits between its SIGTERM and SIGKILL.
    Duration ownerKillGrace = 2.seconds;
    /// The nano-coder executable that runs each process's log collector
    /// (`collectLog`, issue #533), or empty to have the process write its
    /// log directly (unit tests, whose runner has no `__collect-log` mode).
    /// With a collector the log keeps under its byte cap for the process's
    /// whole life, while the session idles and after it ends (`keep`).
    string collectorExe;
    /// Where else nano-coder may be (issue #694), tried in order when
    /// `collectorExe` is gone: an upgrade deleted the versioned path this
    /// session started from. Each must pass `speaksCollector`.
    string[] collectorFallbacks;
    /// The child handles of the processes this nano-coder started.
    private Pid[uint] children;
    /// Reap-only handles of kept children from earlier sessions (issue
    /// #534): after `/restart` or `/resume` of another session a kept
    /// process is still our child, so its exit is waited for here, or its
    /// zombie would stay until nano-coder exits. Bounded by the kept
    /// processes still running; an adopted entry takes its pid over.
    private Pid[] orphans;
    /// Handles of `orphans` taken over by adopted entries (by pid): the
    /// entry reaps its own former child while it runs (`sameProcess`), and
    /// the next transition hands a still-running one back to `orphans`.
    private Pid[int] adoptedHandles;

    /// A table for a new session: no entries, the same configuration
    /// (sandbox, keep policy, grace, mask, env exclusions). One place
    /// copies the settings, so a session transition can't drop one.
    ProcessTable freshSession()
    {
        ProcessTable t;
        t.sandbox = sandbox;
        t.allowKeep = allowKeep;
        t.grace = grace;
        t.maskCommand = maskCommand;
        t.stripEnv = stripEnv.dup;
        t.owner = owner;
        t.ownerPoll = ownerPoll;
        t.ownerKillGrace = ownerKillGrace;
        t.collectorExe = collectorExe;
        t.collectorFallbacks = collectorFallbacks.dup;
        // The children left here are kept ones still running: the new
        // session can't list them, but must still reap them.
        t.orphans = orphans.dup;
        foreach (c; children.byValue) t.orphans ~= c;
        // An adopted kept child still running is ours to reap again; a
        // finished one was reaped by its entry, so its handle is stale.
        foreach (ref p; items)
            if (p.adopted && p.state == ProcState.running)
                if (auto h = p.pid in adoptedHandles) t.orphans ~= *h;
        t.reapOrphans();
        return t;
    }

    /// Whether any entry is (as far as known) running.
    bool anyRunning() const pure nothrow
    {
        foreach (ref p; items) if (p.state == ProcState.running) return true;
        return false;
    }

    /// Run one tool call. Throws `ToolError` for a bad call.
    string execute(JSONValue args, string sessionCwd)
    {
        if (args.type != JSONType.object) throw new ToolError("process arguments must be a JSON object");
        auto action = requireString(args, "action", toolName);
        // Only a known action name reaches the session log: an invalid one
        // is model text that could hold a secret, so it gets a fixed label.
        import std.algorithm.searching : canFind;
        lastFields = JSONValue(["action": ["start", "list", "tail", "stop"].canFind(action) ? action : "invalid"]);
        refresh();
        switch (action)
        {
            case "start":
            {
                auto command = requireString(args, "command", toolName);
                string name, cwd = sessionCwd;
                if (auto n = "name" in args) if (n.type == JSONType.string) name = n.str;
                if (auto c = "cwd" in args) if (c.type == JSONType.string && c.str.length)
                    {
                        // Relative to the session's directory, as the permission check resolves it.
                        import std.path : absolutePath, buildNormalizedPath, expandTilde;
                        cwd = buildNormalizedPath(absolutePath(expandTilde(c.str), sessionCwd));
                    }
                bool keep;
                if (auto k = "keep" in args) keep = k.type == JSONType.true_;
                return start(command, name, cwd, keep, sessionCwd);
            }
            case "list": return list();
            case "tail":
            {
                auto id = idArg(args);
                auto bytes = optInt(args, "bytes", defaultTailBytes);
                if (bytes <= 0 || bytes > maxTailBytes)
                    throw new ToolError(format(`process argument "bytes" must be between 1 and %s`, maxTailBytes));
                return tail(id, bytes.to!size_t);
            }
            case "stop":
            {
                auto id = idArg(args);
                string sig = "TERM";
                if (auto s = "signal" in args) if (s.type == JSONType.string) sig = s.str;
                return stop(id, sig, "agent");
            }
            default:
                throw new ToolError(format(`process: unknown action "%s" (start, list, tail or stop)`, action));
        }
    }

    private uint idArg(JSONValue args)
    {
        auto v = "id" in args;
        if (v is null || v.type != JSONType.integer || v.integer <= 0)
            throw new ToolError(`process: missing required argument "id" (a positive integer)`);
        auto id = clampU(v.integer);
        lastFields["id"] = long(id);
        if (find(id) is null) throw new ToolError(format("process: no process %s (list shows them)", id));
        return id;
    }

    /// The entry `id`, or null.
    BgProcess* find(uint id) return pure nothrow
    {
        foreach (ref p; items) if (p.id == id) return &p;
        return null;
    }

    /// Start `command` in `cwd`. The sandbox's grants are derived from
    /// `sandboxRoot` (the session's workspace; `cwd` when null), never from
    /// the requested directory, so choosing a `cwd` can't move the boundary.
    string start(string command, string name, string cwd, bool keep, string sandboxRoot = null)
    {
        import std.file : exists, isDir;
        import std.path : buildPath, absolutePath;
        import std.string : indexOf;
        if (command.indexOf('\0') >= 0) throw new ToolError(`process argument "command" contains a NUL byte`);
        if (cwd.length && !(exists(cwd) && isDir(cwd)))
            throw new ToolError(format("process: the working directory %s does not exist", cwd));
        if (command.length + name.length + cwd.length > maxMetaBytes)
            throw new ToolError(format("process: the command is over %s bytes; put it in a script", maxMetaBytes));
        // The log path is bounded by the session dir; 4 KiB covers it.
        if (!makeRoom(command.length + name.length + cwd.length + 4096))
            throw new ToolError(format("process: too many processes are running (%s, or %s bytes of commands); stop one first",
                maxEntries, maxMetaBytes));
        string note;
        if (keep && !allowKeep)
        {
            keep = false;
            note = "\n(keep is ignored in a headless session: it stops when the job ends)";
        }
        auto dir = logDir.length ? logDir : buildPath(imported!"std.file".tempDir, "nano-coder-processes");
        dir = dir.absolutePath;
        // Raw process output may hold secrets: keep the directory and the
        // logs owner-only, whatever the umask. Made and chmodded through
        // descriptors, never through a symlink a sandboxed command swapped in
        // for the directory or an ancestor (issue #490).
        if (imported!"nano.safeio".makeLogDirNoFollow(dir) != 0)
            throw new ToolError(format("process: can't make %s private", dir));
        immutable id = ++lastId;
        lastFields["id"] = long(id);
        auto logPath = buildPath(dir, format("%s-%s.log", id, stdTimeNow)).absolutePath;
        // Opened O_NOFOLLOW and checked through the fd: a symlink or hard
        // link a sandboxed command planted at the path is never written
        // through (issue #490).
        auto outF = openLog(logPath), inF = File("/dev/null", "r");
        if (collectorExe.length)
        {
            outF.close();
            outF = startCollector(chooseCollector(collectorExe, collectorFallbacks), logPath, logCap);
        }
        Config cfg;
        cfg.preExecFunction = &imported!"nano.safeio".commandChildSetup;
        string[] argv = ["bash", "-c", command];
        string[string] env;
        if (sandbox.active)
        {
            env = sandboxCacheEnv();
            auto setup = nugetConfigSetup(env, imported!"nano.paths".homeDir(), stripEnv);
            // Through the egress proxy when `allow_hosts` is set (issue #334).
            foreach (k, v; sandbox.egressEnv()) env[k] = v;
            // Fails closed: an exception when the sandbox can't be applied.
            argv = sandbox.command("bash", command, sandboxRoot.length ? sandboxRoot : cwd,
                cwd.length ? imported!"std.path".absolutePath(cwd) : null, setup);
        }
        // Which session is calling (issue #660); a label, never a credential.
        imported!"nano.agentid".addAgentIdEnv(env, agentId);
        if (stripEnv.length)
        {
            import std.process : environment;
            auto full = environment.toAA;
            foreach (string k; stripEnv) full.remove(k);
            foreach (k, v; env) full[k] = v;
            env = full;
            cfg.flags |= Config.Flags.newEnv;
        }
        if (!keep)
        {
            import std.process : thisProcessID;
            // The watchdog's bash execs the sandbox helper, so the helper is
            // named through this process's exe link, not /proc/self/exe,
            // which there would be bash (issue #634).
            version (linux) argv = imported!"nano.landlock".viaWrapper(argv, thisProcessID);
            argv = ownerWatchArgv(owner ? owner : thisProcessID, ownerPoll, ownerKillGrace, argv);
        }
        Pid pid;
        try pid = spawnProcess(argv, inF, outF, outF, env, cfg, cwd);
        catch (ProcessException e)
        {
            import nano.tools.bash : handleSpawnFailure;
            throw new ToolError(handleSpawnFailure(e.msg));
        }
        outF.close();
        import nano.safeio : processStartTime;
        immutable p = pid.processID;
        // A process the session must stop is killed on a fatal signal or an
        // ACP shutdown too (procreap); a kept one is left alone.
        if (!keep)
        {
            import nano.procreap : track;
            track(p);
        }
        BgProcess e;
        e.id = id;
        e.name = name;
        e.command = command;
        e.cwd = cwd;
        e.logPath = logPath;
        e.pid = p;
        e.startTime = processStartTime(p);
        e.startedAt = stdTimeNow / 10_000_000 - 62_135_596_800;
        e.keep = keep;
        items ~= e;
        children[id] = pid;
        // Its first output: wait briefly for a line or for it to exit.
        auto deadline = monoNow + peek;
        while (monoNow < deadline)
        {
            refresh();
            auto cur = find(id);
            if (cur.state != ProcState.running) break;
            ulong size;
            // Sized through a no-follow fd, like every other log access (issue #503).
            immutable lfd = imported!"nano.safeio".openOwnRegularNoFollow(logPath, size);
            if (lfd >= 0) imported!"nano.safeio".closeFd(lfd);
            if (size > 0) { sleepFor(30.msecs); break; }
            sleepFor(10.msecs);
        }
        refresh();
        // An exited process's last output may still be in the collector's
        // pipe: give it a moment to drain (bounded, as a descendant may
        // hold the pipe open).
        auto drainBy = monoNow + collectorDrainWait;
        while (find(id).state != ProcState.running && collecting(logPath) && monoNow < drainBy)
            sleepFor(10.msecs);
        auto cur = *find(id);
        // A rotation moves the startup output to `<log>.head`: read it from there.
        import std.file : exists;
        auto head = readHead(exists(cur.logPath ~ ".head") ? cur.logPath ~ ".head" : cur.logPath,
            startPeekBytes);
        auto text = format("Started process %s%s: pid %s%s.\nLog: %s", id, labelText(cur, " (", ")"), p,
            keep ? ", kept when the session ends" : "", logPath);
        if (cur.state != ProcState.running)
            text ~= format("\nIt already exited (%s).", exitText(cur.exitCode));
        text ~= head.length ? "\nFirst output:\n" ~ head : "\n(no output yet)";
        return text ~ note;
    }

    /// The bytes all entries keep alive (see `maxMetaBytes`).
    size_t totalMetaBytes() const pure nothrow @nogc
    {
        size_t n;
        foreach (ref p; items) n += metaBytes(p);
        return n;
    }

    /// Drop the oldest finished entries until one more, of `extra` bytes,
    /// fits under both `maxEntries` and `maxMetaBytes`; false when only
    /// running entries are left and it still doesn't fit.
    private bool makeRoom(size_t extra)
    {
        while (items.length >= maxEntries || totalMetaBytes + extra > maxMetaBytes)
        {
            size_t idx = size_t.max;
            // A log still being collected is not final yet (issue #533).
            foreach (i, ref p; items)
                if (p.state != ProcState.running && !collecting(p.logPath)) { idx = i; break; }
            if (idx == size_t.max) return false;
            removeLogs(items[idx].logPath);
            children.remove(items[idx].id);
            import std.algorithm : remove;
            items = items.remove(idx);
        }
        return true;
    }

    /// Reap exited children, check adopted ones and rotate logs over the cap.
    void refresh()
    {
        import nano.safeio : processExists, processStartTime;
        reapOrphans();
        foreach (ref p; items)
        {
            if (p.state != ProcState.running) continue;
            if (p.id in children) reapIfExited(p, ProcState.exited, null);
            else
            {
                // Note members while the leader's identity still matches, even
                // if it is a zombie: its session may hold a fresh descendant.
                if (p.adopted && sameIdentity(p)) p.members = noteMembers(p.members, p.pid);
                if (!sameProcess(p))
                {
                    // The leader exited on its own: its noted descendants must not outlive it.
                    killMembers(p.members);
                    // An adopted leader the shutdown reaper killed was stopped
                    // by the session's end (issue #535); it has no exit status.
                    immutable reaped = p.adopted
                        && imported!"nano.procreap".shutdownReapedAdopted(p.pid, p.startTime);
                    finish(p, reaped ? ProcState.stopped : ProcState.exited, unknownExit,
                        reaped ? "session_end" : null);
                    if (reaped) shutdownStopped++;
                }
            }
        }
        // Finished entries too: their last output may have crossed the cap.
        // A log whose collector is live is rotated by that collector alone.
        foreach (ref p; items) rotateUncollected(p.logPath, logCap);
    }

    /// Stop reap-only tracking of `pid` (an adopted entry owns it now).
    private void dropOrphan(int pid)
    {
        Pid[] rest;
        foreach (c; orphans)
        {
            if (c.osHandle != pid) rest ~= c;
            else adoptedHandles[pid] = c;
        }
        orphans = rest;
    }

    /// Forget the reap-only handle of `pid`: its child was already reaped.
    private void retireOrphan(int pid)
    {
        Pid[] rest;
        foreach (c; orphans)
            if (c.osHandle != pid) rest ~= c;
        orphans = rest;
        adoptedHandles.remove(pid);
    }

    /// Reap the kept children of earlier sessions that have exited, even
    /// when this table has no entries (an orphan-only session ending).
    void reapKept()
    {
        reapOrphans();
    }

    /// Reap the kept children of earlier sessions that have exited.
    private void reapOrphans()
    {
        import std.process : tryWait;
        Pid[] live;
        foreach (c; orphans)
        {
            try
            {
                if (!tryWait(c).terminated) live ~= c;
            }
            // Already reaped elsewhere (ECHILD): nothing left to wait for.
            catch (ProcessException) {}
        }
        orphans = live;
    }

    /// The pids of the reap-only handles (for tests).
    int[] orphanPids()
    {
        int[] r;
        foreach (c; orphans) r ~= c.osHandle;
        return r;
    }

    /// If child `p` has exited, sweep its session and untrack it while its
    /// zombie still reserves the pid, then reap it. True when it had exited.
    private bool reapIfExited(ref BgProcess p, ProcState state, string by)
    {
        import nano.safeio : exitedUnreaped;
        auto c = p.id in children;
        if (c is null || !exitedUnreaped(p.pid)) return false;
        finish(p, state, unknownExit, by);
        p.exitCode = wait(*c);
        children.remove(p.id);
        attributeShutdownKill(p);
        return true;
    }

    /// A child the ACP shutdown reaper signalled (`procreap.shutdownReaped`)
    /// and that died of SIGKILL was stopped by the session's end, not exited
    /// on its own: record it so, and count it for `endSession` (issue #535).
    /// One that exited normally before the reaper got to it stays `exited`.
    private void attributeShutdownKill(ref BgProcess p)
    {
        import core.sys.posix.signal : SIGKILL;
        if (p.state != ProcState.exited || p.exitCode != -SIGKILL) return;
        if (!imported!"nano.procreap".shutdownReaped(p.pid)) return;
        p.state = ProcState.stopped;
        p.stoppedBy = "session_end";
        shutdownStopped++;
    }

    private static void finish(ref BgProcess p, ProcState state, int code, string by)
    {
        import nano.procreap : sweepSession, untrack;
        p.state = state;
        p.exitCode = code;
        p.stoppedBy = by;
        // Nothing else of its session may outlive it (a background child).
        if (!p.adopted) sweepSession(p.pid);
        p.members = null;
        // An adopted entry was never tracked: its pid may since name a
        // newly tracked command, whose slot must stay. It sits in the
        // adopted table instead (keyed with its start time).
        if (!p.adopted) untrack(p.pid);
        else imported!"nano.procreap".untrackAdopted(p.pid);
    }

    /// Children a shutdown handler starts join the session after the first
    /// note: note them while the leader's identity still matches (a zombie
    /// leader's session can still hold them).
    private static void noteInto(ref Member[] members, ref BgProcess p)
    {
        members = noteMembers(members, p.pid);
        p.members = members;
    }

    /// Whether the entry's pid still names the process it started (alive or
    /// a zombie): its start time matches. Session members are noted while
    /// this holds, before liveness marks the leader exited.
    static bool sameIdentity(const ref BgProcess p)
    {
        import nano.safeio : processExists, processStartTime;
        if (!processExists(p.pid)) return false;
        auto t = processStartTime(p.pid);
        return t != 0 && t == p.startTime;
    }

    /// Whether the entry's pid still names the process it started (its
    /// start time matches): false for a dead or reused pid.
    static bool sameProcess(const ref BgProcess p)
    {
        import nano.safeio : processExists, processIsZombie, processStartTime, reapExitedChild;
        if (!processExists(p.pid)) return false;
        auto t = processStartTime(p.pid);
        // Identity first: a reused pid may be another child of ours, whose
        // status its owner must still be able to wait for.
        if (t == 0 || t != p.startTime) return false;
        if (!p.adopted) return true;
        // An adopted entry may still be our child (a kept one after
        // `/resume` or `/relaunch`): reap it once it exits, or its zombie
        // would pass for a running process.
        if (p.adopted && reapExitedChild(p.pid)) return false;
        // An adopted entry that is not our child can't be reaped here; its
        // zombie must still not count as running (issue #537). It may also
        // be our child that exited after the reap above: the zombie keeps
        // its pid (identity checked above), so retry the reap before the
        // entry is discarded, or it would stay a zombie.
        if (p.adopted && processIsZombie(p.pid))
        {
            reapExitedChild(p.pid);
            return false;
        }
        return true;
    }

    /// `text` through `maskCommand` when one is set: commands and labels
    /// both reach user-visible output and may carry a credential.
    string masked(string text)
    {
        return imported!"nano.option".match!((m) => m(text), () => text)(maskCommand);
    }

    /// The process label as shown: masked, on one line, with `pre`/`post`
    /// around it; empty when the entry has no label.
    string labelText(const ref BgProcess p, string pre, string post)
    {
        return p.name.length ? pre ~ oneLine(masked(p.name)) ~ post : "";
    }

    /// The registry, one line per entry.
    string list()
    {
        if (!items.length) return "No background processes.";
        string s;
        foreach (ref p; items) s ~= line(p) ~ "\n";
        return s;
    }

    /// One entry's line: id, name, pid, state, uptime, exit code, log size.
    string line(const ref BgProcess p)
    {
        import std.file : getSize, exists;
        ulong size;
        // An empty base would name ".1" and ".head" in the working directory.
        if (p.logPath.length)
        foreach (path; [p.logPath, p.logPath ~ ".1", p.logPath ~ ".head"])
            if (exists(path))
            {
                try size += getSize(path);
                catch (FileException) {} // vanished between the checks: count nothing
            }
        auto now = stdTimeNow / 10_000_000 - 62_135_596_800;
        auto up = p.state == ProcState.running ? format(", up %s", humanSecs(now - p.startedAt)) : "";
        auto exit = p.state == ProcState.running ? "" : ", " ~ exitText(p.exitCode)
            ~ (p.stoppedBy.length ? " (stopped by " ~ p.stoppedBy.replaceUnderscore ~ ")" : "");
        return format("%s%s  pid %s  %s%s%s  log %s bytes%s  $ %s", p.id, labelText(p, " ", ""), p.pid,
            stateName(p.state), up, exit, size, p.keep ? "  kept" : "",
            oneLine(masked(p.command)));
    }

    /// The last `bytes` bytes of entry `id`'s log.
    string tail(uint id, size_t bytes)
    {
        auto p = find(id);
        // One byte more than asked tells a cut tail from a whole log.
        auto t = safeTail(p.logPath, bytes);
        lastFields["bytes"] = long(t.length);
        auto head = format("[process %s, %s, last %s bytes of %s]\n", id, stateName(p.state), t.length, p.logPath);
        return head ~ (t.length ? t : "(no output)");
    }

    /// Stop entry `id`: `sig` to its group, SIGKILL after the grace period.
    string stop(uint id, string sig, string by)
    {
        import core.sys.posix.signal : SIGTERM, SIGINT, SIGHUP, SIGKILL;
        int signo;
        switch (sig)
        {
            case "TERM", "SIGTERM": signo = SIGTERM; break;
            case "INT", "SIGINT": signo = SIGINT; break;
            case "HUP", "SIGHUP": signo = SIGHUP; break;
            case "KILL", "SIGKILL": signo = SIGKILL; break;
            default: throw new ToolError(format(`process: unknown signal "%s" (TERM, INT, HUP or KILL)`, sig));
        }
        auto p = find(id);
        if (p.state != ProcState.running)
            return format("Process %s already %s (%s).", id, stateName(p.state), exitText(p.exitCode));
        bool killed = signalAndWait(*p, signo, by);
        return format("Stopped process %s%s: %s%s.", id, labelText(*p, " (", ")"),
            exitText(p.exitCode), killed ? format(", SIGKILL after %s s", grace.total!"msecs" / 1000.0) : "");
    }

    /// Signal the group, wait up to `grace`, then SIGKILL. True when SIGKILL
    /// was needed.
    private bool signalAndWait(ref BgProcess p, int signo, string by)
    {
        import core.sys.posix.signal : SIGKILL;
        import nano.safeio : killPid;
        // An adopted process is signalled only while its start time still
        // matches: its pid may have been reused since.
        // Its saved members may outlive it: finish them off first (as refresh does).
        if (p.adopted && sameIdentity(p)) p.members = noteMembers(p.members, p.pid);
        if (p.adopted && !sameProcess(p))
        {
            killMembers(p.members);
            finish(p, ProcState.exited, unknownExit, null);
            return false;
        }
        // An adopted session can't be swept by id once its leader is gone
        // (the id may be reused), so note its members now, by pid and start
        // time, and finish them off once the leader exits.
        auto members = p.adopted ? noteMembers(p.members, p.pid) : null;
        killPid(-p.pid, signo);
        auto deadline = monoNow + grace;
        bool killed;
        for (;;)
        {
            if (p.id in children)
            {
                import nano.procreap : sessionHasMembers;
                import nano.safeio : exitedUnreaped;
                // The leader (e.g. a shell wrapper) may exit at once while its
                // server child is still shutting down: give the session the
                // whole grace period before the sweep in `finish` kills it.
                immutable done = stopDone(() => exitedUnreaped(p.pid),
                    () => !killed && monoNow < deadline && sessionHasMembers(p.pid));
                if (done && reapIfExited(p, ProcState.stopped, by)) return killed;
            }
            else
            {
                if (sameIdentity(p)) noteInto(members, p);
                if (!sameProcess(p))
                {
                    killMembers(members);
                    finish(p, ProcState.stopped, unknownExit, by);
                    return killed;
                }
            }
            if (monoNow >= deadline && !killed)
            {
                if (!p.adopted || sameProcess(p)) killPid(-p.pid, SIGKILL);
                killed = true;
                deadline = monoNow + 2.seconds; // SIGKILL can't be ignored; only reaping remains
            }
            else if (monoNow >= deadline)
            {
                killMembers(members);
                finish(p, ProcState.stopped, unknownExit, by);
                return killed;
            }
            sleepFor(10.msecs);
        }
    }

    /// The session ends: stop every running process, except a kept one when
    /// `keep` is honoured. Returns what it did, with a line per kept process.
    /// Processes the ACP shutdown reaper killed, whenever a refresh noticed
    /// it, count as stopped by `session_end` too (issue #535).
    Cleanup endSession()
    {
        refresh();
        Cleanup c;
        c.stopped = shutdownStopped;
        shutdownStopped = 0;
        foreach (ref p; items)
        {
            if (p.state != ProcState.running) continue;
            if (p.keep && allowKeep)
            {
                c.kept++;
                auto ports = listeningPorts(p.pid);
                c.keptNotes ~= format("process %s%s: pid %s%s, log %s", p.id, labelText(p, " (", ")"), p.pid,
                    ports.length ? ", listening on " ~ ports : "", p.logPath);
                continue;
            }
            signalAndWait(p, imported!"core.sys.posix.signal".SIGTERM, "session_end");
            c.stopped++;
            children.remove(p.id);
        }
        return c;
    }

    /// The registry as saved in the session log.
    /// Command and label are masked here: the session log writer doesn't
    /// mask, and adoption needs neither for execution.
    JSONValue toJSON()
    {
        JSONValue[] arr;
        foreach (ref p; items)
        {
            JSONValue j = ["id": JSONValue(long(p.id)), "pid": JSONValue(p.pid), "pgid": JSONValue(p.pid),
                "start_time": JSONValue(p.startTime), "started_at": JSONValue(p.startedAt),
                "state": JSONValue(stateName(p.state)), "keep": JSONValue(p.keep)];
            j["name"] = masked(p.name);
            j["command"] = masked(p.command);
            j["cwd"] = p.cwd;
            j["log"] = p.logPath;
            if (p.exitCode != unknownExit) j["exit_code"] = p.exitCode;
            if (p.stoppedBy.length) j["stopped_by"] = p.stoppedBy;
            if (p.members.length)
            {
                JSONValue[] ms;
                foreach (m; p.members)
                    ms ~= JSONValue(["pid": JSONValue(m.pid), "start_time": JSONValue(m.startTime)]);
                j["members"] = JSONValue(ms);
            }
            arr ~= j;
        }
        JSONValue o = ["last_id": JSONValue(long(lastId))];
        o["items"] = JSONValue(arr);
        return o;
    }

    /// Adopt a saved registry (a resume): entries saved as running are
    /// checked, and kept as running (adopted) only when the pid is alive
    /// with the saved start time. Returns a line per live one.
    string[] adopt(JSONValue saved)
    {
        items = null;
        children = null;
        // Handles adopted by the replaced entries go back to reap-only.
        foreach (c; adoptedHandles.byValue) orphans ~= c;
        adoptedHandles = null;
        lastId = 0;
        string[] alive;
        if (saved.type != JSONType.object) return null;
        if (auto l = "last_id" in saved) if (l.type == JSONType.integer && l.integer > 0) lastId = clampU(l.integer);
        auto arr = "items" in saved;
        if (arr is null || arr.type != JSONType.array) return null;
        foreach (j; arr.arrayNoRef)
        {
            if (j.type != JSONType.object) continue;
            BgProcess p;
            p.id = clampU(intField(j, "id"));
            p.pid = clampI(intField(j, "pid"));
            // pid 1 is init: a group kill of -1 would signal everything.
            if (!p.id || p.pid <= 1) continue;
            p.startTime = intField(j, "start_time");
            p.startedAt = intField(j, "started_at");
            p.name = strField(j, "name");
            p.command = strField(j, "command");
            p.cwd = strField(j, "cwd");
            p.logPath = strField(j, "log");
            p.state = parseState(strField(j, "state"));
            p.stoppedBy = strField(j, "stopped_by");
            // keep is honoured only where this session allows it.
            if (auto k = "keep" in j) p.keep = allowKeep && k.type == JSONType.true_;
            if (auto e = "exit_code" in j) if (e.type == JSONType.integer) p.exitCode = clampI(e.integer);
            if (p.state == ProcState.running)
            {
                // Not in procreap's child table (its pid isn't reserved: it is
                // no child of ours). A live leader goes in the adopted table
                // below, which the fatal-exit reaper signals only while the
                // start time still matches; `endSession` stops it too.
                p.adopted = true; // before the check: it reaps an exited former child
                // Note its members before `sameProcess` may reap an exited
                // leader: its server children must not be left behind. Only
                // for a verified identity, so a reused pid's session is never noted.
                // Saved members (noted before an earlier resume reaped the
                // leader) count only while their start time still matches.
                import nano.safeio : processExists, processStartTime;
                auto prior = liveMembers(savedMembers(j));
                immutable verified = p.startTime != 0 && processExists(p.pid)
                    && processStartTime(p.pid) == p.startTime;
                if (verified)
                    p.members = noteMembers(prior, p.pid);
                else
                    p.members = prior;
                // One check: it may reap the leader, so a second would see it gone.
                immutable leaderLive = p.startTime != 0 && sameProcess(p);
                // A verified leader that is gone now was reaped by that
                // check: its handle is stale, and a later reaper could
                // consume a reused pid's status. An identity mismatch keeps
                // the handle (the pid may still be our kept child).
                if (verified && !leaderLive) retireOrphan(p.pid);
                // A leader that already exited stays running while members
                // live, so the next refresh or cleanup kills them.
                if (p.startTime == 0 || (!leaderLive && !p.members.length))
                {
                    p.adopted = false;
                    p.state = ProcState.exited;
                    p.members = null;
                }
                // Killed at a fatal exit too, but only while its start time
                // still matches (a reused pid is never signalled). A session
                // whose leader already exited can't be checked that way, so
                // its surviving members are stopped only by `endSession` and
                // the next refresh, never at a fatal exit.
                else if (!p.keep && leaderLive) imported!"nano.procreap".trackAdopted(p.pid, p.startTime);
                // The adopted entry reaps its own former child now
                // (`sameProcess`): a second reaper could reap a reused pid.
                if (p.state == ProcState.running && leaderLive) dropOrphan(p.pid);
            }
            if (p.id > lastId) lastId = p.id;
            // A finished entry may be dropped to stay under the caps, but a
            // running one never: it would escape session cleanup. Masking can
            // make a saved entry larger than it was in memory, so shrink a
            // running entry's display fields when it still doesn't fit.
            if (!makeRoom(metaBytes(p)))
            {
                if (p.state != ProcState.running) continue;
                p.name = clipCopy(p.name, restoredFieldBytes);
                p.command = clipCopy(p.command, restoredFieldBytes);
                p.cwd = clipCopy(p.cwd, restoredFieldBytes);
            }
            items ~= p;
            if (p.state == ProcState.running) alive ~= line(items[$ - 1]);
        }
        return alive;
    }
}

/// Whether a stopped child may be reaped and its session swept: its leader has
/// exited and no member is still owed its grace period. The leader is asked
/// once: were it to exit between two looks, the members would never be checked
/// and the sweep would kill a child that is still shutting down.
private bool stopDone(scope bool delegate() @safe leaderExited, scope bool delegate() @safe membersOwedGrace)
{
    return leaderExited() && !membersOwedGrace();
}

unittest // a leader that exits just after the look isn't reaped before its members were checked
{
    int looks;
    bool members = true;
    bool exits() => looks++ > 0; // still running at the first look only
    assert(!stopDone(&exits, () => members), "not seen to exit: nothing to reap yet");
    assert(looks == 1, "one look decides");
    assert(!stopDone(&exits, () => members), "exited, but a member is still shutting down");
    members = false;
    assert(stopDone(&exits, () => members));
}

/// A process noted by pid and start time, signalled only while both match.
private struct Member { int pid; long startTime; }

/// Whether `m` is still the same, running process: a zombie member (exited,
/// awaiting a parent that isn't us) must not keep its session tracked.
private bool memberLive(const Member m)
{
    import nano.safeio : processExists, processIsZombie, processStartTime;
    return processExists(m.pid) && processStartTime(m.pid) == m.startTime && !processIsZombie(m.pid);
}

/// The members of session `sid` other than its leader.
private Member[] sessionMembers(int sid)
{
    import nano.safeio : allPids, sessionOf, processIsZombie, processStartTime;
    Member[] m;
    if (sid <= 1) return null;
    foreach (q; allPids())
        if (q > 1 && q != sid && sessionOf(q) == sid && !processIsZombie(q))
            if (auto t = processStartTime(q)) m ~= Member(q, t);
    return m;
}

/// `old`'s members that are still the same process, plus session `sid`'s
/// current ones, each pid once.
private Member[] noteMembers(const Member[] old, int sid)
{
    Member[] m = sessionMembers(sid);
    foreach (o; old)
    {
        bool seen;
        foreach (x; m) if (x.pid == o.pid) { seen = true; break; }
        if (!seen && memberLive(o)) m ~= o;
    }
    return m;
}

/// The `members` saved with a registry entry; malformed ones are skipped.
private Member[] savedMembers(JSONValue j)
{
    Member[] m;
    auto a = "members" in j;
    if (a is null || a.type != JSONType.array) return null;
    foreach (e; a.arrayNoRef)
    {
        if (e.type != JSONType.object) continue;
        auto pid = clampI(intField(e, "pid"));
        auto t = intField(e, "start_time");
        if (pid > 1 && t != 0) m ~= Member(pid, t);
    }
    return m;
}

/// The members that are still the same process.
private Member[] liveMembers(const Member[] old)
{
    Member[] m;
    foreach (o; old) if (memberLive(o)) m ~= o;
    return m;
}

/// SIGKILL every noted member that is still the same process.
private void killMembers(const Member[] members)
{
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid, processExists, processStartTime;
    foreach (m; members)
        if (processExists(m.pid) && processStartTime(m.pid) == m.startTime) killPid(m.pid, SIGKILL);
}

private uint clampU(long v) pure
{
    import std.algorithm : clamp;
    return clamp(v, 0, uint.max).to!uint;
}

private int clampI(long v) pure
{
    import std.algorithm : clamp;
    return clamp(v, int.min, int.max).to!int;
}

private long intField(const ref JSONValue j, string k)
{
    if (auto v = k in j) if (v.type == JSONType.integer) return v.integer;
    return 0;
}

private string strField(const ref JSONValue j, string k)
{
    if (auto v = k in j) if (v.type == JSONType.string) return v.str;
    return null;
}

private string replaceUnderscore(string s) pure
{
    import std.array : replace;
    return s.replace("_", " ");
}

/// An exit status as text.
string exitText(int code) pure
{
    if (code == unknownExit) return "exit code unknown";
    if (code < 0) return format("killed by signal %s", -code);
    return format("exit code %s", code);
}

private string humanSecs(long s) pure
{
    if (s < 0) s = 0;
    if (s < 60) return format("%ss", s);
    if (s < 3600) return format("%sm%02ss", s / 60, s % 60);
    return format("%sh%02sm", s / 3600, s % 3600 / 60);
}

/// `s` on one display line: every C0/C1 control, ESC and DEL becomes a
/// space (so a model-supplied command or label can't move the cursor, style
/// the terminal or forge frame output), then it is shortened to 80 bytes.
private string oneLine(string s) pure
{
    import std.utf : byDchar;
    import std.array : appender;
    auto a = appender!string;
    foreach (dchar c; s.byDchar)
        a.put(c < 0x20 || (c >= 0x7f && c < 0xa0) || (c >= 0x2028 && c <= 0x2029) ? dchar(' ') : c);
    auto t = a[];
    if (t.length <= 80) return t;
    size_t n = 80;
    // Back up to a code-point boundary: never split a UTF-8 sequence.
    while (n > 0 && (t[n] & 0xC0) == 0x80) --n;
    return t[0 .. n] ~ "…";
}

unittest // oneLine drops terminal controls before shortening
{
    assert(oneLine("a\x1b[2Jb\nc\rd\x07e\u009bf") == "a [2Jb c d e f");
    assert(oneLine("ok") == "ok");
}

/// The first `n` bytes of a log, as text. A cut head ends at a safe line
/// boundary (`nano.tools.lineHead`), so a secret spanning the cut can't
/// reach the masker without its tail.
private string readHead(string path, size_t n)
{
    import nano.tools : lineHead;
    try
    {
        // One byte more than shown tells a cut head from a whole log.
        auto got = readRange(path, 0, n + 1);
        if (got.length <= n) return lossyUtf8(got);
        return lineHead(lossyUtf8(got[0 .. n]), got[n] == '\n').idup;
    }
    catch (ErrnoException) return null; // missing or unreadable: show no output
}

/// `path` opened for reading as a log the parent owns: never through a
/// symlink or a hard link a sandboxed command planted in the log directory
/// (`openOwnRegularNoFollow`, issue #490). Throws `ErrnoException`.
private File openLog(string path, out ulong size)
{
    import nano.safeio : fileFromFd, openOwnRegularNoFollow;
    import std.exception : errnoEnforce;
    immutable fd = openOwnRegularNoFollow(path, size);
    errnoEnforce(fd >= 0, "can't open log " ~ path);
    return fileFromFd(fd, "rb");
}

/// At most `n` bytes of `path` from `offset`: a fixed-size read, so output
/// appended meanwhile can't grow it.
private ubyte[] readRange(string path, ulong offset, size_t n)
{
    ulong size;
    auto f = openLog(path, size);
    f.seek(offset);
    auto buf = new ubyte[n];
    return f.rawRead(buf);
}

/// The last `n` bytes of `path`, sized from the same descriptor it reads.
private ubyte[] readLast(string path, size_t n)
{
    ulong size;
    auto f = openLog(path, size);
    f.seek(saturatingSub(size, n));
    auto buf = new ubyte[n];
    return f.rawRead(buf);
}

/// The last `n` bytes of a log and its rotated half (`<path>.1`), oldest
/// first. Once the log has rotated, its kept startup output (`<path>.head`)
/// and `rotatedMarker` come first, as the oldest part, when `n` leaves room
/// for them after the recent bytes they precede.
ubyte[] readTail(string path, size_t n)
{
    auto head = keptHead(path, n);
    return head ~ readRecent(path, n - head.length);
}

/// The kept startup output plus `rotatedMarker`, or nothing when the log has
/// not rotated or `n` leaves too little room for the recent bytes after it.
private ubyte[] keptHead(string path, size_t n)
{
    import std.file : exists;
    ubyte[] head;
    if (path.length && exists(path ~ ".head"))
    {
        try head = readRange(path ~ ".head", 0, startPeekBytes) ~ imported!"std.string".representation(rotatedMarker);
        catch (ErrnoException) {} // vanished, or not a plain log we own (#490): the recent output alone
        if (head.length * 2 > n) head = null; // too small a tail: recent output only
    }
    return head;
}

/// The last `bytes` bytes of a log as text, safe to mask: like `readTail`,
/// but a cut recent part starts at a safe line boundary (`lineTail`,
/// `dropOrphanIndent`), so it never begins inside a secret's value with its
/// key cut off. The kept head is already whole lines and is never trimmed.
string safeTail(string path, size_t bytes)
{
    import nano.tools : lineTail, dropOrphanIndent;
    auto head = keptHead(path, bytes);
    auto room = bytes - head.length;
    // One byte more than asked tells a cut tail from a whole log.
    auto raw = readRecent(path, room + 1);
    string recent;
    if (raw.length > room)
        recent = dropOrphanIndent(lineTail(lossyUtf8(raw[1 .. $]), raw[0] == '\n')).idup;
    else if (path.length && imported!"std.file".exists(path ~ ".1"))
        // The whole recent output fits, but it starts at the rotated half,
        // which `rotate` or `capSide` cut at a byte offset, maybe inside a
        // secret's line: it is a cut too, of unknown line boundary.
        recent = dropOrphanIndent(lineTail(lossyUtf8(raw), false)).idup;
    else recent = lossyUtf8(raw);
    return lossyUtf8(head) ~ recent;
}

/// The last `n` bytes of a log and its rotated half (`<path>.1`), oldest first.
private ubyte[] readRecent(string path, size_t n)
{
    import std.file : exists;
    ubyte[] cur;
    if (exists(path))
    {
        try
        {
            cur = readLast(path, n);
        }
        catch (ErrnoException) {} // vanished, or not a plain log we own (#490): nothing from it
    }
    if (cur.length > n) cur = cur[$ - n .. $];
    if (cur.length < n && path.length && exists(path ~ ".1"))
    {
        auto need = n - cur.length;
        try
        {
            auto prev = readLast(path ~ ".1", need);
            if (prev.length > need) prev = prev[$ - need .. $];
            cur = prev ~ cur;
        }
        catch (ErrnoException) {} // vanished, or not a plain log we own (#490): the current half alone
    }
    return cur;
}

/// The startup bytes a rotation keeps: at most `startPeekBytes`, and a
/// quarter of the cap, so head and marker stay well under it.
size_t rotateHeadBytes(size_t cap) pure nothrow @nogc
{
    return cap / 4 < startPeekBytes ? cap / 4 : startPeekBytes;
}

/// The whole lines among the first `n` bytes of `got` (which holds one byte
/// more, to tell a line ending exactly at `n`): a line cut at `n` is dropped,
/// so a credential on it never survives as a prefix the masker can't match.
ubyte[] wholeLines(ubyte[] got, size_t n) pure nothrow @nogc
{
    if (got.length <= n) return got;
    if (got[n] == '\n') return got[0 .. n];
    foreach_reverse (i; 0 .. n)
        if (got[i] == '\n') return got[0 .. i + 1];
    return got[0 .. 0];
}

unittest
{
    import std.string : representation;
    auto b = "ab\ncd\nef".dup.representation;
    assert(wholeLines(b, 4) == "ab\n".representation);
    assert(wholeLines(b, 5) == "ab\ncd".representation);
    assert(wholeLines(b, 6) == "ab\ncd\n".representation);
    assert(wholeLines(b, 1).length == 0);
    assert(wholeLines(b, 20) == b);
}

/// Put between the kept startup bytes and the recent output in a tail of a rotated log.
enum string rotatedMarker = "\n[... log rotated: startup output above, recent output below ...]\n";

/// Keep a log under `cap` bytes: past it, its last half moves to `<path>.1`
/// and the log starts again (the child appends with O_APPEND, so it carries
/// on at the new end). Output written between the copy and the truncation is
/// lost; the cap matters more than those bytes. On the first rotation the
/// log's startup lines (at most `rotateHeadBytes(cap)` bytes: a bind error,
/// the config it loaded) go to `<path>.head`, cut back to a whole line by
/// `wholeLines` so a credential is never split, and `readTail` shows them first,
/// so rotation never hides them nor puts them after newer output.
void rotate(string path, size_t cap)
{
    import std.file : getSize, exists, FileException;
    if (!path.length || !exists(path)) return;
    // Each file has its own limit, checked whatever the others hold: a
    // sandboxed command that can write the log directory may grow the
    // rotated half or the kept head directly (issue #490).
    capSide(path ~ ".1", cap / 2, false);
    capSide(path ~ ".head", rotateHeadBytes(cap), true);
    try
    {
        auto size = getSize(path);
        if (size <= cap) return;
        auto keep = readRange(path, size - cap / 2, cap / 2);
        if (keep.length > cap / 2) keep = keep[$ - cap / 2 .. $];
        if (!exists(path ~ ".head"))
        {
            auto head = wholeLines(readRange(path, 0, rotateHeadBytes(cap) + 1), rotateHeadBytes(cap));
            writeLogFile(path ~ ".head", head);
        }
        writeLogFile(path ~ ".1", keep);
        if (imported!"nano.safeio".truncateOwnRegularNoFollow(path) != 0)
            throw new FileException(path, "can't truncate the log");
    }
    catch (FileException) {} // a failed rotation is retried on the next check
    catch (ErrnoException) {} // ditto (the log vanished between the size and the read)
}

/// Cut the side file `path` (`.1` or `.head`) back to `limit` bytes when it
/// is over: its first (`head`) or last bytes, whole lines for the head.
private void capSide(string path, size_t limit, bool head)
{
    import std.file : exists, FileException;
    try
    {
        if (!exists(path)) return;
        ulong size;
        immutable fd = imported!"nano.safeio".openOwnRegularNoFollow(path, size);
        if (fd >= 0) imported!"nano.safeio".closeFd(fd);
        // A planted link or foreign file is replaced, never kept.
        if (fd >= 0 && size <= limit) return;
        const(ubyte)[] data;
        if (fd >= 0)
            data = head ? wholeLines(readRange(path, 0, limit + 1), limit)
                        : readRange(path, size - limit, limit);
        writeLogFile(path, data);
    }
    catch (FileException) {} // retried on the next check
    catch (ErrnoException) {} // ditto
}

unittest // each log file keeps under its own limit, independently of the others (issue #490)
{
    import std.file : tempDir, getSize, fwrite = write;
    import std.path : buildPath;
    import std.array : replicate;
    auto p = buildPath(privateTestDir, format("nano-bgproc-sidecap-%s.log", stdTimeNow));
    scope (exit) removeLogs(p);
    ownerOnlyFile(p);
    fwrite(p, "small\n"); // the main log is under its cap
    writeLogFile(p ~ ".1", cast(const(ubyte)[]) "y".replicate(5000));
    writeLogFile(p ~ ".head", cast(const(ubyte)[]) "line\n".replicate(1000));
    rotate(p, 1000);
    assert(getSize(p ~ ".1") <= 500, "the rotated half keeps its own limit");
    assert(getSize(p ~ ".head") <= rotateHeadBytes(1000), "the head keeps its own limit");
    assert(getSize(p) == 6, "a log under its cap is untouched");
}

/// Replace `path` with a new owner-only file holding `data`, dropping (never
/// following) a symlink or hard link planted there (issue #490).
private void writeLogFile(string path, const(ubyte)[] data)
{
    import std.file : FileException;
    if (imported!"nano.safeio".replaceOwnFileNoFollow(path, data) != 0)
        throw new FileException(path, "can't write the rotated log");
}

/// Create `path` empty if absent and make it 0600, so a log never holds
/// output while readable by other users.
private void ownerOnlyFile(string path)
{
    openLog(path).close();
}

/// Open the log at `path` for appending, owner-only, never following a
/// symlink nor writing to a planted hard link (`openLogAppendNoFollow`).
private File openLog(string path)
{
    import std.file : FileException;
    import nano.safeio : openLogAppendNoFollow, fileFromFd;
    immutable fd = openLogAppendNoFollow(path);
    if (fd < 0) throw new FileException(path, "can't open the log safely");
    return fileFromFd(fd, "a");
}

/// The argument that runs nano-coder as a log collector (`collectLogMain`).
enum collectLogArg = "__collect-log";

/// Asks a nano-coder binary which collector it runs: `nano-coder
/// __collect-log --protocol` prints `collectProtocol` and exits (issue #694).
enum collectProtocolArg = "--protocol";

/// The answer to `collectProtocolArg`. Raise the number when the collector's
/// arguments, lock or log files change, so a session never hands its log to
/// another version's collector that treats them differently.
enum collectProtocol = "nano-coder collect-log 1";

/// Longest a fallback binary may take to answer `collectProtocolArg`.
enum collectProtocolWait = 5.seconds;

/// Longest answer read from a fallback binary: one that prints this much is no
/// collector of ours, and is stopped rather than read on.
private enum collectProtocolMax = 256;

/// Whether `exe` is a nano-coder whose collector speaks `collectProtocol`.
/// An older one rejects the argument. `exe` is unverified, so it runs like any
/// command: in a tracked session of its own, which is killed whole (SIGKILL)
/// when it takes over `wait_`, prints `collectProtocolMax` bytes or exits.
bool speaksCollector(string exe, Duration wait_ = collectProtocolWait)
{
    import std.process : pipe;
    import std.stdio : StdioException;
    import std.string : strip;
    import nano.procreap : sweepSession, track, untrack;
    import nano.safeio : commandChildSetup, exitedUnreaped, readFd, setNonBlocking;
    try
    {
        // A pipe rather than a file, so its output never reaches the disk.
        auto p = pipe();
        Config cfg;
        cfg.preExecFunction = &commandChildSetup;
        auto pid = spawnProcess([exe, collectLogArg, collectProtocolArg], File("/dev/null", "r"), p.writeEnd,
            File("/dev/null", "w"), null, cfg);
        immutable sid = pid.processID;
        track(sid);
        p.writeEnd.close();
        setNonBlocking(p.readEnd.fileno);
        auto buf = new ubyte[collectProtocolMax];
        size_t got;
        void drain()
        {
            while (got < buf.length)
            {
                immutable n = readFd(p.readEnd.fileno, buf[got .. $]);
                if (n <= 0) return; // end of output, or nothing more yet
                got += n;
            }
        }
        immutable deadline = monoNow + wait_;
        bool exited;
        for (;;)
        {
            exited = exitedUnreaped(sid); // before the drain, which then reads all it printed
            drain();
            if (exited || got == buf.length || monoNow >= deadline) break;
            sleepFor(5.msecs);
        }
        // Swept while the leader is unreaped: its pid can't name another session yet.
        sweepSession(sid);
        untrack(sid);
        return wait(pid) == 0 && exited && got < buf.length && lossyUtf8(buf[0 .. got]).strip == collectProtocol;
    }
    catch (ProcessException) return false; // it can't be run: not a usable collector
    catch (StdioException) return false; // no pipe to read the answer from: ditto
    catch (ErrnoException) return false; // no /dev/null: ditto
}

/// The executable to run a log collector with: `exe` while it exists, else
/// the first of `fallbacks` that is executable and passes `speaksCollector`
/// (issue #694). Throws when an upgrade left none.
private string chooseCollector(string exe, const string[] fallbacks)
{
    import nano.safeio : isExecutableFile;
    if (isExecutableFile(exe)) return exe;
    foreach (f; fallbacks)
        if (isExecutableFile(f) && speaksCollector(f)) return f;
    throw new ToolError(format("process: can't start the log collector: nano-coder was upgraded under this session "
        ~ "(%s is gone, and no compatible nano-coder was found in its place); /relaunch to continue", exe));
}

/// Most bytes the collector reads before it checks the log's size: the log
/// stays within `cap` plus this.
enum collectChunk = 64 * 1024;

/// Longest `start` waits for an exited process's collector to drain.
enum collectorDrainWait = 500.msecs;

/// Whether a live collector still holds the log at `path` (issue #533): it
/// keeps an exclusive flock on `<path>.lock` until it has drained its input.
bool collecting(string path) nothrow
{
    import nano.safeio : tryLockFile, LockResult;
    return path.length && tryLockFile(path ~ ".lock", true) == LockResult.contended;
}

/// `rotate` the log at `path` unless a live collector owns it, holding its
/// lock meanwhile, so the session and the collector never rotate the same
/// log at once (a second rotation would overwrite `.1` with an empty tail).
void rotateUncollected(string path, size_t cap)
{
    if (!path.length) return;
    auto l = imported!"nano.safeio".lockExclusive(path ~ ".lock", false, true);
    if (l.held) rotate(path, cap);
}

/// Start a log collector for `logPath` (issue #533): `exe __collect-log
/// <log> <cap>`, detached in a session of its own, so it outlives this
/// nano-coder and no signal to our group or the process's reaches it.
/// Returns the write end of its input pipe, for the process's stdout and
/// stderr; the collector exits once every writer has closed it. The
/// collector inherits, as its stdout, an fd holding `<log>.lock`, so the
/// lock is held from before it starts until it has drained (`collecting`).
private File startCollector(string exe, string logPath, size_t cap)
{
    auto lock = imported!"nano.safeio".lockExclusive(logPath ~ ".lock", false, true);
    if (!lock.held) throw new ToolError("process: can't lock the log for its collector");
    immutable lfd = lock.dupHandle;
    if (lfd < 0) throw new ToolError("process: can't lock the log for its collector");
    auto lockOut = imported!"nano.safeio".fileFromFd(lfd, "w");
    import nano.safeio : pipeFds, fileFromFd, closeFd;
    int[2] fds;
    if (pipeFds(fds) != 0) throw new ToolError("process: can't make the log pipe");
    File rd;
    try rd = fileFromFd(fds[0], "rb"); // closes its own end when it fails
    catch (ErrnoException e)
    {
        closeFd(fds[1]);
        throw e;
    }
    auto wr = fileFromFd(fds[1], "wb");
    auto devnull = File("/dev/null", "w");
    scope (exit) lockOut.close();
    Config cc;
    cc.flags = Config.Flags.detached;
    // Not `commandChildSetup`: this is nano-coder itself, not a command.
    cc.preExecFunction = () nothrow @nogc { setsid(); return true; };
    try spawnProcess([exe, collectLogArg, logPath, cap.to!string], rd, lockOut, devnull, null, cc);
    catch (ProcessException e)
    {
        wr.close();
        throw new ToolError("process: can't start the log collector: " ~ e.msg);
    }
    rd.close();
    return wr;
}

/// Copy `inFd` to the log at `path` until end of input, rotating the log
/// (`rotate`) after every read, so it stays under `cap` (plus one
/// `collectChunk`) however long the process runs (issue #533). Opened like
/// every log, never through a planted link. The path is reopened for every
/// write, so a log replaced under it (whatever its size) gets the next
/// bytes, never an unlinked file. The caller owns `<path>.lock`, so this
/// is the log's only rotator.
void collectLog(int inFd, string path, size_t cap)
{
    import nano.safeio : readFd;
    openLog(path).close(); // an unopenable log fails before any input is read
    auto buf = new ubyte[collectChunk];
    for (;;)
    {
        immutable n = readFd(inFd, buf);
        if (n <= 0) break;
        try
        {
            auto f = openLog(path);
            f.rawWrite(buf[0 .. n]);
            f.close();
        }
        catch (ErrnoException) {} // disk full or the like: drop these bytes, keep draining
        catch (FileException) {} // the log can't be opened just now: ditto
        rotate(path, cap);
    }
}

/// The `nano-coder __collect-log <log> <cap>` entry: collect stdin into the
/// log. Returns the exit status.
int collectLogMain(string path, string cap)
{
    import std.conv : ConvException;
    size_t n;
    try n = cap.to!size_t;
    catch (ConvException) return 1; // a bad cap: nothing sensible to enforce
    try collectLog(0, path, n);
    catch (FileException) return 1; // an unopenable log: nothing to collect into
    catch (ErrnoException) return 1; // ditto
    return 0;
}

unittest // the collector keeps the log under its cap while copying a long output (issue #533)
{
    import std.file : getSize, exists, fwrite = write, remove;
    import std.path : buildPath;
    import std.array : replicate;
    import std.stdio : File;
    auto p = buildPath(privateTestDir, format("nano-bgproc-collect-%s.log", stdTimeNow));
    auto src = p ~ ".src";
    scope (exit) { removeLogs(p); if (exists(src)) remove(src); }
    fwrite(src, "startup line\n" ~ "x".replicate(700 * 1024) ~ "\nlast line\n");
    ownerOnlyFile(p);
    auto input = File(src, "rb");
    collectLog(input.fileno, p, 100 * 1024);
    assert(getSize(p) <= 100 * 1024 + collectChunk, "the log stays within its cap");
    assert(exists(p ~ ".1") && exists(p ~ ".head"), "the log rotated");
    assert(imported!"std.algorithm".canFind(readTail(p, 64), imported!"std.string".representation("last line")), "the newest output is kept");
}

unittest // a log a collector holds is rotated by it alone, and is not final yet (issue #533)
{
    import std.file : getSize, exists, fwrite = write;
    import std.path : buildPath;
    import std.array : replicate;
    auto p = buildPath(privateTestDir, format("nano-bgproc-collected-%s.log", stdTimeNow));
    scope (exit) removeLogs(p);
    ownerOnlyFile(p);
    fwrite(p, "x".replicate(5000));
    {
        auto held = imported!"nano.safeio".lockExclusive(p ~ ".lock", false, true);
        assert(held.held);
        assert(collecting(p), "a held lock means a live collector");
        rotateUncollected(p, 1000);
        assert(getSize(p) == 5000 && !exists(p ~ ".1"), "the session leaves a collected log alone");
    }
    assert(!collecting(p), "the collector drained");
    rotateUncollected(p, 1000);
    assert(getSize(p) == 0 && exists(p ~ ".1"), "an uncollected log is rotated by the session");
    removeLogs(p);
    assert(!exists(p ~ ".lock"), "its lock goes with the log");
}

unittest // a bad cap or log fails cleanly
{
    assert(collectLogMain("/nonexistent-dir/x.log", "100") == 1);
    assert(collectLogMain("/tmp/x.log", "lots") == 1);
}

unittest // a symlinked log directory is never followed, for writes or chmod (issue #490)
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, symlink, exists, readText, getAttributes, FileException, fwrite = write;
    import std.path : buildPath;
    import std.exception : assertThrown;
    auto root = buildPath(privateTestDir, format("nano-bgproc-dirswap-%s", stdTimeNow));
    auto outside = buildPath(root, "outside"), logs = buildPath(root, "logs");
    mkdirRecurse(outside);
    imported!"nano.safeio".chmodPath(root, octal!700);
    scope (exit) rmdirRecurse(root);
    imported!"nano.safeio".chmodPath(outside, octal!755);
    fwrite(buildPath(outside, "1.log"), "precious\n");
    imported!"nano.safeio".chmodPath(buildPath(outside, "1.log"), octal!644);
    symlink(outside, logs);
    assert(imported!"nano.safeio".makeLogDirNoFollow(logs) != 0, "a symlinked directory is refused");
    assert(imported!"nano.safeio".makeLogDirNoFollow(buildPath(logs, "sub")) != 0, "so is one below it");
    assert((getAttributes(outside) & octal!777) == octal!755, "its target is never chmodded");
    auto log = buildPath(logs, "1.log");
    assertThrown!FileException(openLog(log), "an open through it is refused");
    assertThrown!FileException(openLog(buildPath(logs, "2.log")), "a create through it is refused");
    assert(!exists(buildPath(outside, "2.log")));
    writeLogFile(buildPath(root, "real.log"), cast(const(ubyte)[]) "ok"); // the real directory still works
    assertThrown!FileException(writeLogFile(log, cast(const(ubyte)[]) "x"), "a replace through it is refused");
    assert(imported!"nano.safeio".truncateOwnRegularNoFollow(log) != 0);
    ulong size;
    assert(imported!"nano.safeio".openOwnRegularNoFollow(log, size) < 0);
    assert(readText(buildPath(outside, "1.log")) == "precious\n");
    assert(imported!"nano.safeio".makeLogDirNoFollow(buildPath(root, "new", "logs")) == 0);
    assert((getAttributes(buildPath(root, "new", "logs")) & octal!777) == octal!700);
}

unittest // a log open never follows a symlink or hard link swapped in (issue #490)
{
    import std.file : tempDir, readText, remove, symlink, fwrite = write, FileException, getAttributes;
    import std.path : buildPath;
    import std.process : execute;
    import std.exception : assertThrown;
    auto dir = buildPath(tempDir, format("nano-bgproc-swap-%s", stdTimeNow));
    imported!"std.file".mkdirRecurse(dir);
    imported!"nano.safeio".chmodPath(dir, octal!700);
    scope (exit) imported!"std.file".rmdirRecurse(dir);
    auto victim = buildPath(dir, "victim"), log = buildPath(dir, "1.log");
    fwrite(victim, "precious\n");
    imported!"nano.safeio".chmodPath(victim, octal!644);
    symlink(victim, log);
    assertThrown!FileException(openLog(log), "a symlink must be refused");
    remove(log);
    assert(execute(["ln", victim, log]).status == 0);
    assertThrown!FileException(openLog(log), "a hard link must be refused");
    assert(readText(victim) == "precious\n");
    assert((getAttributes(victim) & octal!777) == octal!644);
    remove(log);
    auto f = openLog(log);
    f.write("ok");
    f.close();
    assert(readText(log) == "ok" && (getAttributes(log) & octal!777) == octal!600);
}

unittest // logs and their rotated copy are owner-only
{
    import std.file : tempDir, getAttributes, remove, fwrite = write;
    import std.path : buildPath;
    auto p = buildPath(privateTestDir, format("nano-bgproc-perm-%s.log", stdTimeNow));
    scope (exit) removeLogs(p);
    ownerOnlyFile(p);
    assert((getAttributes(p) & octal!777) == octal!600);
    fwrite(p, new char[64]);
    rotate(p, 16);
    assert((getAttributes(p ~ ".1") & octal!777) == octal!600);
}

version (unittest)
/// A private (0700) directory for this run's log tests: log I/O refuses a
/// directory others may access (issue #503), like the shared temp directory.
private string privateTestDir()
{
    import std.path : buildPath, absolutePath;
    import std.process : thisProcessID;
    auto d = buildPath(imported!"std.file".tempDir, format("nano-bgproc-logs-%s", thisProcessID)).absolutePath;
    assert(imported!"nano.safeio".makeLogDirNoFollow(d) == 0, "can't make the test log directory");
    return d;
}

unittest // a log directory others may access is refused, and removal never follows a swapped directory (issue #503)
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, symlink, exists, fwrite = write, FileException;
    import std.path : buildPath;
    import std.exception : assertThrown;
    import std.conv : octal;
    auto root = buildPath(privateTestDir, format("open-%s", stdTimeNow));
    mkdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    imported!"nano.safeio".chmodPath(root, octal!755);
    auto log = buildPath(root, "1.log");
    fwrite(log, "x\n");
    assertThrown!FileException(openLog(log), "a group/other-accessible directory is refused");
    ulong size;
    assert(imported!"nano.safeio".openOwnRegularNoFollow(log, size) < 0);
    assert(readTail(log, 100).length == 0, "nothing is read from it");
    removeLogs(log);
    assert(exists(log), "nothing is removed from it");
    // A symlink in place of the directory: removal never follows it.
    imported!"nano.safeio".chmodPath(root, octal!700);
    auto link = buildPath(privateTestDir, format("link-%s", stdTimeNow));
    symlink(root, link);
    scope (exit) imported!"std.file".remove(link);
    removeLogs(buildPath(link, "1.log"));
    assert(exists(log), "a swapped-in directory symlink is never followed");
}

private void removeLogs(string path)
{
    // An empty base would name ".1" and ".head" in the working directory.
    if (!path.length) return;
    // Relative to the directory's fd, never through a planted symlink
    // (issue #503); a failure (already gone, or a directory that is not
    // ours) leaves nothing of ours to remove.
    foreach (p; [path, path ~ ".1", path ~ ".head", path ~ ".lock"])
        imported!"nano.safeio".unlinkLogNoFollow(p);
}

/// How long `listeningPorts` waits for `lsof` before reporting ports unknown,
/// so a stalled probe never blocks exit, `/restart` or `/resume`.
enum portProbeTimeout = 2.seconds;

/// The TCP ports process group `pgid` listens on, best effort (`lsof`), or
/// null when unknown (no `lsof`, a failure, or no answer within `timeout`).
string listeningPorts(int pgid, Duration timeout = portProbeTimeout)
{
    return probePorts(["lsof", "-a", "-g", pgid.to!string, "-iTCP", "-sTCP:LISTEN", "-P", "-n", "-Fn"], timeout);
}

/// Runs the port probe `argv` with a deadline read through `nano.clock`; on
/// timeout the probe is killed and the ports are unknown (null). Output goes
/// to a temporary file, not a pipe, so a large answer never blocks the probe
/// on a full pipe until the deadline.
package string probePorts(string[] argv, Duration timeout)
{
    import std.process : tryWait, Config;
    import std.utf : UTFException, validate;
    import std.array : appender;
    import std.typecons : Yes;
    import nano.safeio : killPid;
    import std.string : lineSplitter, lastIndexOf;
    import std.algorithm : canFind;
    import std.array : join;
    string[] ports;
    try
    {
        // An anonymous temp file: no name a sandboxed command could pre-plant
        // as a symlink for this unsandboxed parent to truncate.
        auto f = File.tmpfile();
        // Retained: spawnProcess would otherwise close the copy read back below.
        auto pid = spawnProcess(argv, File("/dev/null"), f, f, null, Config.retainStdout | Config.retainStderr);
        immutable deadline = monoNow() + timeout;
        for (;;)
        {
            auto w = tryWait(pid);
            if (w.terminated)
            {
                if (w.status != 0) return null;
                break;
            }
            if (monoNow() >= deadline)
            {
                killPid(pid.processID, 9); // a failure means it already exited
                wait(pid);
                return null;
            }
            sleepFor(10.msecs);
        }
        f.rewind();
        auto buf = appender!string;
        foreach (line; f.byLine(Yes.keepTerminator)) buf ~= line;
        auto text = buf[];
        validate(text);
        foreach (l; text.lineSplitter)
            if (l.length > 1 && l[0] == 'n')
            {
                auto c = l.lastIndexOf(':');
                if (c >= 0 && !ports.canFind(l[c + 1 .. $])) ports ~= l[c + 1 .. $].idup;
            }
    }
    catch (ProcessException) return null; // no lsof: ports unknown
    catch (FileException) return null; // no output file: ports unknown
    catch (ErrnoException) return null; // output file not creatable: ports unknown
    catch (UTFException) return null; // garbled output: ports unknown
    return ports.join(", ");
}

unittest // the log keeps under its byte cap, with the rotated half readable by tail
{
    import std.file : tempDir, exists, remove, fwrite = write, getSize;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.array : replicate;
    auto path = buildPath(privateTestDir, format("nano-bgproc-rot-%s.log", thisProcessID));
    scope (exit) removeLogs(path);
    fwrite(path, "S".replicate(250) ~ "a".replicate(650) ~ "b".replicate(200));
    rotate(path, 1000);
    assert(getSize(path) == 0 && getSize(path ~ ".1") == 500);
    rotate(path, 1000);
    assert(getSize(path ~ ".1") == 500);
    imported!"std.file".append(path, "c".replicate(10));
    assert(lossyUtf8(readTail(path, 5)) == "ccccc");
    import std.algorithm : startsWith, endsWith;
    assert(lossyUtf8(readTail(path, 20)).endsWith("c".replicate(10)));
}

unittest // issue #490: log readers never follow a planted symlink or hard link
{
    import std.file : tempDir, fwrite = write, remove, symlink, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.algorithm : canFind;
    import std.process : execute;
    auto secret = buildPath(tempDir, format("nano-bgproc-secret-%s", thisProcessID));
    auto path = buildPath(privateTestDir, format("nano-bgproc-link-%s.log", thisProcessID));
    fwrite(secret, "SECRET=hunter2\n");
    scope (exit) { removeLogs(path); if (exists(secret)) remove(secret); }
    foreach (hard; [false, true])
        foreach (suffix; ["", ".1", ".head"])
        {
            removeLogs(path);
            fwrite(path, "recent\n");
            if (suffix.length) fwrite(path ~ ".1", "older\n");
            if (suffix.length) fwrite(path ~ ".head", "start\n");
            if (exists(path ~ suffix)) remove(path ~ suffix);
            if (hard) assert(execute(["ln", secret, path ~ suffix]).status == 0);
            else symlink(secret, path ~ suffix);
            auto what = format("%s %s", hard ? "hard link" : "symlink", suffix.length ? suffix : "log");
            assert(!lossyUtf8(readTail(path, 4096)).canFind("hunter2"), "readTail through a " ~ what);
            assert(!safeTail(path, 4096).canFind("hunter2"), "safeTail through a " ~ what);
            assert(!readHead(path ~ suffix, 4096).canFind("hunter2"), "readHead through a " ~ what);
        }
}

unittest // issue #490: rotation never writes through a planted symlink or hard link
{
    import std.file : tempDir, fwrite = write, remove, symlink, exists, readText, getAttributes, isSymlink;
    import std.path : buildPath;
    import std.process : thisProcessID, execute;
    import std.array : replicate;
    auto victim = buildPath(tempDir, format("nano-bgproc-victim-%s", thisProcessID));
    auto path = buildPath(privateTestDir, format("nano-bgproc-rlink-%s.log", thisProcessID));
    scope (exit) { removeLogs(path); if (exists(victim)) remove(victim); }
    foreach (hard; [false, true])
        foreach (suffix; ["", ".1", ".head"])
        {
            removeLogs(path);
            fwrite(victim, "precious\n");
            imported!"nano.safeio".chmodPath(victim, octal!644);
            fwrite(path, "x".replicate(64));
            if (suffix.length)
            {
                if (hard) assert(execute(["ln", victim, path ~ suffix]).status == 0);
                else symlink(victim, path ~ suffix);
            }
            else
            {
                remove(path);
                if (hard) assert(execute(["ln", victim, path]).status == 0);
                else symlink(victim, path);
                fwrite(victim, "x".replicate(64));
            }
            rotate(path, 16);
            auto what = format("%s %s", hard ? "hard link" : "symlink", suffix.length ? suffix : "log");
            if (suffix.length)
            {
                assert(readText(victim) == "precious\n", "rotate wrote through a " ~ what);
                assert(suffix == ".head" || !isSymlink(path ~ suffix), "rotate kept a " ~ what);
            }
            else assert(readText(victim) == "x".replicate(64), "rotate truncated through a " ~ what);
            assert((getAttributes(victim) & octal!777) == octal!644, "rotate chmodded through a " ~ what);
        }
}

unittest // rotation keeps the startup output at the start of the log, across rotations
{
    import std.file : tempDir, fwrite = write, readText, append;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.array : replicate;
    import std.algorithm : startsWith, canFind;
    auto path = buildPath(privateTestDir, format("nano-bgproc-rothead-%s.log", thisProcessID));
    scope (exit) removeLogs(path);
    auto startup = "error: bind failed\n";
    fwrite(path, startup ~ "x".replicate(2000));
    rotate(path, 1000);
    assert(lossyUtf8(readTail(path, 600)).startsWith(startup ~ rotatedMarker), "the first rotation keeps the startup lines");
    append(path, "y".replicate(2000));
    rotate(path, 1000);
    append(path, "recent\n");
    auto t = lossyUtf8(readTail(path, 600));
    assert(t.startsWith(startup ~ rotatedMarker), "a later rotation keeps them too");
    import std.algorithm : endsWith;
    assert(t.endsWith("recent\n"), "the tail still ends with the newest output");
    assert(lossyUtf8(readTail(path, 10)) == "yyyrecent\n", "a small tail is recent output only");
    assert(imported!"std.file".getSize(path) < 1000, "the log still stays under its cap");
}

unittest // a credential crossing the kept startup boundary is dropped, not cut
{
    import std.file : tempDir, fwrite = write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.array : replicate;
    import std.algorithm : canFind;
    auto path = buildPath(privateTestDir, format("nano-bgproc-rotsecret-%s.log", thisProcessID));
    scope (exit) removeLogs(path);
    auto pad = "p".replicate(rotateHeadBytes(1000) - 10) ~ "\n";
    fwrite(path, pad ~ "TOKEN=abcdefghijklmnop\n" ~ "x".replicate(2000));
    rotate(path, 1000);
    auto t = lossyUtf8(readTail(path, 800));
    assert(!t.canFind("TOKEN=abc"), "no prefix of the split credential survives");
}

unittest // a recent cut inside a credential starts at a safe line, and the startup line survives
{
    import std.file : tempDir, fwrite = write, append;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.array : replicate;
    import std.algorithm : canFind, startsWith, endsWith;
    auto path = buildPath(privateTestDir, format("nano-bgproc-recentsecret-%s.log", thisProcessID));
    scope (exit) removeLogs(path);
    auto startup = "error: bind failed\n";
    fwrite(path, startup ~ "x".replicate(2000));
    rotate(path, 1000);
    auto secret = "TOKEN=abcdefghijklmnopqrstuvwx\n";
    auto after = "r".replicate(200) ~ "\nrecent\n";
    append(path, secret ~ after);
    auto head = startup ~ rotatedMarker;
    // Room for the head plus the secret line minus its first 10 bytes.
    auto bytes = head.length + secret.length - 10 + after.length;
    auto t = safeTail(path, bytes);
    assert(t.startsWith(head), "the startup line is kept whole");
    assert(!t.canFind("wx\n") || t.canFind("TOKEN="), "no keyless credential fragment");
    assert(!t.canFind("ghij"), "the cut credential line is dropped");
    assert(t.endsWith("recent\n"));
}

unittest // a rotated half that starts mid-line never leaks a keyless credential fragment (issue #490)
{
    import std.file : tempDir, fwrite = write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.algorithm : canFind, endsWith;
    auto path = buildPath(privateTestDir, format("nano-bgproc-cuthalf-%s.log", thisProcessID));
    scope (exit) removeLogs(path);
    // A `.1` cut inside a secret's value, as rotate/capSide leave it, and
    // an orphaned block-scalar line after it.
    fwrite(path ~ ".1", "ghijklmnopqrstuvwx\n  q8Zr2LmNpXwV7tY1\nok line\n");
    fwrite(path, "recent\n");
    auto t = safeTail(path, 4096);
    assert(!t.canFind("ghij"), "the cut first line of the rotated half is dropped");
    assert(!t.canFind("q8Zr"), "an orphaned indented value is dropped");
    assert(t.canFind("ok line\n") && t.endsWith("recent\n"));
}

unittest // the registry's command text is bounded in bytes, evicting the oldest finished entries
{
    import std.array : replicate;
    ProcessTable t;
    auto big = "x".replicate(maxMetaBytes / 4);
    foreach (i; 0 .. 8)
    {
        BgProcess b;
        b.id = ++t.lastId;
        b.command = big;
        b.state = ProcState.exited;
        if (t.makeRoom(metaBytes(b))) t.items ~= b;
        assert(t.totalMetaBytes <= maxMetaBytes);
    }
    assert(t.items.length < 8 && t.items[$ - 1].id == 8, "the oldest finished entries went");
    // Running entries are never evicted: a start that won't fit is refused.
    foreach (ref p; t.items) p.state = ProcState.running;
    assert(!t.makeRoom(maxMetaBytes / 2));
    assert(t.items.length && t.items[0].id != 1);
}

unittest // a command over the byte cap is refused before anything starts
{
    import std.array : replicate;
    import std.exception : assertThrown;
    ProcessTable t;
    assertThrown!ToolError(t.start("x".replicate(maxMetaBytes + 1), "", "", false));
    assert(!t.items.length);
}

unittest // a saved entry whose pid is alive with another start time is not adopted (a reused pid)
{
    import std.process : thisProcessID;
    import nano.safeio : processStartTime;
    auto me = thisProcessID;
    JSONValue saved = parseJSON(format(`{"last_id":3,"items":[
        {"id":1,"pid":%s,"start_time":%s,"state":"running","command":"x"},
        {"id":2,"pid":%s,"start_time":%s,"state":"running","command":"y"},
        {"id":3,"pid":%s,"start_time":0,"state":"stopped","command":"z","exit_code":0}]}`,
        me, processStartTime(me) + 12345, me, processStartTime(me), me));
    ProcessTable t;
    auto alive = t.adopt(saved);
    assert(t.lastId == 3 && t.items.length == 3);
    assert(t.items[0].state == ProcState.exited, "a reused pid must not be adopted");
    assert(t.items[1].state == ProcState.running && t.items[1].adopted);
    assert(alive.length == 1);
    // Stopping the reused-pid entry never signals it: it is already exited.
    assert(t.stop(1, "TERM", "agent").canFindText("already exited"));
    // Don't stop entry 2 (it is this test process): forget it.
    t.items[1].state = ProcState.exited;
    imported!"nano.procreap".untrack(me);
    imported!"nano.procreap".untrackAdopted(me);
    // The round trip keeps every field the resume needs.
    auto back = parseJSON(t.toJSON.toString);
    assert(back["items"].arrayNoRef.length == 3 && back["items"][0]["pgid"].integer == me);
}

unittest // a restore never drops a running entry, even over the caps
{
    import std.array : replicate;
    import std.process : thisProcessID;
    import nano.safeio : processStartTime;
    auto me = thisProcessID;
    auto big = "x".replicate(maxMetaBytes);
    auto saved = parseJSON(format(`{"items":[{"id":1,"pid":1,"start_time":0,"state":"exited","command":"%s"},
        {"id":2,"pid":%s,"start_time":%s,"state":"running","command":"%s","name":"%s"}]}`,
        big, me, processStartTime(me), big, big));
    ProcessTable t;
    auto alive = t.adopt(saved);
    assert(alive.length == 1 && t.items.length == 1, "the finished entry makes room");
    assert(t.items[0].state == ProcState.running && t.items[0].command.length == restoredFieldBytes);
    assert(t.items[0].name.length == restoredFieldBytes);
    // Don't stop this test process: forget it.
    t.items[0].state = ProcState.exited;
    imported!"nano.procreap".untrack(me);
    imported!"nano.procreap".untrackAdopted(me);
}

unittest // a restored keep is dropped where keep isn't honoured; reads stay within their byte bound
{
    import std.process : thisProcessID;
    import nano.safeio : processStartTime;
    auto me = thisProcessID;
    auto saved = parseJSON(format(`{"items":[{"id":1,"pid":%s,"start_time":%s,"state":"running","keep":true}]}`,
        me, processStartTime(me)));
    ProcessTable headless;
    // Never leave this test process in the fatal-exit kill table.
    scope (exit) imported!"nano.procreap".untrackAdopted(me);
    headless.adopt(saved);
    assert(!headless.items[0].keep, "a headless session must not honour a restored keep");
    ProcessTable interactive;
    interactive.allowKeep = true;
    interactive.adopt(saved);
    assert(interactive.items[0].keep);
    // An adopted entry is never in the signal-time reaper (its pid isn't reserved).
    import std.algorithm : canFind;
    assert(!imported!"nano.procreap".live().canFind(me));
    // The headless (non-keep) entry is in the start-time-checked adopted table.
    assert(imported!"nano.procreap".liveAdopted().canFind(me));

    import std.file : tempDir, fwrite = write;
    import std.path : buildPath;
    import std.array : replicate;
    auto path = buildPath(privateTestDir, format("nano-bgproc-range-%s.log", me));
    scope (exit) removeLogs(path);
    fwrite(path, "x".replicate(1000));
    assert(readRange(path, 10, 5).length == 5);
    assert(readRange(path, 998, 5).length == 2);
}

private bool canFindText(string hay, string needle) pure
{
    import std.algorithm : canFind;
    return hay.canFind(needle);
}

unittest // argument validation
{
    import std.exception : collectExceptionMsg;
    import std.algorithm : canFind;
    ProcessTable t;
    assert(collectExceptionMsg(t.execute(parseJSON(`{}`), ".")).canFind(`"action"`));
    assert(collectExceptionMsg(t.execute(parseJSON(`{"action":"fly"}`), ".")).canFind("unknown action"));
    assert(collectExceptionMsg(t.execute(parseJSON(`{"action":"stop","id":4}`), ".")).canFind("no process 4"));
    assert(collectExceptionMsg(t.execute(parseJSON(`{"action":"tail"}`), ".")).canFind(`"id"`));
    assert(t.execute(parseJSON(`{"action":"list"}`), ".") == "No background processes.");
    assert(t.lastFields["action"].str == "list");
    collectExceptionMsg(t.execute(parseJSON(`{"action":"sk-secret"}`), "."));
    assert(t.lastFields["action"].str == "invalid");
    t.stripEnv = ["A_SECRET"];
    t.allowKeep = true;
    auto f = t.freshSession();
    assert(f.stripEnv == ["A_SECRET"] && f.allowKeep && f.items.length == 0);
    auto d = definition(false);
    assert(("keep" in d.parameters["properties"]) is null);
    assert(("keep" in definition(true).parameters["properties"]) !is null);
}

unittest // a long command is cut on a code-point boundary
{
    import std.utf : validate;
    auto s = oneLine("a" ~ "é".replicateStr(60));
    validate(s);
    assert(s.length <= 80 + "…".length);
}

private string replicateStr(string s, size_t n) pure
{
    import std.array : replicate;
    return s.replicate(n);
}

unittest // an exited former child adopted on resume is reaped, not reported running
{
    import std.process : spawnProcess, Config;
    import nano.safeio : processStartTime, exitedUnreaped;
    auto pid = spawnProcess(["true"]);
    immutable p = pid.processID;
    immutable st = processStartTime(p);
    while (!exitedUnreaped(p)) {}
    BgProcess b;
    b.pid = p;
    b.startTime = st;
    b.adopted = true;
    assert(!ProcessTable.sameProcess(b), "a zombie former child must not pass for running");
}

version (linux) unittest // an adopted zombie that can't be reaped here is not reported running
{
    import std.process : spawnProcess, wait;
    import nano.safeio : processStartTime, exitedUnreaped, processIsZombie;
    auto pid = spawnProcess(["true"]);
    scope (exit) wait(pid);
    immutable p = pid.processID;
    immutable st = processStartTime(p);
    while (!exitedUnreaped(p)) {}
    assert(processIsZombie(p));
    BgProcess b;
    b.pid = p;
    b.startTime = st;
    b.adopted = false; // as for a non-child: no reaping, only the zombie check
    assert(ProcessTable.sameProcess(b), "a non-adopted entry relies on its owner's reaping");
    // memberLive is checked directly: an adopted sameProcess would reap our
    // own child first, while a real adopted non-child reaches the zombie check.
    assert(!memberLive(Member(p, st)), "a zombie member must not count as live");
}

version (linux)
{
    /// Test fixture: prints `$$ $!` and execs `sleep`, whose background
    /// child exits only after that exec, so it stays an unreaped zombie.
    private enum zombieFixture = `p=$$; sh -c 'while [ "$(cat /proc/'$p'/comm)" != sleep ]; do :; done' & echo $$ $!; exec sleep 5`;

    /// Test helper: waits up to 5 s for `pid` to be a zombie, so a broken
    /// fixture fails the test instead of hanging it.
    private bool awaitZombie(int pid)
    {
        import core.time : seconds;
        import nano.clock : monoNow, since;
        import nano.safeio : processIsZombie;
        immutable start = monoNow;
        while (since(start) < 5.seconds)
            if (processIsZombie(pid)) return true;
        return false;
    }
}

version (linux) unittest // an adopted foreign zombie (a grandchild its parent won't reap) is not running
{
    import core.sys.posix.signal : SIGKILL;
    import std.process : pipeProcess, Redirect, wait;
    import nano.safeio : killPid;
    import std.conv : to;
    import std.string : strip;
    import nano.safeio : processStartTime, processIsZombie;
    // `sleep` inherits the backgrounded `true` and never reaps it.
    // The child exits only once its parent has exec'd `sleep`, so `sh`
    // can't reap it first.
    auto pp = pipeProcess(["sh", "-c", zombieFixture], Redirect.stdout);
    scope (exit) { killPid(pp.pid.processID, SIGKILL); wait(pp.pid); }
    import std.array : split;
    immutable z = pp.stdout.readln.strip.split[1].to!int;
    assert(awaitZombie(z), "the fixture child must become a zombie");
    BgProcess b;
    b.pid = z;
    b.startTime = processStartTime(z);
    b.adopted = true;
    assert(ProcessTable.sameIdentity(b), "a zombie keeps its identity for member discovery");
    assert(!ProcessTable.sameProcess(b), "an adopted foreign zombie must not pass for running");
}

version (linux) unittest // fresh session enumeration skips zombie members
{
    import core.sys.posix.signal : SIGKILL;
    import std.process : pipeProcess, Redirect, wait;
    import nano.safeio : killPid;
    import std.conv : to;
    import std.string : strip;
    import nano.safeio : processIsZombie;
    auto pp = pipeProcess(["setsid", "sh", "-c", zombieFixture], Redirect.stdout);
    scope (exit) { killPid(pp.pid.processID, SIGKILL); wait(pp.pid); }
    import std.array : split;
    auto f = pp.stdout.readln.strip.split;
    immutable sid = f[0].to!int, z = f[1].to!int;
    assert(awaitZombie(z), "the fixture child must become a zombie");
    foreach (m; noteMembers(null, sid)) assert(m.pid != z, "a zombie member must not be noted");
}

unittest // an exited adopted process that is not our child is not reported running
{
    import std.process : pipeProcess, Redirect, wait;
    import nano.safeio : killPid;
    import std.string : strip;
    import nano.safeio : processStartTime, processIsZombie;
    // The background sleep's parent execs into a sleep that never reaps it:
    // once it exits it stays a zombie no wait of ours can collect. The
    // background subshell exits only once its parent has become that sleep,
    // so the shell can never reap it first.
    auto sh = pipeProcess(["sh", "-c",
        "p=$$; (until ps -o comm= -p $p | grep -q sleep; do sleep 0.01; done) & echo $!; exec sleep 5"],
        Redirect.stdout);
    scope (exit) { killPid(sh.pid.processID, 9); wait(sh.pid); }
    immutable g = sh.stdout.readln.strip.to!int;
    BgProcess b;
    b.pid = g;
    b.startTime = processStartTime(g);
    b.adopted = true;
    assert(b.startTime != 0);
    immutable deadline = monoNow + 3.seconds;
    while (!processIsZombie(g))
    {
        assert(monoNow < deadline, "the grandchild never exited");
        sleepFor(5.msecs);
    }
    assert(!ProcessTable.sameProcess(b), "a foreign zombie must not pass for running");
    assert(!memberLive(Member(g, b.startTime)), "nor keep its session's entry running");
}

unittest // a whole log is never cut as a tail; a cut head or tail stops at a safe line boundary
{
    import std.file : tempDir, fwrite = write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.algorithm : canFind;
    auto path = buildPath(privateTestDir, format("nano-bgproc-cut-%s.log", thisProcessID));
    scope (exit) removeLogs(path);
    ProcessTable t;
    BgProcess b;
    b.id = 1;
    b.logPath = path;
    b.state = ProcState.exited;
    t.items ~= b;
    fwrite(path, "ready\n");
    assert(t.tail(1, 6).canFind("\nready\n"), "a complete log must be shown whole");
    fwrite(path, "x\nready\n");
    assert(t.tail(1, 6).canFind("\nready\n"), "a tail starting on a line must keep it");
    fwrite(path, "TOKEN=abcdefgh\nok\n");
    assert(!t.tail(1, 10).canFind("efgh"), "a keyless cut value must be dropped");
    assert(readHead(path, 100) == "TOKEN=abcdefgh\nok\n");
    assert(readHead(path, 15) == "TOKEN=abcdefgh\n");
    assert(!readHead(path, 10).canFind("TOKEN=abcd"), "a head cut inside a value must drop it");
}

unittest // identity is checked before reaping: a reused pid's other child keeps its status
{
    import std.process : spawnProcess, wait;
    import nano.safeio : processStartTime, exitedUnreaped;
    auto pid = spawnProcess(["true"]);
    immutable p = pid.processID;
    immutable st = processStartTime(p);
    while (!exitedUnreaped(p)) {}
    BgProcess b;
    b.pid = p;
    b.startTime = st + 1; // another process's identity at this pid
    b.adopted = true;
    assert(!ProcessTable.sameProcess(b));
    assert(wait(pid) == 0, "the owner must still be able to reap its child");
}

unittest // the whole command is masked before the display cut, so a secret across byte 80 can't leak a prefix
{
    import std.algorithm : canFind;
    import std.array : replace;
    import nano.option : some;
    ProcessTable t;
    BgProcess p;
    p.id = 1;
    p.state = ProcState.exited;
    immutable secret = "S3CRETVALUE".replicateStr(4);
    p.command = "x".replicateStr(70) ~ " " ~ secret;
    t.maskCommand = some!(string delegate(string) @safe)((string c) => c.replace(secret, "[masked]"));
    auto l = t.line(p);
    assert(l.canFind("[masked]"));
    assert(!l.canFind("S3CRET"));
}

unittest // a label is masked too, in the listing and in a kept-process note
{
    import std.algorithm : canFind;
    import std.array : replace;
    import nano.option : some;
    ProcessTable t;
    BgProcess p;
    p.id = 1;
    p.state = ProcState.exited;
    p.name = "api TOKEN=S3CRETLABEL";
    p.command = "true";
    t.maskCommand = some!(string delegate(string) @safe)((string c) => c.replace("S3CRETLABEL", "[masked]"));
    auto l = t.line(p);
    assert(l.canFind("[masked]") && !l.canFind("S3CRET"));
    assert(t.labelText(p, " (", ")") == " (api TOKEN=[masked])");
}

unittest // the saved registry masks command and label: the session log writer doesn't
{
    import std.algorithm : canFind;
    import std.array : replace;
    import nano.option : some;
    ProcessTable t;
    t.maskCommand = some!(string delegate(string) @safe)((string s) => s.replace("s3cret", "***"));
    BgProcess b;
    b.id = 1;
    b.pid = 2;
    b.name = "srv s3cret";
    b.command = "run --token s3cret";
    b.state = ProcState.exited;
    t.items ~= b;
    auto j = t.toJSON.toString;
    assert(!j.canFind("s3cret"), j);
    assert(t.items[0].command.canFind("s3cret"), "the entry itself is unchanged");
}

version (linux) unittest // an already-exited adopted leader with a live session child stays tracked
{ // setsid(1) is util-linux; macOS has no such binary.
    import std.conv : text;
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : processStartTime, exitedUnreaped, killPid;
    // setsid in a non-leader child execs sh in place, so sh's pid is the session.
    auto pid = spawnProcess(["setsid", "sh", "-c", "sleep 5 & exit 0"]);
    immutable leader = pid.processID;
    immutable st = processStartTime(leader);
    immutable deadline = monoNow + 900.msecs;
    while (!exitedUnreaped(leader))
    {
        assert(monoNow < deadline, "the setsid leader never exited");
        sleepFor(1.msecs);
    }
    ProcessTable t;
    auto saved = parseJSON(text(`{"last_id":1,"items":[{"id":1,"pid":`, leader, `,"start_time":`, st,
        `,"state":"running","command":"x"}]}`));
    t.adopt(saved);
    auto members = t.items[0].members.dup;
    foreach (m; members) killPid(m.pid, SIGKILL);
    assert(members.length == 1, "the live sleeper must be noted before the leader is reaped");
    assert(t.items[0].state == ProcState.running, "a leader with live members must stay tracked");
}

unittest // saved members survive a round trip, and only still-live ones are restored
{
    import std.process : thisProcessID;
    import nano.safeio : processStartTime;
    ProcessTable t;
    BgProcess b;
    b.id = 1;
    b.pid = 2;
    b.state = ProcState.exited;
    immutable self = thisProcessID;
    b.members = [Member(self, processStartTime(self)), Member(self, 1)];
    t.items ~= b;
    auto j = t.toJSON;
    auto saved = savedMembers(j["items"].arrayNoRef[0]);
    assert(saved.length == 2, "members must be saved");
    auto live = liveMembers(saved);
    assert(live.length == 1 && live[0].startTime == processStartTime(self), "a stale start time must be dropped");
}

unittest // finishing an adopted entry leaves a tracked slot with its (reused) pid alone
{
    import std.algorithm : canFind;
    import nano.procreap : track, untrack, live;
    enum fake = 434343;
    assert(track(fake));
    scope (exit) untrack(fake);
    BgProcess p;
    p.pid = fake;
    p.adopted = true;
    ProcessTable.finish(p, ProcState.exited, unknownExit, null);
    assert(live().canFind(fake));
}
