/// The second half of the destructive-command guard: every literal value a
/// variable may hold (issue #668).
///
/// `nano.guard` reads a line the simple way: a variable assigned once has that
/// value, one assigned twice is unknown, and quoting is flattened away. That
/// check always runs first and is final when it refuses. This module then works
/// out what the shell may really make of each word and hands those literal
/// words to a separate copy of the same guard. A line runs only when both
/// checks allow it, and nothing found here reaches the first check, so this
/// one can only add refusals.
///
/// Where nothing certain can be said, this check adds nothing and leaves the
/// verdict to the first one.
module nano.guardvalues;

@safe:

import std.algorithm : all, any, canFind, count, countUntil, filter, map, startsWith, endsWith;
import std.array : array, replicate;
import std.conv : to;
import std.format : format;
import std.regex : ctRegex, matchFirst;
import std.string : indexOf, strip;
import nano.cmdexpand;
import nano.guard;
import nano.option : Option, some;
import nano.paths;
import nano.shell;

/// Most literal values kept for one variable of a command line; past it the
/// guard refuses a destructive use of the variable rather than miss one.
enum maxKnownValues = 64;

/// The characters the shell splits unquoted expansions at unless `IFS` is set.
enum string defaultIfs = " \t\n";

/// What a variable of a command line may hold, as far as static analysis
/// knows. The analysis doesn't follow branches, subshells or child shells, so
/// a later assignment never replaces an earlier one: any of them may be the
/// value in force where the variable is used (issue #668).
struct Values
{
    /// Every literal value it may hold, without duplicates.
    string[] values;
    /// It may also hold a value computed at run time.
    bool computed;
    /// It has more than `maxKnownValues` literal values; the rest are missing.
    bool truncated;
    /// It only ever holds a copy of `IFS` (`OLDIFS=$IFS`).
    bool savesIfs;

    /// Whether `values[0]` is the only value the line gives it.
    bool known() const pure nothrow => values.length == 1 && !computed && !truncated;

    /// Whether `add` can change nothing any more, so that no value is worth
    /// working out for it (issue #688). One may be truncated with room left:
    /// the values it has still count as separators when it is `IFS`.
    bool full() const pure nothrow => truncated && values.length >= maxKnownValues;

    /// Record one more literal value it may hold.
    void add(string value) pure
    {
        if (values.canFind(value)) return;
        if (values.length >= maxKnownValues) truncated = true;
        else values ~= value;
    }
}

/// Which assignments of a line `ValueGuard` takes into account. Each reading may
/// miss what the other refuses: an assignment that only `all` finds may never
/// reach the rest of the line (`coproc d=x`), and then hides the inherited value.
/// So a line is checked with every reading.
enum Reading
{
    all, /// also those after `time` or `coproc`, in arrays and with blanks in a subscript
    plain, /// only those that are one word in the usual place
}

/// Every literal value the assignments of `commands` (the guard's original
/// source, as for `assignments`) give each variable, nested scripts included.
Values[string] literalValues(const Simple[] commands, Reading reading = Reading.all)
{
    Values[string] out_;
    collectValues(commands, 0, reading, out_);
    return out_;
}

