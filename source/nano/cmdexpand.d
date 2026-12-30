/// Command normalization and loop classification for permission checks
/// (port of the "command normalization" half of src/permissions.rs).
///
/// `expandAll` turns parsed simple commands into the commands that actually
/// run: wrappers (`sudo`, `env`, `timeout`, `xargs`, ...) are stripped and
/// nested scripts (`bash -c`, `eval`, `ssh host CMD`, `find -exec`,
/// here-documents fed to a shell) are parsed and inspected. Shell loop
/// commands are checked like top-level ones. Anything that cannot be inspected throws `Blocked`
/// (Rust: `Err(String)`), with the same wording as the Rust implementation.
module nano.cmdexpand;

@safe:

import std.conv : to;

import nano.arith : toLong;

import std.algorithm : canFind, any, all, startsWith, endsWith, map, filter;
import std.array : join, split, array;
import std.format : format;
import std.regex : regex, matchFirst, ctRegex;
import std.string : indexOf, lastIndexOf, stripLeft;
import nano.shell;
import nano.result : orThrow, toOption, unwrap;

/// A reason a command is blocked or cannot be inspected, with the concrete
/// rewrite that gets the agent unstuck (issue #426). There is deliberately no
/// constructor without a hint: a new rule cannot ship a bare message. `msg`
/// is `reason. hint`, so callers that only read `msg` still show both.
class Blocked : Exception
{
    /// What is wrong, naming the offending fragment.
    string reason;
    /// How to proceed: the specific rewrite for this rule. Never empty.
    string hint;

    this(string reason, string hint) pure
    in (hint.length, "every block reason needs a rewrite hint")
    {
        super(reason ~ ". " ~ hint);
        this.reason = reason;
        this.hint = hint;
    }
}

/// The rewrite for a loop the guard cannot verify.
enum string loopHint = "Write the loop out as explicit commands, one per item, chained with `;` "
    ~ "(the guard checks each one)";

/// The rewrite for a command that is too complex or malformed to inspect.
enum string simplifyHint = "Split it into simpler commands with literal arguments, one per call";

/// The rewrite for a command with a quote that is never closed.
enum string quoteHint = "Close or escape the quote at that position (inside single quotes write an apostrophe as "
    ~ "`'\\''`), or pass the text in a here-document with a quoted delimiter (`<<'EOF'`)";

/// The rewrite for a command that failed to parse with `error`.
string parseHint(string error) pure { return isQuoteError(error) ? quoteHint : simplifyHint; }

/// The rewrite for a command a configured deny rule matches.
enum string denyHint = "A deny rule in the permissions config forbids it; don't rephrase the command to slip past "
    ~ "the rule";

/// The rewrite for a destructive command: there is none.
enum string destructiveHint = "There is no safe rewrite: nano-coder never runs this on its own";

/// The rewrite for a value computed at run time. `fragment` is the
/// offending text: a command substitution gets "run it first", a variable
/// gets "use the literal value".
string computedHint(string fragment) pure
{
    auto sub = firstSubstitution(fragment);
    // A command that doesn't parse was cut short (a case-pattern `)`):
    // don't ask the model to run it.
    // Inside `${x:-$(y)}` the command runs only sometimes, and after a `#`
    // it may be a comment that never runs: give no run-first advice at all.
    if (fragment.canFind("${") || mayHaveComment(fragment))
        return format("Use the literal value instead of `%s`", fragment);
    if (sub.length && sub != "..." && wholeCommand(sub))
        return format("Run `%s` first in its own call, then pass the literal value", sub);
    if (fragment.canFind("$(") || fragment.canFind('`'))
        return format("Run the command inside `%s` first in its own call, then pass the literal value", fragment);
    return format("Use the literal value instead of `%s`", fragment);
}

/// The rewrite for `$VAR` (or another expansion) in command position.
string programHint(string word) pure
{
    if (word.canFind("$(") || word.canFind('`')) return computedHint(word);
    return format("Use the literal path of the program instead of `%s`", word);
}

/// The rewrite for a redirect whose target is computed or relative.
string redirectHint(string target) pure
{
    return format("Redirect to an absolute literal path under the workspace or the temp dir instead of `%s`, "
        ~ "or turn the OS write sandbox on", target);
}

/// The commands inside the top-level `$(...)` and backtick substitutions
/// of `text`, in order. Quoting and escapes are honoured: a `$(` inside
/// single quotes is literal text, and a `)` quoted inside the substitution
/// does not close it. Stops at the first unterminated substitution.
string[] substitutions(string text) pure
{
    string[] found;
    bool dq;
    size_t i;
    while (i < text.length)
    {
        auto c = text[i];
        if (c == '\\') { i += 2; continue; }
        if (c == '\'' && !dq)
        {
            auto end = text[i + 1 .. $].indexOf('\'');
            if (end < 0) break;
            i += end + 2;
            continue;
        }
        if (c == '"') { dq = !dq; ++i; continue; }
        if (c == '`')
        {
            auto end = backtickEnd(text, i);
            if (end == 0) break;
            found ~= decodeBacktick(text[i + 1 .. end]);
            i = end + 1;
            continue;
        }
        if (c == '$' && i + 1 < text.length && text[i + 1] == '(')
        {
            auto arith = i + 2 < text.length && text[i + 2] == '('; // `$((`: arithmetic, not a command
            auto end = parenEnd(text, i + 1);
            if (end == 0) break;
            if (!arith) found ~= text[i + 2 .. end];
            i = end + 1;
            continue;
        }
        ++i;
    }
    return found;
}

/// The command a backtick body runs: inside backticks the shell drops a
/// backslash before `$`, a backtick or a backslash (as `Parser.backtick`).
private string decodeBacktick(string body) pure
{
    string o;
    for (size_t i; i < body.length; ++i)
    {
        if (body[i] == '\\' && i + 1 < body.length && (body[i + 1] == '$' || body[i + 1] == '`' || body[i + 1] == '\\'))
            ++i;
        o ~= body[i];
    }
    return o;
}

