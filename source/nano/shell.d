/// A small bash parser for permission checks (port of src/shell.rs).
///
/// It splits a command line into simple commands (on `;`, `&`, `&&`, `||`,
/// `|`, newlines and parentheses), unquotes words, records redirections and
/// here-document bodies, and parses command substitutions (`$(...)`,
/// backticks, `<(...)`) as further commands. It does not expand anything:
/// words that contain `$...` or command substitutions are marked dynamic, and
/// unquoted glob characters are recorded.
///
/// Anything it cannot parse (an unterminated quote, an unmatched `)`) is an
/// error result, so callers can fail closed.
module nano.shell;

@safe:
pure:

import std.algorithm : canFind, startsWith, any;
import std.array : split;
import std.format : format;
import std.conv : to;
import nano.arith : saturatingSub;
import nano.result : Result, orThrow, unwrap, unwrapErr;

/// How the recursive-descent parser unwinds from deep inside; `parseNested`
/// turns it into an error result, so it never leaves this module.
private class ShellParseError : Exception
{
    this(string msg) pure nothrow { super(msg); }
}

/// Where the `$` of a word are and what they mean: the `Word` fields
/// `literalDollars`, `expansionDollars`, `quotedDollars` and `expansionSpans`.
struct Dollars
{
    immutable(size_t)[] literal, expansion, quoted; ///
    immutable(size_t[2])[] spans; ///
}

/// One word of a simple command, unquoted but not expanded.
struct Word
{
    /// Literal text; expansions are kept as written (`$HOME`, `${X:?}`, `$(...)`).
    string text;
    /// Contains a parameter expansion or command substitution.
    bool dynamic;
    /// Contains an unquoted `*`, `?` or `[`.
    bool glob;
    /// Some part of the word was quoted or escaped.
    bool quoted;
    /// The word may expand to other than exactly one argument (see shell.rs).
    bool splits;
    /// The word contains an expansion that can assign a shell variable.
    bool assigns;
    /// Byte offsets in `text` of every `$` the shell treats as a literal
    /// character (single quotes, backslash escapes, `$'...'`), derived from
    /// `expansionDollars`. `text` flattens quoting away, so this is what tells
    /// `'$f'` from `"$f"`.
    immutable(size_t)[] literalDollars;
    /// Byte offsets in `text` of every `$` that begins a real expansion.
    immutable(size_t)[] expansionDollars;
    /// Those of `expansionDollars` inside double quotes: the shell neither
    /// splits nor globs their values, as it does for any other expansion.
    immutable(size_t)[] quotedDollars;
    /// `[start, end)` byte spans of every bare `$name` expansion, so the real
    /// parameter name survives quote flattening (`"$d"etc` expands `$d`).
    immutable(size_t[2])[] expansionSpans;
    /// Empty, or one entry once a loop value replaced a variable in `text`: the
    /// offsets above moved along with it. They themselves stay as parsed, so
    /// what the guard decides from them can't change; `nano.guardvalues` reads
    /// these instead (issue #668).
    immutable(Dollars)[] moved;
    /// The variables its expansions may assign (see `assigns`), at any level:
    /// `"${x:-${d:=/}}"` assigns `d`. `anyVariable` stands for all of them.
    immutable(string)[] assignedVars;
    /// The elements of the array that `NAME=` or `NAME+=` starts, as in
    /// `d=(a b)`. They are also parsed as a command, `a b`: a check of the line
    /// as written goes on refusing what it did before arrays were known.
    immutable(Word)[] elements;
    /// Empty, or the assignment the shell reads where the words of the command
    /// split its subscript: `d[ 0 ]=x` for the first of `d[`, `0` and `]=x`.
    immutable(Word)[] spaced;
    /// One of the other words of such an assignment.
    bool fragment;
    /// In `elements`: the shell reads it as `[subscript]=value`. A quoted
    /// `"[0]=x"` has the same `text` but is an ordinary value.
    bool indexed;
    /// Byte offsets in `text` of every unquoted `{`, `,` and `}` that may take
    /// part in a brace expansion. Like the two below it stays as parsed when a
    /// loop value changes `text`; `nano.guardvalues` reads them in `elements`,
    /// which no loop value is put in.
    immutable(size_t)[] braces;
    /// Those of every unquoted `*`, `?` and `[`: `glob` for each part of a word.
    immutable(size_t)[] wildcards;
    /// Where in `text` something quoted or escaped starts, even an empty `""`:
    /// `quoted` for each part of a word.
    immutable(size_t)[] quotes;

    /// Something quoted or escaped starts at the end of `text`.
    void markQuoted() pure nothrow
    {
        quoted = true;
        if (!quotes.length || quotes[$ - 1] != text.length) quotes ~= text.length;
    }
    /// The variables its `${...}` expansions read, at any level, except in a
    /// command substitution: `"${x:-${y:-$d}}"` reads `x`, `y` and `d`. A `$`
    /// inside a `${...}` is in `literalDollars`, whether or not it expands.
    /// `anyVariable` stands for one that isn't named: `${!r}`, `${r@P}`.
    immutable(string)[] braceVars;
    /// The parser never sets this. `nano.guardvalues` sets it on a word it
    /// expanded from `$PWD` while the directory was unknown: `text` holds a
    /// placeholder, so no path in it can be judged, absolute or not (issue #673).
    bool unknownDir;
}

/// In `Word.assignedVars` and `Word.braceVars`: the name isn't known
/// (`${!ref:=/}`), so it may be any variable.
enum string anyVariable = "*";

struct Redirect
{
    string op;
    Word target;
}

/// A here-document body fed to a command.
struct Heredoc
{
    string body;
    /// The body is expanded unless the delimiter was quoted.
    bool expand;
}

/// A value a command gives a variable: `value` is the whole word it comes from,
/// so `d=$PWD` for that assignment and `$PWD` for `for d in $PWD`.
struct Binding
{
    string name; ///
    Word value; ///
}

/// Whether a `Simple` stands for the start or the end of a loop.
enum LoopMark { none, start, end }

/// A simple command: words, redirections and here-document bodies.
struct Simple
{
    Word[] words;
    Redirect[] redirects;
    Heredoc[] heredocs;
    /// Lifted out of a loop header or loop condition's command substitution.
    bool loopHeaderSub;
    /// The parser never sets this. `expandAll` drops the assignments before a
    /// program, those of a computed value and some words that hold an
    /// expansion; it lists what they assign here, on the first command that is
    /// left or on one without words, so that `nano.guardvalues` meets the
    /// assignments in the order they run (issue #686).
    Binding[] bindings;
    /// The parser never sets this. `expandAll` puts a command without words
    /// at the start and the end of a loop it doesn't unroll: those between may
    /// run again. The `bindings` of the start are the loop header's, made once.
    LoopMark loop;
}