private void collectValues(const Simple[] commands, size_t depth, Reading reading, ref Values[string] out_)
{
    foreach (cmd; commands)
    {
        collectCommandValues(cmd, reading, out_);
        if (depth >= maxExpandDepth) continue;
        foreach (inner; nestedCommands(cmd, depth, false)) collectValues(inner, depth + 1, reading, out_);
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

/// How many assignments stand before the literal `read` that `words` run; 0
/// when they run anything else. Such an assignment is in force only for the
/// `read`, so an `IFS` among them splits no expansion of the commands after it.
private size_t readPrefix(const Word[] words) pure
{
    immutable count = words.countUntil!(w => !mayAssign(w.text));
    return count > 0 && words[count].text == "read" && !words[count].dynamic ? count : 0;
}

/// `words` with an assignment that its subscript's blanks split up put back
/// together (`d[ 0 ]=x`).
private const(Word)[] rejoined(const Word[] words) pure
{
    if (!words.any!(w => w.fragment || w.spaced.length)) return words;
    const(Word)[] out_;
    foreach (w; words)
        if (!w.fragment) out_ ~= w.spaced.length ? w.spaced[0] : w;
    return out_;
}

/// `w` with `prefix` before it, its expansions moved along.
private Word prefixed(string prefix, const Word w) pure
{
    auto r = copyWord(w);
    r.text = prefix ~ w.text;
    r.expansionDollars = null;
    foreach (at; w.expansionDollars) r.expansionDollars ~= at + prefix.length;
    r.expansionSpans = null;
    foreach (span; w.expansionSpans)
    {
        size_t[2] moved = [span[0] + prefix.length, span[1] + prefix.length];
        r.expansionSpans ~= moved;
    }
    return r;
}

/// One of the words that brace expansion makes of a word.
private struct Alternative
{
    string text;
    immutable(size_t)[] dollars; /// offsets in `text` where an expansion starts
    bool glob; /// has an unquoted wildcard
    bool quoted; /// some part of it was quoted, if only `""`

    Alternative opBinary(string op : "~")(const Alternative next) const pure
    {
        immutable(size_t)[] moved = dollars;
        foreach (at; next.dollars) moved ~= at + text.length;
        return Alternative(text ~ next.text, moved, glob || next.glob, quoted || next.quoted);
    }
}

/// Expands the braces of a word as the shell does, in order. Unlike
/// `braceExpand` it knows which braces and commas were quoted, and handles
/// nested braces and expansions among the alternatives.
private struct BraceExpander
{
    private enum maxDepth = 32;
    private enum maxBytes = 1 << 16; // of text built for one word
    private const Word word;
    private size_t[] closing; // for each of `word.braces`, the index of its `}`, or 0
    private size_t built;
    /// Only the first `maxKnownValues` alternatives are there.
    bool cut;
    /// Too complex to expand: the alternatives mean nothing.
    bool failed;

    this(const Word word) pure
    {
        this.word = word;
        closing = new size_t[word.braces.length];
        size_t[] open;
        foreach (i, at; word.braces)
        {
            if (word.text[at] == '{') open ~= i;
            else if (word.text[at] == '}' && open.length)
            {
                closing[open[$ - 1]] = i;
                open = open[0 .. $ - 1];
            }
        }
    }

    Alternative[] all() pure => span(0, word.text.length, 0, word.braces.length, 0);

    private Alternative slice(size_t from, size_t to) const pure
    {
        immutable(size_t)[] dollars;
        foreach (at; within(word.expansionDollars, from, to)) dollars ~= at - from;
        return Alternative(word.text[from .. to], dollars, within(word.wildcards, from, to).length > 0, hasQuotes(from, to));
    }

    /// Those of `offsets`, which are in order, in `[from, to)`. Found without
    /// reading the others: a word may have thousands of groups.
    private static immutable(size_t)[] within(immutable(size_t)[] offsets, size_t from, size_t to) pure
    {
        import std.range : assumeSorted;
        auto sorted = offsets.assumeSorted;
        return offsets[sorted.lowerBound(from).length .. sorted.lowerBound(to).length];
    }

    /// Whether something is quoted in `[from, to)`. Quotes at `to` count: they
    /// stand before the brace or comma there (`{"",x}`).
    private bool hasQuotes(size_t from, size_t to) const pure => within(word.quotes, from, to + 1).length > 0;

    /// Each of `heads` before each of `tails`.
    private Alternative[] product(const Alternative[] heads, const Alternative[] tails) pure
    {
        Alternative[] out_;
        foreach (h; heads)
            foreach (t; tails)
            {
                if (out_.length >= maxKnownValues) { cut = true; return out_; }
                built += h.text.length + t.text.length;
                if (built > maxBytes) { failed = true; return null; }
                out_ ~= h ~ t;
            }
        return out_;
    }

    /// The alternatives of the text `[from, to)`, whose braces are those at
    /// `[first, last)` in `word.braces`.
    private Alternative[] span(size_t from, size_t to, size_t first, size_t last, size_t depth) pure
    {
        if (depth > maxDepth) failed = true;
        auto out_ = [Alternative.init];
        size_t done = from; // up to here the text is in `out_`
        // The last outermost group that is literal but has others in it, and
        // whether it has a `..`. `bash` takes such a group for a range when one
        // in it expands, and may drop its braces: `{{,x}/etc/../etc}`.
        size_t literalEnd;
        bool dotted;
        for (size_t i = first; i < last && !failed;)
        {
            immutable end = closing[i];
            auto items = end ? group(i, end, depth) : null;
            if (!items.length) // a literal character
            {
                if (end > i + 1 && end > literalEnd)
                {
                    literalEnd = end;
                    dotted = word.text[word.braces[i] .. word.braces[end]].canFind("..");
                }
                ++i;
                continue;
            }
            if (dotted && i < literalEnd) { failed = true; break; }
            out_ = product(product(out_, [slice(done, word.braces[i])]), items);
            done = word.braces[end] + 1;
            i = end + 1;
        }
        return failed ? null : product(out_, [slice(done, to)]);
    }

    /// What the braces at `open` and `end` in `word.braces` expand to; none
    /// when they are literal (`{x}`).
    private Alternative[] group(size_t open, size_t end, size_t depth) pure
    {
        Alternative[] items;
        size_t from = word.braces[open] + 1, first = open + 1;
        void item(size_t at)
        {
            if (items.length >= maxKnownValues) { cut = true; return; }
            items ~= span(from, word.braces[at], first, at, depth + 1);
            from = word.braces[at] + 1;
            first = at + 1;
        }
        for (size_t i = open + 1; i < end && !failed; ++i)
        {
            if (closing[i]) i = closing[i];
            else if (word.text[word.braces[i]] == ',') item(i);
        }
        if (first > open + 1) { item(end); return items; }
        if (end != open + 1) return null;
        // `{1..3}`, which nothing quoted or expanded can be part of.
        immutable start = word.braces[open], stop = word.braces[end];
        auto whole = word.text[start .. stop + 1];
        string[] range;
        if (whole.canFind("..") && !hasQuotes(start + 1, stop) && !within(word.expansionDollars, start, stop).length
            && braceExpand(whole, range))
            foreach (r; range) items ~= Alternative(r);
        return items;
    }
}

unittest
{
    import nano.option : unwrap;
    import nano.result : toOption;
    static BraceExpander of(string element)
    {
        return BraceExpander(parse("d=(" ~ element ~ ")").toOption.unwrap("test line parses")[0].words[0].elements[0]);
    }
    static string[] texts(string element)
    {
        string[] out_;
        foreach (a; of(element).all) out_ ~= a.text;
        return out_;
    }
    assert(texts("a{b,,c}d") == ["abd", "ad", "acd"] && texts("{a,b}{c,d}") == ["ac", "ad", "bc", "bd"]);
    assert(texts("{,{/etc,x}}") == ["", "/etc", "x"] && texts("{{a,b}}") == ["{a}", "{b}"]);
    assert(texts(`{"a,b",c}`) == ["a,b", "c"] && texts(`{a,b\}`) == ["{a,b}"] && texts(`{"{,",c}`) == ["{,", "c"]);
    assert(texts("{a{,/etc}") == ["{a", "{a/etc"] && texts("{x}{a,b}}") == ["{x}a}", "{x}b}"]);
    assert(texts("{1..3}x") == ["1x", "2x", "3x"] && texts("x") == ["x"]);
    assert(texts(`{"1"..3}`) == ["{1..3}"] && texts(`{1..3\}`) == ["{1..3}"] && texts(`""{1..2}""`) == ["1", "2"]);
    assert(of("a{$x,b$y}").all == [Alternative("a$x", [1]), Alternative("ab$y", [2])]);
    // Wildcards and quotes count only for the alternatives they are in.
    assert(of(`{"*",*,,"",\?}`).all == [Alternative("*", null, false, true), Alternative("*", null, true),
        Alternative(""), Alternative("", null, false, true), Alternative("?", null, false, true)]);
    assert(of(`{a,b*}""{"c",d}`).all.map!(a => a.glob).array == [false, false, true, true]);
    assert(of(`{a,b}""`).all.all!(a => a.quoted) && !of(`{a,b}{c,"d"}`).all[0].quoted);
    // Large ones are cut or given up on, not worked out.
    auto many = of("{a,b}".replicate(12));
    assert(many.all.length == maxKnownValues && many.cut && !many.failed);
    foreach (big; ["{a,b}".replicate(5_000), "{a,".replicate(5_000) ~ "}".replicate(5_000)])
    {
        auto expander = of(big);
        assert(!expander.all.length && expander.failed);
    }
    // `bash` may drop the outer braces of these.
    foreach (odd; ["{{,x}/etc/../etc}", "{a,{..{b,c}}}", "{{{1..2}}..}"])
    {
        auto expander = of(odd);
        assert(!expander.all.length && expander.failed, odd);
    }
    assert(texts("{..{x}}{a,b}") == ["{..{x}}a", "{..{x}}b"]);
    // Literal groups cost no more than their own text, side by side or nested.
    foreach (big; ["{$x}".replicate(16_000), "{$x".replicate(10_000) ~ "}".replicate(10_000)])
    {
        auto all = of(big).all;
        assert(all.length == 1 && all[0].text == big && all[0].dollars.length == big.count('$'));
    }
}

/// Add what the array assignment `w` (`d=(a b)`) may set to `out_`. `$d` is the
/// element at index 0: the first one, or one with a subscript that may be 0. It
/// always may be empty, too, whatever the elements are: an associative array may
/// have no key 0, `unset "d[0]"` removes the element, and one may be computed.
private void collectElements(const Word w, ref Values[string] out_)
{
    auto name = assignedName(w.text);
    // `d+=(x)` sets it only when `d` had no elements: it may keep what it held.
    auto prefix = w.text.endsWith("+=") ? name ~ "[0]=" : name ~ "=";
    bool atZero = true; // the next element may be the first
    foreach (i, e; w.elements)
    {
        if (e.indexed)
        {
            collectAssignment(prefixed(name, e), out_, true);
            // With braces to expand (`[0]={a,b}`) `bash` takes it for an
            // ordinary word instead, a glob that may match nothing.
            if (!e.braces.length || BraceExpander(e).all.length == 1) atZero = false;
        }
        if (atZero && collectFirst(prefix, e, out_)) atZero = false;
        // An associative array takes keys and values in turn: `d=(0 /etc)`.
        if (i % 2 == 0 && e.text == "0" && i + 1 < w.elements.length)
            collectAssignment(prefixed(prefix, w.elements[i + 1]), out_);
    }
    collectAssignment(w, out_); // as `d=`
    // The words an `$IFS` splits into are no copy of it.
    if (auto known = name in out_) known.savesIfs = false;
}

/// Add what `prefix` (`d=`) gets when the element `e` is the first of its
/// array. Returns whether `e` certainly leaves an element, so that no later one
/// is the first.
private bool collectFirst(string prefix, const Word e, ref Values[string] out_)
{
    if (!e.braces.length)
    {
        collectAssignment(prefixed(prefix, e), out_);
        return !e.splits; // `$x` may expand to no element at all
    }
    // Unlike in a plain assignment, the braces expand (`d=({/etc,x})`).
    auto expander = BraceExpander(e);
    auto alternatives = expander.all;
    foreach (a; alternatives)
    {
        // An alternative without any text is dropped, unless it has quotes (`{"",x}`).
        if (!a.text.length && !a.quoted) continue;
        Word word;
        word.text = a.text;
        word.expansionDollars = a.dollars;
        word.dynamic = a.dollars.length > 0;
        word.glob = a.glob;
        collectAssignment(prefixed(prefix, word), out_);
        if (!word.dynamic && !word.glob) return true;
    }
    if (expander.cut || expander.failed) out_.require(assignedName(prefix)).truncated = true;
    return false;
}

/// Add what the assignments of `cmd` itself may set to `out_`.
private void collectCommandValues(const Simple cmd, Reading reading, ref Values[string] out_)
{
    immutable all = reading == Reading.all;
    auto words = all ? rejoined(cmd.words[assignmentOffset(cmd.words) .. $]) : cmd.words[loopCommandOffset(cmd.words) .. $];
    immutable forRead = readPrefix(words);
    if (words.length && declBuiltins.canFind(words[0].text)) words = words[1 .. $];
    foreach (name; expansionAssigned(cmd))
    {
        auto known = &out_.require(name);
        known.computed = true;
        known.savesIfs = false;
    }
    // Wherever it stands (`eval d=(x)`): the shell accepts an array only where it assigns.
    if (all) foreach (w; words)
        if (w.elements.length) collectElements(w, out_);
    foreach (i, w; words)
    {
        if (all && w.elements.length) continue;
        if (!mayAssign(w.text))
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
        if (i < forRead && (w.text.startsWith("IFS=") || w.text.startsWith("IFS+="))) continue;
        collectAssignment(w, out_, false, reading);
    }
}

/// Add what the assignment word `w` may set to `out_`. `emptied`: `w` stands
/// in an array, so an element it appends to (`d=([0]+=x)`) may hold nothing yet,
/// and one it computes (`d+=([0]=$x)`) may be empty.
private void collectAssignment(const Word w, ref Values[string] out_, bool emptied = false,
    Reading reading = Reading.all)
{
    import std.process : environment;
    auto name = assignedName(w.text);
    // `$d` is `${d[0]}`, so `d[0]=/` may set it; `d[1]=/` doesn't.
    immutable subscripted = w.text[name.length .. $].startsWith("[");
    size_t[] operators; // where the `=` or `+=` may be
    if (!subscripted) operators = [name.length];
    else foreach (close; subscriptEnds(w.text, name.length, reading == Reading.all))
    {
        auto index = w.text[name.length + 1 .. close];
        if (reading == Reading.all) index = index.strip;
        if (index.length && allDigits(index) && index.any!(c => c != '0')) continue;
        operators ~= close + 1;
    }
    if (!operators.length) return;
    auto copied = subscripted ? null : soleVariable(w, name.length + 1);
    // `IFS=$OLDIFS` restores a value `IFS` had, which already counts.
    if (name == "IFS" && copied.length)
        if (auto saved = copied in out_)
            if (saved.savesIfs) return;
    immutable appends = operators.any!(at => w.text[at] == '+');
    // `d+=x` extends any value `d` may hold: one from this line, else the
    // inherited one (empty when unset). The shell ignores an inherited `IFS`.
    auto prior = name in out_;
    auto held = prior !is null ? (prior.full ? null : prior.values.dup) : appends || subscripted ? [name == "IFS" ? defaultIfs : environment.get(name, "")] : null;
    immutable savesIfs = copied == "IFS" && (prior is null || prior.savesIfs);
    auto known = &out_.require(name);
    known.savesIfs = savesIfs;
    if (w.dynamic || w.glob || appends || subscripted) known.computed = true;
    if (known.full) return;
    // A subscript may name another element: `d` may keep what it held. That is
    // recorded already unless it is the inherited value.
    immutable inherited = prior is null;
    if (subscripted && inherited) foreach (v; held) known.add(v);
    foreach (at; operators)
    {
        if (known.full) return; // one word may have thousands of operators
        immutable append = w.text[at] == '+';
        immutable valueAt = at + (append ? 2 : 1);
        // Only an expansion in the value itself hides the value: one in the
        // subscript doesn't, and an assignment never expands a glob.
        if (w.expansionDollars.any!(dollar => dollar >= valueAt))
        {
            if (emptied && !append) known.add("");
            continue;
        }
        auto value = w.text[valueAt .. $];
        if (append && (value.length || inherited)) foreach (v; held) known.add(v ~ value);
        if (!append || emptied) known.add(value);
    }
}

/// Every variable name `word` may expand (`$d`, `${d}`, `${d:-x}`). A
/// literal `$d` counts too.
string[] variablesIn(const Word word)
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

/// One text a word may expand to; `known` is false when a
/// variable in it has no value nano-coder can determine.
private struct Expanded
{
    string text;
    bool known;
    /// `[start, end)` spans of `text` that came from unquoted expansions: the
    /// shell splits them into words and expands their globs.
    size_t[2][] open;

    /// Whether an unquoted expansion brought in a wildcard.
    bool globs() const pure => open.any!(s => text[s[0] .. s[1]].any!(c => "*?[".canFind(c)));

    /// Whether an unquoted expansion left text for the shell to split.
    bool splits() const pure nothrow => open.any!(s => s[1] > s[0]);

    /// Whether all text the shell may split is an ordinary path, without a
    /// character a line would plausibly put in `IFS`.
    bool plain() const pure
    {
        import std.ascii : isAlphaNum;
        return open.all!(s => text[s[0] .. s[1]].all!(c => c.isAlphaNum || c > 0x7F || "._-/~*?[]".canFind(c)));
    }

    /// The words the shell splits it into at `separators`; none when it is blank.
    string[] fields(string separators) const pure
    {
        string[] out_;
        size_t from;
        void end(size_t to) { if (to > from) out_ ~= text[from .. to]; }
        foreach (s; open)
            foreach (i; s[0] .. s[1])
                if (separators.canFind(text[i])) { end(i); from = i + 1; }
        end(text.length);
        return out_;
    }
}

unittest
{
    auto e = Expanded("a b c d", true, [[2, 5]]); // `"a "$x" d"` with x="b c"
    assert(e.fields(" ") == ["a b", "c d"] && !e.globs);
    assert(Expanded("a b", true).fields(" ") == ["a b"]);
    assert(Expanded(" ", true, [[0, 1]]).fields(" ") == []);
    assert(Expanded("a b/c-1.o", true, [[2, 9]]).plain && !Expanded("a b", true, [[0, 3]]).plain);
    assert(!Expanded("a:/etc", true, [[0, 6]]).plain);
    assert(Expanded("*/*", true, [[2, 3]]).globs && !Expanded("*/x", true, [[2, 3]]).globs);
}

/// One way the shell may expand a word and split it.
private struct Splitting
{
    Expanded whole;
    string[] fields;
}

private Blocked tooManyValues(const Word word) pure
{
    return new Blocked(format("the variables in `%s` may hold too many different values to check", word.text),
        "Use a literal path, or split the line into separate commands");
}

/// Most texts one word is checked for. A word whose variables may hold more
/// combinations of values is refused.
private enum maxExpansions = 256;

/// Most rounds of a loop that are followed from one directory to another;
/// past it the directory is unknown.
private enum maxLoopMoves = 8;

/// Most commands followed again for the later rounds of a line's loops. Each
/// level of nesting multiplies them, so past it the line is refused.
private enum maxReplayed = 20_000;

/// Programs whose operands are paths the guard judges.
private immutable string[] pathPrograms = ["rm", "mv", "chmod", "chown", "chgrp", "find", "dd", "shred", "blkdiscard"];
/// Those that write a device: like a redirect, a computed target is refused
/// unless the sandbox confines it.
private immutable string[] devicePrograms = ["dd", "shred", "blkdiscard"];

/// Whether `program`, one of `devicePrograms`, writes to an operand among the
/// words `fields`: `dd` only to `of=`, the others to all but their flags. (What
/// follows a `--` is for the first check, which sees the whole line.)
private bool writesOperand(string program, const string[] fields) pure
{
    if (program == "dd") return fields.any!(f => f.startsWith("of="));
    return !fields.length || fields.any!(f => !f.startsWith("-"));
}

unittest
{
    assert(writesOperand("dd", ["if=y", "of="]) && !writesOperand("dd", ["if="]) && !writesOperand("dd", null));
    assert(writesOperand("shred", ["-n3", "x"]) && writesOperand("shred", null) && !writesOperand("shred", ["-n"]));
}

/// Whether the guard judges the operands of `program` when `arg` is one of its
/// arguments: `rm`, `chmod` and `find` matter only with a flag.
private bool makesDangerous(string program, string arg) pure
{
    switch (program)
    {
    case "find": return arg == "-delete";
    case "rm", "chmod", "chown", "chgrp":
        return arg == "--recursive" || arg == "--no-preserve-root"
            || (arg.startsWith("-") && !arg.startsWith("--") && arg.any!(c => c == 'r' || c == 'R'));
    default: return true;
    }
}

unittest
{
    assert(makesDangerous("rm", "-fr") && makesDangerous("chmod", "--recursive") && makesDangerous("find", "-delete"));
    assert(!makesDangerous("rm", "-f") && !makesDangerous("rm", "r") && !makesDangerous("find", "-name"));
    assert(makesDangerous("mv", "x"));
}

/// Checks a line with the values its variables may hold. Run it after
/// `Guard.check` allowed the line.
struct ValueGuard
{
    /// Judges the expanded words. A copy: it follows the directories the values
    /// lead to, and the guard that checks the line as written never sees them.
    private Guard judge;
    private const(Values)[string] values;
    /// The variables that may hold a path made from `$PWD` while the directory
    /// was unknown, so far. As for `values`, a later assignment removes none.
    private bool[string] lost;
    /// The variables that may stand for another one (`declare -n r=d`);
    /// `anyVariable` when a declaration doesn't show which.
    private bool[string] references;
    /// The commands read so far of the outermost open loop, those of its inner
    /// loops and their marks included, and where in them each open loop starts.
    private const(Simple)[] looped;
    private size_t[] loopStarts;
    private size_t replayed; // commands, see `maxReplayed`
    private Reading reading;

    /// `guard` as set up for the line, before it checked anything.
    this(Guard guard, const Simple[] source, const bool[string] loopBound, Reading reading)
    {
        this.reading = reading;
        judge = guard;
        judge.literal = true;
        auto found = literalValues(source, reading);
        foreach (name, _; loopBound) found.require(name).computed = true;
        values = found;
    }

    /// Check every command of the line in order.
    void check(const Simple[] commands, size_t depth = 0)
    {
        foreach (cmd; commands)
        {
            if (cmd.loop == LoopMark.end)
            {
                immutable start = loopStarts[$ - 1];
                loopStarts = loopStarts[0 .. $ - 1];
                repeatLoop(looped[start .. $]);
                if (loopStarts.length) looped ~= cmd;
                else looped = null;
                continue;
            }
            followBindings(cmd);
            // The header of an inner loop runs again with the outer one.
            if (loopStarts.length) looped ~= cmd;
            if (cmd.loop == LoopMark.start) loopStarts ~= looped.length;
            foreach (r; cmd.redirects)
                if (writesFile(r)) redirect(r.target);
            if (!cmd.words.length) continue;
            const first = cmd.words[0];
            if (reading == Reading.all && (first.spaced.length || first.fragment))
            {
                // `d[ 0 ]=x rm -rf /`: the first check takes `d[` for the program.
                recheck(cmd, rejoined(cmd.words)[first.spaced.length ? 1 : 0 .. $], depth);
                continue;
            }
            if (!isAssignment(first.text) && mayAssign(first.text))
            {
                // `a[b[0]]=c rm -rf /`: the first check takes the assignment
                // for the program.
                recheck(cmd, cmd.words[1 .. $], depth);
                continue;
            }
            if (first.dynamic && !first.glob)
            {
                bool known;
                auto flat = judge.substitute(first.text, known).strip;
                auto real_ = expand(first, null);
                // What a resolved command does to variables isn't tracked, so
                // `u=un; "$u"set d` must not pass as whatever `$uset` holds.
                if (!known || !real_.known || real_.text.strip != flat)
                    throw new Blocked(format("`%s` runs a command computed at run time", first.text), programHint(first.text));
                const(Word)[] words;
                foreach (part; real_.fields(defaultIfs)) words ~= literalWord(first, part, false);
                recheck(cmd, words ~ cmd.words[1 .. $], depth);
                continue;
            }
            auto program = basename(first.text);
            auto args = cmd.words[1 .. $];
            if (moves(program, args)) continue;
            if (pathPrograms.canFind(program)) pathCommand(program, args);
            else judge.command(program, args);
        }
    }

    /// Note the variables `cmd` gives a value made from an unknown `$PWD`, or
    /// from another such variable (`d=$PWD; e=$d`, issue #686).
    private void followBindings(const Simple cmd)
    {
        void bind(string name, const Word value)
        {
            if (unknownPwd(value)) lost[isReference(name) ? anyVariable : name] = true;
        }
        foreach (b; cmd.bindings) bind(b.name, b.value);
        if (!cmd.words.length) return;
        // `expandAll` takes `d[a[0]]=$PWD` for a program.
        auto program = basename(cmd.words[0].text);
        immutable declares = declBuiltins.canFind(program);
        // `export -n` is something else: it stops exporting.
        if (["declare", "typeset", "local"].canFind(program) && cmd.words[1 .. $].any!mayMakeReference)
            foreach (w; cmd.words[1 .. $])
                // An unquoted `-$x` may split into the option and names.
                if (!w.text.startsWith("-") || w.splits) references[computedArgument(w) ? anyVariable : assignedName(w.text)] = true;
        foreach (w; declares ? cmd.words[1 .. $] : cmd.words[0 .. 1])
        {
            if (mayAssign(w.text)) bind(assignedName(w.text), w);
            else if (declares && computedArgument(w)) bind(anyVariable, w);
            foreach (e; w.elements) bind(assignedName(w.text), e);
        }
    }

    /// Whether the variable `name` may stand for another one.
    private bool isReference(string name) const pure nothrow
    {
        return name in references || anyVariable in references;
    }

    /// Whether the text of `w`, an argument of a declaration, doesn't show which
    /// variable it sets, if any: `"$v=x"`, `$flags`, `{d,e}=x`.
    private static bool computedArgument(const Word w) pure
    {
        return (w.dynamic || w.glob || w.splits) && !mayAssign(w.text);
    }

    /// Whether `w`, an argument of `declare`, may be or hold the option `-n`.
    private static bool mayMakeReference(const Word w) pure
    {
        import std.ascii : isAlpha;
        if (w.text.startsWith("--")) return false;
        if (w.text.startsWith("-")) return w.text.canFind('n') || computedArgument(w);
        // One that starts with a letter is a name, whatever follows.
        return computedArgument(w) && !(w.text.length && (w.text[0].isAlpha || w.text[0] == '_'));
    }

    /// Follow `program` if it changes the directory.
    private bool moves(string program, const Word[] args)
    {
        if (program == "cd" || program == "pushd") changeDir(args);
        else if (program == "popd") judge.base = null;
        else return false;
        return true;
    }

    /// Follow the assignments of a finished loop again, as its later rounds do:
    /// they start in the directory, and with the variables, the round before
    /// left. A path that is unknown only then is refused too. What comes after
    /// the loop is judged from the directory its first round left, as before.
    private void repeatLoop(const Simple[] loop)
    {
        auto left = judge.base;
        scope (exit) judge.base = left;
        size_t rounds; // that ended in another directory than they started in
        while (true)
        {
            immutable known = lost.length;
            auto from = judge.base;
            replay(loop);
            immutable moved = judge.base != from;
            // Links can lead round in circles: give up on the directory.
            if (moved && ++rounds == maxLoopMoves) judge.base = null;
            if (lost.length == known && (!moved || rounds > maxLoopMoves)) return;
        }
    }

    /// Follow one more round of a loop. A loop inside it starts anew, so all its
    /// rounds are followed again.
    private void replay(const Simple[] loop)
    {
        for (size_t i = 0; i < loop.length; ++i)
        {
            const cmd = loop[i];
            if (++replayed > maxReplayed)
                throw new Blocked("the line's loops are nested too deeply, or too long, to inspect", simplifyHint);
            followBindings(cmd);
            if (cmd.loop == LoopMark.start)
            {
                const inner = loopBody(loop[i + 1 .. $]);
                replay(inner);
                repeatLoop(inner);
                i += inner.length + 1; // to its end mark
                continue;
            }
            if (!cmd.words.length) continue;
            auto program = basename(cmd.words[0].text);
            auto args = cmd.words[1 .. $];
            if (!moves(program, args) && pathPrograms.canFind(program) && args.any!(a => unknownPwd(a)))
                pathCommand(program, args);
        }
    }

    /// The commands of `rest` before the end mark of the loop they are in.
    private static const(Simple)[] loopBody(return scope const(Simple)[] rest) pure nothrow
    {
        size_t open = 1;
        foreach (i, cmd; rest)
        {
            if (cmd.loop == LoopMark.start) ++open;
            else if (cmd.loop == LoopMark.end && --open == 0) return rest[0 .. i];
        }
        return rest;
    }

    /// Check `cmd` as the command line `words`, seen through wrappers again.
    private void recheck(const Simple cmd, const Word[] words, size_t depth)
    {
        if (depth >= maxExpandDepth) throw new Blocked("commands nest too deeply to inspect", simplifyHint);
        auto rest = withWords(cmd, words);
        rest.redirects = null; // checked already
        if (words.length) check(expandAll([rest]), depth + 1);
    }

    /// Refuse a redirect to a device `target` may name.
    void redirect(const Word target)
    {
        // As one word: `sh` may not split a redirect target.
        foreach (e; expansions(target)) deviceWrite(target, e.text, e.known);
        if (judge.sandboxed && separatorsUnknown) return;
        // `bash` splits it, which drops blanks around a path. Several words
        // are an error there, so only a single one names a file.
        foreach (way; splittings(target))
            if (way.fields.length == 1) deviceWrite(target, way.fields[0], way.whole.known);
    }

    private void deviceWrite(const Word target, string text, bool known)
    {
        if (known) judge.deviceWrite(text);
        else refuseComputed(target);
    }

    private void refuseComputed(const Word target)
    {
        if (!judge.sandboxed) throw new Blocked(format("it writes to `%s`, a target computed at run time", target.text),
            redirectHint(target.text));
    }

    /// Follow a `cd`. The directory is unknown unless every word is certain:
    /// each value a variable may hold, also none, leads to another one.
    private void changeDir(const Word[] args)
    {
        Word[] words;
        foreach (a; args)
        {
            auto e = expand(a, null);
            // A marked variable may hold more than the values known here.
            if (!e.known || unknownPwd(a)) { judge.base = null; return; }
            words ~= literalWord(a, e.text, a.glob);
        }
        judge.changeDir(words);
    }

    /// Judge a command whose operands are paths once for each way one of its
    /// words may expand, with the others at one of theirs: a word is judged on
    /// its own, only its position depends on the rest.
    private void pathCommand(string program, const Word[] args)
    {
        const(Word)[][][] ways;
        Option!Blocked undecided;
        foreach (a; args)
        {
            try ways ~= wordWays(program, a);
            catch (Blocked rule)
            {
                undecided = some(rule);
                ways ~= [(const(Word)[]).init];
            }
        }
        // `rm -f $files` can't reach a directory, however `$files` splits.
        if (!args.any!(a => makesDangerous(program, a.text))
            && !ways.any!(way => way.any!(words => words.any!(w => makesDangerous(program, w.text))))) return;
        foreach (rule; undecided) throw rule;
        // Operands that may vanish do: `find $d -delete` then starts at `.`.
        const(Word)[][] usual;
        foreach (way; ways)
        {
            auto empty = way.filter!(w => !w.length || (w.length == 1 && !w[0].text.length)).array;
            usual ~= empty.length ? empty[0] : way[0];
        }
        void judgeWith(size_t at, const Word[] chosen)
        {
            const(Word)[] words;
            foreach (i, u; usual) words ~= i == at ? chosen : u;
            judge.command(program, words);
        }
        judgeWith(args.length, null);
        foreach (i, way; ways)
            if (way.length > 1) foreach (w; way) judgeWith(i, w);
    }

    /// The literal words each way of expanding `word`, an argument of
    /// `program`, leaves; never empty. Refuses a device write to a computed target.
    private const(Word)[][] wordWays(string program, const Word word)
    {
        immutable device = devicePrograms.canFind(program);
        immutable lost = unknownPwd(word);
        const(Word) literalWord(string text, bool glob)
        {
            auto w = ValueGuard.literalWord(word, text, glob);
            w.unknownDir = lost;
            return w;
        }
        const(Word)[][] out_;
        foreach (way; splittings(word))
        {
            if (device && !way.whole.known && writesOperand(program, way.fields)) { refuseComputed(word); continue; }
            const(Word)[] words;
            foreach (field; way.fields) words ~= literalWord(field, word.glob);
            if (!words.length && (word.quoted && !word.splits)) words ~= literalWord("", false);
            out_ ~= words;
            // The value that leaves no word may be out of date (`d=; v=d;
            // export "$v=$PWD"`): it may also be a path from the unknown `$PWD`.
            if (!words.length && lost) out_ ~= [literalWord("", false)];
            // A wildcard from a value also adds the parent it empties. The path
            // as text stays checked: the parent alone would hide what follows
            // the wildcard (`build/*/../../.git`).
            if (word.glob || !way.whole.globs) continue;
            const(Word)[] globs;
            foreach (field; way.fields) globs ~= literalWord(field, true);
            out_ ~= globs;
        }
        if (!out_.length) out_ ~= (const(Word)[]).init;
        return out_;
    }

    /// Whether `word` expands `$PWD`, in any form (`/$PWD`, `${PWD%/*}`,
    /// `${x:-$PWD}` at any depth), while the directory is unknown: the shell may
    /// still be in the workspace, so no text stands for the path (issue #673).
    /// Also whether it expands a variable set from such a `$PWD` (issue #686), or
    /// one it doesn't name (`${!r}`), which may be either.
    private bool unknownPwd(const Word word) const
    {
        import std.regex : matchAll;
        static re = ctRegex!(`\$\{?([A-Za-z_][A-Za-z0-9_]*)`);
        // A value the line gives `PWD` itself doesn't make it known: a `cd`
        // overwrites it, and it may be set later or in a branch not taken.
        immutable pwdLost = judge.base is null;
        if (!pwdLost && !lost.length) return false;
        bool unknown(string name)
        {
            return (pwdLost && name == "PWD") || name in lost || anyVariable in lost
                || name == anyVariable || isReference(name);
        }
        if (word.braceVars.any!unknown) return true;
        const w = withMovedDollars(word);
        foreach (m; matchAll(w.text, re))
            if (!w.literalDollars.canFind(m.pre.length) && unknown(bareName(w, m.pre.length, m[1]))) return true;
        return false;
    }

    private static Word literalWord(const Word word, string text, bool glob) pure
    {
        Word w;
        w.text = text;
        w.glob = glob;
        w.quoted = word.quoted;
        return w;
    }

    /// Whether the line gives `IFS` a value nano-coder can't determine.
    private bool separatorsUnknown() const pure
    {
        auto ifs = "IFS" in values;
        return ifs !is null && (ifs.computed || ifs.truncated);
    }

    /// Every way the shell may expand `word` and split it into words: each of
    /// its `expansions`, split at the default separators and at each value the
    /// line gives `IFS`. One value at a time: `IFS=/` splits `x:/etc` into
    /// harmless words that hide the `/etc` that `IFS=:` leaves. Throws
    /// `Blocked` when there are too many ways, or the separators aren't known
    /// and the text holds more than an ordinary path.
    private Splitting[] splittings(const Word word)
    {
        auto wholes = expansions(word);
        auto ifs = "IFS" in values;
        string[] separators = [defaultIfs];
        if (ifs !is null && wholes.any!(e => e.splits))
        {
            if (separatorsUnknown && !wholes.all!(e => e.plain))
                throw new Blocked(format("the shell splits `%s` at the characters in IFS, which nano-coder can't determine",
                    word.text), "Quote the variable, or set IFS to one literal value");
            separators ~= ifs.values.filter!(v => v != defaultIfs).array;
            if (wholes.length * separators.length > maxExpansions) throw tooManyValues(word);
        }
        Splitting[] out_;
        foreach (e; wholes)
            foreach (at; e.splits ? separators : separators[0 .. 1]) out_ ~= Splitting(e, e.fields(at));
        return out_;
    }

    /// Every text `word` may expand to: `expand` for each combination of
    /// the values its variables may hold (issue #668). A variable that may
    /// also hold a computed value gets a placeholder as one of its values.
    /// Throws `Blocked` when there are too many combinations to check.
    private Expanded[] expansions(const Word unrolled)
    {
        const word = withMovedDollars(unrolled);
        if (!word.dynamic) return [Expanded(word.text, true)];
        size_t[string][] picks = [null];
        bool[string] seen;
        if (!judge.varsUnknown) foreach (name; variablesIn(word))
        {
            auto a = name in values;
            if (a is null || name in seen) continue;
            seen[name] = true;
            if (a.truncated) throw tooManyValues(word);
            immutable choices = a.values.length + (a.computed ? 1 : 0);
            if (choices < 2) continue; // `expand` finds the only one itself
            if (picks.length * choices > maxExpansions) throw tooManyValues(word);
            size_t[string][] next;
            foreach (pick; picks)
                foreach (i; 0 .. choices)
                {
                    auto p = pick.dup;
                    p[name] = i;
                    next ~= p;
                }
            picks = next;
        }
        Expanded[] out_;
        foreach (pick; picks) out_ ~= expand(word, pick);
        return out_;
    }

    /// Expand the variables of `word`, where `pick` chooses the value of a variable that may hold
    /// several, as an index into its `Values.values` (past the end: the computed
    /// one); without a choice such a variable is not known. A `$` the lexer
    /// found to be literal (`'$d'`) stays.
    private Expanded expand(const Word unrolled, const size_t[string] pick)
    {
        const word = withMovedDollars(unrolled);
        import std.process : environment;
        static re = ctRegex!(`\$\{([A-Za-z_][A-Za-z0-9_]*)(:?[?\-=+][^}]*)?\}|\$([A-Za-z_][A-Za-z0-9_]*)|\$\([^)]*\)|\$\(\.\.\.\)`);
        auto text = word.text;
        bool k = !text.canFind('`'); // left only inside a `${...}`
        string replace(Captures)(Captures caps, string bare)
        {
            string name = caps[1].length ? caps[1] : bare;
            if (!name.length)
            {
                k = false;
                return "";
            }
            // A loop or child script may have rebound any name: no value is
            // trusted, for paths, directories and programs alike (issue #617).
            if (judge.varsUnknown)
            {
                k = false;
                return "__" ~ name ~ "__";
            }
            string value;
            bool have = false;
            if (auto a = name in values)
            {
                auto chosen = name in pick;
                have = true;
                if (chosen !is null && *chosen < a.values.length) value = a.values[*chosen];
                else if (a.known) value = a.values[0];
                else { k = false; value = "__" ~ name ~ "__"; }
            }
            else if (name == "PWD")
            {
                // Unknown, not empty, after a `cd` that can't be followed: the
                // guard refuses a path from this word (`unknownPwd`, issue #673).
                have = true;
                if (judge.base !is null) value = judge.base;
                else { k = false; value = "__PWD__"; }
            }
            else if (name == "HOME") { value = judge.home; have = value !is null; }
            else
            {
                value = judge.envUntrusted ? null : environment.get(name);
                have = value !is null;
            }
            if (have && !value.length) have = false;
            if (!have) k = false;
            string m = caps[2];
            string mm = m.startsWith(":") ? m[1 .. $] : m;
            if (have)
            {
                if (mm.startsWith("+")) return mm[1 .. $];
                return value;
            }
            if (mm.startsWith("?")) return "__" ~ name ~ "__";
            if (mm.startsWith("-") || mm.startsWith("=")) return mm[1 .. $];
            return "";
        }
        string out_;
        size_t[2][] open;
        size_t pos = 0; // up to here `text` is in `out_`
        size_t from = 0;
        while (true)
        {
            auto m = matchFirst(text[from .. $], re);
            if (m.empty) break;
            immutable start = from + m.pre.length;
            from = start + 1;
            if (word.literalDollars.canFind(start)) continue;
            // `"$d"etc` reads `$detc`: the lexer knows where the name ends.
            auto bare = m[3].length ? bareName(word, start, m[3]) : null;
            from = start + (bare.length ? 1 + bare.length : m.hit.length);
            out_ ~= text[pos .. start];
            immutable at = out_.length;
            out_ ~= replace(m, bare);
            if (!word.quotedDollars.canFind(start)) open ~= [at, out_.length];
            pos = from;
        }
        out_ ~= text[pos .. $];
        return Expanded(out_, k, open);
    }
}

/// Every literal value a variable may hold is kept (issue #668).
unittest
{
    import nano.option : unwrap;
    import nano.result : toOption;
    Values d(string c) { return literalValues(parse(c).toOption.unwrap("test line parses"))["d"]; }
    assert(d("d=x; d=/") == Values(["x", "/"]) && !d("d=x; d=/").known);
    assert(d("d=x; d=x").known);
    assert(d("d=/; bash -c 'd=x'") == Values(["/", "x"]));
    assert(d("d=/; bash <<'EOF'\nd=x\nEOF") == Values(["/", "x"]));
    assert(d("d=$(mktemp -d)") == Values(null, true));
    assert(d("d=/; d=$(mktemp -d)") == Values(["/"], true));
    assert(d("d=/; echo ${d:=x}") == Values(["/"], true));
    assert(d("d=/u; d+=sr") == Values(["/u", "/usr"], true));
    assert(d("d=$(mktemp -d); d+=/") == Values(null, true));
    assert(d("d=x; d[0]=/") == Values(["x", "/"], true) && d("d=x; d[1]=/").known);
    assert(d("d=x; d[i=0]+=/") == Values(["x", "x/"], true));
    // An expansion in the subscript, or a glob, doesn't hide a literal value.
    foreach (index; ["$i", "${a[0]}", "a[0]", "$(echo 0)", "`echo 0`", "$((0))", "\"$i\""])
        assert(d("d=x; d[" ~ index ~ "]=/") == Values(["x", "/"], true), index);
    // Where the subscript ends isn't certain: each value it may leave counts.
    foreach (index; ["b[0]=0", "${a[0]=[}", "${a[0]=]}", "${a:+]=}", "$((a[0]=0))", "\"]=\""])
        assert(d("d=x; d[" ~ index ~ "]=/").values.canFind("/"), index);
    assert(d("d=x; d[0]=a[1]=/") == Values(["x", "a[1]=/"], true));
    assert(d("d=x; d[$i]+=/") == Values(["x", "x/"], true));
    assert(d("d=x; d[$i]=$y") == Values(["x"], true));
    // `$d` is the first element of an array, or the one its subscript puts there.
    assert(d("d=(/ x)") == Values(["/", ""]) && d("d=('/' x) y") == Values(["/", ""]) && d("d=()") == Values([""]));
    assert(d("d=x; d=(/ y)") == Values(["x", "/", ""]) && d("d=x; d=([1]=/)") == Values(["x", ""]));
    assert(d("d=($x / y)") == Values(["/", ""], true) && d("d=({/,x})").values.canFind("/"));
    // An alternative that may vanish leaves the next one first; a literal one ends the search.
    foreach (e; ["{,/}", "{,{/,x}}", "{,}/", "{,/} y"]) assert(d("d=(" ~ e ~ ")") == Values(["/", ""]), e);
    assert(d("d=({$x,/} y)") == Values(["/", ""], true) && d("d=({x*,/} y)") == Values(["x*", "/", ""], true));
    assert(d(`d=({"",/})`) == Values([""]) && d(`d=({,"/"})`) == Values(["/", ""]));
    assert(d(`d=({"x*",/,y*})`) == Values(["x*", ""]) && d(`d=({$x,"/"})`) == Values(["/", ""], true));
    assert(d("d=({a,b} /)") == Values(["a", ""]) && d("d=({{,/})") == Values(["{", ""]));
    assert(d(`d=("$x" /)`) == Values([""], true) && d(`d=("[0]=/")`) == Values(["[0]=/", ""]));
    assert(d("d=([x] /)") == Values(["[x]", "/", ""], true) && d("d=x; d[ 1 ]=a[0]=/").known);
    assert(d("d=([1]=a[0]=/)") == Values([""]) && d("d=([ 0 ]=a[1]=/)").values.canFind("a[1]=/"));
    assert(d("d=(" ~ "{,}".replicate(7) ~ " /)").truncated);
    assert(d("d=x; d+=(/)") == Values(["x", "/"], true));
    assert(d("d=y; d=([ 0 ]+=/)") == Values(["y", "y/", "/", ""], true));
    // A key 0 of an associative array; a key elsewhere is not one.
    assert(d("d=(0 /)") == Values(["0", "/", ""]) && d("d=(a 0 /)") == Values(["a", ""]));
    // An element with a subscript that is computed may be empty, unless it isn't the one at 0.
    assert(d("d=x; d+=([0]=$y)") == Values(["x", ""], true) && d("d=x; d+=([1]=$y)") == Values(["x"], true));
    assert(d("d=x; d[ 0 ]=/") == Values(["x", "/"], true) && d("d=x; d[ 1 ]=/").known);
    assert(d("d=x; d=/*") == Values(["x", "/*"], true));
    Values ifs(string c) { return literalValues(parse(c).toOption.unwrap("test line parses")).get("IFS", Values()); }
    assert(ifs("IFS=:; IFS=/") == Values([":", "/"]) && ifs("IFS=:") == Values([":"]));
    // One set only for a `read` is gone after it.
    foreach (c; ["IFS= read -r d", "IFS=$x read -r d", "a=b IFS+=: read d", "if IFS=, read d; then :; fi"])
        assert(ifs(c) == Values(), c);
    foreach (c; ["IFS=: eval x", "IFS=: true", "export IFS=: read", "IFS=:; IFS=. read d"]) assert(ifs(c) == Values([":"]), c);
    assert(ifs("IFS=. read IFS") == Values(null, true));
    assert(ifs("IFS+=:") == Values([defaultIfs ~ ":"], true));
    foreach (c; ["read -r IFS", "printf -v IFS :", "command read a IFS"]) assert(ifs(c) == Values(null, true), c);
    assert(ifs("unset IFS") == Values() && ifs("echo IFS") == Values());
    // Putting a saved `IFS` back adds no value, unless the copy may have changed.
    foreach (c; ["o=$IFS; IFS=:; IFS=$o", `o="$IFS"; IFS=:; IFS="${o}"`, "local o=$IFS; IFS=:; local IFS=$o"])
        assert(ifs(c) == Values([":"]), c);
    foreach (c; ["o=($IFS); IFS=$o", "o=$IFS; o[ 0 ]=x; IFS=$o", "o=$IFS; o=$x; IFS=$o", "o=$x; o=$IFS; IFS=$o", "o=$IFS; read o; IFS=$o", "o=$IFS; o+=x; IFS=$o",
        "o=$IFS; o[$i]=x; IFS=$o", "o=$IFS; echo ${o:=$x}; IFS=$o", "o=$IFS; IFS=$o$x", "o=$IFSx; IFS=$o",
        `o=$IFS; IFS="$o"x`, "IFS=$o"])
        assert(ifs(c).computed, c);
    string many;
    foreach (i; 0 .. maxKnownValues + 1) many ~= "d=" ~ i.to!string ~ "; ";
    assert(d(many).truncated && d(many).values.length == maxKnownValues);
    // Past the cap nothing is worked out, but what else is known still counts (issue #688).
    foreach (more; ["d+=y;", "d[0]+=y;", "d=y;", "d=([0]+=y);"])
        assert(d(many ~ more.replicate(1_000)).values == d(many).values && d(many ~ more).truncated, more);
    assert(!d(many).computed && d(many ~ "d+=y").computed && d(many ~ "d=$x").computed);
    assert(d("d+=y ".replicate(10_000)).full && d("d[" ~ "b]+=".replicate(12_500) ~ "x").full);
    // Nor does an assignment that adds nothing copy the long values it finds below the cap.
    foreach (nothing; ["d+=;", "d[0]=y;"])
    {
        // Each append doubles the values, many of one length: slow to copy and to compare.
        auto below = "d=" ~ "z".replicate(25_000) ~ ";d+=a;d+=b;d+=c;d+=e;d+=f;d=y;";
        assert(d(below).values.length == 33 && !d(below).truncated);
        assert(d(below ~ nothing.replicate(15_000)).values == d(below).values, nothing);
    }
}