/// Whether `text`, recovered from a substitution, is surely a whole command
/// rather than one cut short by a `)` the scanner doesn't understand (a
/// case pattern, or one inside a comment). Fails closed: any `case`/`esac`
/// word or any `#` that may start a comment makes it unverifiable, since
/// telling keywords and comments from argument text needs full parsing.
private bool wholeCommand(string text) pure
{
    if (!parse(text).isOk || mayHaveComment(text)) return false;
    static bool isWord(dchar c) pure { return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'); }
    size_t keyword(string kw)
    {
        size_t n;
        for (size_t i; i + kw.length <= text.length; ++i)
            if (text[i .. i + kw.length] == kw && (i == 0 || !isWord(text[i - 1]))
                && (i + kw.length == text.length || !isWord(text[i + kw.length])))
                ++n;
        return n;
    }
    return keyword("case") == 0 && keyword("esac") == 0;
}

/// Whether `text` has a `#` where it may start a comment (at the start or
/// after a blank or any shell metacharacter, redirects included). Quotes are ignored on purpose: telling a
/// quoted `#` from a comment needs full parsing, so callers fail closed.
private bool mayHaveComment(string text) pure
{
    foreach (i, c; text)
        if (c == '#' && (i == 0 || " \t\n;&|()<>".canFind(text[i - 1]))) return true;
    return false;
}

/// Index of the backtick closing the one at `open`, or 0 when unterminated.
private size_t backtickEnd(string text, size_t open) pure
{
    for (size_t j = open + 1; j < text.length; ++j)
    {
        if (text[j] == '\\') { ++j; continue; }
        if (text[j] == '`') return j;
    }
    return 0;
}

/// Index of the `)` closing the `(` at `open`, skipping quoted text,
/// escapes and nested substitutions; 0 when unterminated.
private size_t parenEnd(string text, size_t open) pure
{
    size_t depth;
    bool dq;
    for (size_t j = open; j < text.length; ++j)
    {
        auto c = text[j];
        if (c == '\\') { ++j; continue; }
        if (c == '\'' && !dq)
        {
            auto end = text[j + 1 .. $].indexOf('\'');
            if (end < 0) return 0;
            j += end + 1;
            continue;
        }
        if (c == '"') { dq = !dq; continue; }
        if (c == '`')
        {
            auto end = backtickEnd(text, j);
            if (end == 0) return 0;
            j = end;
            continue;
        }
        if (c == '$' && j + 1 < text.length && text[j + 1] == '(')
        {
            auto end = parenEnd(text, j + 1);
            if (end == 0) return 0;
            j = end;
            continue;
        }
        if (dq) continue;
        if (c == '(') ++depth;
        else if (c == ')' && --depth == 0) return j;
    }
    return 0;
}

/// The command inside the first `$(...)` or backtick substitution in
/// `text`, or null when there is none (or it is unterminated).
string firstSubstitution(string text) pure
{
    auto all = substitutions(text);
    return all.length ? all[0] : null;
}

/// The command inside the only `$(...)` or backtick substitution in `text`,
/// or null when there is none or more than one: with several, a hint can't
/// tell which one the block is about, so it must not name one. Fails
/// closed: it also gives null when any other substitution marker appears
/// in the raw text (nested, or inside single quotes where a nested shell
/// would still run it), or when the recovered command doesn't parse (a
/// case-pattern `)` ends the scan early): naming a command that isn't the
/// cause, or isn't valid shell, would mislead.
string onlySubstitution(string text) pure
{
    // `$'...'` (ANSI-C quoting, where `\'` does not end the string) and
    // here-documents (whose quoted bodies are literal) need full parsing to
    // map a `$(` to a real substitution: fail closed rather than guess.
    // A `${...}` expansion may run a nested substitution conditionally
    // (`${x:-$(y)}`), and a comment hides any `$(` after it: fail closed.
    if (text.canFind("$'") || text.canFind("<<") || text.canFind("${") || mayHaveComment(text)) return null;
    auto all = substitutions(text);
    if (all.length != 1) return null;
    size_t dollar, tick;
    foreach (i, c; text)
    {
        if (c == '`') ++tick;
        else if (c == '$' && i + 1 < text.length && text[i + 1] == '('
            && !(i + 2 < text.length && text[i + 2] == '(')) ++dollar;
    }
    if (!((dollar == 1 && tick == 0) || (dollar == 0 && tick == 2))) return null;
    if (!wholeCommand(all[0])) return null;
    return all[0];
}

/// A block for a loop the guard cannot verify.
Blocked loopBlocked(string reason) pure
{
    return new Blocked(reason, loopHint);
}

unittest
{
    assert(firstSubstitution("x $(cat payload) y") == "cat payload");
    assert(firstSubstitution("a `id -u` b") == "id -u");
    assert(firstSubstitution("$(echo $(pwd))") == "echo $(pwd)");
    assert(firstSubstitution("$((1+2))") is null);
    assert(firstSubstitution("$HOME") is null);
    assert(onlySubstitution("x $(cat payload) y") == "cat payload");
    assert(onlySubstitution("echo $(date); bash -c \"$(cat p)\"") is null);
    assert(firstSubstitution(`bash -c "$(printf 'echo )')"`) == "printf 'echo )'");
    assert(firstSubstitution(`x "it's $(id -u)"`) == "id -u");
    assert(firstSubstitution(`$(echo "$(pwd))")`) == `echo "$(pwd))"`);
    assert(onlySubstitution(`cat payload; bash -c "$(cat payload)"`) == "cat payload");
    assert(onlySubstitution("$((1+2)) $(cat p)") == "cat p");
    assert(firstSubstitution("$(unterminated") is null);
    assert(onlySubstitution("$(echo $(pwd))") is null);
    assert(onlySubstitution(`echo $(bash -c "$(cat payload)")`) is null);
    assert(onlySubstitution(`echo $(date); bash -c 'bash -c "$(cat payload)"'`) is null);
    assert(onlySubstitution(`bash -c "$(case x in x) printf 'echo hi';; esac)"`) is null);
    assert(onlySubstitution(`bash -c "$(case esac in *) printf 'echo hi';; esac)"`) is null);
    assert(onlySubstitution("bash -c \"$(printf 'echo one' # )\nprintf 'echo two')\"") is null);
    assert(onlySubstitution("bash -c `printf 'echo \\$HOME'`") == "printf 'echo $HOME'");
    assert(onlySubstitution(`bash -c "$(printf 'a#b')"`) == "printf 'a#b'");
    assert(onlySubstitution(`echo $'it\\'s $(id)'; bash -c "$(cat p)"`) is null);
    assert(onlySubstitution("bash <<'EOF'\necho $(id)\nEOF") is null);
    assert(onlySubstitution("bash -c \"$(cat p)\" <<EOF\nx\nEOF") is null);
    // Issue #429: hard shell forms give the right hint or none, never a wrong one.
    // Concatenated quotes: quoting is tracked across the joined parts.
    assert(onlySubstitution(`bash -c 'a'"$(cat p)"`) == "cat p");
    assert(onlySubstitution(`bash -c "a"'b'"$(cat p)"'c'`) == "cat p");
    assert(onlySubstitution(`bash -c 'a'"b'"'$(id)'`) is null);
    assert(onlySubstitution(`bash -c "a"'$(id)'"$(cat p)"`) is null);
    assert(onlySubstitution(`bash -c 'it'"'"'s $(id)'`) is null);
    // Comments: a substitution after `#` never runs, so naming it would mislead.
    assert(onlySubstitution(`bash -c x # $(cat p)`) is null);
    assert(onlySubstitution("bash -c \"$(cat p)\" # note") is null);
    assert(onlySubstitution("#$(cat p)") is null);
    // Parameter expansions: `${x:-$(y)}` runs `y` only sometimes; no hint.
    assert(onlySubstitution(`bash -c "${x:-$(cat p)}"`) is null);
    assert(onlySubstitution(`bash -c "${x#$(cat p)}"`) is null);
    assert(onlySubstitution(`bash -c "$(cat p)" ${y}`) is null);
    assert(computedHint(`$(case x in x)`) == "Run the command inside `$(case x in x)` first in its own call, then pass the literal value");
    // Never run-first advice for a conditional or possibly commented-out command.
    assert(computedHint(`${x:-$(id)}`) == "Use the literal value instead of `${x:-$(id)}`");
    assert(computedHint("echo # $(printf COMMENTED) $(printf LIVE)").startsWith("Use the literal value"));
    assert(computedHint("(:)# $(cat payload)").startsWith("Use the literal value"));
    assert(computedHint("echo ># $(printf COMMENTED) $(printf LIVE)").startsWith("Use the literal value"));
    assert(computedHint("cat <# $(printf COMMENTED) $(printf LIVE)").startsWith("Use the literal value"));
    assert(onlySubstitution(`bash -c "$CMD"; (:)# $(cat payload)`) is null);
    assert(computedHint("$(cat payload)") == "Run `cat payload` first in its own call, then pass the literal value");
    assert(computedHint("$(...)").canFind("Run the command inside `$(...)` first"));
    assert(computedHint("$CMD") == "Use the literal value instead of `$CMD`");
    assert(programHint("$CMD") == "Use the literal path of the program instead of `$CMD`");
    assert(redirectHint("$OUT").canFind("absolute literal path") && redirectHint("$OUT").canFind("`$OUT`"));
}

// Guard: no rule can construct a bare block message (issue #426).
unittest
{
    static assert(!__traits(compiles, new Blocked("bare reason")));
    auto b = new Blocked("it does x", "Do y");
    assert(b.msg == "it does x. Do y" && b.reason == "it does x" && b.hint == "Do y");
}

enum maxExpandDepth = 8;

immutable string[] safeDevices = ["/dev/null", "/dev/zero", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty"];
immutable string[] interpreters = ["python", "python3", "node", "ruby", "perl", "php", "deno", "bun"];

string commandText(const Simple cmd) pure
{
    return cmd.words.map!(w => w.text).join(" ");
}

/// A redirection operator that writes to its target.
bool isWriteRedirect(string op) pure
{
    return [">", ">>", ">|", "&>", "&>>", "<>", ">&"].canFind(op);
}

/// A redirect that writes a file: a write operator whose target is not a
/// file-descriptor duplication or close (`2>&1`, `>&2`, `1>&-`), which
/// writes no file. `>&word` with any other word still names a file.
bool writesFile(const Redirect r) pure
{
    import std.ascii : isDigit;
    if (!isWriteRedirect(r.op)) return false;
    if (r.op != ">&" || r.target.dynamic) return true;
    auto t = r.target.text;
    return !(t == "-" || (t.length && t.all!isDigit));
}

unittest
{
    assert(!writesFile(Redirect(">&", Word("1"))));
    assert(!writesFile(Redirect(">&", Word("-"))));
    assert(!writesFile(Redirect("<", Word("1"))));
    assert(writesFile(Redirect(">&", Word("out.txt"))));
    assert(writesFile(Redirect("&>", Word("1"))));
    assert(writesFile(Redirect(">", Word("1"))));
}

string basename(string text) pure
{
    auto i = text.lastIndexOf('/');
    return i < 0 ? text : text[i + 1 .. $];
}

/// Whether `text` starts with `NAME=`, `NAME+=`, `NAME[...]=` or `NAME[...]+=`.
bool isAssignment(string text) pure
{
    immutable eq = text.indexOf('=');
    if (eq < 0) return false;
    // A subscript may hold a `=` itself.
    immutable open = text[0 .. eq].indexOf('[');
    if (open >= 0)
    {
        if (!isShellIdentifier(text[0 .. open])) return false;
        return subscriptEnds(text, open).length > 0;
    }
    auto name = text[0 .. eq];
    return isShellIdentifier(name.endsWith("+") ? name[0 .. $ - 1] : name);
}

/// Offsets of every `]` that may close the subscript opened at `open` in an
/// assignment word: each one before a `=` or `+=`. `Word.text` has lost the
/// quotes and an expansion may hold brackets of its own (`a[${b[0]=[}]=c`), so
/// callers check each candidate instead of guessing one. An index of digits
/// only is certain: nothing after it is looked at.
private size_t[] subscriptEnds(string text, size_t open) pure
{
    size_t[] ends;
    foreach (i; open + 1 .. text.length)
    {
        if (text[i] != ']') continue;
        auto rest = text[i + 1 .. $];
        if (!rest.startsWith("=") && !rest.startsWith("+=")) continue;
        ends ~= i;
        if (i > open + 1 && allDigits(text[open + 1 .. i])) break;
    }
    return ends;
}

unittest
{
    assert(subscriptEnds("a[0]=b[1]=c", 1) == [3]);
    assert(subscriptEnds("a[b[0]]=c", 1) == [6]);
    assert(subscriptEnds("a[${b[0]=[}]=c", 1) == [7, 11]);
    assert(subscriptEnds("a[]=", 1) == [2]);
    assert(subscriptEnds("a[0", 1) == []);
}

unittest
{
    foreach (t; ["a=", "_a1=b=c", "a+=b", "a[0]=b", "a[i=1]+=b", "a[]=", "a=[", "a=b]",
        "a[b[0]]=c", "a[b[0]=1]+=c", "a[${b[0]}]=c", "a[[]=c", "a[]]=c"]) assert(isAssignment(t), t);
    foreach (t; ["", "a", "=b", "1a=b", "a++=b", "a-b=c", "a[0=b", "a[0]b=c", "[0]=b", "a]=b", "a[b[0]]c", "+=b", "--a=b"])
        assert(!isAssignment(t), t);
}

bool isShellIdentifier(string text) pure
{
    if (!text.length) return false;
    auto c = text[0];
    if (!(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return false;
    foreach (ch; text[1 .. $])
        if (!(ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9'))) return false;
    return true;
}

bool allDigits(string s) pure
{
    foreach (c; s) if (c < '0' || c > '9') return false;
    return true;
}

/// `s` with its words replaced (redirects, heredocs and flags kept).
Simple withWords(const Simple s, const(Word)[] words) pure
{
    Simple r;
    r.words = words.dup;
    r.redirects = s.redirects.dup;
    r.heredocs = s.heredocs.dup;
    r.loopHeaderSub = s.loopHeaderSub;
    return r;
}

/// A command with only words (Rust: `Simple { words, ..Default::default() }`).
Simple bare(const(Word)[] words) pure
{
    Simple r;
    r.words = words.dup;
    return r;
}

// ---- find / glob helpers ---------------------------------------------------

/// True when a `find` narrowing predicate could match a `.git` path.
bool findPredicateReachesGit(const Word[] args)
{
    static immutable gitPaths = [".git", "./.git", "a/.git", "a/.git/HEAD", "a/b/.git"];
    foreach (i, arg; args)
    {
        if (i + 1 >= args.length) break;
        auto v = args[i + 1].text;
        switch (arg.text)
        {
        case "-name", "-iname": if (globReaches(v, [".git"])) return true; break;
        case "-path", "-ipath", "-wholename", "-iwholename": if (globReaches(v, gitPaths)) return true; break;
        case "-regex", "-iregex": if (regexReaches(v, gitPaths)) return true; break;
        default:
        }
    }
    return false;
}

private string escapeRegexChar(dchar c) pure
{
    import std.conv : to;
    if (`\.+*?()|[]{}^$`.canFind(c)) return "\\" ~ c.to!string;
    return c.to!string;
}

/// Whether a shell glob matches any target (fail closed on a bad pattern).
bool globReaches(string pattern, const string[] targets)
{
    string re = "^";
    foreach (dchar c; pattern)
        re ~= c == '*' ? ".*" : c == '?' ? "." : escapeRegexChar(c);
    re ~= "$";
    return regexReaches(re, targets);
}

/// Whether a regex matches any target (fail closed on a bad pattern).
bool regexReaches(string pattern, const string[] targets)
{
    try
    {
        auto r = regex(pattern);
        foreach (t; targets)
            if (!matchFirst(t, r).empty) return true;
        return false;
    }
    catch (Exception) return true; // an unparsable pattern might reach anything: answer yes, the safe side
}

/// Whether a `.git` directory exists at or below `root` (symlinks not
/// followed; a tree larger than the budget is treated as containing one).
bool containsGitDir(string root)
{
    import std.file : dirEntries, SpanMode, DirEntry;
    import std.path : baseName;
    string[] stack = [root];
    size_t budget = 20_000;
    while (stack.length)
    {
        auto dir = stack[$ - 1];
        stack = stack[0 .. $ - 1];
        if (budget == 0) return true;
        --budget;
        try
        {
            foreach (DirEntry e; dirEntries(dir, SpanMode.shallow, false))
            {
                if (e.isSymlink || !e.isDir) continue;
                if (baseName(e.name) == ".git") return true;
                stack ~= e.name;
            }
        }
        catch (Exception) continue; // an unreadable directory can't hold a .git we could reach; skip it
    }
    return false;
}

// ---- sequences and loops -------------------------------------------------------

Simple[] expandAll(const Simple[] parsed)
{
    return expandAllChecked(parsed).commands;
}

/// A command run inside a loop (body, condition or header substitution).
/// Its words may hold run-time values, so the caller matches deny rules
/// against it conservatively and doesn't let an allow rule skip the
/// built-in guards for it (issue #617).
struct Unverified
{
    Simple command;
}

/// The expansion of a parsed command line: the commands to check, plus the
/// loop fallout the caller must account for.
struct Expansion
{
    /// Every command the line runs, with loops classified by effect.
    Simple[] commands;
    /// The commands run inside loops that were not unrolled.
    Unverified[] unverified;
    /// Variables of loops that were unrolled away: the loop still ran, so the
    /// name stays loop-bound for the destructive-path guard.
    string[] bound;
    /// The original parsed commands (loop headers and assignments intact) the
    /// guard's dataflow is built from; the executable `commands` lose
    /// bindings to the unroll.
    Simple[] guardSource;
    /// Literal absolute targets of write redirects inside loops. The loop
    /// passes as verified only if the caller confines each one to the
    /// workspace or the temp dir (`Policy.checkCommand`, issue #420). Kept
    /// as parsed words so quoting (a literal `'$TMPDIR'`) is not lost.
    Word[] loopWrites;
    /// Whether a loop on the line runs a builtin that may bind a variable
    /// (`read`, `mapfile`, `declare`, ...) or a nested script. The guard then
    /// treats every variable on the line as unknown instead of tracking which
    /// names the loop wrote (issue #617). Also set when the line runs a
    /// script in a child process (`env sh -c`, `watch`, `ssh`): its own
    /// assignments are kept out of the dataflow, so its variables are unknown.
    bool loopRebinds;
}

/// Write redirects a loop may make, collected for the caller to confine.
/// When `permitted` is false every write redirect in a loop is refused; the
/// expansion of a command line (nested scripts included) permits them.
struct LoopWrites
{
    /// Whether a literal absolute target may be collected instead of refused.
    bool permitted;
    /// The collected targets, as parsed (quoting metadata intact).
    Word[] targets;
}

/// Most iterations a literal word list is unrolled into (issue #164).
enum maxLoopUnroll = 64;
/// Most body commands all unrolled loops of one command line may produce.
enum maxUnrolledCommands = 1024;

struct ExpandCtx
{
    Unverified[] unverified;
    /// Whether literal-list `for` loops may be unrolled; off while running the
    /// hard-block pre-check over a loop's original form.
    bool unroll = true;
    /// Remaining unrolled-command budget.
    size_t budget = maxUnrolledCommands;
    /// Variables of loops that were unrolled away.
    string[] bound;
    /// Loop write redirects to confine; refused when not `permitted`.
    LoopWrites writes;
    /// How many loops enclose the command being expanded. A nested script
    /// (`eval`, `bash -c`) run from a loop body runs once per iteration, so
    /// its commands are recorded as unverified too (issue #617).
    size_t loopDepth;

    /// Whether an enclosing `expand` call already records its output.
    bool recording;
    /// Whether a nested script ran inside a loop (see `Expansion.loopRebinds`).
    bool nestedInLoop;
    /// Whether a wrapper in executable position (`watch`, `ssh HOST`,
    /// `env -S`) ran a script in a child process, whose assignments the
    /// dataflow skips (see `Expansion.loopRebinds`).
    bool childScript;

    void note(const Simple command) pure
    {
        unverified ~= Unverified(withWords(command, command.words));
    }
}

/// Expand a parsed command line. Hard blocks throw `Blocked`.
Expansion expandAllChecked(const Simple[] parsed)
{
    Expansion e;
    ExpandCtx ctx;
    ctx.writes.permitted = true;
    expandSequenceWith(parsed, 0, e.commands, false, ctx);
    e.unverified = ctx.unverified;
    e.loopWrites = ctx.writes.targets;
    e.bound = ctx.bound;
    e.loopRebinds = ctx.nestedInLoop || ctx.unverified.any!(u => bindsVariable(u.command))
        || ctx.childScript;
    foreach (s; parsed) e.guardSource ~= withWords(s, s.words);
    return e;
}

/// Builtins that can bind a variable or change its attributes.
immutable string[] bindingBuiltins = ["read", "mapfile", "readarray", "declare", "typeset", "local", "readonly",
    "export", "let", "printf", "getopts", "unset", "eval", "source", ".", "wait"];

/// Whether `cmd` (wrappers already stripped) runs a builtin that may bind a
/// variable other than by a leading `NAME=value`.
bool bindsVariable(const Simple cmd)
{
    size_t i = 0;
    while (i < cmd.words.length && isAssignment(cmd.words[i].text)) ++i;
    return i < cmd.words.length && (cmd.words[i].dynamic || bindingBuiltins.canFind(basename(cmd.words[i].text)));
}

void parseInner(string script, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    if (depth >= maxExpandDepth) throw new Blocked("commands nest too deeply", simplifyHint);
    // The position in the error counts from the start of the nested script.
    expandInner(parseNested(script, depth)
        .orThrow!(e => new Blocked("in a nested shell script: " ~ e, parseHint(e))), depth, out_, ctx);
}

/// Expand the commands parsed from a script or here-document body nested in
/// a command at `depth`.
private void expandInner(const Simple[] parsed, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    if (ctx.loopDepth) ctx.nestedInLoop = true;
    // The nested script's loops share the caller's context: their commands
    // stay marked as run-time dependent and their write redirects reach the
    // caller's confinement (the OS sandbox, or the target checks), issue #617.
    expandSequenceWith(parsed, depth + 1, out_, false, ctx);
}

/// Text of a script argument (`bash -c SCRIPT`, `eval ...`); throws when it is
/// computed at run time and so cannot be inspected.
string scriptText(const Word[] words) pure
{
    auto text = words.map!(w => w.text).join(" ");
    bool opaque = words.any!(w => w.text.canFind("$(...)"))
        || (words.length == 1 && words[0].dynamic && words[0].text.stripLeft.startsWith("$"));
    if (opaque) throw new Blocked(format("the script `%s` is computed at run time", text), computedHint(text));
    return text;
}

private struct LoopFrame
{
    string kind;
    bool inBody;
}

/// Expand a parsed command sequence, classifying shell loops by effect: once
/// a `for`/`select`/`while`/`until` opens, every condition and body command
/// until the matching `done` must be provably read-only. `readonly` is set
/// when the sequence is itself a loop header/condition substitution.
void expandSequenceWith(const Simple[] parsed, size_t depth, ref Simple[] out_, bool readonly, ref ExpandCtx ctx)
{
    LoopFrame[] loops;
    size_t index = 0;
    while (index < parsed.length)
    {
        auto simple = parsed[index];
        if (simple.loopHeaderSub)
        {
            // A header/condition substitution is a loop's runtime input: its
            // nested scripts keep their runtime markers (issue #617).
            ++ctx.loopDepth;
            scope (exit) --ctx.loopDepth;
            auto start = index;
            while (index < parsed.length && parsed[index].loopHeaderSub) ++index;
            auto run = parsed[start .. index];
            if (run.any!(s => startsReadonlyLoopKeyword(s)))
            {
                Simple[] cleared;
                foreach (s; run)
                {
                    auto c = withWords(s, s.words);
                    c.loopHeaderSub = false;
                    cleared ~= c;
                }
                // A header/condition substitution's values are produced at run
                // time, so a literal-looking list inside it is not a literal the
                // unroll can substitute: keep the inner loop's classification.
                immutable saved = ctx.unroll;
                ctx.unroll = false;
                scope (exit) ctx.unroll = saved;
                expandSequenceWith(cleared, depth, out_, true, ctx);
            }
            else
                foreach (cmd; run)
                {
                    checkReadonlyLoopCommand(cmd, "loop", "header or condition substitution", ctx.writes);
                    expand(cmd, depth, out_, ctx);
                }
            continue;
        }
        ++index;
        auto offset = loopCommandOffset(simple.words);
        string head = offset < simple.words.length && isLoopKeyword(simple.words[offset]) ? simple.words[offset].text : null;
        bool startsLoop = head !is null && ["for", "select", "while", "until"].canFind(head);
        bool closesLoop = head == "done" && loops.length > 0;
        if (!loops.length && !startsLoop)
        {
            if (readonly || ctx.loopDepth)
            {
                auto effective = withWords(simple, simple.words[offset .. $]);
                checkReadonlyLoopCommand(effective, "loop", "header or condition substitution", ctx.writes);
            }
            expand(simple, depth, out_, ctx);
            continue;
        }
        if (loops.length && simple.words[0 .. offset].any!(w => w.text == "do"))
            loops[$ - 1].inBody = true;

        // Issue #164: a `for` loop over a literal list is exactly the commands
        // it unrolls to. Not while an enclosing loop frame is active (the
        // unrolled body would drop the outer loop's read-only requirement).
        if (startsLoop && ctx.unroll && head == "for" && !loops.length && !ctx.loopDepth)
        {
            auto end = matchingDone(parsed, index - 1);
            if (end >= 0)
            {
                // Classify the loop as written first, without unrolling: this
                // keeps every hard block and yields the fallback expansion.
                auto region = parsed[index - 1 .. end + 1];
                ExpandCtx scratch;
                scratch.writes.permitted = ctx.writes.permitted;
                scratch.unroll = false;
                scratch.budget = 0;
                scratch.loopDepth = ctx.loopDepth;
                Simple[] scratchOut;
                expandSequenceWith(region, depth, scratchOut, readonly, scratch);
                // Attempt the unroll even when the loop already classifies
                // read-only, so the caller's deny scan sees the values.
                ctx.writes.targets ~= scratch.writes.targets;
                Simple[] unrolled;
                if (unrollLiteralLoop(region, offset, ctx.budget, parsed[0 .. index - 1], unrolled))
                {
                    // The loop still ran: keep its variable loop-bound.
                    if (offset + 1 < region[0].words.length) ctx.bound ~= region[0].words[offset + 1].text;
                    // Re-raise hard blocks a substitution introduced; `expand`
                    // records each unrolled command as a loop command.
                    foreach (cmd; unrolled)
                    {
                        checkReadonlyLoopCommand(cmd, "for", "body", ctx.writes);
                        // A nested script's single-quoted `$var` is not
                        // substituted: keep it under the loop's context.
                        ++ctx.loopDepth;
                        scope (exit) --ctx.loopDepth;
                        expand(cmd, depth, out_, ctx);
                    }
                }
                else
                {
                    out_ ~= scratchOut;
                    ctx.unverified ~= scratch.unverified;
                    // A nested script the classification saw inside the loop
                    // may rebind variables, as on the unrolled path.
                    if (scratch.nestedInLoop) ctx.nestedInLoop = true;
                }
                index = end + 1;
                continue;
            }
        }

        if (startsLoop)
        {
            auto kind = head;
            auto phase = (kind == "while" || kind == "until") ? "condition" : "header";
            checkLoopSideEffects(simple, kind, phase, ctx.writes);
            if (kind == "for" || kind == "select") validateLoopHeader(simple, offset, kind);
            loops ~= LoopFrame(kind, false);
            if ((kind == "while" || kind == "until") && offset + 1 < simple.words.length)
            {
                auto condWords = simple.words[offset + 1 .. $];
                auto condOffset = loopCommandOffset(condWords);
                auto condition = withWords(simple, condWords[condOffset .. $]);
                checkReadonlyLoopCommand(condition, kind, "condition", ctx.writes);
                ++ctx.loopDepth;
                scope (exit) --ctx.loopDepth;
                expand(condition, depth, out_, ctx);
            }
            continue;
        }
        auto frame = loops[$ - 1];
        if (closesLoop)
        {
            checkLoopSideEffects(simple, frame.kind, "closing", ctx.writes);
            if (offset + 1 < simple.words.length)
                throw loopBlocked(format("cannot inspect words after `done` in `%s`",
                    commandText(simple)));
            loops = loops[0 .. $ - 1];
            continue;
        }
        auto phase = frame.inBody ? "body" : "condition";
        auto effective = withWords(simple, simple.words[offset .. $]);
        checkReadonlyLoopCommand(effective, frame.kind, phase, ctx.writes);
        {
            ++ctx.loopDepth;
            scope (exit) --ctx.loopDepth;
            expand(effective, depth, out_, ctx);
        }
    }
    if (loops.length)
        throw loopBlocked(format("unterminated `%s` loop cannot be inspected",
            loops[$ - 1].kind));
}

/// Offset of the first word that is not a leading control-flow keyword.
size_t loopCommandOffset(const Word[] words) pure
{
    size_t offset = 0;
    while (offset < words.length)
    {
        auto w = words[offset];
        if (!isLoopKeyword(w) || !["!", "if", "then", "else", "elif", "do", "{", "}", "fi", "esac"].canFind(w.text)) break;
        ++offset;
    }
    return offset;
}

bool isLoopKeyword(const Word w) pure { return !w.dynamic && !w.quoted; }

/// A mutable deep copy of `w`.
Word copyWord(const Word w) pure
{
    Word r;
    r.text = w.text;
    r.dynamic = w.dynamic;
    r.glob = w.glob;
    r.quoted = w.quoted;
    r.splits = w.splits;
    r.assigns = w.assigns;
    r.assignedVars = w.assignedVars;
    r.literalDollars = w.literalDollars;
    r.expansionDollars = w.expansionDollars;
    r.quotedDollars = w.quotedDollars;
    r.expansionSpans = w.expansionSpans;
    return r;
}

/// The part of `w` from byte `from` on (a path attached to an option:
/// `--target-directory="$d"`). What the lexer recorded about its `$`s moves
/// along; the text alone can't tell `"$d"` from `'$d'`.
Word sliceWord(const Word w, size_t from) pure
{
    auto r = copyWord(w);
    r.text = w.text[from .. $];
    size_t[size_t] moved;
    foreach (i; from .. w.text.length)
        if (w.text[i] == '$') moved[i] = i - from;
    moveDollars(r, moved);
    return r;
}

/// Rewrite the `$` offsets of `w` after its text changed: `moved` maps the old
/// offset of each `$` that is still there to its new one.
private void moveDollars(ref Word w, const size_t[size_t] moved) pure
{
    immutable(size_t)[] move(const size_t[] offsets)
    {
        immutable(size_t)[] out_;
        foreach (at; offsets)
            if (auto to = at in moved) out_ ~= *to;
        return out_;
    }
    w.literalDollars = move(w.literalDollars);
    w.expansionDollars = move(w.expansionDollars);
    w.quotedDollars = move(w.quotedDollars);
    immutable(size_t[2])[] spans;
    foreach (span; w.expansionSpans)
        if (auto to = span[0] in moved)
        {
            immutable size_t[2] next = [*to, *to + (span[1] - span[0])];
            spans ~= next;
        }
    w.expansionSpans = spans;
}

unittest
{
    import nano.option : unwrap;
    Word w(string c) { return parse(c).toOption.unwrap("test line parses")[$ - 1].words[0]; }
    foreach (rest; [`'$d'`, `"$d"etc`, `$d`, `a'$b'"$c"$d`, `"${d}"'$'`, "`x`$d"])
    {
        auto direct = w(rest), sliced = sliceWord(w(`-t` ~ rest), 2);
        direct.quoted = sliced.quoted;
        direct.dynamic = sliced.dynamic;
        assert(sliced == direct, rest);
    }
    assert(sliceWord(w(`$a'$b'`), 2).literalDollars == [0] && !sliceWord(w(`$a'$b'`), 2).expansionDollars.length);
    // A loop value put in place of a variable moves the ones after it.
    Word unrolled;
    assert(substituteWord(w(`"$x"'$b'"$c"d`), "x", "long", null, unrolled));
    auto written = w(`long'$b'"$c"d`);
    assert(unrolled == written, unrolled.text);
}

/// Index of the `done` closing the loop whose header is `parsed[start]`, or -1.
ptrdiff_t matchingDone(const Simple[] parsed, size_t start) pure
{
    size_t depth = 0;
    foreach (index; start .. parsed.length)
    {
        auto words = parsed[index].words;
        auto offset = loopCommandOffset(words);
        if (offset >= words.length || !isLoopKeyword(words[offset])) continue;
        auto head = words[offset].text;
        if (head == "for" || head == "select" || head == "while" || head == "until") ++depth;
        else if (head == "done" && depth > 0)
        {
            --depth;
            if (depth == 0) return toLong(index);
        }
    }
    return -1;
}

private bool isIdentChar(char c) pure
{
    return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

/// Unroll a `for NAME in WORDS; do BODY; done` loop whose word list is literal
/// (plain words, quoted strings, brace expansion) into its body repeated once
/// per value with the loop variable substituted, so each command is judged
/// exactly as the explicit command it becomes. False when the loop cannot be
/// unrolled exactly (Rust `unroll_literal_loop` returning `None`).
bool unrollLiteralLoop(const Simple[] region, size_t offset, ref size_t budget, const Simple[] prior,
    out Simple[] result)
{
    if (region.length < 2) return false;
    auto header = region[0];
    auto done = region[$ - 1];
    auto body = region[1 .. $ - 1];
    // The effective IFS: the last literal `IFS=...` assignment-position word
    // before the loop on this line (`echo IFS=x` is an argument, not a binding).
    string ifs = null;
    foreach (cmd; prior)
    {
        auto words = cmd.words[loopCommandOffset(cmd.words) .. $];
        if (words.length && !words[0].dynamic && declBuiltins.canFind(words[0].text)) words = words[1 .. $];
        bool here = false, programFollows = false;
        string value;
        foreach (w; words)
        {
            if (w.dynamic || w.glob || !isAssignment(w.text)) { programFollows = true; break; }
            if (w.text.startsWith("IFS=")) { here = true; value = w.text[4 .. $]; }
        }
        if (here)
        {
            // `IFS=x true` binds IFS for that one command only (or not,
            // depending on the program): decline rather than guess.
            if (programFollows) return false;
            ifs = value is null ? "" : value;
        }
    }
    if (header.redirects.length || header.heredocs.length || done.heredocs.length) return false;
    if (offset + 2 >= header.words.length) return false;
    auto variable = header.words[offset + 1];
    if (variable.dynamic || variable.quoted || !isShellIdentifier(variable.text)) return false;
    // `_` is rebound to the last argument of every simple command.
    if (variable.text == "_") return false;
    // A prior declaration can give the variable transforming attributes.
    if (priorDeclares(prior, variable.text)) return false;
    auto keyword = header.words[offset + 2];
    if (keyword.text != "in" || !isLoopKeyword(keyword)) return false;
    string[] values;
    foreach (word; header.words[offset + 3 .. $])
    {
        if (word.glob || word.assigns || word.text.canFind('$') || word.text.canFind('`') || word.text.canFind('\\'))
            return false;
        if (word.text.canFind('{') || word.text.canFind('}'))
        {
            // The lexer marks an unquoted brace list/range dynamic; an unmarked
            // brace word is literal text (`{x}`, `{}`).
            if (word.dynamic)
            {
                if (word.quoted) return false;
                string[] expanded;
                if (!braceExpand(word.text, expanded)) return false;
                values ~= expanded;
            }
            else values ~= word.text;
        }
        else
        {
            if (word.dynamic) return false;
            values ~= word.text;
        }
        if (values.length > maxLoopUnroll) return false;
    }
    // Tilde expansion runs before the binding and is unmarked by the lexer.
    if (values.any!(v => v.startsWith("~"))) return false;
    auto total = values.length * body.length;
    if (total > budget) return false;
    // A body that rebinds the variable, writes IFS, or holds a nested loop
    // cannot be replayed flat.
    bool[string] rebinds;
    foreach (simple; body) collectLoopBodyWrites(simple.words[loopCommandOffset(simple.words) .. $], rebinds);
    if (variable.text in rebinds || "IFS" in rebinds) return false;
    foreach (simple; body)
        if (simple.words[loopCommandOffset(simple.words) .. $].any!(w => isLoopKeyword(w)
                && ["for", "select", "while", "until", "done"].canFind(w.text)))
            return false;
    auto name = variable.text;
    Simple[] unrolled;
    foreach (value; values)
        foreach (simple; body)
        {
            if (simple.heredocs.any!(h => h.expand && h.body.canFind('$'))) return false;
            Word[] words;
            foreach (w; simple.words)
            {
                Word sub;
                if (!substituteWord(w, name, value, ifs, sub)) return false;
                // Only a plain `$VAR` may stay dynamic: a command substitution,
                // brace or assigning expansion re-runs per iteration.
                if (sub.assigns || (sub.dynamic && (sub.text.canFind('`') || sub.text.canFind('{')
                        || sub.text.canFind('}') || sub.text.canFind("$("))))
                    return false;
                words ~= sub;
            }
            Redirect[] redirects;
            foreach (r; simple.redirects.dup ~ done.redirects.dup)
            {
                Word target;
                if (!substituteWord(r.target, name, value, ifs, target)) return false;
                if (target.assigns || (target.dynamic && (target.text.canFind('`') || target.text.canFind('{')
                        || target.text.canFind('}'))))
                    return false;
                redirects ~= Redirect(r.op, target);
            }
            // Strip leading control keywords (`do`, `then`) so the unrolled
            // command is the plain command it stands for.
            auto c = withWords(simple, words[loopCommandOffset(words) .. $]);
            c.redirects = redirects;
            unrolled ~= c;
        }
    budget -= total;
    result = unrolled;
    return true;
}

/// Whether any command in `prior` runs a declaration builtin whose arguments
/// name `name` or are computed (wrappers seen through by scanning every word).
bool priorDeclares(const Simple[] prior, string name) pure
{
    foreach (cmd; prior)
    {
        auto words = cmd.words;
        foreach (k, w; words)
        {
            if (w.dynamic || !declBuiltins.canFind(basename(w.text))) continue;
            foreach (arg; words[k + 1 .. $])
            {
                if (arg.dynamic) return true;
                string head = arg.text;
                foreach (i, ch; head)
                    if (ch == '=' || ch == '[') { head = head[0 .. i]; break; }
                while (head.endsWith("+")) head = head[0 .. $ - 1];
                if (head == name) return true;
            }
        }
    }
    return false;
}

/// Replace `$name` / `${name}` in `word` with `value`. False when the word uses
/// the variable another way (`${name:-x}`, `${#name}`), mixes a literal
/// (quoted/escaped) `$name` with real expansions, or when word splitting,
/// pathname or brace expansion would turn `value` into something other than
/// one literal argument. `ifs` null means the default IFS.
bool substituteWord(const Word word, string name, string value, string ifs, out Word result) pure
{
    if (!word.dynamic)
    {
        result = copyWord(word);
        return true;
    }
    auto text = word.text;
    string out_;
    size_t[size_t] moved; // see `moveDollars`
    bool replaced = false;
    size_t i = 0;
    while (i < text.length)
    {
        if (text[i] != '$') { out_ ~= text[i]; ++i; continue; }
        moved[i] = out_.length;
        auto rest = text[i + 1 .. $];
        if (rest.startsWith("$")) { moved[i + 1] = out_.length + 1; out_ ~= "$$"; i += 2; continue; }
        // Trust the lexer's real span over the flat text (`"$d"etc` is `$d`).
        bool spanIsName = word.expansionSpans.any!(sp => sp[0] == i && sp[1] == i + 1 + name.length);
        bool spanKnown = word.expansionSpans.any!(sp => sp[0] == i);
        if (rest.startsWith(name))
        {
            auto after = rest[name.length .. $];
            if (spanIsName || (!spanKnown && !(after.length && isIdentChar(after[0]))))
            {
                // A literal `$name` (single-quoted, escaped) stays in place.
                if (word.literalDollars.canFind(i)) out_ ~= "$" ~ name;
                else { out_ ~= value; replaced = true; moved.remove(i); }
                i += 1 + name.length;
                continue;
            }
        }
        if (rest.startsWith("{"))
        {
            auto inner = rest[1 .. $];
            if (inner.startsWith(name) && inner[name.length .. $].startsWith("}"))
            {
                if (word.literalDollars.canFind(i)) out_ ~= "${" ~ name ~ "}";
                else { out_ ~= value; replaced = true; moved.remove(i); }
                i += 3 + name.length;
                continue;
            }
            // Any other braced form mentioning the variable is not plain.
            auto close = inner.indexOf('}');
            auto bodyText = close < 0 ? inner : inner[0 .. close];
            size_t s = 0;
            foreach (k; 0 .. bodyText.length + 1)
                if (k == bodyText.length || !isIdentChar(bodyText[k]))
                {
                    if (bodyText[s .. k] == name) return false;
                    s = k + 1;
                }
        }
        out_ ~= '$';
        ++i;
    }
    // A preserved literal `$name` alongside real expansions is ambiguous: the
    // checked operand would not be the executed one.
    foreach (lit; word.literalDollars)
    {
        if (lit + 1 > text.length) continue;
        auto after = text[lit + 1 .. $];
        if ((after.startsWith(name) && !(after.length > name.length && isIdentChar(after[name.length])))
            || (after.startsWith("{") && after[1 .. $].startsWith(name) && after[1 + name.length .. $].startsWith("}")))
            return false;
    }
    if (!replaced)
    {
        result = copyWord(word);
        return true;
    }
    if (word.splits)
    {
        // An unquoted substitution word-splits on the effective IFS and is
        // then pathname-expanded.
        auto split = ifs is null ? " \t\n" : ifs;
        if (!value.length || value.any!(c => split.canFind(c) || "*?[".canFind(c))) return false;
    }
    // A brace surviving substitution is brace-expanded by the shell.
    if (out_.canFind('{') || out_.canFind('}')) return false;
    result = copyWord(word);
    result.text = out_;
    moveDollars(result, moved);
    result.dynamic = out_.canFind('$') || out_.canFind('`');
    result.splits = result.dynamic ? word.splits : word.glob;
    return true;
}

/// Bash brace expansion of an unquoted literal word: comma lists and integer
/// or single-letter ranges (with an optional step), with any prefix and
/// suffix. False on nested or unbalanced braces; a non-expanding brace group
/// (`{}`, `{x}`) is kept literally.
bool braceExpand(string text, out string[] result) pure
{
    import core.checkedint : adds, subs;
    import std.conv : to, ConvException;
    import std.ascii : isAlpha;
    auto open = text.indexOf('{');
    if (open < 0)
    {
        if (text.canFind('}')) return false;
        result = [text];
        return true;
    }
    auto closeRel = text[open .. $].indexOf('}');
    if (closeRel < 0) return false;
    auto close = open + closeRel;
    auto inner = text[open + 1 .. close];
    if (inner.canFind('{')) return false;
    auto prefix = text[0 .. open], suffix = text[close + 1 .. $];
    if (prefix.canFind('}')) return false;
    string[] items;
    static bool parseLong(string s, out long v)
    {
        try { v = s.to!long; return true; }
        catch (ConvException) return false;
    }
    if (inner.canFind(','))
        items = inner.split(",");
    else if (inner.indexOf("..") >= 0)
    {
        auto dd = inner.indexOf("..");
        auto from = inner[0 .. dd], rest = inner[dd + 2 .. $];
        string to_ = rest;
        ulong step = 1;
        auto dd2 = rest.indexOf("..");
        if (dd2 >= 0)
        {
            to_ = rest[0 .. dd2];
            auto stepText = rest[dd2 + 2 .. $];
            if (!stepText.length || !allDigits(stepText)) return false;
            try step = stepText.to!ulong;
            catch (ConvException) return false;
            if (step == 0) step = 1;
        }
        long a, b;
        if (parseLong(from, a) && parseLong(to_, b))
        {
            immutable ulong diff = a <= b ? ulong(b) - ulong(a) : ulong(a) - ulong(b); // two's complement: exact
            if (diff >= maxLoopUnroll) return false;
            // Bash pads only when an endpoint has an explicit leading zero.
            bool padded = (from.length > 1 && from.startsWith("0")) || from.startsWith("-0")
                || (to_.length > 1 && to_.startsWith("0")) || to_.startsWith("-0");
            auto width = from.length > to_.length ? from.length : to_.length;
            if (step > long.max) step = long.max;
            immutable long st = step.to!long;
            long n = a;
            for (;;)
            {
                items ~= padded ? format("%0*d", width, n) : n.to!string;
                if (n == b) break;
                bool overflow = false;
                auto next = a <= b ? adds(n, st, overflow) : subs(n, st, overflow);
                if (overflow) break;
                n = next;
                if ((a <= b && n > b) || (a > b && n < b)) break;
                if (items.length > maxLoopUnroll) return false;
            }
        }
        else if (from.length == 1 && to_.length == 1 && isAlpha(from[0]) && isAlpha(to_[0]))
        {
            long ca = from[0], cb = to_[0];
            if ((ca <= cb ? cb - ca : ca - cb) >= maxLoopUnroll) return false;
            immutable long st = step > long.max ? long.max : step.to!long;
            long c = ca;
            for (;;)
            {
                items ~= [c.to!char].idup;
                if (c == cb) break;
                bool overflow = false;
                auto next = ca <= cb ? adds(c, st, overflow) : subs(c, st, overflow);
                if (overflow) break;
                c = next;
                if ((ca <= cb && c > cb) || (ca > cb && c < cb)) break;
                if (items.length > maxLoopUnroll) return false;
            }
        }
        else return false;
    }
    else
    {
        // Not an expansion: the braces are literal; expand the rest.
        string[] tail;
        if (!braceExpand(suffix, tail)) return false;
        foreach (t; tail) result ~= prefix ~ "{" ~ inner ~ "}" ~ t;
        return true;
    }
    string[] tails;
    if (!braceExpand(suffix, tails)) return false;
    foreach (item; items)
        foreach (t; tails)
        {
            result ~= prefix ~ item ~ t;
            if (result.length > maxLoopUnroll) return false;
        }
    return true;
}

bool startsReadonlyLoopKeyword(const Simple s) pure
{
    return s.words.length && isLoopKeyword(s.words[0]) && ["if", "for", "select", "while", "until", "case", "!", "{",
        "do", "then", "else", "elif", "fi", "done", "esac", "}"].canFind(s.words[0].text);
}

void validateLoopHeader(const Simple simple, size_t offset, string kind) pure
{
    auto bad = format("cannot inspect `%s` loop header `%s`; only `for NAME [in WORDS]` loops are supported "
        ~ "(arithmetic `for ((...))` loops are not)", kind, commandText(simple));
    if (offset + 1 >= simple.words.length) throw loopBlocked(bad);
    auto variable = simple.words[offset + 1];
    if (variable.dynamic || variable.quoted || !isShellIdentifier(variable.text)) throw loopBlocked(bad);
    if (dangerousLoopAssignments.canFind(variable.text))
        throw loopBlocked(format("cannot allow `%s` loop: header `%s` binds `%s`, which can change what the loop's "
            ~ "commands run", kind, commandText(simple), variable.text));
}

void checkLoopSideEffects(const Simple cmd, string kind, string phase, ref LoopWrites writes) pure
{
    auto rendered = commandText(cmd);
    foreach (r; cmd.redirects)
    {
        if (!isWriteRedirect(r.op) || isSafeLoopRedirect(r)) continue;
        // Collected whatever its shape: the caller confines it (the OS
        // sandbox, or the target checks without one, issue #617).
        if (writes.permitted)
        {
            writes.targets ~= copyWord(r.target);
            continue;
        }
        throw loopBlocked(format("cannot allow `%s` loop: %s command `%s` writes via redirection `%s %s`; keep the "
                ~ "loop free of file-writing redirections", kind, phase, rendered,
                r.op, r.target.text));
    }
    foreach (h; cmd.heredocs)
    {
        if (h.expand && (h.body.canFind("$(") || h.body.canFind('`')))
            throw loopBlocked(format("cannot allow `%s` loop: %s command `%s` uses a command substitution in an "
                ~ "expanding here-document; move that work out of the loop",
                kind, phase, rendered));
        if (h.expand && heredocBodyAssigns(h.body))
            throw loopBlocked(format("cannot allow `%s` loop: %s command `%s` assigns a shell variable via an "
                ~ "expansion in an expanding here-document; move that assignment out of the loop", kind, phase, rendered));
    }
    foreach (w; cmd.words.dup ~ cmd.redirects.map!(r => r.target).array)
        if (w.assigns)
            throw loopBlocked(format("cannot allow `%s` loop: %s command `%s` assigns a shell variable via expansion "
                ~ "`%s`; move that assignment out of the loop", kind, phase,
                rendered, w.text));
}

/// Whether a redirect target is a literal absolute path: no expansion of
/// any kind (variable, substitution, tilde, glob, brace), so it names the
/// same file whatever ran before it (issue #420).
bool isLiteralAbsoluteTarget(const Word w) pure
{
    import std.algorithm : any;
    auto t = w.text;
    return !w.dynamic && !w.glob && !w.assigns && t.startsWith("/")
        && !t.any!(c => c == '$' || c == '`' || c == '~' || c == '*' || c == '?' || c == '[' || c == '{'
            || c == '\\' || c < ' ');
}

bool isSafeLoopRedirect(const Redirect r) pure
{
    if (r.target.dynamic) return false;
    auto t = r.target.text;
    return safeDevices.canFind(t) || (r.op == ">&" && (t == "-" || (t.length && allDigits(t))));
}

immutable string[] dangerousLoopAssignments = ["PATH", "LD_PRELOAD", "LD_AUDIT", "LD_LIBRARY_PATH",
    "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "GREP_OPTIONS"];

immutable string[] arithTestOps = ["-eq", "-ne", "-lt", "-le", "-gt", "-ge"];

/// Check what is specific to one loop command. Throws `Blocked` for a hard
/// block (a program computed at run time, a dangerous assignment, a write the
/// caller can't confine, ...); returns null otherwise. The command itself
/// then faces the same checks as a top-level one (deny and allow rules, the
/// built-in destructive guards), with the loop variable an unknown value
/// (issue #617): there is no read-only allowlist for loop bodies.
string checkReadonlyLoopCommand(const Simple cmd, string kind, string phase, ref LoopWrites writes)
{
    checkLoopSideEffects(cmd, kind, phase, writes);
    auto rendered = commandText(cmd);
    string fail(string what) { return format("cannot allow `%s` loop: %s command `%s` %s", kind, phase, rendered, what); }
    string assignmentName(string text)
    {
        auto name = text[0 .. (text.indexOf('=') < 0 ? text.length : text.indexOf('='))];
        while (name.endsWith("+")) name = name[0 .. $ - 1];
        if (name.indexOf('[') >= 0) name = name[0 .. name.indexOf('[')];
        return name;
    }
    void checkArithSubscript(string text)
    {
        size_t idLen = 0;
        while (idLen < text.length && (text[idLen] == '_' || (text[idLen] >= 'a' && text[idLen] <= 'z')
                || (text[idLen] >= 'A' && text[idLen] <= 'Z') || (text[idLen] >= '0' && text[idLen] <= '9')))
            ++idLen;
        if (idLen < text.length && text[idLen] == '[')
        {
            if (subscriptEnds(text, idLen).any!(close => arithmeticAssigns(text[idLen + 1 .. close])))
                throw loopBlocked(fail(format("assigns a shell variable through the arithmetic array subscript of `%s`", text)));
        }
    }
    void checkDangerous(string name)
    {
        if (dangerousLoopAssignments.canFind(name))
            throw loopBlocked(fail(format("assigns `%s`, which can change what the loop's commands run", name)));
    }
    size_t i = 0;
    while (i < cmd.words.length && isAssignment(cmd.words[i].text))
    {
        checkArithSubscript(cmd.words[i].text);
        checkDangerous(assignmentName(cmd.words[i].text));
        ++i;
    }
    if (i >= cmd.words.length) return null;
    // Validate the original program word before dispatching on its basename:
    // `$CMD`, a glob (`s?`) or `/tmp/env` is not a known wrapper whatever its
    // basename spells.
    auto first = cmd.words[i];
    if (first.dynamic) throw loopBlocked(fail("runs a command computed at run time"));
    enum globProgram = "runs a program name the shell expands as a glob at run time";
    static bool globText(string t) pure
    {
        return t != "[" && t != "[[" && (t.canFind('*') || t.canFind('?') || t.canFind('['));
    }
    if (globText(first.text)) throw loopBlocked(fail(globProgram));
    if (first.text.canFind('/'))
    {
        auto parent = first.text[0 .. first.text.lastIndexOf('/')];
        if (parent != "/bin" && parent != "/usr/bin")
            throw loopBlocked(fail(format("runs path-qualified program `%s`, which cannot be verified as a read-only "
                ~ "utility", first.text)));
    }
    auto programIndex = i;
    bool qualified = first.text.canFind('/');
    switch (basename(first.text))
    {
    case "builtin":
        if (!qualified) programIndex = i + 1;
        break;
    case "command":
        if (qualified) break;
        auto j = i + 1;
        while (j < cmd.words.length && cmd.words[j].text == "-p") ++j;
        if (j < cmd.words.length && (cmd.words[j].text == "-v" || cmd.words[j].text == "-V")) return null;
        if (j < cmd.words.length && cmd.words[j].text == "--") ++j;
        else if (j < cmd.words.length && cmd.words[j].text.startsWith("-") && cmd.words[j].text.length > 1)
            throw loopBlocked(fail("uses unsupported `command` options"));
        programIndex = j;
        break;
    case "export", "local", "declare", "typeset", "readonly":
        // A declaration builtin's arguments are assignments: validate each
        // exactly as a leading one. A computed argument may name any
        // variable (`export "$name=..."` with `name=PATH`).
        foreach (w; cmd.words[i + 1 .. $])
        {
            // Any option flag (`-n` nameref, `-i` integer, `-a`, ...) changes
            // how later writes bind: refused as a class (issue #617).
            if ((w.dynamic && (w.text.startsWith("-") || w.text.startsWith("+")))
                    || (w.text.length > 1 && (w.text[0] == '-' || w.text[0] == '+')))
                throw loopBlocked(fail(format("runs `%s` with option `%s`, which changes how variables bind",
                    basename(first.text), w.text)));
            // A glob may expand to any name too (a file named `PATH=.`).
            if ((w.dynamic || w.glob) && !w.text.startsWith("-") && (w.text.indexOf('=') < 0
                    || !isAssignment(w.text) || w.text[0 .. w.text.indexOf('=')].canFind('$')))
                throw loopBlocked(fail("declares a variable whose name is computed at run time"));
            if (!isAssignment(w.text)) continue;
            checkArithSubscript(w.text);
            checkDangerous(assignmentName(w.text));
        }
        return null;
    case "env":
        // `env` applies `NAME=value` words then runs its argument; `--` ends
        // option processing, not the assignments.
        auto j = i + 1;
        bool optionsDone = false;
        while (j < cmd.words.length)
        {
            auto t = cmd.words[j].text;
            if (!optionsDone && t == "--") { optionsDone = true; ++j; continue; }
            if (!optionsDone)
            {
                if (t == "-u" || t == "-C" || t == "--unset" || t == "--chdir") { j += 2; continue; }
                // Every other option is unmodeled (an attached `-S'...'` would
                // hide a command): reject rather than skip.
                if (t.startsWith("-") && t.length > 1)
                    throw loopBlocked(fail("uses an `env` option that cannot be inspected"));
            }
            if (isAssignment(t))
            {
                checkDangerous(assignmentName(t));
                ++j;
                continue;
            }
            break;
        }
        programIndex = j;
        break;
    // Command transformers run their argument as a program: resolve them as
    // `expand()` does so the effective command faces the loop checks.
    case "timeout": programIndex = skipOptions(cmd.words, i + 1, "sk", timeoutLongWithValue) + 1; break;
    case "nice": programIndex = skipOptions(cmd.words, i + 1, "n", []); break;
    case "sudo", "doas": programIndex = skipOptions(cmd.words, i + 1, "ugCDhprtUTR", sudoLongWithValue); break;
    case "stdbuf": programIndex = skipOptions(cmd.words, i + 1, "ioe", []); break;
    case "setsid", "nohup", "unbuffer", "busybox", "time":
        programIndex = skipOptions(cmd.words, i + 1, "", []);
        break;
    // The same wrappers `expand()` strips, with the same options, so every
    // layer's assignments face the checks before the next one is unwrapped.
    case "caffeinate": programIndex = skipOptions(cmd.words, i + 1, "tw", []); break;
    case "xargs": programIndex = skipOptions(cmd.words, i + 1, "InPLdEsa", xargsLongWithValue); break;
    case "exec":
        if (qualified) break;
        programIndex = skipOptions(cmd.words, i + 1, "a", []);
        // A bare `exec` only applies its redirects, checked above.
        if (programIndex >= cmd.words.length) return null;
        break;
    case "coproc": throw loopBlocked(fail("starts a coprocess that cannot be inspected"));
    case "ionice": programIndex = skipOptions(cmd.words, i + 1, "cnpt", []); break;
    case "chrt":
        auto j = skipOptions(cmd.words, i + 1, "", []);
        if (j < cmd.words.length && allDigits(cmd.words[j].text)) ++j;
        programIndex = j;
        break;
    default:
    }
    if (programIndex >= cmd.words.length) throw loopBlocked(fail("does not name a command to inspect"));
    // A wrapper only selects how the effective command is found: classify the
    // unwrapped remainder recursively (each step consumes at least one word).
    if (programIndex > i) return checkReadonlyLoopCommand(withWords(cmd, cmd.words[programIndex .. $]), kind, phase, writes);
    auto programWord = cmd.words[programIndex];
    if (programWord.dynamic)
        throw loopBlocked(fail("runs a command computed at run time"));
    if (globText(programWord.text)) throw loopBlocked(fail(globProgram));
    auto programText = programWord.text;
    auto program = basename(programText);
    if (programText.canFind('/'))
    {
        auto parent = programText[0 .. programText.lastIndexOf('/')];
        if (parent != "/bin" && parent != "/usr/bin")
            throw loopBlocked(fail(format("runs path-qualified program `%s`, which cannot be verified as a read-only "
                ~ "utility", programText)));
    }
    auto args = cmd.words[programIndex + 1 .. $];
    if ((program == "[[" || program == "[" || program == "test") && args.any!(w => arithTestOps.canFind(w.text)))
        foreach (w; args)
            if (arithmeticAssigns(w.text))
                throw loopBlocked(fail(format("runs an arithmetic test whose operand `%s` assigns a shell variable", w.text)));
    enum abbrevValue = "abbreviates a `%s` option that takes a value; GNU resolves the prefix, but its value cannot "
        ~ "be told from the `--` terminator — spell the option in full";
    switch (program)
    {
    case "sort":
        // A file `sort -o` writes is judged like a top-level one (issue #617);
        // `--compress-program` runs another program, which the loop can't show.
        if (hasLongOption(args, "--compress-program", sortShortWithValue, sortLongWithValue)
            || hasAbbreviatedLongOption(args, ["compress-program"], sortShortWithValue, sortLongWithValue))
            throw loopBlocked(fail("uses a `sort` option that runs another program"));
        if (hasAbbreviatedValueOption(args, sortLongWithValue)) throw loopBlocked(fail(format(abbrevValue, "sort")));
        checkLoopDynamicOptionPosition(args, cmd, kind, phase, program);
        break;
    case "read": checkLoopReadDestinations(args, kind, phase, rendered); break;
    case "printf":
        checkLoopPrintfDestination(args, kind, phase, rendered);
        // `printf -v` binds a variable: refused in loops (issue #617). A
        // computed first word could be `-v` too.
        foreach (w; args)
        {
            if (w.text == "--" || !(w.text.startsWith("-") || w.dynamic || w.glob)) break;
            if (w.dynamic || w.glob || w.text.startsWith("-v"))
                throw loopBlocked(fail("runs `printf -v` or a computed option, which may assign a shell variable"));
        }
        break;
    case "getopts", "unset":
        throw loopBlocked(fail(format("runs `%s`, which binds or removes shell variables", program)));
    case "let":
        // `let` evaluates its operands recursively: `let expr` with
        // `expr=PATH=0` assigns `PATH`, so no operand can be proven inert.
        throw loopBlocked(fail("runs `let`, whose arithmetic may assign any shell variable"));
    case "eval":
        // `source FILE` reads a file the sandbox and guards already see; its
        // bindings make every variable unknown (`Expansion.loopRebinds`).
        if (args.any!(w => w.dynamic || w.glob))
            throw loopBlocked(fail(format("runs `%s` with text computed at run time", program)));
        break;
    case "mapfile", "readarray":
        // Literal words only; `-C` runs a callback the loop can't show.
        foreach (w; args)
        {
            if (w.dynamic || w.glob || w.quoted)
                throw loopBlocked(fail(format("passes `%s` a computed argument", program)));
            if (w.text.startsWith("-") && w.text.canFind('C'))
                throw loopBlocked(fail(format("uses a `%s` callback that cannot be inspected", program)));
            if (!w.text.startsWith("-")) rejectDangerousLoopDestination(w, kind, phase, rendered, program);
        }
        break;
    default:
    }
    return null;
}

void rejectDangerousLoopDestination(const Word name, string kind, string phase, string rendered, string builtin) pure
{
    if (name.dynamic || name.quoted || name.glob)
        throw loopBlocked(format("cannot allow `%s` loop: %s command `%s` writes a shell variable with `%s` whose name "
            ~ "is computed at run time or produced by filename expansion",
            kind, phase, rendered, builtin));
    auto base = name.text.indexOf('[') >= 0 ? name.text[0 .. name.text.indexOf('[')] : name.text;
    if (dangerousLoopAssignments.canFind(base))
        throw loopBlocked(format("cannot allow `%s` loop: %s command `%s` writes `%s` with `%s`, which can change what "
            ~ "the loop's commands run", kind, phase, rendered, base, builtin));
}

private bool readOptionTakesValue(dchar c) pure { return "adinNptu".canFind(c); }

void checkLoopReadDestinations(const Word[] args, string kind, string phase, string rendered) pure
{
    auto uninspectable = format("cannot allow `%s` loop: %s command `%s` uses a `read` option that cannot be "
        ~ "inspected", kind, phase, rendered);
    size_t i = 0;
    while (i < args.length)
    {
        auto arg = args[i];
        auto text = arg.text;
        if (text == "--") { ++i; break; }
        if (!(text.startsWith("-") && text.length > 1)) break;
        if (arg.dynamic || arg.glob) throw loopBlocked(uninspectable);
        import std.conv : to;
        auto letters = text[1 .. $].to!(dchar[]);
        size_t k = 0;
        while (k < letters.length)
        {
            auto letter = letters[k];
            if (letter == 'a')
            {
                if (k + 1 < letters.length)
                {
                    Word n;
                    n.text = letters[k + 1 .. $].to!string;
                    rejectDangerousLoopDestination(n, kind, phase, rendered, "read");
                }
                else
                {
                    ++i;
                    if (i >= args.length) throw loopBlocked(uninspectable);
                    rejectDangerousLoopDestination(args[i], kind, phase, rendered, "read");
                }
                k = letters.length;
            }
            else if (readOptionTakesValue(letter))
            {
                if (k + 1 >= letters.length)
                {
                    ++i;
                    if (i >= args.length || args[i].splits) throw loopBlocked(uninspectable);
                }
                k = letters.length;
            }
            else if (letter == 'r' || letter == 's' || letter == 'e') ++k;
            else throw loopBlocked(uninspectable);
        }
        ++i;
    }
    foreach (name; args[(i < args.length ? i : args.length) .. $])
        rejectDangerousLoopDestination(name, kind, phase, rendered, "read");
}

void checkLoopPrintfDestination(const Word[] args, string kind, string phase, string rendered) pure
{
    string fail(string what) { return format("cannot allow `%s` loop: %s command `%s` %s", kind, phase, rendered, what); }
    size_t i = 0;
    while (i < args.length)
    {
        auto arg = args[i];
        auto text = arg.text;
        if (text == "--") { ++i; break; }
        if (!text.startsWith("-")) break;
        if (arg.dynamic || arg.glob)
            throw loopBlocked(fail("passes a computed or glob argument to `printf` where it could be read as an option"));
        if (text == "-v")
        {
            if (i + 1 >= args.length)
                throw loopBlocked(fail("uses `printf -v` without a destination"));
            rejectDangerousLoopDestination(args[i + 1], kind, phase, rendered, "printf");
            i += 2;
            continue;
        }
        if (text.startsWith("-v"))
        {
            Word n;
            n.text = text[2 .. $];
            n.dynamic = arg.dynamic;
            n.glob = arg.glob;
            rejectDangerousLoopDestination(n, kind, phase, rendered, "printf");
            ++i;
            continue;
        }
        if (text.length > 1) { ++i; continue; }
        break;
    }
    if (i < args.length)
    {
        auto fmt = args[i];
        if (fmt.glob)
            throw loopBlocked(fail("runs `printf` with a format produced by filename expansion, which could write shell "
                ~ "variables"));
        if (fmt.dynamic)
            throw loopBlocked(fail("runs `printf` with a format computed at run time, which could write shell variables"));
        if (printfFormatWrites(fmt.text))
            throw loopBlocked(fail("uses a `printf` `%n` conversion that writes a shell variable"));
    }
}

/// Whether a `printf` format contains a `%n` conversion (`%%` is literal).
bool printfFormatWrites(string fmt) pure
{
    size_t i = 0;
    while (i < fmt.length)
    {
        if (fmt[i] != '%') { ++i; continue; }
        ++i;
        if (i >= fmt.length) break;
        if (fmt[i] == '%') { ++i; continue; }
        while (i < fmt.length && ("-+ #'.*".canFind(fmt[i]) || (fmt[i] >= '0' && fmt[i] <= '9'))) ++i;
        while (i < fmt.length && "lhLjztq".canFind(fmt[i])) ++i;
        if (i < fmt.length && fmt[i] == 'n') return true;
    }
    return false;
}

// ---- option scanning ----------------------------------------------------------

enum sortShortWithValue = "kotTS";
immutable string[] sortLongWithValue = ["--batch-size", "--buffer-size", "--compress-program", "--files0-from", "--key",
    "--output", "--random-source", "--separator", "--temporary-directory"];
enum fileShortWithValue = "mMfFe";
immutable string[] fileLongWithValue = ["--magic-file", "--exclude", "--exclude-quiet", "--separator"];

/// Whether a value-taking short option is the last letter of its bundle.
bool shortConsumesNext(string text, string shortWithValue) pure
{
    import std.utf : count;
    auto opts = text[1 .. $];
    size_t pos = 0;
    foreach (dchar c; opts)
    {
        if (shortWithValue.canFind(c)) return pos + 1 == opts.count;
        ++pos;
    }
    return false;
}

private bool consumesNext(string text, string shortWithValue, const string[] longWithValue) pure
{
    if (text.startsWith("--")) return !text[2 .. $].canFind('=') && longWithValue.canFind(text);
    return shortConsumesNext(text, shortWithValue);
}

/// The option-position words of a `sort`/`file` invocation.
const(Word)[] optionPositionWords(const Word[] args, string shortWithValue, const string[] longWithValue) pure
{
    const(Word)[] out_;
    size_t i = 0;
    while (i < args.length)
    {
        auto arg = args[i];
        auto text = arg.text;
        if (text == "--") break;
        if (arg.dynamic || arg.glob) { out_ ~= arg; ++i; continue; }
        if (!text.startsWith("-") || text == "-") { ++i; continue; }
        out_ ~= arg;
        i += consumesNext(text, shortWithValue, longWithValue) ? 2 : 1;
    }
    return out_;
}

const(Word)[] optionWords(const Word[] args, string shortWithValue, const string[] longWithValue) pure
{
    return optionPositionWords(args, shortWithValue, longWithValue).filter!(a => !a.dynamic && !a.glob).array;
}

void checkLoopDynamicOptionPosition(const Word[] args, const Simple cmd, string kind, string phase, string program) pure
{
    string short_ = program == "sort" ? sortShortWithValue : program == "file" ? fileShortWithValue : "";
    const string[] long_ = program == "sort" ? sortLongWithValue : program == "file" ? fileLongWithValue : [];
    auto err = format("cannot allow `%s` loop: %s command `%s` passes a computed or glob argument to `%s` where it "
        ~ "could be read as an option; put `--` before it",
        kind, phase, commandText(cmd), program);
    if (hasAbbreviatedValueOption(args, long_)) throw loopBlocked(err);
    size_t i = 0;
    while (i < args.length)
    {
        auto arg = args[i];
        auto text = arg.text;
        if (text == "--") break;
        if (arg.dynamic || arg.glob) throw loopBlocked(err);
        if (!text.startsWith("-") || text == "-") { ++i; continue; }
        if (consumesNext(text, short_, long_))
        {
            if (i + 1 < args.length && args[i + 1].splits) throw loopBlocked(err);
            i += 2;
        }
        else ++i;
    }
}

bool hasShortOption(const Word[] args, dchar letter, string shortWithValue, const string[] longWithValue) pure
{
    foreach (arg; optionWords(args, shortWithValue, longWithValue))
    {
        if (!arg.text.startsWith("-") || arg.text.startsWith("--") || arg.text.length < 2) continue;
        foreach (dchar c; arg.text[1 .. $])
        {
            if (c == letter) return true;
            if (shortWithValue.canFind(c)) break;
        }
    }
    return false;
}

bool hasLongOption(const Word[] args, string name, string shortWithValue, const string[] longWithValue) pure
{
    return optionWords(args, shortWithValue, longWithValue).any!(a => a.text == name || a.text.startsWith(name ~ "="));
}

private string longName(string text) pure
{
    auto body = text[2 .. $];
    auto eq = body.indexOf('=');
    return eq < 0 ? body : body[0 .. eq];
}

bool hasAbbreviatedLongOption(const Word[] args, const string[] dangerous, string shortWithValue,
    const string[] longWithValue) pure
{
    foreach (arg; optionWords(args, shortWithValue, longWithValue))
    {
        if (!arg.text.startsWith("--")) continue;
        auto name = longName(arg.text);
        if (name.length && dangerous.any!(full => full.startsWith(name))) return true;
    }
    return false;
}

bool hasAbbreviatedValueOption(const Word[] args, const string[] longWithValue) pure
{
    foreach (arg; optionWords(args, "", longWithValue))
    {
        if (!arg.text.startsWith("--")) continue;
        auto name = longName(arg.text);
        if (name.length && longWithValue.any!(f => f.startsWith("--") && f.length - 2 > name.length
                && f[2 .. $].startsWith(name)))
            return true;
    }
    return false;
}

/// The inline script an interpreter runs via `-c`/`-e`/`--eval`, if any.
bool interpreterInlineScript(const Word[] args, out Word script) pure
{
    foreach (i, arg; args)
    {
        auto t = arg.text;
        if (["-c", "-e", "-E", "-r", "--eval", "eval"].canFind(t))
        {
            if (i + 1 >= args.length) return false;
            script = args[i + 1];
            return true;
        }
        if ((t.startsWith("-c") || t.startsWith("-e") || t.startsWith("-E") || t.startsWith("-r")) && t.length > 2)
        {
            script.text = t[2 .. $];
            script.dynamic = arg.dynamic;
            return true;
        }
        if (t.startsWith("--eval="))
        {
            script.text = t[7 .. $];
            script.dynamic = arg.dynamic;
            return true;
        }
    }
    return false;
}

// ---- wrappers and containers --------------------------------------------------

immutable string[] sudoLongWithValue = ["--user", "--group", "--chdir", "--role", "--type", "--prompt", "--host",
    "--close-from", "--command-timeout"];
immutable string[] xargsLongWithValue = ["--max-args", "--max-chars", "--max-lines", "--max-procs", "--delimiter",
    "--arg-file", "--process-slot-var"];
immutable string[] timeoutLongWithValue = ["--kill-after", "--signal"];
immutable string[] dockerLongWithValue = ["--env", "--user", "--workdir", "--volume", "--publish", "--name",
    "--network", "--net", "--hostname", "--entrypoint", "--env-file", "--label", "--label-file", "--mount",
    "--add-host", "--device", "--dns", "--expose", "--link", "--log-driver", "--restart", "--memory", "--cpus",
    "--platform", "--detach-keys", "--volumes-from", "--tmpfs", "--ulimit", "--sysctl", "--cap-add", "--cap-drop",
    "--security-opt", "--pid", "--ipc", "--uts", "--group-add", "--health-cmd", "--stop-signal", "--stop-timeout",
    "--pull", "--attach", "--cidfile"];

/// Index of the command `docker|podman [container] exec|run ... CMD` runs.
bool containerCommandStart(const Word[] words, size_t from, out size_t start) pure
{
    if (from < words.length && words[from].text == "container") ++from;
    if (!(from < words.length && (words[from].text == "exec" || words[from].text == "run"))) return false;
    ++from;
    start = skipOptions(words, from, "eupvwmhl", dockerLongWithValue) + 1;
    return start < words.length;
}

/// A `-v`/`--volume`/`--mount` spec that bind-mounts a host path.
bool mountBindsHost(string spec) pure
{
    static bool pathLike(string s) pure { return s.startsWith("/") || s.startsWith(".") || s.startsWith("~"); }
    if (spec.canFind("type=bind")) return true;
    if (spec.canFind("source=") || spec.canFind("src="))
    {
        foreach (kv; spec.split(","))
        {
            if (kv.startsWith("source=") && pathLike(kv[7 .. $])) return true;
            if (kv.startsWith("src=") && pathLike(kv[4 .. $])) return true;
        }
        return false;
    }
    auto colon = spec.indexOf(':');
    return colon >= 0 && pathLike(spec[0 .. colon]);
}

/// Why a container invocation escapes the sandbox, or null.
string containerEscape(const Word[] words, size_t from) pure
{
    if (from < words.length && words[from].text == "container") ++from;
    if (!(from < words.length && (words[from].text == "exec" || words[from].text == "run"))) return null;
    ++from;
    auto i = from;
    while (i < words.length)
    {
        auto text = words[i].text;
        if (text == "--" || !text.startsWith("-") || text == "-") break;
        auto eq = text.indexOf('=');
        string name = eq >= 0 ? text[0 .. eq] : text;
        bool hasInline = eq >= 0;
        bool hasValue = hasInline || i + 1 < words.length;
        string value = hasInline ? text[eq + 1 .. $] : (i + 1 < words.length ? words[i + 1].text : null);
        if (name == "--privileged") return "--privileged";
        if (name == "--device" || name == "--cap-add" || name == "--security-opt") return name;
        if ((name == "-v" || name == "--volume" || name == "--mount") && hasValue && mountBindsHost(value))
            return format("host bind mount `%s`", value);
        if (["--pid", "--ipc", "--uts", "--userns", "--cgroupns", "--network", "--net"].canFind(name) && hasValue
            && (value == "host" || value.endsWith(":host") || value.endsWith("=host")))
            return format("%s host namespace", name);
        bool consumes = !hasInline && (name.startsWith("--")
            ? dockerLongWithValue.canFind(name)
            : shortConsumesNext(name, "eupvwmhl"));
        i += consumes ? 2 : 1;
    }
    return null;
}

size_t skipOptions(const Word[] words, size_t i, string withValue, const string[] longWithValue) pure
{
    while (i < words.length)
    {
        auto text = words[i].text;
        if (text == "--") return i + 1;
        if (!text.startsWith("-") || text == "-") break;
        bool consume = text.startsWith("--")
            ? !text.canFind('=') && longWithValue.canFind(text)
            : shortConsumesNext(text, withValue);
        i += consume ? 2 : 1;
    }
    return i;
}


/// Strip assignments, keywords and wrappers (`sudo`, `env`, `timeout`,
/// `xargs`, ...), and look inside `bash -c`, `eval`, `ssh host CMD`,
/// `find -exec` and here-documents fed to a shell, so guards and rules see
/// the commands that actually run.
void expand(const Simple simple, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    // The one place loop commands are recorded (issue #617): everything a
    // command expands to inside a loop, unrolled or not, header
    // substitutions, wrappers and nested scripts included.
    if (!ctx.loopDepth || ctx.recording)
    {
        expandCommand(simple, depth, out_, ctx);
        return;
    }
    ctx.recording = true;
    scope (exit) ctx.recording = false;
    auto before = out_.length;
    expandCommand(simple, depth, out_, ctx);
    foreach (c; out_[before .. $]) ctx.note(c);
}

/// `expand` without the loop recording.
private void expandCommand(const Simple simple, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    auto words = simple.words;
    inspectHeredocs(simple, depth, out_, ctx);
    size_t i = 0;
    void push(size_t from) { out_ ~= withWords(simple, words[(from < words.length ? from : words.length) .. $]); }
    const(Word)[] rest(size_t from) { return from < words.length ? words[from .. $] : []; }
    // Behind `env` a shell runs as a child process: the assignment dataflow
    // skips its script, so it counts as a child script too.
    bool underEnv;
    while (true)
    {
        if (i >= words.length)
        {
            // An assignment-only command keeps its static binding for the
            // guard's dataflow; a dynamic/glob value is dropped (the name is
            // marked assigned-at-run-time instead).
            push(words.all!(w => !w.dynamic && !w.glob) ? 0 : i);
            return;
        }
        auto text = words[i].text;
        if (isAssignment(text)) { ++i; continue; }
        switch (basename(text))
        {
        case "[[":
            push(i);
            return;
        case "for", "select":
            throw loopBlocked(format("cannot analyze `%s` loop variables safely", text));
        case "command":
            if (onlyLooksUp(words, i)) return;
            i = skipWrapper(words, i);
            break;
        case "env":
            i = skipEnvOptions(words, i);
            underEnv = true;
            if (i >= words.length) break;
            // A split-string's script may be attached or `=`-joined.
            auto t = words[i].text;
            string attached;
            if (t == "-S" || t == "--split-string") attached = scriptText(rest(i + 1));
            else if (t.startsWith("-S")) attached = t[2 .. $];
            else if (t.startsWith("--split-string=")) attached = t["--split-string=".length .. $];
            else break;
            ctx.childScript = true;
            parseInner(attached, depth, out_, ctx);
            return;
        case "watch":
            auto j = skipOptions(words, i + 1, "nq", []);
            if (!rest(j).length) return;
            ctx.childScript = true;
            parseInner(scriptText(rest(j)), depth, out_, ctx);
            return;
        case "eval":
            parseInner(scriptText(rest(i + 1)), depth, out_, ctx);
            return;
        case "ssh":
            auto j = skipOptions(words, i + 1, "bcDEeFIiJLlmOoPpQRSWw", []) + 1; // host
            push(i);
            if (!rest(j).length) return;
            ctx.childScript = true;
            parseInner(scriptText(rest(j)), depth, out_, ctx);
            return;
        case "bash", "sh", "zsh", "dash", "ksh", "ash", "mksh", "fish":
            if (underEnv) ctx.childScript = true;
            expandShell(simple, i, depth, out_, ctx);
            return;
        case "source", ".":
            push(i);
            if (sourcesStdin(words, i)) expandStdin(simple, depth, out_, ctx);
            return;
        case "docker", "podman":
            push(i);
            auto reason = containerEscape(words, i + 1);
            if (reason !is null)
                throw new Blocked(format("container invocation escapes the sandbox via %s: the container runtime performs "
                    ~ "this write as a separate, unsandboxed process", reason),
                    "Remove the host bind mounts and the privileged, host-namespace, device and capability options");
            if (depth >= maxExpandDepth) return;
            size_t start;
            if (containerCommandStart(words, i + 1, start))
            {
                auto inner = bare(words[start .. $]);
                if (ctx.loopDepth) checkReadonlyLoopCommand(inner, "loop", "body", ctx.writes);
                expand(inner, depth + 1, out_, ctx);
            }
            return;
        case "find":
            push(i);
            auto j = i + 1;
            while (j < words.length)
            {
                if (["-exec", "-execdir", "-ok", "-okdir"].canFind(words[j].text))
                {
                    auto start = j + 1;
                    auto end = start;
                    while (end < words.length && words[end].text != ";" && words[end].text != "+") ++end;
                    auto inner = bare(words[start .. end]);
                    // Inside a loop the inner command runs per iteration.
                    if (ctx.loopDepth) checkReadonlyLoopCommand(inner, "loop", "body", ctx.writes);
                    expand(inner, depth + 1, out_, ctx);
                    j = end;
                }
                ++j;
            }
            return;
        default:
            immutable next = skipWrapper(words, i);
            if (next > i) { i = next; break; }
            push(i);
            return;
        }
    }
}

/// The word after the keyword or wrapper command (`do`, `sudo`, `timeout 5`)
/// at `i` and its options, or `i` when there is none. `env` and
/// `command -v` need more: see `skipEnvOptions` and `onlyLooksUp`.
private size_t skipWrapper(const Word[] words, size_t i) pure
{
    switch (basename(words[i].text))
    {
    case "!", "if", "then", "else", "elif", "do", "while", "until", "{", "}", "fi", "done", "esac", "coproc",
        "nohup", "builtin", "unbuffer", "busybox":
        return i + 1;
    case "function": return i + 2;
    case "time", "command", "setsid": return skipOptions(words, i + 1, "", []);
    case "exec": return skipOptions(words, i + 1, "a", []);
    case "sudo", "doas": return skipOptions(words, i + 1, "ugCDhprtUTR", sudoLongWithValue);
    case "nice": return skipOptions(words, i + 1, "n", []);
    case "ionice": return skipOptions(words, i + 1, "cnpt", []);
    case "stdbuf": return skipOptions(words, i + 1, "ioe", []);
    case "caffeinate": return skipOptions(words, i + 1, "tw", []);
    case "xargs": return skipOptions(words, i + 1, "InPLdEsa", xargsLongWithValue);
    case "chrt":
        i = skipOptions(words, i + 1, "", []);
        return i < words.length && allDigits(words[i].text) ? i + 1 : i;
    case "timeout": return skipOptions(words, i + 1, "sk", timeoutLongWithValue) + 1; // the duration
    default: return i;
    }
}

/// Whether the `command` at `i` is a `command -v NAME`, which runs nothing.
private bool onlyLooksUp(const Word[] words, size_t i) pure
{
    return i + 1 < words.length && (words[i + 1].text == "-v" || words[i + 1].text == "-V");
}

/// The first word after the `env` at `i`, its options and its assignments:
/// the program, or the option of a split-string (`-S SCRIPT`).
private size_t skipEnvOptions(const Word[] words, size_t i) pure
{
    ++i;
    while (i < words.length)
    {
        auto t = words[i].text;
        if (t == "--") return i + 1;
        if (t.startsWith("-S") || t == "--split-string" || t.startsWith("--split-string=")) break;
        if (["-u", "-C", "--unset", "--chdir"].canFind(t)) i += 2;
        else if (t.startsWith("-") || isAssignment(t)) ++i;
        else break;
    }
    return i;
}

/// Where a shell command line (`bash [options] [-c SCRIPT | FILE]`) gets its
/// script from.
private struct ShellScript
{
    const(Word)[] inline; /// the `-c` script, if any
    bool stdin;           /// standard input
    bool operand;         /// a script file or arguments are given
}

/// ditto, for the shell at `words[at]`.
private ShellScript shellScript(const Word[] words, size_t at) pure
{
    ShellScript found;
    auto j = at + 1;
    while (j < words.length)
    {
        auto text = words[j].text;
        if (text == "--" || text == "-") { ++j; break; }
        if (!(text.startsWith("-") || text.startsWith("+"))) break;
        if (text.startsWith("--"))
        {
            j += (text == "--rcfile" || text == "--init-file") ? 2 : 1;
            continue;
        }
        auto pos = text[1 .. $].indexOf('c');
        if (pos >= 0)
        {
            found.stdin = false;
            auto attached = text[1 + pos + 1 .. $];
            if (attached.length)
            {
                Word script;
                script.text = attached;
                script.dynamic = words[j].dynamic;
                found.inline = [script];
            }
            else if (j + 1 < words.length) found.inline = words[j + 1 .. j + 2];
            return found;
        }
        if (text.startsWith("-") && text.canFind('s')) found.stdin = true;
        j += (text.endsWith("o") || text.endsWith("O")) ? 2 : 1;
    }
    found.operand = j < words.length;
    if (!found.operand || isStdinFile(words[j].text)) found.stdin = true;
    return found;
}

private bool isStdinFile(string path) pure
{
    return ["/dev/stdin", "/dev/fd/0", "/proc/self/fd/0"].canFind(path);
}

/// Whether the `source` or `.` at `words[at]` reads standard input.
private bool sourcesStdin(const Word[] words, size_t at) pure
{
    immutable file = skipOptions(words, at + 1, "", []);
    return file < words.length && isStdinFile(words[file].text);
}

/// Whether a shell runs the standard input of the command `words` as a
/// script. Only the program that runs counts, found as `expandCommand` does:
/// `echo bash` reads nothing.
private bool runsStdin(const Word[] words) pure
{
    size_t i = 0;
    while (i < words.length)
    {
        auto text = words[i].text;
        if (isAssignment(text)) { ++i; continue; }
        auto program = basename(text);
        if (shells.canFind(program)) return shellScript(words, i).stdin;
        if (program == "source" || program == ".") return sourcesStdin(words, i);
        // `xargs` reads its input itself.
        if (program == "xargs" || (program == "command" && onlyLooksUp(words, i))) return false;
        immutable next = program == "env" ? skipEnvOptions(words, i) : skipWrapper(words, i);
        if (next == i) return false;
        i = next;
    }
    return false;
}

/// Look inside the script of the shell at `simple.words[at]`.
void expandShell(const Simple simple, size_t at, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    auto words = simple.words;
    out_ ~= withWords(simple, words[at .. $]);
    auto script = shellScript(words, at);
    if (script.inline.length) parseInner(scriptText(script.inline), depth, out_, ctx);
    if (!script.stdin) return;
    immutable inspected = expandStdin(simple, depth, out_, ctx);
    if (script.operand) return;
    bool fromFile = simple.redirects.any!(r => r.op == "<" || r.op == "0<");
    if (fromFile || !inspected)
        throw new Blocked(format("`%s` reads its script from standard input (a pipe or file redirect) that cannot be "
            ~ "inspected", words[at].text), "Pass the script via `-c` or a here-document so it can be checked");
}

/// Look inside the here-documents and here-strings of `simple`, which a shell
/// runs as a script. Returns whether it has any.
private bool expandStdin(const Simple simple, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    bool found;
    foreach (h; simple.heredocs)
    {
        parseInner(h.body, depth, out_, ctx);
        found = true;
    }
    foreach (r; simple.redirects)
        if (r.op == "<<<")
        {
            parseInner(scriptText([r.target]), depth, out_, ctx);
            found = true;
        }
    return found;
}

/// Inspect expanding here-document bodies for command substitutions the
/// parent shell runs before the command starts. The rest of a body is text,
/// not shell words (issue #666).
void inspectHeredocs(const Simple simple, size_t depth, ref Simple[] out_, ref ExpandCtx ctx)
{
    foreach (h; simple.heredocs)
    {
        if (!h.expand || !(h.body.canFind("$(") || h.body.canFind('`'))) continue;
        if (depth >= maxExpandDepth) throw new Blocked("commands nest too deeply", simplifyHint);
        expandInner(heredocSubstitutions(h.body, depth)
            .orThrow!(e => new Blocked("in a here-document body: " ~ e, parseHint(e))), depth, out_, ctx);
    }
}

// ---- assignment / loop-binding collection (used by the guard) -------------------

/// Most literal values kept for one variable of a command line; past it the
/// guard refuses a destructive use of the variable rather than miss one.
enum maxKnownValues = 64;

/// The characters the shell splits unquoted expansions at unless `IFS` is set.
enum string defaultIfs = " \t\n";

/// What a variable of a command line may hold, as far as static analysis
/// knows. The analysis doesn't follow branches, subshells or child shells, so
/// a later assignment never replaces an earlier one: any of them may be the
/// value in force where the variable is used (issue #668).
struct Known
{
    /// Every literal value it may hold, without duplicates.
    string[] values;
    /// It may also hold a value computed at run time.
    bool computed;
    /// It has more than `maxKnownValues` literal values; the rest are missing.
    bool truncated;
    /// Only elements of it are assigned (`d[$i]=x`), so `$d` may still be the
    /// value it had before the line, or the one a builtin gave it.
    bool elementsOnly;
    /// It only ever holds a copy of `IFS` (`OLDIFS=$IFS`).
    bool savesIfs;

    /// Whether it surely holds `values[0]`.
    bool known() const pure nothrow => values.length == 1 && !computed && !truncated;

    /// Record one more literal value it may hold.
    void add(string value) pure
    {
        if (values.canFind(value)) return;
        if (values.length >= maxKnownValues) truncated = true;
        else values ~= value;
    }
}

/// The variables that expansions in `cmd` may assign while the shell sets it
/// up: in its words, redirect targets and expanding here-document bodies.
immutable(string)[] expansionAssigned(const Simple cmd) pure
{
    immutable(string)[] names;
    foreach (w; cmd.words) names ~= w.assignedVars;
    foreach (r; cmd.redirects) names ~= r.target.assignedVars;
    foreach (h; cmd.heredocs)
        if (h.expand) names ~= heredocAssignedVars(h.body);
    return names;
}

/// The commands nested inside `simple` that run when it does: those of its
/// `nestedScripts`, and those of its here-document bodies. A body is a script
/// only when a shell reads it; otherwise only its substitutions run, and
/// `d=x` in it is text. What can't be parsed contributes nothing.
Simple[][] nestedCommands(const Simple simple, size_t depth, bool childProcesses = true) pure
{
    Simple[][] out_;
    immutable fed = runsStdin(simple.words);
    foreach (h; simple.heredocs)
    {
        bool parsed;
        if (fed)
            foreach (inner; parseNested(h.body, depth).toOption) { out_ ~= inner; parsed = true; }
        if (!parsed && h.expand)
            foreach (inner; heredocSubstitutions(h.body, depth).toOption) out_ ~= inner;
    }
    auto scripts = nestedScripts(simple, childProcesses);
    if (fed)
        foreach (r; simple.redirects)
            if (r.op == "<<<")
            {
                try scripts ~= scriptText([r.target]);
                catch (Blocked) {}
            }
    foreach (script; scripts)
        foreach (inner; parseNested(script, depth).toOption) out_ ~= inner;
    return out_;
}

private immutable string[] shells = ["bash", "sh", "zsh", "dash", "ksh", "ash", "mksh", "fish"];

/// Script texts in the words of `simple` that the shell runs (deliberately
/// permissive; used only to collect assignments).
///
/// `childProcesses` also includes scripts run in another process (`watch`,
/// `ssh HOST`, `env -S`): their writes matter for loop bindings, but an
/// assignment there never reaches this shell, so the assignment dataflow
/// passes `false` and never trusts their values.
string[] nestedScripts(const Simple simple, bool childProcesses = true) pure
{
    auto words = simple.words;
    string[] scripts;
    bool anywhere;
    size_t i = 0;
    while (i < words.length)
    {
        if (isAssignment(words[i].text)) { ++i; continue; }
        auto b = basename(words[i].text);
        if (b == "eval")
        {
            try scripts ~= scriptText(i + 1 < words.length ? words[i + 1 .. $] : []);
            catch (Blocked) {}
            break;
        }
        // Every wrapper whose operands `expandCommand` runs as a script
        // (`watch`, `ssh HOST`, `env -S`) contributes its loop bindings too,
        // so the guard sees a nested `for d in ...` as loop-bound.
        if (!childProcesses && (b == "watch" || b == "ssh" || b == "env")) break;
        if (b == "watch" || b == "ssh")
        {
            auto j = b == "watch" ? skipOptions(words, i + 1, "nq", [])
                : skipOptions(words, i + 1, "bcDEeFIiJLlmOoPpQRSWw", []) + 1;
            if (j < words.length)
            {
                try scripts ~= scriptText(words[j .. $]);
                catch (Blocked) {}
            }
            break;
        }
        if (b == "env")
        {
            foreach (j; i + 1 .. words.length)
            {
                auto t = words[j].text;
                string script;
                if (t == "-S" || t == "--split-string")
                {
                    if (j + 1 < words.length)
                    {
                        try scripts ~= scriptText(words[j + 1 .. $]);
                        catch (Blocked) {}
                    }
                    break;
                }
                if (t.startsWith("-S") && t.length > 2) script = t[2 .. $];
                else if (t.startsWith("--split-string=")) script = t["--split-string=".length .. $];
                if (script.length) { scripts ~= script; break; }
            }
        }
        if (shells.canFind(b))
        {
            auto script = shellScript(words, i).inline;
            if (script.length)
            {
                try scripts ~= scriptText(script);
                catch (Blocked) {}
            }
            break;
        }
        // These take the command line of a shell as arguments, and a computed
        // program may be a wrapper: look at every later word.
        if (words[i].dynamic || words[i].glob || ["find", "docker", "podman"].canFind(b)) anywhere = true;
        if (anywhere) { ++i; continue; }
        if (b == "command" && onlyLooksUp(words, i)) break;
        immutable next = b == "env" ? skipEnvOptions(words, i) : skipWrapper(words, i);
        if (next == i) break; // `echo bash -c 'd=x'` runs no shell
        i = next;
    }
    return scripts;
}

private immutable string[] declBuiltins = ["export", "local", "declare", "typeset", "readonly"];

/// The assignment dataflow of `commands` (the guard's original source, loop
/// headers and assignment words intact), recursing into nested scripts
/// (`bash -c`, `eval`, shell-fed here-docs) whose assignments stay in scope.
Known[string] assignments(const Simple[] commands)
{
    Known[string] out_;
    collectAssignments(commands, 0, out_);
    return out_;
}

/// The variables that surely hold a value `assignments` finds wherever `line`
/// uses them: those that plain assignments at its very start set, before any
/// other command, branch or subshell. None when something later may unset one,
/// runs a script in a shell that may not inherit them, or has a computed name:
/// `${u}set d` may be any builtin. `expanded` are the commands without their
/// wrappers (`command ${u}set d`).
bool[string] settledVars(string line, const Simple[] commands, const Simple[] expanded = null)
{
    import std.string : strip;
    static assignment = ctRegex!("^([A-Za-z_][A-Za-z0-9_]*)=(?:\"[^\"\\\\`(]*\"|'[^']*'|[^\\s;&|()<>\"'\\\\`])*[ \\t]*(?:;|\\n|&&)");
    static bool mayUnset(const Simple c) pure
    {
        if (c.words.any!(w => w.text.canFind("unset"))) return true; // also `un\set`
        if (!c.words.length || isAssignment(c.words[0].text)) return false;
        auto name = c.words[0];
        if (name.text == "[" || name.text == "[[") return false; // reads as a wildcard
        return name.dynamic || name.glob || name.text == "trap"; // its script runs later
    }
    if (line.canFind("unset") || commands.any!mayUnset || expanded.any!mayUnset
        || commands.any!(c => nestedCommands(c, 0).length)) return null;
    bool[string] names;
    auto rest = line.strip;
    while (true)
    {
        auto m = matchFirst(rest, assignment);
        if (m.empty) return names;
        names[m[1]] = true;
        rest = m.post.strip;
    }
}

unittest
{
    import nano.option : unwrap;
    string[] s(string c)
    {
        import std.algorithm : sort;
        auto names = settledVars(c, parse(c).toOption.unwrap("test line parses")).keys;
        sort(names);
        return names;
    }
    assert(s("d=/; echo") == ["d"] && s("d=x && e='a b'\nf=\"$d y\"; echo") == ["d", "e", "f"]);
    assert(s("d=x; [ -e y ] && e=z; echo") == ["d"]);
    foreach (c; ["(d=x); echo", "d=x true; echo", "d=x | cat; echo", "d=x & echo", "d=x || e=y; echo", "true && d=x; echo",
        "d=$(x); echo", "d=x; unset d; echo", "bash -c 'd=x'; echo", "d=x; bash -c 'echo'", "d=x; eval echo", "echo",
        "d=x; u=un; ${u}set d; echo", "d=x; un\\set d; echo", "d=x; $c d; echo", "d=x; trap \"${u}set d\" DEBUG; echo", "d=x; `c` d; echo"])
        assert(s(c) == [], c);
}

void collectAssignments(const Simple[] commands, size_t depth, ref Known[string] out_)
{
    foreach (cmd; commands)
    {
        collectCommandAssignments(cmd, out_);
        if (depth >= maxExpandDepth) continue;
        foreach (inner; nestedCommands(cmd, depth, false)) collectAssignments(inner, depth + 1, out_);
    }
}

/// The variable whose expansion is all there is in `w` from `from` on (`$d`,
/// `"${d}"`), or null.
private string soleVariable(const Word w, size_t from) pure
{
    if (!w.expansionDollars.canFind(from)) return null;
    auto name = w.text[from + 1 .. $];
    if (name.startsWith("{") && name.endsWith("}")) name = name[1 .. $ - 1];
    return isShellIdentifier(name) && bareName(w, from, name) == name ? name : null;
}

/// Add what the assignments of `cmd` itself may set to `out_`.
void collectCommandAssignments(const Simple cmd, ref Known[string] out_)
{
    import std.process : environment;
    auto offset = loopCommandOffset(cmd.words);
    auto words = cmd.words[offset .. $];
    if (words.length && declBuiltins.canFind(words[0].text)) words = words[1 .. $];
    foreach (name; expansionAssigned(cmd))
    {
        auto known = &out_.require(name);
        known.computed = true;
        known.elementsOnly = known.savesIfs = false;
    }
    foreach (i, w; words)
    {
        if (!isAssignment(w.text))
        {
            if (w.text.startsWith("-")) continue;
            // `read IFS`, `printf -v IFS`: how values split is then unknown.
            // (`unset IFS` restores the default, which is always checked.)
            bool[string] written;
            if (w.text != "unset") collectLoopBodyWrites(words[i .. $], written);
            if ("IFS" in written) out_.require("IFS").computed = true;
            foreach (name, _; written)
                if (auto known = name in out_) known.savesIfs = false;
            break;
        }
        auto name = assignedName(w.text);
        // `$d` is `${d[0]}`, so `d[0]=/` may set it; `d[1]=/` doesn't.
        immutable subscripted = w.text[name.length .. $].startsWith("[");
        size_t[] operators; // where the `=` or `+=` may be
        if (!subscripted) operators = [name.length];
        else foreach (close; subscriptEnds(w.text, name.length))
        {
            auto index = w.text[name.length + 1 .. close];
            if (index.length && allDigits(index) && index.any!(c => c != '0')) continue;
            operators ~= close + 1;
        }
        if (!operators.length) continue;
        auto copied = subscripted ? null : soleVariable(w, name.length + 1);
        // `IFS=$OLDIFS` restores a value `IFS` had, which already counts.
        if (name == "IFS" && copied.length)
            if (auto saved = copied in out_)
                if (saved.savesIfs) continue;
        immutable appends = operators.any!(at => w.text[at] == '+');
        // `d+=x` extends any value `d` may hold: one from this line, else the
        // inherited one (empty when unset). The shell ignores an inherited `IFS`.
        auto prior = name in out_;
        auto held = prior !is null ? prior.values.dup : appends || subscripted ? [name == "IFS" ? defaultIfs : environment.get(name, "")] : null;
        immutable elementsOnly = subscripted && (prior is null || prior.elementsOnly);
        immutable savesIfs = copied == "IFS" && (prior is null || prior.savesIfs);
        auto known = &out_.require(name);
        known.elementsOnly = elementsOnly;
        known.savesIfs = savesIfs;
        if (w.dynamic || w.glob || appends || subscripted) known.computed = true;
        // A subscript may name another element: `d` may keep what it held.
        if (subscripted) foreach (v; held) known.add(v);
        foreach (at; operators)
        {
            immutable append = w.text[at] == '+';
            immutable valueAt = at + (append ? 2 : 1);
            // Only an expansion in the value itself hides the value: one in the
            // subscript doesn't, and an assignment never expands a glob.
            if (w.expansionDollars.any!(dollar => dollar >= valueAt)) continue;
            auto value = w.text[valueAt .. $];
            if (append) foreach (v; held) known.add(v ~ value);
            else known.add(value);
        }
    }
}

/// Names whose value cannot be trusted to a pre-loop literal, recursing into
/// nested scripts as `assignments` does.
bool[string] loopBoundVars(const Simple[] commands)
{
    bool[string] out_;
    collectLoopBoundVars(commands, 0, 0, out_);
    return out_;
}

/// `enclosingLoops` counts the loops still open around a nested script, so a
/// write inside `for x in a; do eval 'read d'; done` is loop-bound too.
void collectLoopBoundVars(const Simple[] commands, size_t depth, size_t enclosingLoops, ref bool[string] out_)
{
    size_t loopDepth = enclosingLoops;
    foreach (cmd; commands)
    {
        // Nor can the value an expansion assigns, in or out of a loop.
        foreach (name; expansionAssigned(cmd)) out_[name] = true;
        auto offset = loopCommandOffset(cmd.words);
        string head = offset < cmd.words.length && isLoopKeyword(cmd.words[offset]) ? cmd.words[offset].text : null;
        bool startsLoop = head !is null && ["for", "select", "while", "until"].canFind(head);
        bool closesLoop = head == "done" && loopDepth > enclosingLoops;
        if (startsLoop)
        {
            if ((head == "for" || head == "select") && offset + 1 < cmd.words.length)
            {
                auto v = cmd.words[offset + 1];
                if (!v.dynamic && !v.quoted && isShellIdentifier(v.text)) out_[v.text] = true;
            }
            if (head == "select") out_["REPLY"] = true;
            if (head == "while" || head == "until")
            {
                auto cond = cmd.words[offset + 1 .. $];
                auto co = loopCommandOffset(cond);
                collectLoopBodyWrites(cond[(co < cond.length ? co : cond.length) .. $], out_);
            }
            ++loopDepth;
            // A condition's nested script (`while eval 'read d'`) runs every
            // iteration: its writes are loop-bound too.
            if (depth < maxExpandDepth)
                foreach (inner; nestedCommands(cmd, depth)) collectLoopBoundVars(inner, depth + 1, loopDepth, out_);
            continue;
        }
        if (closesLoop) { --loopDepth; continue; }
        if (loopDepth > 0) collectLoopBodyWrites(cmd.words[offset .. $], out_);
        // A loop inside a nested script rebinds its variable for the
        // script's later commands.
        if (depth < maxExpandDepth)
            foreach (inner; nestedCommands(cmd, depth)) collectLoopBoundVars(inner, depth + 1, loopDepth, out_);
    }
}

private string assignedName(string text) pure
{
    auto name = text[0 .. (text.indexOf('=') < 0 ? text.length : text.indexOf('='))];
    while (name.endsWith("+")) name = name[0 .. $ - 1];
    if (name.indexOf('[') >= 0) name = name[0 .. name.indexOf('[')];
    return name;
}

private void insertReferenced(const Word w, ref bool[string] out_)
{
    foreach (n; referencedVarNames(w)) insertVarName(n, out_);
}

/// Record every variable a loop-body command writes: assignments (including a
/// declaration builtin's arguments), nested loop headers, `read`/`printf -v`/
/// `mapfile`/`unset`/`getopts`/`env` destinations and implicit `PWD` writes,
/// seeing through `builtin`/`command` wrappers (`expansionAssigned` has the
/// assigning expansions).
void collectLoopBodyWrites(const Word[] words, ref bool[string] out_)
{
    size_t i = 0;
    if (i < words.length && isLoopKeyword(words[i]) && (words[i].text == "for" || words[i].text == "select"))
    {
        if (i + 1 < words.length && !words[i + 1].dynamic && !words[i + 1].quoted && isShellIdentifier(words[i + 1].text))
            out_[words[i + 1].text] = true;
        if (words[i].text == "select") out_["REPLY"] = true;
        return;
    }
    if (i < words.length && isLoopKeyword(words[i]) && (words[i].text == "while" || words[i].text == "until"))
    {
        auto cond = words[i + 1 .. $];
        auto co = loopCommandOffset(cond);
        collectLoopBodyWrites(cond[(co < cond.length ? co : cond.length) .. $], out_);
        return;
    }
    if (i < words.length && words[i].text == "builtin")
    {
        collectLoopBodyWrites(words[i + 1 .. $], out_);
        return;
    }
    if (i < words.length && words[i].text == "command")
    {
        auto j = i + 1;
        while (j < words.length && words[j].text == "-p") ++j;
        if (j < words.length && (words[j].text == "-v" || words[j].text == "-V")) return;
        if (j < words.length && words[j].text == "--") ++j;
        collectLoopBodyWrites(words[(j < words.length ? j : words.length) .. $], out_);
        return;
    }
    if (i < words.length && declBuiltins.canFind(words[i].text))
    {
        ++i;
        foreach (w; words[i .. $])
        {
            if (w.text == "--") continue;
            if (isAssignment(w.text))
            {
                auto name = assignedName(w.text);
                if (name.length) out_[name] = true;
            }
            else if (w.dynamic) insertReferenced(w, out_);
        }
    }
    while (i < words.length && isAssignment(words[i].text))
    {
        auto name = assignedName(words[i].text);
        if (name.length) out_[name] = true;
        ++i;
    }
    if (i >= words.length) return;
    auto args = words[i + 1 .. $];
    switch (basename(words[i].text))
    {
    case "read": collectReadDestinations(args, out_); break;
    case "printf": collectPrintfDestination(args, out_); break;
    case "mapfile", "readarray":
        // Every operand may be the array (a superset; issue #617).
        out_["MAPFILE"] = true;
        foreach (a; args)
        {
            if (a.dynamic) insertReferenced(a, out_);
            else if (!a.text.startsWith("-")) insertVarName(a.text, out_);
        }
        break;
    case "unset":
        foreach (a; args)
        {
            if (a.text == "--" || (a.text.startsWith("-") && a.text.length > 1)) continue;
            if (a.dynamic) insertReferenced(a, out_);
            else insertVarName(a.text, out_);
        }
        break;
    case "cd", "pushd", "popd":
        out_["PWD"] = true;
        out_["OLDPWD"] = true;
        break;
    case "getopts":
        out_["OPTARG"] = true;
        out_["OPTIND"] = true;
        if (args.length > 1)
        {
            if (args[1].dynamic) insertReferenced(args[1], out_);
            else insertVarName(args[1].text, out_);
        }
        break;
    case "env":
        size_t j = 0;
        bool optionsDone = false;
        while (j < args.length)
        {
            auto t = args[j].text;
            if (!optionsDone && t == "--") { optionsDone = true; ++j; continue; }
            if (!optionsDone && (t == "-u" || t == "--unset"))
            {
                if (j + 1 < args.length) insertVarName(args[j + 1].text, out_);
                j += 2;
                continue;
            }
            if (!optionsDone && t.startsWith("-") && t.length > 1) { ++j; continue; }
            if (isAssignment(t))
            {
                auto name = assignedName(t);
                if (name.length) out_[name] = true;
                ++j;
                continue;
            }
            break;
        }
        break;
    default:
    }
}

void collectReadDestinations(const Word[] args, ref bool[string] out_) pure
{
    import std.conv : to;
    size_t i = 0;
    bool sawArray = false;
    while (i < args.length)
    {
        auto text = args[i].text;
        if (text == "--") { ++i; break; }
        if (!(text.startsWith("-") && text.length > 1)) break;
        auto letters = text[1 .. $].to!(dchar[]);
        size_t k = 0;
        while (k < letters.length)
        {
            auto letter = letters[k];
            if (letter == 'a')
            {
                sawArray = true;
                if (k + 1 < letters.length) insertVarName(letters[k + 1 .. $].to!string, out_);
                else
                {
                    ++i;
                    if (i < args.length) insertVarName(args[i].text, out_);
                }
                k = letters.length;
            }
            else if (readOptionTakesValue(letter))
            {
                if (k + 1 >= letters.length) ++i;
                k = letters.length;
            }
            else ++k;
        }
        ++i;
    }
    auto destinations = args[(i < args.length ? i : args.length) .. $];
    foreach (n; destinations) insertVarName(n.text, out_);
    if (!destinations.length && !sawArray) out_["REPLY"] = true;
}

void collectPrintfDestination(const Word[] args, ref bool[string] out_) pure
{
    size_t i = 0;
    while (i < args.length)
    {
        auto text = args[i].text;
        if (text == "--") break;
        if (text == "-v")
        {
            if (i + 1 < args.length) insertVarName(args[i + 1].text, out_);
            i += 2;
            continue;
        }
        if (text.startsWith("-v")) { insertVarName(text[2 .. $], out_); ++i; continue; }
        if (text.startsWith("-") && text.length > 1) { ++i; continue; }
        break;
    }
}

void insertVarName(string text, ref bool[string] out_) pure
{
    auto b = text.indexOf('[') >= 0 ? text[0 .. text.indexOf('[')] : text;
    if (isShellIdentifier(b)) out_[b] = true;
}

/// Every variable name `word` may expand (`$d`, `${d}`, `${d:-x}`), used to
/// fail closed on a computed write destination (`declare "$d=/etc"`). A literal
/// `$d` counts too.
string[] referencedVarNames(const Word word)
{
    import std.regex : matchAll;
    static re = ctRegex!(`\$\{?([A-Za-z_][A-Za-z0-9_]*)`);
    string[] names;
    foreach (m; matchAll(word.text, re)) names ~= bareName(word, m.pre.length, m[1]);
    return names;
}

/// The variable that the `$` at `at` of `word` expands: the lexer's name for a
/// bare `$name`, since the flat text of `"$d"etc` reads `$detc`; else `name`.
string bareName(const Word word, size_t at, string name) pure
{
    foreach (span; word.expansionSpans)
        if (span[0] == at) return word.text[at + 1 .. span[1]];
    return name;
}

/// Whether `word` may expand any of `names`.
bool referencesVars(const Word word, const bool[string] names)
{
    return names.length && referencedVarNames(word).any!(name => name in names);
}

/// An assignment in a script another process runs (`ssh HOST`, `watch`,
/// `env -S`) never sets this shell's variable, so the dataflow must not
/// trust it; `eval` runs in this shell and does.
unittest
{
    import nano.option : unwrap;
    foreach (c; ["ssh host 'HOME=./scratch'", "watch 'HOME=./scratch'", "env -S 'HOME=./scratch'"])
    {
        auto a = assignments(parseNested(c, 0).toOption.unwrap("test line parses"));
        assert("HOME" !in a, c);
    }
    auto e = assignments(parseNested("eval 'HOME=./scratch'", 0).toOption.unwrap("test line parses"));
    assert(e["HOME"].known && e["HOME"].values == ["./scratch"]);
}

/// Every literal value a variable may hold is kept (issue #668).
unittest
{
    import nano.option : unwrap;
    Known d(string c) { return assignments(parse(c).toOption.unwrap("test line parses"))["d"]; }
    assert(d("d=x; d=/") == Known(["x", "/"]) && !d("d=x; d=/").known);
    assert(d("d=x; d=x").known);
    assert(d("d=/; bash -c 'd=x'") == Known(["/", "x"]));
    assert(d("d=/; bash <<'EOF'\nd=x\nEOF") == Known(["/", "x"]));
    assert(d("d=$(mktemp -d)") == Known(null, true));
    assert(d("d=/; d=$(mktemp -d)") == Known(["/"], true));
    assert(d("d=/; echo ${d:=x}") == Known(["/"], true));
    assert(d("d=/u; d+=sr") == Known(["/u", "/usr"], true));
    assert(d("d=$(mktemp -d); d+=/") == Known(null, true));
    assert(d("d=x; d[0]=/") == Known(["x", "/"], true) && d("d=x; d[1]=/").known);
    assert(d("d=x; d[i=0]+=/") == Known(["x", "x/"], true));
    // An expansion in the subscript, or a glob, doesn't hide a literal value.
    foreach (index; ["$i", "${a[0]}", "a[0]", "$(echo 0)", "`echo 0`", "$((0))", "\"$i\""])
        assert(d("d=x; d[" ~ index ~ "]=/") == Known(["x", "/"], true), index);
    // Where the subscript ends isn't certain: each value it may leave counts.
    foreach (index; ["b[0]=0", "${a[0]=[}", "${a[0]=]}", "${a:+]=}", "$((a[0]=0))", "\"]=\""])
        assert(d("d=x; d[" ~ index ~ "]=/").values.canFind("/"), index);
    assert(d("d=x; d[0]=a[1]=/") == Known(["x", "a[1]=/"], true));
    assert(d("d=x; d[$i]+=/") == Known(["x", "x/"], true));
    assert(d("d=x; d[$i]=$y") == Known(["x"], true));
    assert(d("d=x; d=/*") == Known(["x", "/*"], true));
    Known ifs(string c) { return assignments(parse(c).toOption.unwrap("test line parses")).get("IFS", Known()); }
    assert(ifs("IFS=:; IFS=/") == Known([":", "/"]) && ifs("IFS= read -r d") == Known([""]));
    assert(ifs("IFS+=:") == Known([defaultIfs ~ ":"], true));
    foreach (c; ["read -r IFS", "printf -v IFS :", "command read a IFS"]) assert(ifs(c) == Known(null, true), c);
    assert(ifs("unset IFS") == Known() && ifs("echo IFS") == Known());
    // Putting a saved `IFS` back adds no value, unless the copy may have changed.
    foreach (c; ["o=$IFS; IFS=:; IFS=$o", `o="$IFS"; IFS=:; IFS="${o}"`, "local o=$IFS; IFS=:; local IFS=$o"])
        assert(ifs(c) == Known([":"]), c);
    foreach (c; ["o=$IFS; o=$x; IFS=$o", "o=$x; o=$IFS; IFS=$o", "o=$IFS; read o; IFS=$o", "o=$IFS; o+=x; IFS=$o",
        "o=$IFS; o[$i]=x; IFS=$o", "o=$IFS; echo ${o:=$x}; IFS=$o", "o=$IFS; IFS=$o$x", "o=$IFSx; IFS=$o",
        `o=$IFS; IFS="$o"x`, "IFS=$o"])
        assert(ifs(c).computed, c);
    assert(d("d[$i]=x").elementsOnly && d("d[0]=x; d[$i]=y").elementsOnly);
    foreach (c; ["d=x; d[$i]=y", "d[$i]=y; d=x", "d[$i]=y; d+=x"]) assert(!d(c).elementsOnly, c);
    string many;
    foreach (i; 0 .. maxKnownValues + 1) many ~= "d=" ~ i.to!string ~ "; ";
    assert(d(many).truncated && d(many).values.length == maxKnownValues);
}