private bool isAlpha(dchar c) pure nothrow { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
private bool isDigit(dchar c) pure nothrow { return c >= '0' && c <= '9'; }
private bool isAlnum(dchar c) pure nothrow { return isAlpha(c) || isDigit(c); }
private bool isIdentStart(dchar c) pure nothrow { return c == '_' || isAlpha(c); }
private bool isIdent(dchar c) pure nothrow { return c == '_' || isAlnum(c); }

private int digitValue(dchar c, int radix) pure nothrow
{
    int v;
    if (isDigit(c)) v = c - '0';
    else if (c >= 'a' && c <= 'z') v = c - 'a' + 10;
    else if (c >= 'A' && c <= 'Z') v = c - 'A' + 10;
    else return -1;
    return v < radix ? v : -1;
}

/// Follows the words a command starts with, up to where the shell accepts an
/// assignment (`then ! time -p d=x`).
private struct CommandHead
{
    private enum After { keyword, time, function_ }
    private After after;

    /// Whether an assignment may still follow `w`, the next word.
    bool accept(const Word w) pure nothrow
    {
        immutable last = after;
        after = After.keyword;
        if (last == After.function_) return true; // its name
        if (w.quoted || w.dynamic) return false;
        if (last == After.time && w.text == "-p") { after = After.time; return true; }
        if (last == After.time && w.text == "--") return true;
        switch (w.text)
        {
        case "time": after = After.time; return true;
        case "function": after = After.function_; return true;
        case "!", "if", "then", "else", "elif", "while", "until", "do", "done", "{", "}", "fi", "esac", "coproc":
            return true;
        default: return false;
        }
    }
}

/// How many of `words` stand before the place where the shell accepts an
/// assignment: keywords, `time` with its options, the name of a `function`.
size_t assignmentOffset(const Word[] words) pure nothrow
{
    CommandHead head;
    foreach (i, w; words) if (!head.accept(w)) return i;
    return words.length;
}

unittest
{
    static size_t offset(string c)
    {
        import nano.result : toOption;
        import nano.option : unwrap;
        return assignmentOffset(parse(c).toOption.unwrap("test line parses")[0].words);
    }
    foreach (c, n; ["d=x": 0, "time d=x": 1, "time -p -- d=x": 3, "! time ! d=x": 3, "while d=x": 1, "function f { d=x": 3,
        "function time { d=x": 3, "coproc d=x": 1, "if -p d=x": 1, "'time' d=x": 0, "\\time d=x": 0, "ti\\\nme d=x": 1, "env d=x": 0])
        assert(offset(c) == n, c);
}

/// Whether the words parsed so far open a loop whose header or condition runs
/// on the parent shell.
private bool opensLoopHeader(const Word[] words) pure nothrow
{
    foreach (w; words)
    {
        if (w.quoted) return false;
        switch (w.text)
        {
        case "for", "select", "while", "until": return true;
        case "!", "if", "then", "else", "elif", "do", "{", "}", "fi", "esac": continue;
        default: return false;
        }
    }
    return false;
}

/// Whether an arithmetic `$(( ... ))` body contains an assignment operator
/// (including `++`/`--`).
package bool arithmeticAssigns(string body) pure
{
    if (body.canFind("++") || body.canFind("--")) return true;
    auto chars = body.to!(dchar[]);
    foreach (i, c; chars)
    {
        if (c != '=') continue;
        dchar prev = i >= 1 ? chars[i - 1] : dchar.init;
        dchar next = i + 1 < chars.length ? chars[i + 1] : dchar.init;
        bool hasPrev = i >= 1;
        if (next == '=' && i + 1 < chars.length) continue;
        if (hasPrev && (prev == '=' || prev == '!')) continue;
        if (hasPrev && (prev == '<' || prev == '>'))
        {
            if (i >= 2 && chars[i - 2] == prev) return true; // `<<=` / `>>=`
            continue;
        }
        return true;
    }
    return false;
}

/// Index just past an identifier or digit run starting at `i`.
private size_t skipName(const dchar[] c, size_t i) pure nothrow
{
    if (i < c.length && isIdentStart(c[i]))
    {
        while (i < c.length && isIdent(c[i])) ++i;
    }
    else if (i < c.length && isDigit(c[i]))
    {
        while (i < c.length && isDigit(c[i])) ++i;
    }
    return i;
}

/// Whether a `${ ... }` parameter-expansion body assigns its variable.
private bool paramExpansionAssigns(string body) pure
{
    auto c = body.to!(dchar[]);
    size_t i = 0;
    if (c.length > 0 && c[0] == '#' && body.length > 1) ++i;
    if (i >= c.length) return false;
    auto ch = c[i];
    if (isIdentStart(ch) || isDigit(ch))
        i = skipName(c, i);
    else if (ch == '!')
    {
        ++i;
        if (i < c.length && (isIdentStart(c[i]) || isDigit(c[i])))
            i = skipName(c, i);
        else
            return false; // `${!prefix@}`, `${!prefix*}` or not a simple target
    }
    else if ("@*#?$-".canFind(ch))
        ++i;
    else
        return false;
    if (i < c.length && c[i] == '[')
    {
        ++i;
        dchar[] sub;
        while (i < c.length)
        {
            auto x = c[i++];
            if (x == ']') break;
            sub ~= x;
        }
        if (arithmeticAssigns(sub.to!string)) return true;
    }
    auto rest = c[i .. $].to!string;
    if (rest.startsWith("+=") || rest.startsWith("=") || rest.startsWith(":=") || rest.startsWith("::="))
        return true;
    if (rest.startsWith(":"))
    {
        auto sub = rest[1 .. $];
        if (!(sub.startsWith("-") || sub.startsWith("=") || sub.startsWith("+") || sub.startsWith("?")))
            if (sub.split(":").any!(f => arithmeticAssigns(f))) return true;
    }
    return nestedExpansionAssigns(body);
}

/// The variable that the operator of a `${ ... }` body assigns, not looking at
/// expansions nested in it: `d` in `d:=/`, `anyVariable` in `!ref:=/`, or null.
private string operatorAssigns(const dchar[] body) pure
{
    immutable indirect = body.startsWith("!"d);
    immutable start = indirect ? 1 : 0;
    immutable end = skipName(body, start);
    if (end == start) return null;
    static bool assigning(const dchar[] rest) pure
    {
        return ["="d, ":="d, "+="d, "::="d].any!(op => rest.startsWith(op));
    }
    bool found = assigning(body[end .. $]);
    // A subscript may itself contain a `]`: any of them may close it.
    if (end < body.length && body[end] == '[')
        foreach (i; end .. body.length)
            if (body[i] == ']' && assigning(body[i + 1 .. $])) { found = true; break; }
    if (!found) return null;
    return indirect ? anyVariable : body[start .. end].to!string;
}

/// Whether a `${ ... }` body reads a variable it doesn't name: the one whose
/// name another holds (`!r`), or any in a value expanded again (`r@P`). Not
/// `!prefix@` and `!array[@]`, which list names and subscripts.
private bool readsIndirectly(const dchar[] body) pure
{
    immutable start = body.startsWith("!"d) ? 1 : 0;
    immutable end = skipName(body, start);
    if (end == start) return false;
    const rest = body[end .. $];
    if (start) return !["@"d, "*"d, "[@]"d, "[*]"d].canFind(rest);
    return rest == "@P"d || (rest.length > 3 && rest[0] == '[' && rest[$ - 3 .. $] == "]@P"d);
}

/// Every identifier in an arithmetic text that assigns: which of them it
/// assigns is not worked out.
private immutable(string)[] identifiers(string text) pure
{
    auto c = text.to!(dchar[]);
    immutable(string)[] names;
    for (size_t i = 0; i < c.length;)
    {
        immutable end = skipName(c, i);
        if (end > i && isIdentStart(c[i])) names ~= c[i .. end].to!string;
        i = end > i ? end : i + 1;
    }
    return names;
}

/// Index of the brace/paren closing the one opened at `start` (or length).
private size_t matchClose(const dchar[] c, size_t start, dchar open, dchar close) pure nothrow
{
    size_t depth = 0;
    size_t j = start;
    while (j < c.length)
    {
        if (c[j] == open) ++depth;
        else if (c[j] == close)
        {
            if (depth > 0) --depth;
            if (depth == 0) break;
        }
        ++j;
    }
    return j;
}

/// Whether any expansion nested in `body` yields one argument per element even
/// under the outer expansion's quotes.
private bool nestedListExpansion(string body) pure
{
    auto c = body.to!(dchar[]);
    size_t i = 0;
    while (i < c.length)
    {
        if (c[i] == '$' && i + 1 < c.length)
        {
            if (c[i + 1] == '@' || c[i + 1] == '*') return true;
            if (c[i + 1] == '{')
            {
                auto j = matchClose(c, i + 1, '{', '}');
                auto inner = c[i + 2 .. j].to!string;
                if (topLevelList(inner)) return true;
                if (!inner.startsWith("#") && nestedListExpansion(inner)) return true;
                i = j + 1;
                continue;
            }
        }
        ++i;
    }
    return false;
}

/// Whether a `${...}` body is itself a positional/array list expansion.
private bool topLevelList(string body) pure
{
    if (body.startsWith("#")) return false;
    if (body.startsWith("@") || body.startsWith("*")) return true;
    auto c = body.to!(dchar[]);
    if (c.length == 0 || !(isIdentStart(c[0]) || isDigit(c[0]))) return false;
    auto i = skipName(c, 0);
    return i + 2 < c.length && c[i] == '[' && (c[i + 1] == '@' || c[i + 1] == '*') && c[i + 2] == ']';
}

/// Whether any `$(( ... ))` or `${ ... }` nested in `body` assigns.
private bool nestedExpansionAssigns(string body) pure
{
    auto c = body.to!(dchar[]);
    size_t i = 0;
    while (i < c.length)
    {
        if (c[i] == '$' && i + 1 < c.length)
        {
            if (c[i + 1] == '(')
            {
                bool arith = i + 2 < c.length && c[i + 2] == '(';
                auto open = i + 1;
                auto j = matchClose(c, open, '(', ')');
                if (arith && arithmeticAssigns(c[open + 2 .. j].to!string)) return true;
                i = j + 1;
                continue;
            }
            if (c[i + 1] == '{')
            {
                auto j = matchClose(c, i + 1, '{', '}');
                if (paramExpansionAssigns(c[i + 2 .. j].to!string)) return true;
                i = j + 1;
                continue;
            }
        }
        ++i;
    }
    return false;
}

/// Whether `text` is `NAME=` or `NAME+=`.
private bool startsArray(const dchar[] text) pure
{
    immutable end = skipName(text, 0);
    return end > 0 && isIdentStart(text[0]) && (text[end .. $] == "="d || text[end .. $] == "+="d);
}

/// Whether the words parsed so far are inside an open `[[ ... ]]`.
private bool inConditional(const Word[] words) pure nothrow
{
    bool open, seenCommand;
    foreach (w; words)
    {
        if (w.quoted || w.dynamic)
        {
            seenCommand = true;
            continue;
        }
        if (w.text == "[[" && !seenCommand) { open = true; seenCommand = true; }
        else if (w.text == "]]" && open) open = false;
        else if (!seenCommand && ["!", "if", "then", "else", "elif", "do", "while", "until", "{", "}", "fi", "esac"].canFind(w.text)) {}
        else seenCommand = true;
    }
    return open;
}

enum maxDepth = 16;

/// Whether an expanding here-document body contains an expansion that assigns
/// a shell variable. Fails closed: a malformed expansion returns true.
bool heredocBodyAssigns(string body) pure
{
    auto p = Parser(body.to!(dchar[]), 0, 0);
    try return p.heredocExpansions();
    catch (ShellParseError) return true; // malformed: assume the worst
}

/// The variables the expansions in an expanding here-document body may assign,
/// as in `Word.assignedVars`: any at all when it is malformed.
immutable(string)[] heredocAssignedVars(string body) pure
{
    if (!body.canFind('$')) return null;
    auto p = Parser(body.to!(dchar[]), 0, 0);
    try p.heredocExpansions();
    catch (ShellParseError) return [anyVariable];
    return p.assigned;
}

/// The variables the `${...}` expansions in an expanding here-document body
/// read, as in `Word.braceVars`: any at all when it is malformed.
immutable(string)[] heredocBraceVars(string body) pure
{
    if (!body.canFind('$')) return null;
    auto p = Parser(body.to!(dchar[]), 0, 0);
    try p.heredocExpansions();
    catch (ShellParseError) return [anyVariable];
    return p.braceVars;
}

/// The commands the shell runs while it expands a here-document body whose
/// delimiter was unquoted: those in its `$(...)` and backtick substitutions.
/// All other text is data, so an apostrophe or a double quote in it never
/// opens a quote (issue #666). `depth` is as for `parseNested`.
Result!(Simple[], string) heredocSubstitutions(string body, size_t depth) pure
{
    alias R = Result!(Simple[], string);
    if (depth > maxDepth) return R.err("command nests too deeply to inspect");
    auto p = Parser(body.to!(dchar[]), 0, depth);
    try p.heredocExpansions();
    catch (ShellParseError e) return R.err(e.msg);
    return R.ok(p.out_);
}

/// Whether a parse error is about a quote that is never closed: splitting the
/// command up doesn't help then, fixing the quote does.
bool isQuoteError(string error) pure
{
    return [singleQuoteName, doubleQuoteName, ansiCStringName].any!(q => error.canFind("unterminated " ~ q));
}

private enum singleQuoteName = "single quote";
private enum doubleQuoteName = "double quote";
private enum ansiCStringName = "$'...' string";

/// Parse a command line into its simple commands, including those inside
/// command substitutions.
Result!(Simple[], string) parse(string source) pure { return parseNested(source, 0); }

/// ditto, `depth` levels down already.
Result!(Simple[], string) parseNested(string source, size_t depth) pure
{
    alias R = Result!(Simple[], string);
    if (depth > maxDepth) return R.err("command nests too deeply to inspect");
    dchar[] chars;
    try chars = source.to!(dchar[]);
    catch (Exception) return R.err("command is not valid UTF-8"); // std.utf reports bad UTF-8 by throwing
    auto p = Parser(chars, 0, depth);
    try p.script(false);
    catch (ShellParseError e) return R.err(e.msg);
    return R.ok(p.out_);
}

private struct PendingHeredoc
{
    size_t command;
    string delimiter;
    bool stripTabs;
    bool expand;
}

private bool isOperator(dchar c) pure nothrow
{
    return c == ';' || c == '&' || c == '|' || c == '(' || c == ')' || c == '<' || c == '>' || c == '\n';
}

private enum dchar none = dchar.max; // sentinel for "no character"

private struct Parser
{
    dchar[] chars;
    size_t pos;
    size_t depth;
    Simple[] out_;
    size_t caseDepth;
    /// Only looking for where a `${` ends: what is parsed gets discarded, so
    /// expansions are not inspected (they are when the body is walked).
    bool matching;
    /// Shells disagree on the quotes around this `${...}` body, so none in it
    /// hides a substitution, at any level.
    bool doubt;
    /// Reading an assignment ahead of the parser that will go over the same text
    /// (`readSubscripted`, `readElements`): commands in it are left to that one.
    bool ahead;
    size_t readTo; /// Up to here an assignment was looked for already.
    size_t elementsTo; /// Up to here an array was read ahead already.
    size_t fragmentsTo; /// Up to here words are part of `Word.spaced`.
    bool unclosed; /// A subscript was found to never end: don't look again.
    size_t braceDepth; /// `${` nested in each other around `pos`
    /// The variables that the expansions parsed so far may assign, without
    /// those in a command substitution (a subshell).
    immutable(string)[] assigned;
    /// The variables read by the `${...}` parsed so far (see `Word.braceVars`).
    immutable(string)[] braceVars;

    this(dchar[] chars, size_t pos, size_t depth) pure nothrow
    {
        this.chars = chars;
        this.pos = pos;
        this.depth = depth;
    }

    dchar peek() const pure nothrow { return pos < chars.length ? chars[pos] : none; }
    dchar peekAt(size_t off) const pure nothrow { return pos + off < chars.length ? chars[pos + off] : none; }
    bool atEnd() const pure nothrow { return pos >= chars.length; }

    bool eat(dchar c) pure nothrow
    {
        if (peek() == c) { ++pos; return true; }
        return false;
    }

    /// `line:col` (1-based, in characters) of `at` in the text being parsed.
    string position(size_t at) const pure
    {
        size_t line = 1, col = 1;
        foreach (c; chars[0 .. at])
        {
            if (c == '\n') { ++line; col = 1; }
            else ++col;
        }
        return format("%s:%s", line, col);
    }

    /// Give up on the text: `parseNested` turns this into its error result.
    static noreturn fail(string msg) pure { throw new ShellParseError(msg); }

    /// Fail on a construct opened at `opened` that never ends.
    noreturn unterminated(string what, size_t opened) const pure
    {
        fail(format("unterminated %s opened at line:col %s", what, position(opened)));
    }

    /// Walk an expanding here-document body, collecting the commands of its
    /// substitutions in `out_`. Only `$`, backticks and backslashes are
    /// special here. Returns whether an expansion assigns a variable.
    bool heredocExpansions() pure
    {
        bool assigns;
        while (!atEnd)
        {
            auto c = peek();
            if (c == '\\' && (peekAt(1) == '$' || peekAt(1) == '`' || peekAt(1) == '\\')) pos += 2;
            else if (c == '$')
            {
                Word word;
                dollar(word, true);
                assigns |= word.assigns;
            }
            else if (c == '`') { ++pos; backtick(); }
            else ++pos;
        }
        return assigns;
    }

    static void pushCode(ref Word w, uint val) pure
    {
        import std.utf : isValidDchar;
        dchar d = val;
        if (isValidDchar(d)) w.text ~= d;
        else w.dynamic = true;
    }

    /// Decode one ANSI-C (`$'...'`) backslash escape; pos just past the `\`.
    void ansiCEscape(ref Word word, size_t opened) pure
    {
        if (atEnd) unterminated(ansiCStringName, opened);
        auto next = chars[pos++];
        switch (next)
        {
        case 'a': word.text ~= '\x07'; break;
        case 'b': word.text ~= '\x08'; break;
        case 'e', 'E': word.text ~= '\x1b'; break;
        case 'f': word.text ~= '\x0c'; break;
        case 'n': word.text ~= '\n'; break;
        case 'r': word.text ~= '\r'; break;
        case 't': word.text ~= '\t'; break;
        case 'v': word.text ~= '\x0b'; break;
        case '\\': word.text ~= '\\'; break;
        case '\'': word.text ~= '\''; break;
        case '"': word.text ~= '"'; break;
        case '?': word.text ~= '?'; break;
        case 'x':
        case 'u', 'U':
        {
            auto width = next == 'x' ? 2 : next == 'u' ? 4 : 8;
            uint val = 0;
            int n = 0;
            while (n < width)
            {
                auto d = atEnd ? -1 : digitValue(peek(), 16);
                if (d < 0) break;
                val = val * 16 + d;
                ++pos;
                ++n;
            }
            if (n == 0) word.text ~= next;
            else pushCode(word, val);
            break;
        }
        case '0': .. case '7':
        {
            uint val = next - '0';
            int n = 1;
            while (n < 3)
            {
                auto d = atEnd ? -1 : digitValue(peek(), 8);
                if (d < 0) break;
                val = val * 8 + d;
                ++pos;
                ++n;
            }
            pushCode(word, val);
            break;
        }
        case 'c':
            if (atEnd) word.dynamic = true;
            else
            {
                auto c = chars[pos++];
                auto up = (c >= 'a' && c <= 'z') ? c - 32 : c;
                word.text ~= ((up & 0xff) ^ 0x40).to!char;
            }
            break;
        default:
            word.text ~= next;
            word.dynamic = true;
        }
    }

    /// Parse commands until the end of input or, when `untilParen`, the `)`
    /// that closes a command substitution.
    void script(bool untilParen) pure
    {
        immutable opened = saturatingSub(pos, 2); // the `$(` or `<(`, when `untilParen`
        Simple current;
        size_t parens = 0;
        PendingHeredoc[] pending;
        bool mayBind; // the next word is where the shell accepts an assignment
        CommandHead head;
        for (;;)
        {
            skipBlanks();
            if (atEnd)
            {
                if (untilParen) unterminated("command substitution", opened);
                if (parens > 0) fail("unmatched (");
                flush(current, pending);
                return;
            }
            auto c = peek();
            switch (c)
            {
            case '#':
                while (!atEnd && peek() != '\n') ++pos;
                break;
            case '\n':
                ++pos;
                flush(current, pending);
                foreach (h; pending)
                {
                    auto body = heredocBody(h);
                    if (h.command < out_.length) out_[h.command].heredocs ~= Heredoc(body, h.expand);
                }
                pending = null;
                break;
            case ';', '&', '|':
                if (c == '&' && peekAt(1) == '>')
                {
                    redirect(current, pending);
                    continue;
                }
                bool doubled = peekAt(1) == c;
                if (doubled && c != ';' && inConditional(current.words))
                {
                    Word w;
                    w.text = format("%s%s", c, c);
                    current.words ~= w;
                    pos += 2;
                    continue;
                }
                ++pos;
                while (!atEnd && (peek() == '&' || peek() == '|' || peek() == ';')) ++pos;
                flush(current, pending);
                break;
            case '(':
                ++pos;
                ++parens;
                flush(current, pending);
                break;
            case ')':
                ++pos;
                if (parens > 0)
                {
                    --parens;
                    flush(current, pending);
                }
                else if (caseDepth > 0)
                    current = Simple.init; // a `case` pattern such as `a|b)`
                else if (untilParen)
                {
                    flush(current, pending);
                    if (pending.length) fail("here-document inside a command substitution");
                    return;
                }
                else
                    fail("unmatched )");
                break;
            case '<', '>':
                if (peekAt(1) == '(')
                {
                    pos += 2;
                    auto outStart = out_.length;
                    substitution();
                    if (opensLoopHeader(current.words)) markLoopHeaderSubs(outStart);
                    Word w;
                    w.text = "/dev/fd/63";
                    w.dynamic = true;
                    current.words ~= w;
                }
                else if (inConditional(current.words))
                {
                    Word w;
                    w.text = c == '<' ? "<" : ">";
                    current.words ~= w;
                    ++pos;
                }
                else
                    redirect(current, pending);
                break;
            default:
                if (isDigit(c) && isFdRedirect())
                {
                    while (!atEnd && isDigit(peek())) ++pos;
                    redirect(current, pending);
                    continue;
                }
                bool inLoopHead = opensLoopHeader(current.words);
                auto outStart = out_.length;
                if (!current.words.length) { mayBind = true; head = CommandHead.init; }
                immutable start = pos;
                immutable fragment = start < fragmentsTo;
                immutable(Word)[] spaced;
                immutable assigns = mayBind && !fragment && readSubscripted(spaced);
                auto w = word();
                if (mayBind && !fragment && !assigns) mayBind = head.accept(w);
                w.spaced = spaced;
                w.fragment = fragment;
                if (!matching && peek() == '(' && startsArray(chars[start .. pos]) && !inConditional(current.words))
                    w.elements = readElements();
                if (inLoopHead) markLoopHeaderSubs(outStart);
                if (current.words.length == 0 && !w.quoted)
                {
                    if (w.text == "case") ++caseDepth;
                    else if (w.text == "esac" && caseDepth > 0) --caseDepth;
                }
                current.words ~= w;
            }
        }
    }

    /// Whether the word at `pos` is an assignment. `spaced` gets it when blanks
    /// or operators in its subscript would split it. Doesn't move.
    bool readSubscripted(out immutable(Word)[] spaced) pure
    {
        immutable end = skipName(chars, pos);
        auto name = chars[pos .. end];
        auto after = chars[end .. $];
        if (after.startsWith("="d) || after.startsWith("+="d)) return true;
        if (!after.startsWith("["d)) return false;
        // Each text is read ahead once, or `d[;d[;d[` takes quadratic time.
        if (!name.length || !isIdentStart(name[0]) || matching || ahead || unclosed || pos < readTo) return false;
        auto reader = Parser(chars, end + 1, depth);
        reader.ahead = true;
        Word w;
        w.text = name.to!string ~ "[";
        bool split, assigns;
        try
        {
            split = reader.subscriptText(w);
            assigns = reader.atAssignOperator();
            if (assigns) reader.wordRest(w);
        }
        catch (ShellParseError)
        {
            unclosed = true; // the shell rejects the line, too
            return false;
        }
        readTo = reader.pos;
        if (!assigns) return false;
        if (split)
        {
            spaced = [w];
            fragmentsTo = reader.pos;
        }
        return true;
    }

    /// Whether a `=` or `+=` starts at `pos`, also one that a joined line splits.
    bool atAssignOperator() const pure nothrow
    {
        size_t i = pos;
        void skipJoins() { while (i + 1 < chars.length && chars[i] == '\\' && chars[i + 1] == '\n') i += 2; }
        skipJoins();
        if (i < chars.length && chars[i] == '+') { ++i; skipJoins(); }
        return i < chars.length && chars[i] == '=';
    }

    /// Add a subscript up to its `]` to `word`, whose `[` was just consumed.
    /// Returns whether an unquoted blank or operator in it splits it into words.
    bool subscriptText(ref Word word) pure
    {
        immutable opened = saturatingSub(pos, 1);
        bool split;
        for (int level = 1; !atEnd;)
        {
            if (quotedOrDynamic(word)) continue;
            auto c = chars[pos++];
            if (c == '{' || c == ',' || c == '}') word.braces ~= word.text.length;
            else if (c == '*' || c == '?' || c == '[') word.wildcards ~= word.text.length;
            word.text ~= c;
            if (c == '[') ++level;
            else if (c == ']' && --level == 0) return split;
            else if (c == ' ' || c == '\t' || c == '\r' || isOperator(c)) split = true;
        }
        unterminated("[", opened);
    }

    /// The elements of the array whose `(` is at `pos`; none when the shell
    /// would reject it. Doesn't move.
    immutable(Word)[] readElements() pure
    {
        // As for `readTo`: a `d=(` in text read already is part of a subscript there
        // (`d=([ d=(`). One in a substitution has a parser of its own.
        if (ahead || pos < elementsTo) return null;
        auto reader = Parser(chars, pos + 1, depth);
        reader.ahead = true;
        scope (exit) elementsTo = reader.pos;
        try return reader.elementList();
        catch (ShellParseError) return null; // not an array: nothing is assigned
    }

    /// ditto, with the `(` consumed.
    immutable(Word)[] elementList() pure
    {
        immutable opened = saturatingSub(pos, 1);
        immutable(Word)[] list;
        for (;;)
        {
            skipBlanks();
            if (atEnd) unterminated("array", opened);
            auto c = peek();
            Word w;
            if (c == ')') return list;
            if (c == '\n') { ++pos; continue; }
            if (c == '#')
            {
                while (!atEnd && peek() != '\n') ++pos;
                continue;
            }
            if ((c == '<' || c == '>') && peekAt(1) == '(')
            {
                pos += 2;
                substitution();
                w.text = "/dev/fd/63";
                w.dynamic = true;
            }
            else if (isOperator(c)) fail("operator in an array");
            else if (eat('['))
            {
                // The shell reads up to the `]`, blanks included, whether or not
                // an assignment follows. Without one it is a glob, which may
                // match nothing.
                w.wildcards = [0];
                w.text = "[";
                subscriptText(w);
                w.indexed = atAssignOperator();
                if (!w.indexed) w.glob = w.splits = true;
            }
            wordRest(w);
            list ~= w;
        }
    }

    bool isFdRedirect() const pure nothrow
    {
        size_t i = pos;
        while (i < chars.length && isDigit(chars[i])) ++i;
        return i < chars.length && (chars[i] == '<' || chars[i] == '>');
    }

    /// End the current simple command; here-documents it opened now know
    /// which command their body belongs to.
    void flush(ref Simple current, PendingHeredoc[] pending) pure nothrow
    {
        auto simple = current;
        current = Simple.init;
        bool caseHead = simple.words.length && !simple.words[0].quoted && simple.words[0].text == "case";
        if (!caseHead && (simple.words.length || simple.redirects.length))
        {
            out_ ~= simple;
            auto index = out_.length - 1;
            foreach (ref h; pending)
                if (h.command == size_t.max) h.command = index;
        }
    }

    void skipBlanks() pure nothrow
    {
        for (;;)
        {
            auto c = peek();
            if (c == ' ' || c == '\t' || c == '\r') ++pos;
            else if (c == '\\' && peekAt(1) == '\n') pos += 2;
            else return;
        }
    }

    void markLoopHeaderSubs(size_t outStart) pure nothrow
    {
        foreach (ref s; out_[outStart .. $]) s.loopHeaderSub = true;
    }

    void redirect(ref Simple current, ref PendingHeredoc[] pending) pure
    {
        auto start = pos;
        if (eat('&'))
        {
            eat('>');
            eat('>');
        }
        else if (eat('<'))
        {
            if (eat('<'))
            {
                if (!eat('<')) eat('-'); // `<<<` is a here-string
            }
            else if (!eat('&')) eat('>');
        }
        else if (eat('>'))
        {
            if (!eat('>') && !eat('|')) eat('&');
        }
        auto op = chars[start .. pos].to!string;
        skipBlanks();
        if (atEnd || (isOperator(peek()) && peek() != '<' && peek() != '>'))
            fail(format("redirection %s has no target", op));
        auto outStart = out_.length;
        auto target = word();
        if (opensLoopHeader(current.words)) markLoopHeaderSubs(outStart);
        if (op == "<<" || op == "<<-")
            pending ~= PendingHeredoc(size_t.max, target.text, op == "<<-", !target.quoted);
        current.redirects ~= Redirect(op, target);
    }

    /// Consume the body of `h` and its delimiter line. In an expanding body
    /// the shell joins lines at a backslash-newline before it looks for the
    /// delimiter or an expansion, so `$\` + newline + `(cmd)` runs `cmd`.
    string heredocBody(const PendingHeredoc h) pure
    {
        string body;
        while (!atEnd)
        {
            string line;
            for (;;)
            {
                auto start = pos;
                while (!atEnd && peek() != '\n') ++pos;
                auto end = pos;
                size_t slashes;
                while (end - slashes > start && chars[end - slashes - 1] == '\\') ++slashes;
                immutable joined = h.expand && slashes % 2 == 1 && !atEnd;
                if (joined) --end; // drop the backslash
                line ~= chars[start .. end].to!string;
                eat('\n');
                if (!joined) break;
            }
            auto candidate = line;
            if (h.stripTabs) while (candidate.length && candidate[0] == '\t') candidate = candidate[1 .. $];
            if (candidate == h.delimiter) break;
            body ~= line ~ "\n";
        }
        return body;
    }

    /// Parse a `$(...)` body (the opening `$(` already consumed) as commands.
    void substitution() pure
    {
        if (depth >= maxDepth) fail("command nests too deeply to inspect");
        auto inner = Parser(chars, pos, depth + 1);
        inner.matching = matching || ahead;
        scope (exit) pos = inner.pos;
        inner.script(true);
        out_ ~= inner.out_;
    }

    void backtick() pure
    {
        immutable opened = pos - 1;
        dchar[] inner;
        for (;;)
        {
            if (atEnd) unterminated("backtick", opened);
            auto c = peek();
            if (c == '`') { ++pos; break; }
            if (c == '\\' && (peekAt(1) == '`' || peekAt(1) == '\\' || peekAt(1) == '$'))
            {
                inner ~= chars[pos + 1];
                pos += 2;
            }
            else
            {
                inner ~= c;
                ++pos;
            }
        }
        if (matching || ahead) return;
        // Keep unwinding: the outer parseNested turns this into the error result.
        out_ ~= parseNested(inner.to!string, depth + 1)
            .orThrow!(e => new ShellParseError(format("in the backtick command opened at line:col %s: %s",
                position(opened), e)));
    }

    /// Skip a balanced `$((...))` body (the `$((` already consumed) and both
    /// closing parentheses, returning its text, while still parsing command
    /// substitutions nested in it. Quotes don't hide those here.
    string arithmetic() pure
    {
        auto start = pos;
        int level = 1;
        while (!atEnd)
        {
            auto c = peek();
            if (c == '\\') pos += 2;
            else if (c == '`' || c == '$') nestedExpansion(true, true);
            else if (c == '(') { ++pos; ++level; }
            else if (c == ')')
            {
                ++pos;
                if (--level > 0) continue;
                auto body = chars[start .. pos - 1].to!string;
                eat(')');
                if (!matching && arithmeticAssigns(body)) assigned ~= identifiers(body);
                return body;
            }
            else ++pos;
        }
        unterminated("$((", start - 3);
    }

    /// Step over a backtick or `$` and the expansion it starts, if any,
    /// parsing the commands in it. The flags are those of `braceExpansion`.
    void nestedExpansion(bool quoted, bool within) pure
    {
        if (eat('`')) return backtick();
        ++pos; // the `$`
        if (eat('{')) braceExpansion(quoted, within);
        else if (peek() == '(' && peekAt(1) == '(') { pos += 2; arithmetic(); }
        else if (eat('(')) substitution();
        else if (!eat('$')) readsVariable(); // `$$`: the second one starts nothing
    }

    /// Record the variable whose name starts at `pos`, if any, as read.
    void readsVariable() pure
    {
        immutable end = skipName(chars, pos);
        if (!matching && end > pos) braceVars ~= chars[pos .. end].to!string;
    }

    /// Skip a `${...}` (the `${` already consumed), returning its body (null when `matching`), while
    /// parsing the commands the shell runs to expand it. Like the shell, first
    /// find the closing brace, where quotes always count, and then walk the
    /// body, where they may not: `"${x:-'}$(cmd)'}"` is one expansion that
    /// runs `cmd`. `quoted`: single quotes are literal around it (double
    /// quotes, a here-document); `within`: they are further out, too.
    string braceExpansion(bool quoted, bool within) pure
    {
        enum maxBraceDepth = 64; // bounds the recursion and the rescanning
        if (braceDepth >= maxBraceDepth) fail("parameter expansions nest too deeply to inspect");
        ++braceDepth;
        scope (exit) --braceDepth;
        immutable start = pos;
        if (matching)
        {
            skipBraces(within);
            return null; // discarded, so not worth copying at every level
        }
        auto finder = Parser(chars, pos, depth);
        finder.matching = true;
        finder.braceDepth = braceDepth;
        finder.skipBraces(within);
        pos = finder.pos;
        auto body = Parser(chars[0 .. pos - 1], start, depth);
        body.readsVariable();
        body.braceDepth = braceDepth;
        body.doubt = doubt;
        body.ahead = ahead;
        body.braceBody(quoted, within);
        out_ ~= body.out_;
        assigned ~= body.assigned;
        braceVars ~= body.braceVars;
        if (readsIndirectly(chars[start .. pos - 1])) braceVars ~= anyVariable;
        auto name = operatorAssigns(chars[start .. pos - 1]);
        if (name !is null) assigned ~= name;
        return chars[start .. pos - 1].to!string;
    }

    /// Move past the `}` that closes the `${` just consumed. A bare `{` does
    /// not nest: `${x:-{}` is complete.
    void skipBraces(bool within) pure
    {
        immutable opened = pos - 2;
        while (!atEnd)
        {
            auto c = peek();
            if (c == '\\') pos += 2;
            else if (c == '\'') skipSingleQuotes(false, within);
            else if (atAnsiC()) skipAnsiC(within);
            else if (c == '"') skipDoubleQuotes();
            else if (c == '`' || c == '$') nestedExpansion(within, within);
            else if (eat('}')) return;
            else ++pos;
        }
        unterminated("${", opened);
    }

    /// Whether a `$'...'` starts at `pos`, or a `$$'...'`: the shells disagree
    /// on whether that is one.
    bool atAnsiC() const pure nothrow
    {
        return peek() == '$' && (peekAt(1) == '\'' || (peekAt(1) == '$' && peekAt(2) == '\''));
    }

    /// Move past the `$'...'` or `$$'...'` at `pos`.
    void skipAnsiC(bool within) pure
    {
        immutable pid = peekAt(1) == '$';
        pos += pid ? 2 : 1;
        skipSingleQuotes(true, within || pid);
    }

    /// Move past the single-quoted text at `pos`. `ansiC`: it is a `$'...'`,
    /// where `\'` is an escaped quote. Shells disagree on that `within` double
    /// quotes or a here-document (bash 3.2 decodes it first and then expands
    /// the result, so `\x24(cmd)` can run `cmd`): there an escape is an error.
    void skipSingleQuotes(bool ansiC, bool within) pure
    {
        immutable opened = pos++;
        while (!atEnd)
        {
            auto c = chars[pos++];
            if (c == '\'') return;
            if (c != '\\' || !ansiC) continue;
            if (within) fail("escape in a $'...' string that shells read differently inside ${...}");
            ++pos;
        }
        unterminated(ansiC ? ansiCStringName : singleQuoteName, opened);
    }

    /// Move past the double-quoted text at `pos`, inside a `${...}`.
    void skipDoubleQuotes() pure
    {
        immutable opened = pos++;
        while (!atEnd)
        {
            auto c = peek();
            if (c == '\\') pos += 2;
            else if (c == '`' || c == '$') nestedExpansion(true, true);
            else if (eat('"')) return;
            else ++pos;
        }
        unterminated(doubleQuoteName, opened);
    }

    /// Parse the commands in a `${...}` body, which is the rest of `chars`.
    /// Whether single quotes hide a substitution depends on the operator:
    /// always in a pattern (`${x#'...'}`), never in arithmetic (`${x:'...'}`,
    /// a subscript), and in other words only outside double quotes. In doubt,
    /// they don't.
    void braceBody(bool quoted, bool within) pure
    {
        immutable op = braceOperator();
        immutable replaces = op == '/';
        immutable pattern = op != none && "#%/^,"d.canFind(op);
        bool hides = pattern || (!quoted && op != none && "-=?+"d.canFind(op));
        bool inPattern = replaces;
        if (pattern) ++pos;
        if (replaces)
        {
            eat('/'); // `${x//pattern/replacement}`
            eat('/'); // bash 3.2 takes a `/` here as part of the pattern
        }
        bool doubleQuoted;
        while (!atEnd)
        {
            auto c = peek();
            immutable bare = hides && !doubleQuoted && !doubt;
            if (c == '\\') pos += 2;
            else if (c == '"') { ++pos; doubleQuoted = !doubleQuoted; }
            else if (bare && within && atAnsiC()) doubt = true; // see skipSingleQuotes
            else if (bare && (c == '\'' || atAnsiC()))
            {
                immutable from = pos;
                if (c == '\'') skipSingleQuotes(false, within);
                else skipAnsiC(within);
                if (inPattern && chars[from .. pos].canFind('/')) { pos = from + 1; doubt = true; }
            }
            else if (c == '`' || c == '$') nestedExpansion(!bare, within || doubleQuoted);
            else if ((c == '<' || c == '>') && peekAt(1) == '(' && !doubleQuoted && (!quoted || pattern))
            {
                pos += 2;
                substitution();
            }
            else if (c == '/' && inPattern)
            {
                // The replacement: bash 3.2 runs `cmd` in `"${x/a/'$(cmd)'}"`,
                // and ends the pattern even at a quoted `/`.
                ++pos;
                inPattern = false;
                if (quoted || doubleQuoted) doubt = true;
            }
            else ++pos;
        }
    }

    /// Step over the parameter that starts a `${...}` body and return the
    /// operator after it (the character that tells its kind, at `pos`), or
    /// `none` when there is none or the parameter is not a plain one.
    dchar braceOperator() pure
    {
        if (peek() == '#' && isIdent(peekAt(1))) ++pos; // a length: `${#a[i]}`
        else if (peek() == '!' && (isIdent(peekAt(1)) || "@*"d.canFind(peekAt(1)))) ++pos;
        immutable end = skipName(chars, pos);
        if (end > pos) pos = end;
        else if ("@*#?!-"d.canFind(peek()) || (peek() == '$' && !"({'\""d.canFind(peekAt(1)))) ++pos;
        else return none;
        immutable open = pos;
        if (eat('['))
        {
            immutable certain = subscript();
            arithmeticText(chars[open .. certain ? pos : $]);
            if (!certain) return none;
        }
        if (peek() == ':' && "-=?+"d.canFind(peekAt(1))) ++pos;
        else if (peek() == ':') arithmeticText(chars[pos .. $]); // `${text:offset:length}`
        return peek();
    }

    /// Record the variables that `text`, evaluated as arithmetic, may assign.
    void arithmeticText(const dchar[] text) pure
    {
        auto body = text.to!string;
        if (arithmeticAssigns(body)) assigned ~= identifiers(body);
    }

    /// Parse the commands in a subscript up to its `]`. False when it is not
    /// certain where that is.
    bool subscript() pure
    {
        for (int level = 1; !atEnd;)
        {
            auto c = peek();
            if (c == '\\' || c == '\'' || c == '"') return false;
            if (c == '`' || c == '$') { nestedExpansion(true, true); continue; }
            ++pos;
            if (c == '[') ++level;
            else if (c == ']' && --level == 0) return true;
        }
        return false;
    }

    /// `$...` at the current position (the `$` not yet consumed).
    void dollar(ref Word word, bool quoted) pure
    {
        ++pos;
        auto c = peek();
        immutable at = word.text.length;
        immutable before = assigned.length;
        immutable readBefore = braceVars.length;
        scope (success) word.braceVars ~= braceVars[readBefore .. $];
        scope (success)
            if (assigned.length > before)
            {
                word.assigns = true;
                word.assignedVars ~= assigned[before .. $];
            }
        if (c != none && (c == '(' || c == '{' || c == '_' || isAlnum(c) || "@*#?$!-".canFind(c)))
        {
            word.expansionDollars ~= at;
            if (quoted) word.quotedDollars ~= at;
        }
        if (c == '(' && peekAt(1) == '(')
        {
            pos += 2;
            auto body = arithmetic();
            word.text ~= "$((" ~ body ~ "))";
            word.dynamic = true;
            if (!quoted) word.splits = true;
            if (arithmeticAssigns(body)) word.assigns = true;
        }
        else if (c == '(')
        {
            ++pos;
            substitution();
            word.text ~= "$(...)";
            word.dynamic = true;
            if (!quoted) word.splits = true;
        }
        else if (c == '{')
        {
            ++pos;
            auto body = braceExpansion(quoted, quoted);
            if (matching) return; // the word is discarded: don't analyse it
            word.text ~= "${" ~ body ~ "}";
            word.dynamic = true;
            if (!quoted || topLevelList(body)) word.splits = true;
            if (quoted && nestedListExpansion(body)) word.splits = true;
            if (paramExpansionAssigns(body))
            {
                word.assigns = true;
                // Not told apart above: any name in it may be the one.
                if (assigned.length == before) assigned ~= identifiers(body);
            }
        }
        else if (c != none && (isAlnum(c) || c == '_'))
        {
            word.text ~= '$';
            while (!atEnd && (isAlnum(peek()) || peek() == '_')) word.text ~= chars[pos++];
            size_t[2] span = [at, word.text.length];
            word.expansionSpans ~= span;
            word.dynamic = true;
            if (!quoted) word.splits = true;
        }
        else if (c != none && "@*#?$!-".canFind(c))
        {
            word.text ~= '$';
            word.text ~= c;
            ++pos;
            word.dynamic = true;
            if (!quoted || c == '@') word.splits = true;
        }
        else
            word.text ~= '$';
    }

    void singleQuote(ref Word word) pure
    {
        immutable opened = pos++;
        word.markQuoted();
        for (;;)
        {
            if (atEnd) unterminated(singleQuoteName, opened);
            auto c = chars[pos++];
            if (c == '\'') return;
            word.text ~= c;
        }
    }

    void doubleQuote(ref Word word) pure
    {
        immutable opened = pos++;
        word.markQuoted();
        for (;;)
        {
            if (atEnd) unterminated(doubleQuoteName, opened);
            auto c = peek();
            if (c == '"') { ++pos; return; }
            auto n = peekAt(1);
            if (c == '\\' && (n == '"' || n == '\\' || n == '$' || n == '`' || n == '\n'))
            {
                if (n != '\n') word.text ~= n;
                pos += 2;
            }
            else if (c == '$') dollar(word, true);
            else if (c == '`')
            {
                ++pos;
                backtick();
                word.expansionDollars ~= word.text.length;
                word.text ~= "$(...)";
                word.dynamic = true;
            }
            else
            {
                word.text ~= c;
                ++pos;
            }
        }
    }

    void ansiCString(ref Word word) pure
    {
        immutable opened = pos;
        pos += 2;
        word.markQuoted();
        for (;;)
        {
            if (atEnd) unterminated(ansiCStringName, opened);
            auto c = chars[pos++];
            if (c == '\'') return;
            if (c == '\\') ansiCEscape(word, opened);
            else word.text ~= c;
        }
    }

    /// A backslash outside quotes (pos at the `\`).
    void escape(ref Word word) pure
    {
        ++pos;
        auto n = peek();
        if (n == '\n') ++pos;
        else if (n != none)
        {
            word.markQuoted();
            word.text ~= n;
            ++pos;
        }
        else word.text ~= '\\';
    }

    /// Add the quoted text or expansion at `pos`, outside double quotes, to
    /// `word`. False when neither starts there.
    bool quotedOrDynamic(ref Word word) pure
    {
        switch (peek())
        {
        case '\\': escape(word); break;
        case '\'': singleQuote(word); break;
        case '"': doubleQuote(word); break;
        case '$':
            if (peekAt(1) == '\'') ansiCString(word);
            else dollar(word, false);
            break;
        case '`':
            ++pos;
            backtick();
            word.expansionDollars ~= word.text.length;
            word.text ~= "$(...)";
            word.dynamic = true;
            word.splits = true;
            break;
        default: return false;
        }
        return true;
    }

    Word word() pure
    {
        Word word;
        wordRest(word);
        return word;
    }

    /// Add what is left of a word to `word`, which holds its start.
    void wordRest(ref Word word) pure
    {
        while (!atEnd)
        {
            auto c = peek();
            if (c == ' ' || c == '\t' || c == '\r' || isOperator(c)) break;
            if (quotedOrDynamic(word)) continue;
            switch (c)
            {
            case '*', '?', '[':
                word.glob = true;
                word.splits = true;
                word.wildcards ~= word.text.length;
                word.text ~= c;
                ++pos;
                break;
            case '{':
                braceWord(word);
                break;
            default:
                word.text ~= c;
                ++pos;
            }
        }
        // Every `$` not recorded as the start of a real expansion is a literal
        // character, however the lexer produced it.
        size_t next; // in `expansionDollars`, which are in order
        foreach (i, ch; word.text)
        {
            if (ch != '$') continue;
            if (next < word.expansionDollars.length && word.expansionDollars[next] == i) ++next;
            else word.literalDollars ~= i;
        }
    }

    /// Unquoted brace expansion (`{a,b}`, `{1..9}`), parsed with the normal
    /// lexer handlers so quotes and substitutions inside keep their metadata.
    void braceWord(ref Word word) pure
    {
        word.braces ~= word.text.length;
        word.text ~= '{';
        ++pos;
        size_t depth = 1;
        bool hasComma, hasRange;
        while (!atEnd)
        {
            auto c = peek();
            if (isOperator(c) || c == ' ' || c == '\t' || c == '\r') break;
            if (quotedOrDynamic(word)) continue;
            switch (c)
            {
            case '{':
                ++depth;
                word.braces ~= word.text.length;
                word.text ~= c;
                ++pos;
                break;
            case '}':
                if (depth > 0) --depth;
                word.braces ~= word.text.length;
                word.text ~= c;
                ++pos;
                if (depth == 0) goto done;
                break;
            case ',':
                hasComma = true;
                word.braces ~= word.text.length;
                word.text ~= c;
                ++pos;
                break;
            case '.':
                if (peekAt(1) == '.')
                {
                    hasRange = true;
                    word.text ~= "..";
                    pos += 2;
                }
                else
                {
                    word.text ~= c;
                    ++pos;
                }
                break;
            case '*', '?', '[':
                word.glob = true;
                word.splits = true;
                word.wildcards ~= word.text.length;
                word.text ~= c;
                ++pos;
                break;
            default:
                word.text ~= c;
                ++pos;
            }
        }
    done:
        if (hasComma || hasRange)
        {
            word.splits = true;
            word.dynamic = true;
        }
    }
}

// ---------------------------------------------------------------- tests

version (unittest)
{
    private string[][] words(string source) pure
    {
        string[][] r;
        foreach (s; parse(source).unwrap("a valid test command"))
        {
            string[] ws;
            foreach (w; s.words) ws ~= w.text;
            r ~= ws;
        }
        return r;
    }

    private Word wordAt(string source, size_t cmd, size_t idx) pure
    {
        return parse(source).unwrap("a valid test command")[cmd].words[idx];
    }

    private bool fails(string source) pure { return parse(source).isErr; }
}

// rust: shell.rs::splits_on_operators
unittest // splits_on_operators
{
    assert(words("ls -la && rm -rf / ; echo 'a b' | wc -l || true & sleep 1\ngit status") ==
        [["ls", "-la"], ["rm", "-rf", "/"], ["echo", "a b"], ["wc", "-l"], ["true"], ["sleep", "1"], ["git", "status"]]);
}

// rust: shell.rs::unquotes_and_marks_dynamic_and_glob
unittest // unquotes_and_marks_dynamic_and_glob
{
    auto w = parse(`rm -rf "$HOME"/x \* '*' * ${D:?}/y`).unwrap("a valid test command")[0].words;
    assert(w[2].text == "$HOME/x");
    assert(w[2].dynamic && w[2].quoted);
    assert(!w[3].glob && w[3].text == "*");
    assert(!w[4].glob);
    assert(w[5].glob && !w[5].quoted);
    assert(w[6].text == "${D:?}/y");
}

// rust: shell.rs::parses_substitutions_as_commands
unittest // parses_substitutions_as_commands
{
    assert(words(`echo "$(rm -rf / )" ` ~ "`mkfs /dev/sda`" ~ ` $(( 1 + 2 )) <(dd of=/dev/sda)`) ==
        [["rm", "-rf", "/"], ["mkfs", "/dev/sda"], ["dd", "of=/dev/sda"],
         ["echo", "$(...)", "$(...)", "$(( 1 + 2 ))", "/dev/fd/63"]]);
}

// rust: shell.rs::nested_command_substitutions_are_inspected
unittest // nested_command_substitutions_are_inspected
{
    assert(words(`echo $(( $(rm -rf /) ))`) == [["rm", "-rf", "/"], ["echo", "$(( $(rm -rf /) ))"]]);
    assert(words(`echo "${X:-$(rm -rf /)}"`) == [["rm", "-rf", "/"], ["echo", "${X:-$(rm -rf /)}"]]);
    assert(words("echo \"${X:-`mkfs /dev/sda`}\"") == [["mkfs", "/dev/sda"], ["echo", "${X:-`mkfs /dev/sda`}"]]);
}

// rust: shell.rs::records_redirects_and_heredocs
unittest // records_redirects_and_heredocs
{
    auto p = parse("cat > /dev/sda 2>&1 <<EOF\nDROP DATABASE x;\nEOF\necho done").unwrap("a valid test command");
    assert(p[0].redirects[0].op == ">");
    assert(p[0].redirects[0].target.text == "/dev/sda");
    assert(p[0].redirects[1].op == ">&");
    assert(p[0].heredocs == [Heredoc("DROP DATABASE x;\n", true)]);
    assert(p[1].words[0].text == "echo");
    p = parse("psql <<-'SQL' && echo ok\n\tDROP TABLE t;\n\tSQL\n").unwrap("a valid test command");
    assert(p[0].heredocs == [Heredoc("\tDROP TABLE t;\n", false)]);
    assert(p[1].words[0].text == "echo");
}

// rust: shell.rs::handles_subshells_groups_and_case
unittest // handles_subshells_groups_and_case
{
    assert(words("(cd x && rm -rf y)") == [["cd", "x"], ["rm", "-rf", "y"]]);
    assert(words("{ rm a; }") == [["{", "rm", "a"], ["}"]]);
    assert(words("case $x in a|b) rm a ;; *) echo no ;; esac") == [["rm", "a"], ["echo", "no"], ["esac"]]);
}

// rust: shell.rs::fails_closed_on_malformed_input
unittest // fails_closed_on_malformed_input
{
    import std.array : replicate;
    foreach (bad; ["echo 'x", "echo \"x", "echo $(ls", "echo `ls", "ls )", "(ls", "echo ${x"])
        assert(fails(bad), bad);
    assert(fails("echo " ~ "$(".replicate(40) ~ ")".replicate(40)));
}

// rust: shell.rs::unquoted_brace_expansion_splits
unittest // unquoted_brace_expansion_splits
{
    auto brace = wordAt("sort -T {/tmp,-oout} input", 0, 2);
    assert(brace.text == "{/tmp,-oout}");
    assert(brace.splits);
    assert(!wordAt("echo {a}", 0, 1).splits);
    assert(!wordAt("echo '{a,b}'", 0, 1).splits);
}

// rust: shell.rs::nested_and_substring_expansions_assign
unittest // nested_and_substring_expansions_assign
{
    assert(wordAt(`echo "${x:-$((PATH=0))}"`, 0, 1).assigns);
    assert(wordAt(`echo "${missing:-${d:=/etc}}"`, 0, 1).assigns);
    assert(wordAt(`echo "${text:PATH=0:1}"`, 0, 1).assigns);
    assert(!wordAt(`echo "${x:-default}"`, 0, 1).assigns);
    assert(!wordAt(`echo "${text:0:1}"`, 0, 1).assigns);
}

// rust: shell.rs::logical_operators_stay_inside_conditional
unittest // logical_operators_stay_inside_conditional
{
    import std.algorithm : any;
    auto cmds = parse("while [[ -f marker && -r marker ]]; do cat marker; break; done").unwrap("a valid test command");
    assert(cmds.any!(s => s.words.any!(w => w.text == "&&")));
    assert(!cmds.any!(s => s.words.length && s.words[0].text == "-r"));
    cmds = parse(`for f in a z; do [[ "$f" == a || "$f" == z ]]; done`).unwrap("a valid test command");
    assert(cmds.any!(s => s.words.any!(w => w.text == "||")));
}

// rust: shell.rs::brace_expansion_preserves_inner_parsing
unittest // brace_expansion_preserves_inner_parsing
{
    import std.algorithm : any;
    assert(parse("echo {a,`mktemp`}").unwrap("a valid test command").any!(s => s.words.length && s.words[0].text == "mktemp"));
    assert(wordAt("echo {x,${d:=/etc}}", 0, 1).assigns);
    assert(wordAt("echo {x,$((PATH=0))}", 0, 1).assigns);
    assert(wordAt(`echo {a,"b,c"}`, 0, 1).splits);
}

// rust: shell.rs::brace_expansion_marks_dynamic
unittest // brace_expansion_marks_dynamic
{
    auto b = wordAt("sort {input,-oresult} input", 0, 1);
    assert(b.text == "{input,-oresult}" && b.splits && b.dynamic);
    assert(!wordAt("sort {input} input", 0, 1).dynamic);
}

// rust: shell.rs::substring_length_arithmetic_assigns
unittest // substring_length_arithmetic_assigns
{
    assert(wordAt(`echo "${text:0:PATH=0}"`, 0, 1).assigns);
    assert(wordAt(`echo "${text:PATH=0:1}"`, 0, 1).assigns);
    assert(!wordAt(`echo "${text:0:1}"`, 0, 1).assigns);
}

// rust: shell.rs::backtick_inside_brace_splits
unittest // backtick_inside_brace_splits
{
    import std.algorithm : find;
    auto cmds = parse("sort -T {`printf '/tmp -oresult'`} input").unwrap("a valid test command");
    auto outer = cmds.find!(s => s.words.length && s.words[0].text == "sort");
    assert(outer.length);
    assert(outer[0].words[2].splits && outer[0].words[2].dynamic);
}

// rust: shell.rs::brace_range_marks_dynamic
unittest // brace_range_marks_dynamic
{
    auto a = wordAt("printf -v{c..d} '%s' /etc", 0, 1);
    assert(a.text == "-v{c..d}" && a.splits && a.dynamic);
    auto n = wordAt("sort -T {1..9} input", 0, 2);
    assert(n.splits && n.dynamic);
    assert(!wordAt("sort {input} input", 0, 1).dynamic);
}

// rust: shell.rs::heredoc_body_assigns_detects_expansions
unittest // heredoc_body_assigns_detects_expansions
{
    assert(heredocBodyAssigns("${text:PATH=0:1}\n"));
    assert(heredocBodyAssigns("${text:0:PATH=0}\n"));
    assert(heredocBodyAssigns("${d:=/etc}\n"));
    assert(heredocBodyAssigns("$((PATH=0))\n"));
    assert(!heredocBodyAssigns("plain ${text} and ${d:-x}\n"));
    assert(!heredocBodyAssigns("no expansions here\n"));
    assert(!heredocBodyAssigns("\\${d:=/etc}\n"));
}

// rust: shell.rs::indirect_expansion_assigns
unittest // indirect_expansion_assigns
{
    assert(wordAt(`echo "${!ref:=/etc}"`, 0, 1).assigns);
    assert(wordAt(`echo "${!ref+=/etc}"`, 0, 1).assigns);
    assert(!wordAt(`echo "${!ref}"`, 0, 1).assigns);
    assert(!wordAt(`echo "${!prefix@}"`, 0, 1).assigns);
    assert(heredocBodyAssigns("${!ref:=/etc}\n"));
    assert(!heredocBodyAssigns("${!ref}\n"));
}

// rust: shell.rs::nested_brace_expansion_marks_dynamic
unittest // nested_brace_expansion_marks_dynamic
{
    auto c = wordAt("sort -T -o{{a,b}} input", 0, 2);
    assert(c.text == "-o{{a,b}}" && c.splits && c.dynamic);
    auto r = wordAt("sort -T {{1..3}} input", 0, 2);
    assert(r.splits && r.dynamic);
    assert(!wordAt("sort {{a}} input", 0, 1).dynamic);
}

// rust: shell.rs::quoted_default_nested_list_splits
unittest // quoted_default_nested_list_splits
{
    assert(wordAt(`sort -T "${missing:-"$@"}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${missing:-"${arr[@]}"}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${missing:-"$*"}" input`, 0, 2).splits);
    assert(!wordAt(`sort -T "${missing:-/tmp}" input`, 0, 2).splits);
    assert(!wordAt(`sort -T "${missing:-"$dir"}" input`, 0, 2).splits);
    assert(!wordAt(`sort -T "${missing:-"${#arr[@]}"}" input`, 0, 2).splits);
    assert(!wordAt(`sort -T "${#arr[@]}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${@}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${arr[@]}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${outer:-${inner:-"$@"}}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${a:-${b:-${c:-"$@"}}}" input`, 0, 2).splits);
    assert(wordAt(`sort -T "${outer:-${inner:-"${arr[@]}"}}" input`, 0, 2).splits);
    assert(!wordAt(`sort -T "${outer:-${inner:-"$dir"}}" input`, 0, 2).splits);
    assert(!wordAt(`sort -T "${outer:-${#arr[@]}}" input`, 0, 2).splits);
}

// rust: shell.rs::brace_wildcard_keeps_glob_metadata
unittest // brace_wildcard_keeps_glob_metadata
{
    auto s = wordAt("sort -T -o{*} input", 0, 2);
    assert(s.text == "-o{*}" && s.glob && s.splits);
    auto q = wordAt("sort -T -o{a?b} input", 0, 2);
    assert(q.glob && q.splits);
    auto c = wordAt("sort -T -o{a[bc]} input", 0, 2);
    assert(c.glob && c.splits);
    auto p = wordAt("sort -T -o{ab} input", 0, 2);
    assert(!p.glob && !p.splits);
}

unittest // ANSI-C escapes decode to the real command
{
    auto w = parse(`bash -c $'\x72m -rf /'`).unwrap("a valid test command")[0].words;
    assert(w[2].text == "rm -rf /" && w[2].quoted && !w[2].dynamic);
    assert(parse(`echo $'\q'`).unwrap("a valid test command")[0].words[1].dynamic);
}

unittest // here-document bodies are text: only their substitutions are commands (issue #666)
{
    static string[] run(string body)
    {
        string[] names;
        foreach (s; heredocSubstitutions(body, 0).unwrap("a valid test body")) names ~= s.words[0].text;
        return names;
    }
    assert(run("it's \\`x\\` and \"half a quote") == []);
    assert(run("it's $(a 'b)') don't `c` \\$(no) \\\\$(d)") == ["a", "c", "d"]);
    assert(run("'$(a)' ${x:-'$(b)'} $((1 + $(c)))") == ["a", "b", "c"]);
    // A pattern's single quotes do hide it, as in the shell.
    assert(run("${y#'$(a)'} ${y[1]%'$(a)'} ${@/'$(a)'/}") == []);
    assert(run("${y[$i]:-'$(a)'} ${y:-#'$(b)'}") == ["a", "b"]);
    assert(heredocSubstitutions("it's $(a 'b)", 0).isErr);
    // The same holds inside double quotes.
    assert(words("echo \"${x:-'$(a)'}\"")[0] == ["a"]);
}

unittest // which quotes in a `${...}` hide a substitution, in each context (checked against bash 3.2 and 5.2)
{
    static void check(string source, string expansion, bool runs)
    {
        auto parsed = parse(source).unwrap("a valid test command: " ~ source);
        assert(parsed.length && parsed[$ - 1].words[0].text == "last", source);
        auto all = parsed[0 .. $ - 1];
        foreach (s; parsed)
            foreach (h; s.heredocs) all ~= heredocSubstitutions(h.body, 0).unwrap("a valid test body: " ~ source);
        assert(all.any!(s => s.words.length && s.words[0].text == "cmd") == runs, source ~ ": " ~ expansion);
    }
    static void all(string e, bool quoted, bool bare)
    {
        check("cat <<EOF\nit's " ~ e ~ "\nEOF\nlast", e, quoted);
        check("echo \"" ~ e ~ "\"\nlast", e, quoted);
        check("echo " ~ e ~ "\nlast", e, bare);
    }
    foreach (e; [`${y#"'$(cmd)'"}`, `${y/"'$(cmd)'"/b}`, `${y#"${u:-'$(cmd)'}"}`, `${u:-"'$(cmd)'"}`, `${y:'$(cmd)'}`,
            `${y:'$(cmd)':1}`, `${y['$(cmd)']}`, `${y[']#']:'$(cmd)'}`, `${u:-'\'}$(cmd)`, `${y#\'$(cmd)\'}`,
            `${u:-{}$(cmd)`, `${u:-'}'$(cmd)}`, `${y#'{'}$(cmd)`, `${y#<(cmd)}`, `$(( ${u:-(1)} + $(cmd) ))`,
            `$(( ${u:-1} + '$(cmd)' ))`, `${$(cmd)}`, `${y/a/"${u:-'$(cmd)'}"}`, `${y:${u:-'$(cmd)'}}`,
            `${y/"/"'$(cmd)'/z}`, `${y/'/$(cmd)'/z}`,
            `${y/"/"${y#'$(cmd)'}/z}`])
        all(e, true, true);
    // Words: single quotes are literal inside double quotes or a here-document.
    foreach (e; [`${u:-'$(cmd)'}`, `${u-'$(cmd)'}`, `${y:+'$(cmd)'}`, `${y[1]:='$(cmd)'}`, `${u:-${u:-'$(cmd)'}}`,
            `${u:-'it}$(cmd)'}`, `${u:-a "b'" '$(cmd)'}`, `${y/a/'$(cmd)'}`, `${y/{/'$(cmd)'}`, `${!i:-'$(cmd)'}`])
        all(e, true, false);
    // Patterns: single quotes hide it everywhere, at any level.
    foreach (e; [`${u:-${y#'$(cmd)'}}`, `${u:-"${y#'$(cmd)'}"}`, `${y#${u:-'$(cmd)'}}`, `${y#'$(cmd)'}`,
            `${y//'$(cmd)'/z}`, `${y/%'$(cmd)'/z}`, `${y^'$(cmd)'}`, `${y[$i]#'$(cmd)'}`, `${y[${u:-0}]%'$(cmd)'}`,
            `${@#'$(cmd)'}`, `${!y#'$(cmd)'}`, `${##'$(cmd)'}`, `$(( ${y#'$(cmd)'} ))`, `${u:-'{'}`, `${u:-'}'}`,
            `${y#'}'}`, `${y#"}"}`])
        all(e, false, false);
    all(`${y#$'$(cmd)'}`, true, false); // bash 3.2 runs it inside double quotes
    all(`${u:-<(cmd)}`, false, true);
    // Inside a quoted replacement or `$'...'` no nested pattern hides it either.
    foreach (e; [`${y/a/'${y#'$(cmd)'}'}`, `${y#$'${y#'$(cmd)'}'}`])
        all(e, true, true);
    check(`echo ${u:-$'\''$(cmd)''}` ~ "\nlast", "ansi", true);
}

unittest // where a `${...}` ends decides what is a command
{
    static bool runs(string source)
    {
        return parse(source).unwrap("a valid test command").any!(s => s.words.length && s.words[0].text == "cmd");
    }
    assert(runs("echo ${u:-{}; cmd }"));
    assert(!runs("echo \"${u:-'}; cmd; '}\""));
    assert(words("printf '%s\\n' \"${x:-'{'}\" b")[0] == ["printf", "%s\\n", "${x:-'{'}", "b"]);
    // The shell rejects these, or shells disagree about them.
    foreach (source; ["echo \"${x:-it's}\"", "echo ${x:-a\"b}", "echo \"${x:-$'a\\'}\" '}\"; cmd '", "echo ${y///{'${y/a/$(cmd)'} '}'", "echo ${x:-$$'a\\'}",
            "echo \"${x#$'\\x24(cmd)'}\"", "echo ${x:-{",
            "echo \"${y:-'${y#'}\"; cmd; echo \"'}\""])
        assert(parse(source).isErr, source);
}

unittest // nested expansions are bounded, and cost no more than their size times their depth
{
    import std.array : replicate;
    assert(parse("echo " ~ "${x:-".replicate(100_000)).isErr);
    assert(parse("echo " ~ "${x:-".replicate(60) ~ "}".replicate(60)).isOk);
    auto deep = parse("echo " ~ "${x:-$(echo ".replicate(15) ~ ")}".replicate(15)).unwrap("a valid test command");
    assert(deep.length == 16);
    // Both at once: analysing the discarded words made this take minutes.
    string mixed = "a";
    foreach (_; 0 .. 5) mixed = "${x:-".replicate(60) ~ "$(echo " ~ mixed ~ ")" ~ "}".replicate(60);
    assert(parse("echo " ~ mixed).unwrap("a valid test command").length == 6);
}

unittest // an expanding here-document joins continued lines first, a quoted one doesn't
{
    auto p = parse("cat <<EOF\nit's $\\\n(a)\\\\\nx\\\nEOF\nEO\\\nF\nb").unwrap("a valid test command");
    assert(p.length == 2 && p[0].heredocs[0].body == "it's $(a)\\\\\nxEOF\n" && p[1].words[0].text == "b");
    p = parse("cat <<'EOF'\nit's \\\nEOF\nb").unwrap("a valid test command");
    assert(p.length == 2 && p[0].heredocs[0].body == "it's \\\n" && p[1].words[0].text == "b");
}

unittest // an unterminated construct is reported where it opens
{
    static string error(string source) { return parse(source).unwrapErr("a malformed test command"); }
    assert(error("echo ok\n  echo 'é' 'b") == "unterminated single quote opened at line:col 2:12");
    assert(error("echo \"a\nb") == "unterminated double quote opened at line:col 1:6");
    assert(error("echo $'a\\") == "unterminated $'...' string opened at line:col 1:6");
    assert(error("echo $(ls") == "unterminated command substitution opened at line:col 1:6");
    assert(error("echo ${x") == "unterminated ${ opened at line:col 1:6");
    assert(error("echo $((1") == "unterminated $(( opened at line:col 1:6");
    assert(error("echo `ls") == "unterminated backtick opened at line:col 1:6");
    assert(error("a\necho `ls 'x`") == "in the backtick command opened at line:col 2:6: "
        ~ "unterminated single quote opened at line:col 1:4");
    assert(isQuoteError(error("echo 'b")) && !isQuoteError(error("echo $(ls")));
}

unittest // the variables a `${...}` reads, at any level
{
    static immutable(string)[] vars(string word)
    {
        return parse("echo " ~ word).unwrap("a valid test command")[$ - 1].words[1].braceVars;
    }
    assert(vars(`"$a${x:-$d}"`) == ["x", "d"] && vars("${x:-$d}/${y}") == ["x", "d", "y"]);
    assert(vars(`"${x:-${y:-a$d}}"`) == ["x", "y", "d"] && vars(`${x:-"$d"}`) == ["x", "d"]);
    assert(vars(`"${x/a/$d}"`) == ["x", "d"] && vars(`"${x#${d}}"`) == ["x", "d"] && vars(`"${@:$d}"`) == ["d"]);
    assert(vars(`${x:-'$d'}`) == ["x"] && vars(`"${x:-'$d'}"`) == ["x", "d"] && vars(`"${x:-\$d}"`) == ["x"]);
    assert(vars(`'${x:-$d}'`) == [] && vars(`"${x:-$(echo ${d})}"`) == ["x"] && vars(`"${x:-$$d}"`) == ["x"]);
    // One that isn't named may be any.
    foreach (e; ["${!r}", "${!r%/x}", "${!r:-x}", "${!r[0]}", "${!r@Q}", `"${!r}"`]) assert(vars(e) == [anyVariable], e);
    assert(vars("${x:-${!r}}") == ["x", anyVariable] && vars("${r@P}") == ["r", anyVariable]);
    assert(vars("${r[0]@P}") == ["r", anyVariable] && vars("${r@Q}${r:-a@P}") == ["r", "r"]);
    foreach (e; ["${!r@}", "${!r*}", "${!r[@]}", "${!r[*]}", "${!}", "${!:-x}", `'${!r}'`]) assert(vars(e) == [], e);
    assert(heredocBraceVars("it's ${x:=${!r}}") == ["x", anyVariable] && heredocBraceVars("${x") == [anyVariable]);
}

unittest // the variables an expansion may assign, at any level
{
    static immutable(string)[] vars(string e)
    {
        // The commands of its substitutions come first.
        auto names = parse("echo \"" ~ e ~ "\"").unwrap("a valid test command")[$ - 1].words[1].assignedVars;
        assert(heredocAssignedVars("it's " ~ e ~ "\n") == names, e);
        return names;
    }
    assert(vars("${d:=/} ${e=x} ${x:-$(echo '(')${f:=${g[$i]:=/}}}") == ["d", "e", "g", "f"]);
    assert(vars("${!ref:=/}") == [anyVariable]);
    assert(vars("$((d = 1))") == ["d"] && vars("${text:d=0:1}") == ["d"]);
    // Arithmetic counts whatever else in the expansion assigns.
    assert(vars("${text:d=0+${e:=0}:1}") == ["d", "e", "e"] && vars("${text:${e:=0}:d=1}") == ["e", "d", "e"]);
    assert(vars("${a[d=0]:=${e:=0}}") == ["d", "e", "a"] && vars("${a[b[0]+(d=0)]:-${e:=0}}") == ["b", "d", "e"]);
    assert(vars("${x:-${text:d=0+${e:=0}:1}}") == ["d", "e", "e"] && vars("${#a[d=0]}${e:=0}") == ["d", "e"]);
    foreach (e; ["${a['0']:d=0+${e:=0}:1}", "${@:d=0+${e:=0}:1}", "${a[${e:=0}]:d=0:1}"]) assert(vars(e).canFind("d"), e);
    assert(vars("${x:-default} ${x#a=b} ${!ref} $((a == b)) $(: ${d:=/})") == []);
    assert(heredocAssignedVars("${d:=/} ${x") == [anyVariable]);
}

unittest // an array assignment keeps its elements, next to the words as before
{
    static string[] elements(string source)
    {
        string[] texts;
        foreach (e; wordAt(source, 0, 0).elements) texts ~= e.text;
        return texts;
    }
    assert(words("d=(/etc 'a b') rm x") == [["d="], ["/etc", "a b"], ["rm", "x"]]);
    assert(elements("d=(/etc 'a b')") == ["/etc", "a b"]);
    assert(elements("d+=( # it's\n\t/etc # (\n b#c )") == ["/etc", "b#c"]);
    assert(elements("d=([ 0 ]=/etc [a[1] + 1]=\"$x\" [a-c]*)") == ["[ 0 ]=/etc", "[a[1] + 1]=$x", "[a-c]*"]);
    static Word element(string source) { return wordAt(source, 0, 0).elements[0]; }
    foreach (c; ["d=([0]=x)", "d=([ 0 ]+='x')", "d=([0]\\\n=x)", "d=([0]+\\\n=x)"]) assert(element(c).indexed, c);
    foreach (c; [`d=("[0]=x")`, `d=(\[0]=x)`, `d=([0]"="x)`, `d=([0]\=x)`, "d=([0]x=y)", "d=([0])", "d=(x[0]=y)"])
        assert(!element(c).indexed, c);
    // Without an assignment it is a glob, blanks and all.
    foreach (c; ["d=([x] y)", "d=([ x ]z y)"]) assert(element(c).glob && element(c).splits, c);
    assert(!element("d=([0]=x)").glob);
    assert(element(`d=(a{b,"{,}",$x}\{,)`).braces == [1, 3, 7, 10]);
    assert(element(`d=(*{"*?",\[[}'?'?)`).wildcards == [0, 6, 9]);
    assert(element("d=([a*]x)").wildcards == [0, 2] && element("d=(x[?])").wildcards == [1, 2]);
    assert(element(`d=(a""''{\b,$'c'"$x"})`).quotes == [1, 2, 4, 5] && !element("d=(a$x)").quotes.length);
    assert(element(`d=(\$a$b'$c'"$d"$)`).literalDollars == [0, 4, 8]);
    assert(elements("d=($(x) <(y) `z`)") == ["$(...)", "/dev/fd/63", "$(...)"]);
    assert(elements("d=()") == [] && elements("d= (a)") == [] && elements("d=(a;b)") == [] && elements("'d'=(a)") == []);
    assert(wordAt("[[ x =~ d=(a) ]]", 0, 3).elements.length == 0);
    assert(wordAt("export x d=(a)", 0, 2).elements.length == 1);
    // The commands in it are found once, and arrays in those too.
    assert(words("d=($(e=(a)))") == [["d="], ["e="], ["a"], ["$(...)"]]);
    assert(wordAt("d=($(e=(a)))", 1, 0).elements[0].text == "a");
    assert(wordAt("d=([ $(e=(a)) ]=x)", 1, 0).elements[0].text == "a");
    assert(wordAt("d=(a); e=(b)", 2, 0).elements[0].text == "b");
}

unittest // an assignment whose subscript the words split
{
    static string spaced(string source, size_t cmd = 0, size_t idx = 0)
    {
        auto w = wordAt(source, cmd, idx);
        return w.spaced.length ? w.spaced[0].text : null;
    }
    auto w = parse("d[ 0 ]=/etc rm x").unwrap("a valid test command")[0].words;
    assert(w.length == 5 && !w[0].fragment && w[1].fragment && w[2].fragment && !w[3].fragment);
    assert(spaced("d[ 0 ]=/etc rm x") == "d[ 0 ]=/etc");
    assert(spaced("d[ a[ 0 ] + \" ]\" ]+='x y'z") == "d[ a[ 0 ] +  ] ]+=x yz");
    assert(spaced("d[0 & 1]=x") == "d[0 & 1]=x" && spaced("d[\n0]=x") == "d[\n0]=x");
    assert(spaced("if x=1 e[0]=2 d[ 0 ]=x; then :; fi", 0, 3) == "d[ 0 ]=x");
    assert(spaced("e[ 1 ]=2 d[ 0 ]=x", 0, 3) == "d[ 0 ]=x");
    foreach (none; ["d[0]=x", "d[ 0 ]", "d[ 0 ] =x", "1d[ 0 ]=x", "d[ 0"]) assert(spaced(none) is null, none);
    assert(spaced("echo d[ 0 ]=x", 0, 1) is null);
}

unittest // reading assignments ahead costs no more than the text times its depth
{
    import std.array : replicate;
    foreach (unit; ["d[;", "d[ 0 ];", "d[ 0 ]=x;", "d=(a);"]) assert(parse(unit.replicate(10_000)).isOk, unit);
    assert(parse("d=(a ".replicate(10_000)).isErr);
    foreach (unit; ["d=([ ", "d=([d=([ ", "d=(a[ ", "d+=([ "]) assert(parse(unit.replicate(10_000)).isErr, unit);
    assert(parse("d=([ ".replicate(10_000) ~ "]".replicate(10_000) ~ ")".replicate(10_000)).isOk);
    assert(parse("d[;".replicate(10_000) ~ "]=".replicate(10_000)).isOk);
    foreach (open; ["d=($(", "d[ $("])
    {
        auto close = open == "d=($(" ? "))" : ") ]=x";
        auto deep = parse(open.replicate(15) ~ "a" ~ close.replicate(15)).unwrap("a valid test command");
        assert(deep.any!(s => s.words[0].text == "a"));
    }
}
