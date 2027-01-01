/// App-owned frame renderer (frame.rs). Each render turns the state into
/// lines at the current width: the transcript, the input editor, then the
/// status bar as the last line. The frame is diffed against the previous one
/// and only what changed is rewritten. A width change clears the screen and
/// scrollback and redraws everything, so history reflows.
///
/// Rust keeps a list of typed items. D keeps the transcript as the logical
/// lines the console printed (`Transcript`, fed the bytes it writes), which
/// reflow the same way; the layout helpers are ported as they are.
module nano.frame;

@safe:

import std.string : representation;
import nano.arith : saturatingSub;
import nano.option : Option, some, none, unwrap;

import std.array : Appender, appender, replace, replicate;
import std.format : format;
import std.datetime.date : TimeOfDay;
import std.algorithm.searching : canFind;
import std.string : indexOf;
import std.utf : decode;
import nano.lineedit : charWidth;

enum syncStart = "\x1b[?2026h", syncEnd = "\x1b[?2026l";
private enum DIM = "\x1b[2m", BOLD = "\x1b[1m", RESET = "\x1b[0m";

/// The sentinel `editorLines` puts where the cursor has no character to
/// overlay (end of the text, on a newline), swapped for a reverse-video
/// blank after layout.
enum dchar cursorMark = '\0';

/// Starts a row that continues the logical line above it (a wrap the
/// renderer made, not a newline in the text). It takes no cell: the renderer
/// drops it and joins the rows through the terminal's own autowrap, so the
/// terminal records a soft wrap and a copy across the rows has no newline.
enum dchar softWrap = '\uE002';
/// `softWrap` as a string.
enum softWrapMark = "\uE002";

/// Marks a line as verbatim (code): `wrapAnsi` breaks it by character at
/// the full width, never at spaces, so a copy across its rows is exact. Takes
/// no cell.
enum dchar verbatim = '\uE003';
/// `verbatim` as a string.
enum verbatimMark = "\uE003";

/// A word separator consumed by a wrap one cell short of the edge before a
/// double-width glyph. The row above can't hold it and the frame pads nothing
/// there (a pad would copy into the joined text), so the wrappers move the
/// separator into this zero-cell mark at the start of the continuation row;
/// the frame emits it as a space and pads the row above to the edge, and a
/// copy across the wrap keeps the words apart.
enum dchar sepWrap = '\uE004';
/// `sepWrap` as a string.
enum sepWrapMark = "\uE004";

/// `s` without soft-wrap, verbatim or separator marks (output that bypasses
/// the frame).
string dropSoftWraps(string s) pure
{
    import std.array : replace;
    return s.replace(softWrapMark, "").replace(verbatimMark, "").replace(sepWrapMark, "");
}

/// `s` with any literal mark character (`softWrap`, `verbatim`, `sepWrap`)
/// replaced by U+FFFD, so untrusted text can never forge wrap metadata.
string escapeMarks(string s) pure
{
    import std.array : replace;
    return s.replace(softWrapMark, "\uFFFD").replace(verbatimMark, "\uFFFD").replace(sepWrapMark, "\uFFFD");
}

size_t cellWidth(dchar c) pure nothrow
{
    return c == cursorMark ? 1 : c == softWrap || c == verbatim || c == sepWrap ? 0 : charWidth(c);
}

private bool isFinal(dchar c) pure nothrow { return c >= '@' && c <= '~'; }

/// Model text shown verbatim (no markdown renderer in between): every
/// control character but newline and tab becomes U+FFFD (CR is dropped), so no escape —
/// a fold or refold mark included — can form, even across chunks.
string rawModelText(string s) pure
{
    import std.uni : isControl;
    import std.utf : byDchar;
    string o;
    foreach (dchar c; s.byDchar)
        if (c != '\r') o ~= c != '\n' && c != '\t' && isControl(c) ? '\uFFFD' : c;
    return o;
}

/// Visible width in cells, ignoring CSI sequences.
size_t visibleWidth(string text) pure
{
    size_t n, i;
    while (i < text.length)
    {
        auto c = decode(text, i);
        if (c == '\x1b')
        {
            if (i < text.length && text[i] == '[')
            {
                i++;
                while (i < text.length) if (isFinal(decode(text, i))) break;
            }
            continue;
        }
        n += cellWidth(c);
    }
    return n;
}

private bool isControl(dchar c) pure nothrow { return c < 0x20 || (c >= 0x7f && c < 0xa0); }

/// Expands tabs (8-column stops) and drops every control and escape except
/// SGR styling, so content can't move the cursor out of its row.
string sanitize(string line) pure
{
    enum TAB = 8;
    // Fast path: when `line` has no tabs, control bytes, or non-SGR escapes,
    // return it verbatim so `wrapAnsi` / `Transcript.cache` share the original
    // backing string instead of allocating a duplicate copy (issue #310).
    {
        bool clean = true;
        size_t p;
        while (p < line.length)
        {
            auto c = decode(line, p);
            if (c == '\x1b')
            {
                if (p < line.length && line[p] == '[')
                {
                    p++;
                    dchar fin = 0;
                    bool valid = true;
                    while (p < line.length)
                    {
                        auto n = decode(line, p);
                        if (isFinal(n)) { fin = n; break; }
                        if (!((n >= '0' && n <= '9') || n == ';' || n == ':')) valid = false;
                    }
                    if (valid && fin == 'm') continue;
                }
                clean = false;
                break;
            }
            if (c == '\t' || (c != cursorMark && isControl(c))) { clean = false; break; }
        }
        if (clean) return line;
    }
    auto out_ = appender!string;
    size_t col, i;
    while (i < line.length)
    {
        auto c = decode(line, i);
        if (c == '\x1b')
        {
            if (i < line.length && line[i] == '[')
            {
                auto start = i - 1;
                i++;
                dchar fin = 0;
                bool valid = true;
                while (i < line.length)
                {
                    auto n = decode(line, i);
                    if (isFinal(n)) { fin = n; break; }
                    if (!((n >= '0' && n <= '9') || n == ';' || n == ':')) valid = false;
                }
                if (valid && fin == 'm') out_ ~= line[start .. i];
            }
            continue;
        }
        if (c == '\t')
        {
            auto n = TAB - col % TAB;
            out_ ~= " ".replicate(n);
            col += n;
            continue;
        }
        if (c == cursorMark) { out_ ~= c; col++; continue; }
        if (isControl(c)) continue;
        out_ ~= c;
        col += cellWidth(c);
    }
    return out_[];
}

/// Truncates a (styled) string to `width` cells with an ellipsis and reset.
string fit(string text, size_t width) pure
{
    text = sanitize(text);
    if (visibleWidth(text) <= width) return text;
    auto keep = width > 0 ? width - 1 : 0;
    auto out_ = appender!string;
    size_t seen, i;
    while (i < text.length)
    {
        auto at = i;
        auto c = decode(text, i);
        if (c == '\x1b')
        {
            if (i < text.length && text[i] == '[')
            {
                i++;
                while (i < text.length) if (isFinal(decode(text, i))) break;
            }
            out_ ~= text[at .. i];
            continue;
        }
        auto w = cellWidth(c);
        if (seen + w > keep) break;
        out_ ~= c;
        seen += w;
    }
    out_ ~= "…" ~ RESET;
    return out_[];
}

/// Wraps one logical line to `width` cells, keeping escape sequences and
/// breaking at spaces where it can.
string[] wrapAnsi(string line, size_t width) pure
{
    import std.string : stripRight, stripLeft, indexOf;
    if (width < 1) width = 1;
    line = sanitize(line);
    // Fast path: if the sanitized line already fits in `width` cells, return a
    // 1-element slice referencing `line` directly without rebuilding it into a
    // new string. Cuts `Transcript.cache` text duplication when lines fit.
    if (visibleWidth(line) <= width) return [line];
    // Code breaks by character: a space is content, and the row above a break
    // is always full, so the copy joins the rows with nothing added.
    immutable code = line.indexOf(verbatimMark) >= 0;
    string[] out_;
    string cur;
    size_t vis;
    ptrdiff_t brk = -1;
    void breakLine(bool wideNext = false)
    {
        if (brk >= 0)
        {
            auto rest = cur[brk .. $];
            auto row = cur[0 .. brk].stripRight(" ");
            out_ ~= row;
            cur = rest.stripLeft(" ");
            // One cell short of the edge before a wide glyph, the separator
            // fits nowhere: the frame pads nothing there, so it survives the
            // wrap as a mark the frame emits as a space (keeping the copy's
            // words apart).
            if (wideNext && row.length < brk && visibleWidth(row) + 1 == width)
                cur = sepWrapMark ~ cur;
            vis = visibleWidth(cur);
        }
        else
        {
            out_ ~= cur;
            cur = null;
            vis = 0;
        }
        brk = -1;
    }
    size_t i;
    while (i < line.length)
    {
        auto at = i;
        auto c = decode(line, i);
        if (c == '\x1b')
        {
            if (i < line.length && line[i] == '[')
            {
                i++;
                while (i < line.length) if (isFinal(decode(line, i))) break;
            }
            cur ~= line[at .. i];
            continue;
        }
        if (c == ' ' && !code)
        {
            if (vis >= width)
            {
                // The separator falls on the edge: it starts the next row, so
                // a copy across the wrap still has it (a row that ends short
                // is padded with spaces instead).
                out_ ~= cur.stripRight(" ");
                cur = " ";
                vis = 1;
                brk = -1;
                continue;
            }
            cur ~= ' ';
            vis++;
            brk = cur.length;
            continue;
        }
        auto w = cellWidth(c);
        if (vis >= width) { if (code) brk = -1; breakLine(w > 1); }
        if (w > 1 && vis + w > width && cur.length) { if (code) brk = -1; breakLine(true); }
        cur ~= line[at .. i];
        vis += w;
    }
    out_ ~= cur;
    foreach (ref r; out_[1 .. $]) r = softWrapMark ~ r;
    return out_;
}

/// Splits on newlines and wraps each line.
string[] wrapBlock(string text, size_t width) pure
{
    import std.algorithm : splitter;
    string[] out_;
    foreach (l; text.splitter('\n')) out_ ~= wrapAnsi(l, width);
    return out_;
}

/// The editor as wrapped rows, with a reverse-video block at `cursor` (an
/// index into `text`'s characters). The prompt may be styled.
string[] editorLines(string prompt, dstring text, size_t cursor, size_t width) pure
{
    import std.algorithm : splitter;
    import std.array : replace;
    import std.conv : to;
    if (width < 1) width = 1;
    if (cursor > text.length) cursor = text.length;
    // The block overlays the character after the insertion point in reverse
    // video (as a terminal's own block cursor does); inserting a blank cell
    // there instead shifted the rest of the line one cell right, reading as
    // an off-by-one against Backspace/Delete ("any" cursor-1-back rendered
    // "an y"). `sanitize` keeps well-formed SGR and `wrapAnsi` carries
    // escapes at no cell cost, so the character keeps exactly its own width.
    // The one-cell sentinel (a reverse-video blank) remains only where
    // there is no printable character to overlay.
    string marked;
    if (cursor < text.length && text[cursor] != '\n'
            && (text[cursor] == '\t' || !isControl(text[cursor])))
        marked = text[0 .. cursor].to!string ~ "\x1b[7m"
            ~ text[cursor .. cursor + 1].to!string ~ "\x1b[27m"
            ~ text[cursor + 1 .. $].to!string;
    else
        marked = (text[0 .. cursor] ~ cursorMark ~ text[cursor .. $]).to!string;
    marked = escapeMarks(marked);
    // The first logical line wraps together with the prompt at the full
    // width (a placeholder of the prompt's cells stands in for it), so a
    // character-broken continuation row is full and a copy across it has
    // no padding inside a long token.
    auto pw = visibleWidth(prompt);
    if (pw >= width) pw = 0;
    auto hold = "\uE005".replicate(pw);
    string[] lines;
    size_t n;
    foreach (logical; marked.splitter('\n'))
        lines ~= wrapAnsi(n++ == 0 ? hold ~ logical : logical, width);
    if (!lines.length) lines = [""];
    import std.algorithm : startsWith;
    assert(lines[0].startsWith(hold));
    lines[0] = BOLD ~ prompt ~ RESET ~ lines[0][hold.length .. $];
    foreach (ref l; lines) l = fit(l, width).replace("\0", "\x1b[7m \x1b[27m");
    return lines;
}

/// The whole frame: transcript, editor, then the status bar as the last
/// line (a multi-line status, such as live sub-agent rows, ends the frame).
string[] compose(const string[] transcript, const string[] editor, string status) pure
{
    import std.array : split;
    return transcript.dup ~ editor.dup ~ status.split("\n");
}

/// The dim `⏸N queued` row under the editor (null when nothing is queued).
string queueIndicator(size_t queued, size_t width) pure
{
    return queued ? fit(format("%s⏸%s queued · /queue to edit%s", DIM, queued, RESET), width ? width : 1) : null;
}

/// A hint shown in place of the status bar (e.g. "Ctrl-C again to exit").
string transientStatus(string text, size_t width) pure
{
    return fit(DIM ~ text ~ RESET, width ? width : 1);
}

/// The first line that differs, or -1 when the frames are identical.
ptrdiff_t firstDiff(const string[] prev, const string[] next) pure nothrow
{
    auto common = prev.length < next.length ? prev.length : next.length;
    foreach (i; 0 .. common) if (prev[i] != next[i]) return i;
    return prev.length != next.length ? common : -1;
}

/// The terminal rows a composed line takes once written (wide glyphs that
/// would cross the edge move whole to the next row).
size_t linePhysicalRows(string line, size_t width) pure
{
    if (width < 1) width = 1;
    size_t rows = 1, col, i;
    while (i < line.length)
    {
        auto c = decode(line, i);
        if (c == '\x1b')
        {
            if (i < line.length && line[i] == '[')
            {
                i++;
                while (i < line.length) if (isFinal(decode(line, i))) break;
            }
            continue;
        }
        auto w = cellWidth(c);
        if (!w) continue;
        if (col + w > width && col > 0) { rows++; col = 0; }
        col += w;
    }
    return rows;
}

size_t physicalRows(const string[] frame, size_t width) pure
{
    size_t n;
    foreach (l; frame) n += linePhysicalRows(l, width);
    return n;
}

/// Owns the terminal and renders frames, diffing against the last one: a
/// size change (or the first frame) clears and redraws everything, anything
/// else rewrites from the first changed line. Writes are synchronized output.
final class FrameRenderer
{
    private void delegate(string) @safe out_;
    private string[] prev;
    private size_t width, height;
    private bool started;
    // After an editor shrink with rows in scrollback, `prev[0 .. frozen]` is
    // physical history standing for the frame's first `frozenLogical` rows
    // (the transcript) plus stale editor rows that can't be taken back.
    private size_t frozen, frozenLogical;
    // The logical transcript the frozen rows stand for: checked against the
    // incoming frame directly, since `prev[0 .. frozen]` may hold old editor
    // rows (after repeated shrinks) that no longer match the logical prefix.
    // Kept as row slices (16 B per row, never the text): comparing them is
    // a short-circuiting memcmp, far cheaper than hashing the scrollback on
    // every render (PR review).
    private string[] frozenText;
    // A row of `prev` whose predecessor still carries a terminal wrap flag
    // (it was a continuation, now blank at the top of the screen): the
    // physical join survives until the row is redrawn from scratch.
    private size_t staleJoin = size_t.max;

    this(void delegate(string) @safe out_) pure { this.out_ = out_; }

    /// The row last drawn on 1-based screen row `y` and its index in the
    /// drawn history, or none for a row above or below it. The frame sits
    /// at the bottom of the screen (`fullRedraw`), one row per entry.
    Option!(size_t) drawnIndexAt(size_t y) const pure nothrow
    {
        if (!started || y < 1 || y > height) return Option!size_t(none);
        immutable top = saturatingSub(prev.length, height);
        immutable blank = saturatingSub(height, prev.length);
        if (y - 1 < blank) return Option!size_t(none);
        return some(top + (y - 1 - blank));
    }

    /// The text of drawn row `i` (`drawnIndexAt`).
    string drawnRow(size_t i) const pure nothrow { return i < prev.length ? prev[i] : null; }

    /// The logical frame index drawn row `i` stands for, for a transcript
    /// row (above any gap): past an editor shrink the first `frozen` drawn
    /// rows are retained history with no logical row of their own, and the
    /// rest are shifted by the difference. None for a frozen row.
    Option!size_t logicalIndex(size_t i) const pure nothrow
    {
        if (i >= prev.length || i < frozen) return Option!size_t(none);
        return some(i - frozen + frozenLogical);
    }

    /// The next render is a full redraw (something else drew on the screen).
    void invalidate() pure { started = false; }

    /// Draws `frame` (one terminal row per entry). `gapAt` is where blank
    /// rows go when the frame gets shorter (the transcript's end): rows that
    /// scrolled into the terminal's scrollback can't move back down, so the
    /// frame keeps its height and the space fills as output arrives.
    void render(const string[] frame, size_t width, size_t height, size_t gapAt = size_t.max)
    {
        if (width < 1) width = 1;
        if (height < 1) height = 1;
        if (!started || width != this.width || height != this.height) fullRedraw(frame, width, height);
        else differential(frame, width, height, gapAt);
        this.width = width;
        this.height = height;
        started = true;
    }

    private void fullRedraw(const string[] frame, size_t width, size_t height)
    {
        auto buf = appender!string;
        // Drop any scroll region, then clear the screen and scrollback: the frame re-emits the whole transcript.
        buf ~= syncStart ~ "\x1b[r\x1b[H\x1b[2J\x1b[3J";
        auto physical = physicalRows(frame, width);
        buf ~= format("\x1b[%s;1H", physical < height ? height - physical + 1 : 1);
        emitRows(buf, frame, width, false);
        buf ~= syncEnd;
        out_(buf[]);
        prev = frame.dup;
        frozen = frozenLogical = 0;
        frozenText = null;
        staleJoin = size_t.max;
    }

    /// Rewrites from the first changed row. Rows that went into the
    /// terminal's scrollback are never touched: new rows scroll in at the
    /// bottom, so a user reading scrollback keeps their place. Only a change
    /// above the screen (a fold toggled far back, the transcript cap) or a
    /// row wider than the terminal redraws everything.
    private void differential(const string[] inFrame, size_t width, size_t height, size_t gapAt)
    {
        // Map the logical frame onto the retained physical history: the
        // transcript prefix is replaced by the frozen rows standing for it,
        // so new output after it fills the gap instead of looking like a
        // change to scrollback.
        const(string)[] frame = inFrame;
        const logicalGap = gapAt;
        if (frozen)
        {
            if (frame.length < frozenLogical || prev.length < frozen
                || frame[0 .. frozenLogical] != frozenText
                || (gapAt != size_t.max && gapAt < frozenLogical))
                return fullRedraw(inFrame, width, height);
            frame = prev[0 .. frozen] ~ frame[frozenLogical .. $];
            if (gapAt != size_t.max) gapAt = gapAt - frozenLogical + frozen;
        }
        auto d = firstDiff(prev, frame);
        if (d < 0) return;
        // Screen rows are computed from entry indices: both frames must be one row per entry.
        if (physicalRows(frame, width) != frame.length || physicalRows(prev, width) != prev.length)
            return fullRedraw(inFrame, width, height);
        auto top = saturatingSub(prev.length, height);
        // A shorter frame keeps its height: blank rows open at the gap (the
        // transcript's end). Compose that first and diff against it, so a
        // shrink that leaves the scrolled-off rows alone never redraws.
        string[] shown;
        if (frame.length < prev.length)
        {
            size_t at = gapAt <= frame.length ? gapAt : d;
            // A gap above the screen would move scrollback rows: open it at
            // the top of the screen instead, past any continuation of a
            // wrapped line (independently of where the change starts).
            if (at < top)
            {
                at = top < frame.length ? top : frame.length;
                while (at < frame.length && joins(frame, at)) at++;
            }
            shown = new string[prev.length];
            shown[0 .. at] = frame[0 .. at];
            shown[at + (prev.length - frame.length) .. $] = frame[at .. $];
            auto sd = firstDiff(prev, shown);
            if (sd < 0) { prev = shown; return; }
            d = sd;
            // Only the rows after the transcript's end (the editor) changed,
            // but some of them scrolled off: leave the scrollback as it is and
            // redraw the screen with the shrunken tail at its bottom.
            if (d < top && gapAt <= frame.length && d >= gapAt
                && frame.length - gapAt <= height && prev.length >= height)
            {
                immutable blank = height - (frame.length - gapAt);
                shown.length = top + blank + (frame.length - gapAt);
                shown[0 .. top] = prev[0 .. top];
                shown[top .. top + blank] = null;
                shown[top + blank .. $] = frame[gapAt .. $];
                frozen = top;
                frozenLogical = logicalGap;
                frozenText = inFrame[0 .. logicalGap].dup;
                d = firstDiff(prev, shown);
                if (d < 0) { prev = shown; return; }
            }
        }
        else shown = frame.dup;
        if (d < top) return fullRedraw(inFrame, width, height);
        size_t diff = d;
        // A soft-wrapped line is rewritten from its start, so the terminal
        // keeps its wrap; but not past the top of the screen, as the rows
        // above are scrollback (the wrap flag of a row up there stays).
        // Rewind through continuations in either frame: a soft wrap that
        // became a hard newline must also clear the old row's wrap flag.
        while (diff > top && (joins(shown, diff) || joins(prev, diff))) diff--;
        // The row above the screen keeps its wrap flag, so a join at `top`
        // that changed (soft became hard or the reverse) can't be rewritten
        // in place: the copy would still join (or split) the old way. A blank
        // row there is harmless: the old line just ends in spaces.
        // A blank row keeps the old flag recorded (`staleJoin`), so filling it
        // later compares against the physical flag, not the blank.
        const prevJoinsTop = joins(prev, top) || staleJoin == top;
        if (diff == top && top > 0 && shown[top].length && joins(shown, top) != prevJoinsTop)
            return fullRedraw(inFrame, width, height);
        if (diff == top && top > 0 && !shown[top].length && prevJoinsTop) staleJoin = top;
        else if (staleJoin != size_t.max && diff <= staleJoin && staleJoin < shown.length && shown[staleJoin].length)
            staleJoin = size_t.max;
        auto row = prev.length >= height ? diff - top + 1 : height - prev.length + diff + 1;
        auto buf = appender!string;
        // A pure append lands one row past the bottom (diff == prev.length). A
        // cursor move there is clamped by the terminal to the last row, so the
        // first appended row would overwrite the current bottom row and leave
        // the screen one row behind the stored frame. Position at the bottom
        // row and scroll once per appended row first, so the previous bottom
        // row moves up into scrollback and the new rows write below it. Only
        // one CRLF here: emitRows already emits a CRLF between rows, which
        // scrolls once for each further appended row.
        // Rewriting from a continuation row skips the line's earlier rows, and
        // with them the SGR state they set: replay it so the clipped rows keep
        // the line's color and style.
        auto lead = activeStyle(shown, diff);
        if (row > height)
        {
            buf ~= syncStart ~ format("\x1b[%s;1H", height) ~ "\r\n" ~ lead;
            emitRows(buf, shown[diff .. $], width, true);
            buf ~= syncEnd;
            out_(buf[]);
            prev = shown;
            return;
        }
        buf ~= syncStart ~ format("\x1b[%s;1H", row) ~ lead;
        emitRows(buf, shown[diff .. $], width, true);
        buf ~= syncEnd;
        out_(buf[]);
        prev = shown;
    }
}

/// The SGR sequences that the rows of row `i`'s logical line above it set,
/// in order: replaying them restores the style active where row `i` starts.
/// Empty when row `i` starts its logical line.
private string activeStyle(const string[] rows, size_t i) pure
{
    if (!joins(rows, i)) return "";
    size_t start = i;
    while (start > 0 && joins(rows, start)) start--;
    auto acc = appender!string;
    foreach (r; rows[start .. i])
    {
        size_t k;
        while (k < r.length)
        {
            if (r[k] == '\x1b' && k + 1 < r.length && r[k + 1] == '[')
            {
                size_t e = k + 2;
                while (e < r.length && !(r[e] >= 0x40 && r[e] <= 0x7e)) e++;
                if (e < r.length)
                {
                    if (r[e] == 'm') acc ~= r[k .. e + 1];
                    k = e + 1;
                    continue;
                }
                break;
            }
            k++;
        }
    }
    return acc[];
}

/// Whether row `i` continues the row above it through a soft wrap.
private bool joins(const string[] rows, size_t i) pure
{
    import std.string : indexOf;
    return i > 0 && i < rows.length
        && (rows[i].indexOf(softWrapMark) >= 0 || rows[i].indexOf(sepWrapMark) >= 0)
        && visibleWidth(dropSoftWraps(rows[i])) > 0;
}

/// Cell width of the first visible glyph of `text` (0 if none).
private size_t firstGlyphWidth(string text) pure
{
    size_t i;
    while (i < text.length)
    {
        import std.utf : stride;
        i += stride(text, i);
        auto w = visibleWidth(text[0 .. i]);
        if (w) return w;
    }
    return 0;
}

/// Writes `rows` from the cursor. A row that continues the one above is
/// reached through autowrap (the row above padded to the edge) rather than a
/// newline, so the terminal joins them when text is copied. With `clear`,
/// each row also erases what was there before.
private void emitRows(ref Appender!string buf, const string[] rows, size_t width, bool clear)
{
    foreach (i, l; rows)
    {
        // A separator consumed by the wrap rides the continuation row as a
        // zero-cell mark; emit it as the space it was.
        auto text = dropSoftWraps(l).replace(sepWrapMark, " ");
        auto cont = joins(rows, i);
        if (i && !cont) buf ~= "\r\n";
        if (clear && !cont) buf ~= "\x1b[2K";
        buf ~= text;
        auto vis = visibleWidth(text);
        if (joins(rows, i + 1))
        {
            // A wide glyph one cell short of the edge wraps by itself; a pad
            // space there would be copied into the joined text. But when the
            // next row carries a wrapped-away separator, the space belongs to
            // the text: pad to the edge so it is emitted.
            auto gap = vis < width ? width - vis : 0;
            if (gap == 1 && rows[i + 1].indexOf(sepWrapMark) < 0
                    && firstGlyphWidth(dropSoftWraps(rows[i + 1])) == 2) gap = 0;
            if (gap) buf ~= " ".replicate(gap);
        }
        else if (clear && cont && vis < width) buf ~= "\x1b[K";
    }
}

/// Collapses a burst of resize events into one render after `quiet` ms.
struct Debouncer
{
    long quiet;
    private long last = long.min;

    void record(long nowMs) pure { last = nowMs; }
    bool ready(long nowMs) pure const { return last == long.min || nowMs - last >= quiet; }
    void clear() pure { last = long.min; }
    bool pending() pure const { return last != long.min; }
}

/// Untrusted text with every line kept and control characters dropped.
string sanitizeLines(string s) pure
{
    import nano.trajectory : terminalSafe;
    import std.algorithm : map;
    import std.array : join, split;
    return s.split('\n').map!(l => terminalSafe(l)).join("\n");
}

/// Expanded detail under a call or thought: sanitized lines, indented by four.
string expandedBody(string text, string style) pure
{
    import std.algorithm : splitter;
    import std.string : strip;
    string out_;
    auto clean = sanitizeLines(text.strip);
    if (!clean.length) return null;
    foreach (l; clean.splitter('\n'))
        out_ ~= "    " ~ (style.length ? style ~ l ~ "\x1b[0m" : l) ~ "\n";
    return out_;
}

/// A tool result with every line shown (`output` already sanitized).
string expandedResult(bool ok, string output, bool color = true) pure
{
    import std.array : replicate, split;
    import std.range : walkLength;
    import std.string : stripRight;
    string mark = ok ? "⎿" : "⎿ error:";
    string on = !color ? "" : ok ? "\x1b[2m" : "\x1b[38;5;203m", off = color ? "\x1b[0m" : "";
    auto body = output.stripRight;
    if (!body.length) return format("  %s%s (no output)%s\n", on, mark, off);
    auto pad = " ".replicate(mark.walkLength + 3);
    string text;
    foreach (i, l; body.split('\n'))
        text ~= (i == 0 ? format("  %s%s %s%s", on, mark, l.stripRight("\r"), off) : pad ~ on ~ l.stripRight("\r") ~ off) ~ "\n";
    return text;
}

// rust: frame.rs::expanded_content_is_sanitized
unittest
{
    assert(expandedResult(true, "a\nb", false) == "  ⎿ a\n    b\n");
    assert(expandedResult(false, "x\ny", false) == "  ⎿ error: x\n           y\n");
    assert(expandedResult(true, "", false) == "  ⎿ (no output)\n");
    import std.algorithm : canFind;
    auto b = expandedBody("{\n  \"a\": 1\n}\x1b]0;pwn\x07\x1b[2J", "");
    assert(b.canFind("    {\n      \"a\": 1\n") && !b.canFind("\x1b"), b);
}

/// The OSC number of a fold mark (`foldMark`).
enum foldOsc = "8770";

/// An in-band mark, written right after a collapsed block, that makes its
/// last `lines` lines a fold: Ctrl-O swaps them for `expanded` (and back).
/// Folds sharing a non-empty `id` (a tool call and its result) toggle
/// together. Only for the frame transcript: a terminal would show it.
string foldMark(string id, size_t lines, string expanded) pure
{
    import std.base64 : Base64;
    import std.conv : to;
    return "\x1b]" ~ foldOsc ~ ";" ~ Base64.encode(id.representation).idup ~ ";" ~ lines.to!string ~ ";"
        ~ Base64.encode(expanded.representation).idup ~ "\x07";
}

/// The OSC number of a refold mark (`refoldMark`).
enum refoldOsc = "8771";

/// An in-band mark that rewrites the latest fold with `id` in place: its
/// collapsed form becomes `collapsed` and its expanded form `expanded`
/// (whichever is shown is redrawn). A thinking block that reasoning
/// streamed after the answer joins is updated this way, so the answer
/// below it stays contiguous. Only for the frame transcript.
string refoldMark(string id, string collapsed, string expanded) pure
{
    import std.base64 : Base64;
    return "\x1b]" ~ refoldOsc ~ ";" ~ Base64.encode(id.representation).idup ~ ";"
        ~ Base64.encode(collapsed.representation).idup ~ ";" ~ Base64.encode(expanded.representation).idup ~ "\x07";
}

/// Where a fold's expanded text lives: in an anonymous temporary file
/// (deleted by the system when the process exits), so a long session holds
/// none of it in memory. Without a file (no writable temporary directory, or
/// `memoryOnly`), only the latest texts are kept, within `budget` bytes.
struct FoldStore
{
    import std.stdio : File;
    private File spill;
    private bool onDisk;
    private ulong end;
    // The in-memory fallback, oldest first.
    private string[ulong] mem;
    private ulong[] order;
    private size_t memBytes, head;
    /// The fallback's byte budget.
    size_t budget = 4 << 20;

    private bool opened;
    /// Never use a file (tests; and once a file failed).
    bool memoryOnly;

    private void open()
    {
        if (opened) return;
        opened = true;
        if (memoryOnly) return;
        onDisk = io(() { spill = File.tmpfile(); }); // no temporary file: keep the latest texts in memory
    }

    /// Runs a file operation; false when it threw.
    private static bool io(scope void delegate() @safe op)
    {
        try { op(); return true; }
        catch (Exception) { return false; } // the callers fall back (memory, a collapsed fold)
    }

    /// Whether texts go to the temporary file.
    bool backedByFile() { open(); return onDisk; }

    /// Stores `text`; the returned reference reads it back.
    FoldRef put(string text)
    {
        open();
        if (onDisk)
        {
            immutable at = end;
            if (io(() { spill.seek(at); spill.rawWrite(text.representation); }))
            {
                end += text.length;
                return FoldRef(at, text.length);
            }
            onDisk = false; // a full disk: memory from here on
        }
        return putMemory(text);
    }

    /// `put` without a file: the latest texts within `budget`.
    private FoldRef putMemory(string text) pure
    {
        auto key = end++ | (1UL << 63);
        mem[key] = text;
        order ~= key;
        memBytes += text.length;
        while (memBytes > budget && head < order.length)
        {
            auto k = order[head++];
            if (auto t = k in mem) { memBytes -= t.length; mem.remove(k); }
        }
        if (head > 1024 && head * 2 > order.length) { order = order[head .. $].dup; head = 0; }
        return FoldRef(key, text.length);
    }

    /// The text `r` refers to; false when it is gone (evicted from memory).
    bool get(FoldRef r, out string text)
    {
        if (r.at & (1UL << 63))
        {
            auto t = r.at in mem;
            if (t is null) return false;
            text = *t;
            return true;
        }
        auto buf = new ubyte[r.length];
        const(ubyte)[] got;
        // An unreadable spill file: the fold stays collapsed.
        if (!io(() { spill.seek(r.at); got = spill.rawRead(buf); }) || got.length != r.length) return false;
        import nano.safeio : utf8Text;
        text = utf8Text(got);
        return true;
    }
}

/// A stored fold text (`FoldStore.put`).
struct FoldRef
{
    ulong at;
    size_t length;
}

/// A block of transcript lines that can show its expanded text instead.
/// Only the reference is kept; while expanded, `collapsed` holds the short form.
private struct Fold
{
    string id;
    size_t start, length;
    FoldRef text;
    string[] collapsed;
    /// The text until `Transcript.settle` stores it.
    string fresh;
    bool expanded, lost, stored;
}

/// The transcript as the logical lines the console printed. `feed` takes
/// the raw bytes: `\n` ends a line, `\r` and `ESC[K`/`ESC[2K` restart the
/// current one (the live thinking line redraws that way), `ESC[2J` clears
/// everything, SGR styling is kept and other escapes are dropped.
struct Transcript
{
    string[] lines;
    string cur;
    /// Bounded: the oldest lines go once there are more than this.
    size_t cap = 20_000;
    /// Folds one Ctrl-O expands (about two screens' worth).
    size_t batch = 20;
    /// Folds switching to verbose expands.
    size_t verboseCap = 200;
    /// Where fold texts go (`settle`).
    FoldStore store;
    private ubyte[] pending;
    private bool cr, verbose;
    /// Inside an unfinished OSC longer than `oscCap`: its bytes are dropped
    /// until the BEL/ST that ends it, so `pending` stays bounded.
    private bool skippingOsc;
    /// Longest unfinished OSC buffered in `pending` (bytes) before the rest
    /// of it is discarded; an endless escape must not grow memory.
    size_t oscCap = 4_096;
    /// Longest fold or refold mark (`foldMark`, `refoldMark`) collected in
    /// `foldOscBuf`: their Base64 payload is a whole tool result or thought,
    /// far past `oscCap` and the frame's 8 KiB reads. Past it the mark is
    /// dropped like any over-long OSC. The buffer is released as soon as the
    /// mark ends, so nothing outlives one mark.
    size_t foldOscCap = 8 << 20;
    /// The body of an unfinished fold or refold mark, appended per read (no
    /// rescan of what came before, so a big mark costs linear time).
    private ubyte[] foldOscBuf;
    private bool inFoldOsc;
    /// The last read ended on the ESC of a possible ST (`ESC \\`) while
    /// collecting or discarding an OSC; a `\\` first in the next read ends it.
    private bool oscEsc;
    private string[][] cache;
    private size_t cacheWidth;
    /// Browse mode's gutter-prefixed rows (`gutterBlank ~ row`), parallel
    /// to `cache` and trimmed with it, so a redraw during a turn reuses them
    /// instead of copying the transcript (issue #633). Empty outside browse
    /// mode; only caret and selected rows are rebuilt per render.
    private string[][] gutterCache;
    private Fold[] folds;
    /// Ids of folds pruned by the line cap: a refold for one re-adds it.
    private bool[string] prunedIds;
    /// `prunedIds` in pruning order, so the oldest are forgotten past `maxPruned`.
    private string[] prunedOrder;
    private enum maxPruned = 256;
    /// Re-added folds waiting for the unfinished line in `cur` to end.
    private Deferred[] deferred;
    private static struct Deferred { Fold fold; string[] shown; }
    /// The line `deferred` waited on has ended; they land before the next
    /// output, after any fold mark for that line (which counts back from it).
    private bool deferredReady;

    /// Appends ready deferred folds at the end.
    private void flushDeferred() pure
    {
        if (!deferredReady) return;
        foreach (d; deferred) appendFold(d.fold, d.shown);
        deferred = null;
        deferredReady = false;
        enforceByteCap();
    }

    void clear() pure
    {
        folds = null;
        lines = null;
        cur = null;
        cache = null;
        gutterCache = null;
        cr = false;
        skippingOsc = false;
        inFoldOsc = oscEsc = false;
        foldOscBuf = null;
        heldBytes = 0;
        sweepFloor = size_t.max;
        browseAt = size_t.max;
        carets = null;
        prunedIds = null;
        prunedOrder = null;
        deferred = null;
        deferredReady = false;
        unsettled = false;
    }

    void feed(scope const(ubyte)[] bytes) pure
    {
        import std.string : indexOf;
        if ((skippingOsc || inFoldOsc) && !bytes.length) return;
        if (skippingOsc || inFoldOsc)
        {
            // Collect a fold mark, or discard an over-long OSC, up to its
            // terminator: BEL, or ST, whose ESC may have ended the last read.
            size_t j, term;
            if (oscEsc && bytes.length && bytes[0] == '\\') term = 1;
            else
            {
                if (oscEsc && inFoldOsc && bytes.length) foldOscBuf ~= 0x1b; // a lone ESC was payload
                oscEsc = false;
                while (j < bytes.length)
                {
                    if (bytes[j] == 0x07) { term = 1; break; }
                    if (bytes[j] == 0x1b && j + 1 < bytes.length && bytes[j + 1] == '\\') { term = 2; break; }
                    j++;
                }
            }
            if (!term)
            {
                auto body = bytes;
                if (body.length && body[$ - 1] == 0x1b) { oscEsc = true; body = body[0 .. $ - 1]; }
                if (inFoldOsc)
                {
                    if (foldOscBuf.length + body.length > foldOscCap) dropFoldOsc();
                    else foldOscBuf ~= body;
                }
                return;
            }
            oscEsc = false;
            if (inFoldOsc)
            {
                if (foldOscBuf.length + j <= foldOscCap)
                {
                    foldOscBuf ~= bytes[0 .. j];
                    import nano.safeio : lossyText;
                    auto mark = lossyText(foldOscBuf);
                    foldOscBuf = null;
                    inFoldOsc = false;
                    osc(mark);
                }
                else dropFoldOsc();
            }
            inFoldOsc = skippingOsc = false;
            foldOscBuf = null;
            bytes = bytes[j + term .. $];
        }
        auto buf = pending ~ bytes;
        // Hold back an incomplete UTF-8 sequence for the next call.
        size_t end = buf.length, k = 0;
        while (k < 4 && k < buf.length && (buf[$ - 1 - k] & 0xC0) == 0x80) k++;
        if (k < buf.length)
        {
            auto lead = buf[$ - 1 - k];
            size_t need = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1;
            if (need > k + 1) end = buf.length - 1 - k;
        }
        pending = buf[end .. $].dup;
        import nano.safeio : lossyText;
        auto s = lossyText(buf[0 .. end]);
        size_t i;
        while (i < s.length)
        {
            auto at = i;
            auto c = decode(s, i);
            if (c == '\n') { endLine(); continue; }
            if (c == '\r') { cr = true; continue; }
            if (c == '\x1b')
            {
                if (i < s.length && s[i] == ']')
                {
                    // OSC: up to BEL or ST; an unfinished one waits for more.
                    auto rest = s[i + 1 .. $];
                    auto bel = rest.indexOf('\x07'), st = rest.indexOf("\x1b\\");
                    if (bel < 0 && st < 0)
                    {
                        import std.algorithm : startsWith;
                        if (rest.startsWith(foldOsc ~ ";") || rest.startsWith(refoldOsc ~ ";"))
                        {
                            // A fold mark: collect it apart from `pending`.
                            auto body = rest.representation ~ pending;
                            pending = null;
                            if (body.length && body[$ - 1] == 0x1b) { oscEsc = true; body = body[0 .. $ - 1]; }
                            inFoldOsc = true;
                            if (body.length > foldOscCap) dropFoldOsc();
                            else foldOscBuf = body.dup;
                            enforceByteCap();
                            return;
                        }
                        if (s.length - at + pending.length > oscCap)
                        {
                            // Keep a trailing ESC: it may start the ST.
                            oscEsc = s[$ - 1] == '\x1b' && !pending.length;
                            pending = null;
                            skippingOsc = true;
                            enforceByteCap();
                            return;
                        }
                        pending = s[at .. $].representation.dup ~ pending;
                        enforceByteCap();
                        return;
                    }
                    auto end_ = bel >= 0 && (st < 0 || bel < st) ? bel : st;
                    osc(rest[0 .. end_]);
                    i += 1 + end_ + (end_ == bel ? 1 : 2);
                    continue;
                }
                if (i < s.length && s[i] == '[')
                {
                    i++;
                    auto ps = i;
                    dchar fin = 0;
                    while (i < s.length) { auto n = decode(s, i); if (isFinal(n)) { fin = n; break; } }
                    auto params = s[ps .. i > ps ? i - 1 : ps];
                    if (fin == 'm') { flushDeferred(); cur ~= s[at .. i]; }
                    else if (fin == 'K') { cur = null; cr = false; }
                    else if (fin == 'J' && (params == "2" || params == "3")) clear();
                }
                continue;
            }
            if (cr) { cur = null; cr = false; }
            flushDeferred();
            // Wrap marks pass through: the app's stdout carries the
            // renderer's generated marks (verbatim code blocks, soft and
            // separator wraps). Literal marks are escaped upstream, before
            // rendering (escapeMarks / mdinline.clean).
            cur ~= s[at .. i];
        }
        // `cur` counts toward the cap live (`bytesHeld` adds it), so a
        // megabyte unfinished line is bounded and a split read is charged
        // exactly once (issue #248 review).
        enforceByteCap();
    }

    /// Gives up on an over-long fold mark: the rest of it is discarded.
    private void dropFoldOsc() pure
    {
        foldOscBuf = null;
        inFoldOsc = false;
        skippingOsc = true;
    }

    private void endLine() pure
    {
        flushDeferred();
        lines ~= cur;
        heldBytes += lineCost(cur);
        cur = null;
        cr = false;
        if (deferred.length) deferredReady = true;
        if (lines.length > cap)
        {
            auto drop = lines.length - cap * 9 / 10;
            // A fold the cut runs through goes whole, with its metadata,
            // so no expanded remnant is left that can't be collapsed.
            foreach (f; folds)
                if (f.start < drop && f.start + f.length > drop)
                    drop = f.start + f.length;
            if (drop > lines.length) drop = lines.length;
            foreach (l; lines[0 .. drop]) heldBytes = saturatingSub(heldBytes, lineCost(l));
            // Copy, not slice: a suffix slice pins the dropped rows'
            // backing array (and their text) under a conservative GC.
            lines = lines[drop .. $].dup;
            cache = cache.length > drop ? cache[drop .. $].dup : null;
            gutterCache = gutterCache.length > drop ? gutterCache[drop .. $].dup : null;
            // A discarded expanded fold's collapsed stash is dropped too:
            // it was counted in `heldBytes` (issue #248 review).
            pruneFolds(drop);
        }
        // Long lines (and folds streaming in expanded) grow the transcript
        // without ever crossing the line cap: bound the bytes too.
        enforceByteCap();
    }

    /// Remembers a pruned fold's id, forgetting the oldest past `maxPruned`.
    private void notePruned(string id) pure
    {
        if (id in prunedIds) return;
        prunedIds[id] = true;
        prunedOrder ~= id;
        if (prunedOrder.length > maxPruned)
        {
            prunedIds.remove(prunedOrder[0]);
            prunedOrder = prunedOrder[1 .. $].dup;
        }
    }

    /// A fold mark (`foldMark`); anything else is dropped.
    private void osc(string body) pure
    {
        import std.array : split;
        import std.base64 : Base64;
        import std.conv : to;
        auto parts = body.split(";");
        if (parts.length != 4 || (parts[0] != foldOsc && parts[0] != refoldOsc)) return;
        try
        {
            if (parts[0] == refoldOsc) { refold(parts); return; }
            scope (exit) flushDeferred();
            import nano.safeio : utf8Text;
            auto id = utf8Text(Base64.decode(parts[1]));
            auto n = parts[2].to!size_t;
            auto expanded = utf8Text(Base64.decode(parts[3]));
            if (!n || n > lines.length) return;
            folds ~= Fold(id, lines.length - n, n);
            folds[$ - 1].fresh = expanded;
            // A result arrives expanded when its call already is, and every
            // fold does in verbose.
            bool want = verbose;
            if (id.length && !want)
                foreach_reverse (ref f; folds[0 .. $ - 1])
                    if (f.id == id) { want = f.expanded; break; }
            if (want)
            {
                swapIn(folds.length - 1, expanded);
                // An automatic expansion (verbose, or a result following its
                // expanded call) inserts the fold's text without a completed
                // line ever checking the byte cap; enforce it now or the
                // transcript sits over budget until the next line ends.
                enforceByteCap();
            }
        }
        catch (Exception) {} // a malformed OSC from the terminal is ignored, like any unknown escape
    }

    /// A refold mark (`refoldMark`): rewrites the latest fold with its id.
    /// The new expanded text is held in `fresh` until the next `settle`
    /// moves it into `store` (this runs inside the pure `feed`); only an
    /// expanded fold keeps lines in memory, its shown text plus the
    /// collapsed stash, both counted in `heldBytes`.
    private void refold(string[] parts) pure
    {
        import std.array : split;
        import std.base64 : Base64;
        import std.string : stripRight;
        import nano.safeio : utf8Text;
        auto id = utf8Text(Base64.decode(parts[1]));
        auto collapsed = utf8Text(Base64.decode(parts[2])).stripRight("\n").split("\n");
        auto expandedText = utf8Text(Base64.decode(parts[3]));
        if (!id.length) return;
        foreach_reverse (k; 0 .. folds.length)
        {
            if (folds[k].id != id) continue;
            auto f = &folds[k];
            string[] shownNow;
            if (f.expanded)
            {
                shownNow = expandedText.stripRight("\n").split("\n");
                foreach (c; f.collapsed) heldBytes = saturatingSub(heldBytes, lineCost(c));
                f.collapsed = collapsed;
                foreach (c; collapsed) heldBytes += lineCost(c);
            }
            else shownNow = collapsed;
            f.fresh = expandedText;
            f.text = FoldRef.init;
            f.stored = false;
            f.lost = false;
            unsettled = true;
            immutable oldLength = f.length;
            foreach (l; lines[f.start .. f.start + oldLength])
                heldBytes = saturatingSub(heldBytes, lineCost(l));
            foreach (l; shownNow) heldBytes += lineCost(l);
            lines = lines[0 .. f.start] ~ shownNow ~ lines[f.start + oldLength .. $];
            f.length = shownNow.length;
            foreach (ref g; folds)
                if (g.start > f.start) g.start = g.start - oldLength + shownNow.length;
            if (cache.length > f.start) cache = cache[0 .. f.start];
            if (gutterCache.length > f.start) gutterCache = gutterCache[0 .. f.start];
            enforceByteCap();
            return;
        }
        // Its fold was pruned: show the update as a fresh fold at the end,
        // so late reasoning is not lost. While an unfinished line is in
        // `cur` it waits for that line to end, so the line stays whole.
        Fold f;
        f.id = id;
        f.length = collapsed.length;
        f.fresh = expandedText;
        foreach (ref d; deferred)
            if (d.fold.id == id) { d = Deferred(f, collapsed); return; }
        if (id !in prunedIds) return;
        prunedIds.remove(id);
        import std.algorithm : countUntil, remove;
        auto at = prunedOrder.countUntil(id);
        if (at >= 0) prunedOrder = prunedOrder.remove(at);
        if (cur.length || deferred.length) { deferred ~= Deferred(f, collapsed); return; }
        appendFold(f, collapsed);
        enforceByteCap();
    }

    /// Appends re-added fold `f`, collapsed as `shown`, at the end; its
    /// text waits in `fresh` for `settle`.
    private void appendFold(Fold f, string[] shown) pure
    {
        f.start = lines.length;
        lines ~= shown;
        foreach (l; shown) heldBytes += lineCost(l);
        folds ~= f;
        unsettled = true;
        // Verbose expands every fold as it arrives; a re-added one is no
        // different, or it would stay collapsed with no way back short of
        // leaving verbose (issue #248 review). Its text is still `fresh`.
        if (verbose) swapIn(folds.length - 1, folds[$ - 1].fresh);
    }

    /// A refold or re-add left an unstored fold that is not at the end.
    private bool unsettled;

    /// Ctrl-O: expands the next batch of collapsed folds, going up from the
    /// bottom (with the others sharing their ids); once every fold has been
    /// expanded, collapses them all. False when nothing changed.
    ///
    /// The sweep's progress is the lowest fold it has reached (`sweepFloor`),
    /// not the expanded state: a sibling expanded by id can sit below the
    /// fold that pulled it in (a call above its result), and the byte cap
    /// can collapse an expansion right away - tracking the expanded state
    /// made every press re-expand the same folds from the bottom, so the
    /// older ones were never reached and collapse-all never came (issue #248
    /// review). The floor persists across a collapse, so the sweep keeps
    /// going up; reaching the top collapses everything and restarts it from
    /// the bottom. Folds that arrive mid-sweep sit below the floor, so they
    /// are not expanded until the sweep wraps (collapse-all, then the next
    /// press starts from the bottom again).
    bool toggle()
    {
        flushDeferred();
        settle();
        size_t floor = sweepFloor > folds.length ? folds.length : sweepFloor;
        size_t todo = batch, changed, reached = floor;
        foreach_reverse (k; 0 .. floor)
        {
            if (!todo) break;
            if (folds[k].lost) continue;
            // Only a fold that actually expands (itself or a sibling)
            // uses a batch slot; unreadable ones are skipped past.
            bool any = swap(k, true);
            if (folds[k].id.length)
                foreach_reverse (j; 0 .. folds.length)
                    if (j != k && folds[j].id == folds[k].id) any |= swap(j, true);
            if (any) { changed++; todo--; reached = k; }
        }
        if (changed)
        {
            // The batch just asked for is evicted last: collapsing it again
            // at once would hide those folds on every cycle (issue #248
            // review), so older expansions go first.
            enforceByteCap(reached, floor);
            sweepFloor = reached;
            return true;
        }
        // Nothing left to expand above the sweep: the press collapses
        // everything, and the sweep starts over from the bottom.
        return collapseAll();
    }

    /// Browse mode (issue #155): the selected fold, or `size_t.max` when
    /// not browsing. Folds sharing a non-empty id (a tool call and its
    /// result) are one item; the selection is the group's topmost fold.
    private size_t browseAt = size_t.max;

    /// Whether browse mode is on.
    bool browsing() const pure nothrow @nogc { return browseAt != size_t.max; }

    /// The topmost fold of `k`'s group (itself when its id is empty).
    private size_t groupHead(size_t k) const pure nothrow @nogc
    {
        if (!folds[k].id.length) return k;
        foreach (j; 0 .. k)
            if (folds[j].id == folds[k].id) return j;
        return k;
    }

    /// Whether folds `a` and `b` are the same browse item.
    private bool sameItem(size_t a, size_t b) const pure nothrow @nogc
    {
        return a == b || (folds[a].id.length && folds[a].id == folds[b].id);
    }

    /// Enters (`on`) browse mode on the latest item, or leaves it. False
    /// when nothing changed (already so, or no fold to browse).
    bool browse(bool on)
    {
        flushDeferred();
        settle();
        if (!on)
        {
            if (!browsing) return false;
            browseAt = size_t.max;
            return true;
        }
        if (browsing) return false;
        foreach_reverse (k; 0 .. folds.length)
            if (!folds[k].lost) { browseAt = groupHead(k); return true; }
        return false;
    }

    /// Moves the browse selection to the previous (`up`) or next item.
    /// False at either end, or when not browsing.
    bool browseMove(bool up) pure
    {
        if (!browsing) return false;
        // Both directions walk the same list: group heads with a readable
        // fold, so interleaved folds are visited in one order either way.
        if (up)
        {
            foreach_reverse (j; 0 .. browseAt)
                if (isItem(j)) { browseAt = j; return true; }
        }
        else
        {
            foreach (j; browseAt + 1 .. folds.length)
                if (isItem(j)) { browseAt = j; return true; }
        }
        return false;
    }

    /// Whether fold `k` heads a browse item with at least one readable fold.
    private bool isItem(size_t k) const pure nothrow @nogc
    {
        if (groupHead(k) != k) return false;
        foreach (j; k .. folds.length)
            if (sameItem(j, k) && !folds[j].lost) return true;
        return false;
    }

    /// Expands the selected item (with its siblings by id), or collapses it
    /// when any of its folds is expanded (the head alone can stay collapsed:
    /// the byte cap or a missing stash). False when nothing changed.
    bool browseToggle()
    {
        if (!browsing) return false;
        settle();
        immutable k = browseAt;
        bool open;
        foreach (j; k .. folds.length)
            if (sameItem(j, k) && folds[j].expanded) { open = true; break; }
        immutable want = !open;
        bool any;
        foreach (j; k .. folds.length)
            if (sameItem(j, k)) any |= swap(j, want);
        if (any && want) enforceByteCap(k, k + 1);
        return any;
    }

    /// The selected item's full text (a call and its result joined), for a
    /// pager; empty when not browsing or the text is gone.
    string browseText()
    {
        import std.algorithm.searching : endsWith;
        if (!browsing) return null;
        settle();
        string all;
        foreach (j; browseAt .. folds.length)
        {
            if (!sameItem(j, browseAt) || folds[j].lost) continue;
            string text = folds[j].fresh;
            if (folds[j].stored && !store.get(folds[j].text, text)) continue;
            if (all.length && !all.endsWith("\n")) all ~= "\n";
            all ~= text;
        }
        return all;
    }

    /// Where the Ctrl-O sweep continues: the lowest fold it has reached
    /// (issue #248 review). `size_t.max` before the first press and after a
    /// collapse, so the next sweep starts from the bottom.
    private size_t sweepFloor = size_t.max;

    /// Collapses every expanded fold and restarts the Ctrl-O sweep from the
    /// bottom. False when none was.
    /// Rebuilds the transcript in one pass: per-fold `swapIn` would rebuild
    /// the whole line array and rescan every fold each time, so collapsing
    /// thousands of folds (Ctrl-O cycling back, leaving verbose) would be
    /// quadratic, blocking the frame thread (issue #248).
    bool collapseAll() pure
    {
        sweepFloor = size_t.max;
        bool any;
        foreach (ref f; folds) any |= f.expanded;
        if (!any) return false;
        string[] nextLines;
        // Reserve the collapsed size, not `lines.length`: the new array is
        // kept, so an expanded-sized reservation would outlive the collapse.
        size_t total = lines.length;
        foreach (ref f; folds)
            if (f.expanded) total = total - f.length + f.collapsed.length;
        nextLines.reserve(total);
        size_t at; // old index the next segment starts at
        foreach (ref f; folds)
        {
            nextLines ~= lines[at .. f.start];
            immutable oldLength = f.length;
            if (f.expanded)
            {
                nextLines ~= f.collapsed;
                // The expanded form (oldLength lines) leaves `lines`; the
                // collapsed stash moves into `lines` in its place (it is the
                // same array, so it is not freed, just relocated). The held
                // total therefore drops by exactly the expanded lines.
                foreach (l; lines[f.start .. f.start + oldLength])
                    heldBytes = saturatingSub(heldBytes, lineCost(l));
                f.length = f.collapsed.length;
                f.collapsed = null;
                f.expanded = false;
            }
            else nextLines ~= lines[f.start .. f.start + f.length];
            at = f.start + oldLength; // old end of this fold
            f.start = nextLines.length - f.length;
        }
        nextLines ~= lines[at .. $];
        lines = nextLines;
        cache = null;
        gutterCache = null;
        return true;
    }

    /// The transcript's byte size: every line, plus the unfinished one and
    /// the collapsed forms held for expanded folds. Expansion inserts a
    /// fold's full text into `lines`, so this is also what Ctrl-O retains.
    /// O(1): `heldBytes` tracks the rows incrementally (`cur` is added live,
    /// endLine's drop, swapIn, collapseAll, clear), so the per-line cap
    /// check stays off the O(lines) walk that made streaming output
    /// quadratic (issue #248 review).
    private size_t bytesHeld() const pure nothrow @nogc
    {
        return heldBytes + cur.length;
    }

    /// What one held row costs: its text plus its `string[]` slot, so
    /// millions of tiny expanded rows can't hide behind a small text
    /// total (issue #248 review).
    private static size_t lineCost(scope const(char)[] l) pure nothrow @nogc
    {
        return l.length + string.sizeof;
    }

    /// `cap` bounds lines, not bytes: a single line can be megabytes, and
    /// Ctrl-O or verbose expansion inserts whole fold texts without a
    /// completed line ever checking the cap, so an idle transcript could
    /// grow without bound (issue #248 review). Once past `byteCap`, collapse
    /// the oldest expanded folds (newest first would fight the user reading
    /// the bottom); their texts stay in `store`, so nothing is lost. When no
    /// fold is left to collapse, drop the oldest ordinary lines, and finally
    /// truncate the unfinished line: plain output is bounded the same way.
    size_t byteCap = 16 << 20;

    /// Running total `bytesHeld` recomputes; kept in sync by every mutation
    /// so the cap checks are O(1) instead of walking every line.
    private size_t heldBytes;

    /// Folds in `keepFrom .. keepTo` that a Ctrl-O press just expanded
    /// (with their siblings by id) are collapsed only after every other
    /// expanded fold.
    private void enforceByteCap(size_t keepFrom = 0, size_t keepTo = 0) pure
    {
        if (bytesHeld() <= byteCap) return;
        bool[] keep;
        if (keepFrom < keepTo && keepTo <= folds.length)
        {
            keep = new bool[folds.length];
            foreach (k; keepFrom .. keepTo)
                if (folds[k].expanded)
                    foreach (j; 0 .. folds.length)
                        if (j == k || (folds[k].id.length && folds[j].id == folds[k].id))
                            keep[j] = true;
        }
        foreach (pass; 0 .. 2)
            foreach (k; 0 .. folds.length)
            {
                if (!folds[k].expanded || (pass == 0 && keep.length && keep[k])) continue;
                swapIn(k, null); // updates heldBytes by the shrink
                if (bytesHeld() <= byteCap) return;
            }
        // Ordinary output: no fold is left to collapse, so the oldest lines
        // go, down to the low-water mark. A fold the cut runs through goes whole, with its metadata, so
        // no collapsed remnant is left that can't be expanded.
        if (lines.length)
        {
            // Prune to a low-water mark (3/4 of the cap), as the line cap
            // does, so the copy below is amortised over many lines instead
            // of repeating for every new line once full (issue #248 review).
            immutable lowWater = byteCap - byteCap / 4;
            size_t drop;
            while (drop < lines.length && bytesHeld() > lowWater)
                heldBytes = saturatingSub(heldBytes, lineCost(lines[drop++]));
            if (drop)
            {
                size_t whole = drop;
                foreach (f; folds)
                    if (f.start < whole && f.start + f.length > whole)
                        whole = f.start + f.length;
                if (whole > lines.length) whole = lines.length;
                // The fold-aligned extension's lines are not subtracted yet.
                foreach (l; lines[drop .. whole])
                    heldBytes = saturatingSub(heldBytes, lineCost(l));
                // Copy so the pruned rows' backing array is released.
                lines = lines[whole .. $].dup;
                cache = cache.length > whole ? cache[whole .. $].dup : null;
                gutterCache = gutterCache.length > whole ? gutterCache[whole .. $].dup : null;
                pruneFolds(whole);
                if (bytesHeld() <= byteCap) return;
            }
        }
        // Only the unfinished line can still be over: keep its tail, where
        // the live output is.
        if (cur.length > byteCap)
        {
            // Start on a code-point boundary so no character is cut in
            // half, and copy: a slice would pin (and keep appending into)
            // the original oversized block.
            size_t from = cur.length - byteCap;
            while (from < cur.length && (cur[from] & 0xC0) == 0x80) from++;
            cur = cur[from .. $].idup;
        }
    }

    /// Drops the folds starting before line `cut` (the lines above it were
    /// just removed), shifts the rest up, subtracts the dropped folds'
    /// collapsed stashes from `heldBytes`, and moves the Ctrl-O sweep floor
    /// down by the number dropped so it keeps pointing at the same fold.
    private void pruneFolds(size_t cut) pure
    {
        Fold[] kept;
        size_t gone;
        foreach (f; folds)
        {
            if (f.start >= cut) { f.start -= cut; kept ~= f; continue; }
            gone++;
            if (f.id.length) notePruned(f.id);
            foreach (c; f.collapsed) heldBytes = saturatingSub(heldBytes, lineCost(c));
        }
        folds = kept;
        if (sweepFloor != size_t.max) sweepFloor = saturatingSub(sweepFloor, gone);
        // The selection follows its fold; a pruned one ends browsing.
        if (browsing) browseAt = browseAt < gone ? size_t.max : browseAt - gone;
        carets = null; // their fold indices moved
    }

    /// Verbose: expands the latest `verboseCap` folds, and every new one;
    /// leaving it collapses them all. True when the transcript changed.
    bool setVerbose(bool on)
    {
        flushDeferred();
        settle();
        if (on == verbose) return false;
        verbose = on;
        if (!on) return collapseAll();
        bool any;
        size_t n;
        foreach_reverse (k; 0 .. folds.length)
        {
            if (n++ >= verboseCap) break;
            any |= swap(k, true);
        }
        if (any) enforceByteCap();
        return any;
    }

    /// Moves the texts of new folds into `store`, so the transcript holds
    /// none (the frame calls it after each read).
    void settle()
    {
        size_t from = folds.length;
        if (unsettled) from = 0;
        else while (from && !folds[from - 1].stored) from--;
        unsettled = false;
        foreach (ref f; folds[from .. $])
        {
            if (f.stored) continue;
            f.text = store.put(f.fresh);
            f.fresh = null;
            f.stored = true;
        }
    }

    /// Shows fold `k` expanded (`want`) or collapsed. False when it can't
    /// (already so, or its text is gone).
    private bool swap(size_t k, bool want)
    {
        auto f = &folds[k];
        if (f.expanded == want || f.lost) return false;
        if (!want) return swapIn(k, null);
        string text = f.fresh;
        if (f.stored && !store.get(f.text, text)) { f.lost = true; return false; }
        return swapIn(k, text);
    }

    /// Shows fold `k` as `text` (expanded), or collapsed when null.
    private bool swapIn(size_t k, string text) pure
    {
        auto f = &folds[k];
        immutable want = text !is null;
        if (f.expanded == want) return false;
        string[] next;
        if (want)
        {
            import std.string : stripRight;
            import std.array : split;
            next = text.stripRight("\n").split("\n");
            f.collapsed = lines[f.start .. f.start + f.length].dup;
            foreach (c; f.collapsed) heldBytes += lineCost(c);
        }
        else
        {
            next = f.collapsed;
            foreach (c; f.collapsed) heldBytes = saturatingSub(heldBytes, lineCost(c));
            f.collapsed = null;
        }
        foreach (l; lines[f.start .. f.start + f.length])
            heldBytes = saturatingSub(heldBytes, lineCost(l));
        foreach (l; next) heldBytes += lineCost(l);
        lines = lines[0 .. f.start] ~ next ~ lines[f.start + f.length .. $];
        immutable oldLength = f.length, newLength = next.length, at = f.start;
        f.length = newLength;
        f.expanded = want;
        foreach (ref g; folds)
            if (g.start > at) g.start = g.start - oldLength + newLength;
        if (cache.length > at) cache = cache[0 .. at];
        if (gutterCache.length > at) gutterCache = gutterCache[0 .. at];
        return true;
    }

    /// A browse item's caret on a rendered row (`render`, issue #624).
    private static struct Caret { size_t row, fold; }
    /// The carets of the last render, in row order; empty when not browsing.
    private Caret[] carets;
    private static struct ItemMark { size_t fold; bool open; }

    /// Every browse item (`isItem`) in fold order, with whether any of its
    /// folds is expanded. One pass: `isItem` per fold would be quadratic.
    private ItemMark[] itemMarks() const pure
    {
        size_t[string] head;
        ItemMark[] marks;
        bool[] readable;
        size_t[] markOf = new size_t[folds.length];
        foreach (j, ref f; folds)
        {
            size_t h = j;
            if (f.id.length)
            {
                if (auto p = f.id in head) h = *p;
                else head[f.id] = j;
            }
            if (h == j) { markOf[j] = marks.length; marks ~= ItemMark(j, false); readable ~= false; }
            else markOf[j] = markOf[h];
            readable[markOf[j]] |= !f.lost;
            marks[markOf[j]].open |= f.expanded;
        }
        ItemMark[] kept;
        foreach (i, mk; marks) if (readable[i]) kept ~= mk;
        return kept;
    }

    /// Browse mode: selects the item whose caret is on rendered row `row`
    /// of the last render, then expands or collapses it (a mouse click,
    /// issue #624). False when no caret is there or nothing changed.
    bool browseClick(size_t row)
    {
        if (!browsing) return false;
        foreach (c; carets)
            if (c.row == row)
            {
                if (c.fold >= folds.length) return false;
                browseAt = c.fold;
                browseToggle();
                return true;
            }
        return false;
    }

    /// The rendered rows of the last render that carry a caret.
    size_t[] caretRows() const pure
    {
        size_t[] rows;
        foreach (c; carets) rows ~= c.row;
        return rows;
    }

    /// Every line wrapped to `width` (the unfinished line last, if any).
    /// Ready deferred folds are drawn but not committed: a fold mark for
    /// the line they waited on may still arrive in a later feed.
    string[] render(size_t width) pure
    {
        // Browse mode draws a two-column gutter for the carets (issue #624):
        // the text wraps that much narrower, so no row grows past `width`.
        immutable gutter = browsing && width > gutterWidth + 1;
        immutable wrap = gutter ? width - gutterWidth : width;
        width = wrap;
        if (width != cacheWidth) { cache = null; gutterCache = null; cacheWidth = width; }
        if (!gutter) gutterCache = null;
        else if (gutterCache.length > cache.length) gutterCache = gutterCache[0 .. cache.length];
        // Reserve once: growing element by element from empty re-copies the
        // array a varying number of times (whether it extends in place
        // depends on what other threads hold in the shared GC heap), so the
        // first render's allocation varied between runs (#310's 2 MiB check).
        cache.reserve(lines.length);
        while (cache.length < lines.length) cache ~= wrapAnsi(lines[cache.length], width);
        if (gutter)
        {
            gutterCache.reserve(cache.length);
            while (gutterCache.length < cache.length)
            {
                auto g = new string[cache[gutterCache.length].length];
                foreach (r, row; cache[gutterCache.length]) g[r] = gutterBlank ~ row;
                gutterCache ~= g;
            }
        }
        size_t total;
        foreach (w; cache) total += w.length;
        string[] out_;
        out_.reserve(total);
        carets = null;
        if (browsing && browseAt < folds.length)
        {
            // The selected item's line ranges, found once per render.
            size_t[2][] spans;
            foreach (j; browseAt .. folds.length)
                if (sameItem(j, browseAt)) spans ~= [folds[j].start, folds[j].start + folds[j].length];
            // Each item's caret (issue #624): on its head's first row, open
            // when any of its folds is expanded.
            auto marks = itemMarks();
            size_t m;
            foreach (i, w; cache)
            {
                bool sel;
                foreach (sp; spans) sel |= i >= sp[0] && i < sp[1];
                while (m < marks.length && folds[marks[m].fold].start < i) m++;
                // The style open at the end of each wrapped row: a highlighted
                // row ends in a reset, so the next row reopens it (issue #628).
                import std.algorithm.searching : startsWith;
                string open;
                foreach (r, row; w)
                {
                    if (sel && open.length)
                        row = row.startsWith(softWrapMark)
                            ? softWrapMark ~ open ~ row[softWrapMark.length .. $] : open ~ row;
                    if (sel) open = openSgr(row);
                    string g = gutterBlank;
                    bool caret;
                    if (gutter && r == 0 && m < marks.length && folds[marks[m].fold].start == i)
                    {
                        g = marks[m].open ? caretOpen : caretClosed;
                        carets ~= Caret(out_.length, marks[m].fold);
                        caret = true;
                    }
                    if (!gutter) g = null;
                    // Plain rows reuse the cached gutter-prefixed copy (#633).
                    if (sel) out_ ~= highlightRow(g ~ row);
                    else if (gutter && !caret) out_ ~= gutterCache[i][r];
                    else out_ ~= g ~ row;
                }
            }
        }
        else foreach (w; cache) out_ ~= w;
        immutable pad = browsing && gutter ? gutterBlank : null;
        if (deferredReady)
            foreach (d; deferred)
                foreach (l; d.shown)
                    foreach (row; wrapAnsi(l, wrap)) out_ ~= pad ~ row;
        if (cur.length) foreach (row; wrapAnsi(cur, wrap)) out_ ~= pad ~ row;
        return out_;
    }
}

/// The SGR state in effect at the end of `row`, as one sequence with no
/// reset in it (empty when nothing is set), so the next wrapped row can
/// reopen it without clearing the browse highlight. Only the effective
/// attributes are kept, never the history: its size is bounded however
/// many style changes the line has (issue #628).
string openSgr(string row) pure nothrow
{
    SgrState st;
    size_t i;
    while (i < row.length)
    {
        if (row[i] != '\x1b' || i + 1 >= row.length || row[i + 1] != '[') { i++; continue; }
        immutable at = i;
        i += 2;
        while (i < row.length && (row[i] < 0x40 || row[i] > 0x7e)) i++;
        if (i >= row.length) break;
        if (row[i++] == 'm') st.apply(row[at + 2 .. i - 1]);
    }
    return st.toSgr();
}

/// The parameters of one SGR sequence (`1;38;5;0`), split so that an
/// extended colour (`38;5;n`, `38;2;r;g;b`) stays one group: its `0`s are
/// colour values, not resets. Calls `dg` with each group.
private void sgrGroups(string params, scope void delegate(string[] group) pure nothrow @safe dg) pure nothrow
{
    import std.array : split;
    auto ps = params.split(";");
    if (ps.length == 0) { dg([""]); return; }
    size_t k;
    while (k < ps.length)
    {
        ps[k] = sgrNormCode(ps[k]);
        size_t n = 1;
        if (k + 1 < ps.length && (ps[k] == "38" || ps[k] == "48" || ps[k] == "58"))
            ps[k + 1] = sgrNormCode(ps[k + 1]);
        if ((ps[k] == "38" || ps[k] == "48" || ps[k] == "58") && k + 1 < ps.length)
            n = ps[k + 1] == "5" ? 3 : ps[k + 1] == "2" ? 5 : 2;
        immutable end = k + n < ps.length ? k + n : ps.length;
        dg(ps[k .. end]);
        k = end;
    }
}

/// `p` with leading zeros stripped from its code (the part before any
/// `:`), so `01` matches `1` and `00` matches `0`; empty stays empty.
private string sgrNormCode(string p) pure nothrow
{
    import std.string : indexOf;
    immutable c = p.indexOf(':');
    immutable code = c < 0 ? p : p[0 .. c];
    size_t z;
    while (z + 1 < code.length && code[z] == '0') z++;
    return z ? p[z .. $] : p;
}

/// The longest SGR group kept for replay, in bytes: room for any valid
/// attribute, including `38:2:<id>:255:255:255`.
private enum size_t sgrMaxGroup = 32;

/// `g` joined with `;`, every `:`-separated number in it stripped of
/// leading zeros, so a padded parameter cannot inflate the replay prefix.
private string sgrNormGroup(const string[] g) pure nothrow
{
    import std.array : appender;
    auto a = appender!string;
    foreach (k, p; g)
    {
        if (k) a ~= ';';
        size_t i;
        while (i < p.length)
        {
            size_t j = i;
            while (j < p.length && p[j] != ':') j++;
            auto n = p[i .. j];
            while (n.length > 1 && n[0] == '0') n = n[1 .. $];
            a ~= n;
            if (j < p.length) a ~= ':';
            i = j + 1;
        }
    }
    return a[];
}

/// Whether the SGR `params` reset all attributes (`0`, or empty).
private bool sgrResets(string params) pure nothrow
{
    bool r;
    sgrGroups(params, (string[] g) { r |= g.length == 1 && (g[0] == "" || g[0] == "0"); });
    return r;
}

/// The effective SGR attributes: one slot per attribute, so a later
/// setting replaces an earlier one.
private struct SgrState
{
    string bold, faint, italic, underline, blink, reverse, conceal, strike, fg, bg, ul;

    void apply(string params) pure nothrow
    {
        sgrGroups(params, (string[] g) {
            import std.array : join;
            import std.string : indexOf;
            // Every number normalised (`0005` is `5`), and a group longer
            // than any valid attribute (`38;2;255;255;255`, colon forms) is
            // ignored: each stored slot is replayed on every continued row,
            // so its bytes must be bounded, not just the slot count.
            immutable s = sgrNormGroup(g);
            if (s.length > sgrMaxGroup) return;
            // Colon-form parameters (`38:5:200`, `4:3`) are keyed by the
            // code before the first `:` and replayed whole.
            immutable c = g[0].indexOf(':');
            immutable key = c < 0 ? g[0] : g[0][0 .. c];
            switch (key)
            {
            case "", "0": this = SgrState.init; break;
            // Bold and faint are independent: both stay until SGR 22.
            case "1": bold = s; break;
            case "2": faint = s; break;
            case "22": bold = null; faint = null; break;
            case "3": italic = s; break;
            case "23": italic = null; break;
            case "4", "21": underline = s == "4:0" ? null : s; break;
            case "24": underline = null; break;
            case "5", "6": blink = s; break;
            case "25": blink = null; break;
            case "7": reverse = s; break;
            case "27": reverse = null; break;
            case "8": conceal = s; break;
            case "28": conceal = null; break;
            case "9": strike = s; break;
            case "29": strike = null; break;
            case "38": fg = s; break;
            case "39": fg = null; break;
            case "48": bg = s; break;
            case "49": bg = null; break;
            case "58": ul = s; break;
            case "59": ul = null; break;
            default:
                if (s.length == 2 && (s[0] == '3' || s[0] == '9') && s[1] >= '0' && s[1] <= '7') fg = s;
                else if (s.length == 2 && s[0] == '4' && s[1] >= '0' && s[1] <= '7') bg = s;
                else if (s.length == 3 && s[0 .. 2] == "10" && s[2] >= '0' && s[2] <= '7') bg = s;
            }
        });
    }

    string toSgr() const pure nothrow
    {
        string p;
        foreach (a; [bold, faint, italic, underline, blink, reverse, conceal, strike, fg, bg, ul])
            if (a.length) p ~= (p.length ? ";" : "") ~ a;
        return p.length ? "\x1b[" ~ p ~ "m" : "";
    }
}

unittest
{
    assert(openSgr("plain") == "");
    assert(openSgr("\x1b[2mab") == "\x1b[2m");
    assert(openSgr("\x1b[1ma\x1b[0m\x1b[2mb") == "\x1b[2m");
    assert(openSgr("\x1b[2mab\x1b[m") == "");
    // A compound reset is replayed as its effective state, never as a reset.
    assert(openSgr("\x1b[0;2mab") == "\x1b[2m");
    // An extended colour's 0 is a value, not a reset.
    assert(openSgr("\x1b[1;38;5;0mab") == "\x1b[1;38;5;0m");
    assert(openSgr("\x1b[38;2;0;0;0mab") == "\x1b[38;2;0;0;0m");
    // Overwritten colours are not replayed: the size stays bounded.
    string many = "\x1b[2m";
    foreach (k; 0 .. 200) many ~= (k % 2 ? "\x1b[31m" : "\x1b[32m") ~ "x";
    assert(openSgr(many) == "\x1b[2;31m");
    // Padded numbers are normalised and oversized groups dropped, so the
    // replay prefix stays bounded in bytes (issue #628).
    import std.array : replicate;
    assert(openSgr("\x1b[38;5;0005mab") == "\x1b[38;5;5m");
    assert(openSgr("\x1b[38:5:0200mab") == "\x1b[38:5:200m");
    assert(openSgr("\x1b[38;5;" ~ "0".replicate(4096) ~ "1mab") == "\x1b[38;5;1m");
    assert(openSgr("\x1b[38:5:" ~ "7".replicate(4096) ~ "mab") == "");
    assert(openSgr("\x1b[31m\x1b[38;2;" ~ "9".replicate(100) ~ ";1;1mab") == "\x1b[31m");
    assert(openSgr("\x1b[1;31mx\x1b[22;39m") == "");
    // Bold and faint combine, in either order, until SGR 22.
    assert(openSgr("\x1b[1;2mtext") == "\x1b[1;2m");
    assert(openSgr("\x1b[2;1mtext") == "\x1b[1;2m");
    assert(openSgr("\x1b[1;2mx\x1b[22mtext") == "");
    // Colon-form colours and underline styles are replayed whole.
    assert(openSgr("\x1b[1;38:5:200mtext") == "\x1b[1;38:5:200m");
    assert(openSgr("\x1b[48:2::1:2:3;4:3mtext") == "\x1b[4:3;48:2::1:2:3m");
    assert(openSgr("\x1b[4:3mx\x1b[4:0mtext") == "");
    assert(openSgr("\x1b[38:5:200mx\x1b[39mtext") == "");
    assert(openSgr("\x1b[01mx") == "\x1b[1m");
    assert(openSgr("\x1b[02;031mx") == "\x1b[2;31m");
    assert(openSgr("\x1b[1mx\x1b[00mtext") == "");
    assert(sgrResets("00"));
    assert(sgrResets("") && sgrResets("0;2") && sgrResets("1;0") && !sgrResets("38;5;0") && !sgrResets("2"));
}

/// Browse mode's gutter (issue #624): a caret marks each item's first
/// row, collapsed or expanded; other rows get blanks of the same width.
enum caretClosed = "▸ ", caretOpen = "▾ ", gutterBlank = "  ";
/// Columns the browse gutter takes.
enum size_t gutterWidth = 2;

/// `row` in reverse video for the browse selection: reapplied after every
/// reset inside it, so styled text stays highlighted; no cell is added.
string highlightRow(string row) pure
{
    import std.array : appender, replace;
    // Reverse video goes back on after any SGR that resets, plain (`0m`,
    // `m`) or compound (`0;2m`), so the whole row stays highlighted.
    auto o = appender!string;
    o ~= "\x1b[7m";
    size_t i, from;
    while (i < row.length)
    {
        if (row[i] != '\x1b' || i + 1 >= row.length || row[i + 1] != '[') { i++; continue; }
        immutable at = i;
        i += 2;
        while (i < row.length && (row[i] < 0x40 || row[i] > 0x7e)) i++;
        if (i >= row.length) break;
        if (row[i++] == 'm' && sgrResets(row[at + 2 .. i - 1]))
        {
            o ~= row[from .. i];
            o ~= "\x1b[7m";
            from = i;
        }
    }
    o ~= row[from .. $];
    return o[].replace("\x1b[27m", "") ~ "\x1b[0m";
}

unittest
{
    assert(highlightRow("a\x1b[1mb\x1b[0mc") == "\x1b[7ma\x1b[1mb\x1b[0m\x1b[7mc\x1b[0m");
    assert(visibleWidth(highlightRow("ab\x1b[0mcd")) == 4);
    assert(highlightRow("a\x1b[0;2mb") == "\x1b[7ma\x1b[0;2m\x1b[7mb\x1b[0m");
    assert(highlightRow("a\x1b[00mb") == "\x1b[7ma\x1b[00m\x1b[7mb\x1b[0m");
    assert(highlightRow("a\x1b[38;5;0mb") == "\x1b[7ma\x1b[38;5;0mb\x1b[0m");
}

// rust: frame.rs::wraps_words_at_the_width
unittest
{
    import std.algorithm : canFind;
    assert(visibleWidth("\x1b[1mab\x1b[0m中") == 4);
    assert(sanitize("a\tb\x1b[2Jc\x1b[31md\r") == "a       bc\x1b[31md");
    assert(sanitize("\x1b[\r31mx") == "x");
    assert(fit("hello world", 6) == "hello…\x1b[0m");
    assert(fit("short", 10) == "short");
    // Rows after the first carry the soft-wrap mark (they continue the line).
    enum M = softWrapMark;
    // A separator on the edge starts the next row, so a copy keeps it.
    assert(wrapAnsi("the quick brown fox", 9) == ["the quick", M ~ " brown", M ~ "fox"]);
    assert(wrapAnsi("the quick brown fox", 10) == ["the quick", M ~ "brown fox"]);
    assert(wrapAnsi("abcdefghij", 4) == ["abcd", M ~ "efgh", M ~ "ij"]);
    assert(wrapAnsi("ab中", 3) == ["ab", M ~ "中"]);
    // A separator one cell short of the edge before a wide glyph rides the
    // continuation as a zero-cell mark, so the copy keeps the words apart.
    assert(wrapAnsi("cmd 中", 4) == ["cmd", M ~ sepWrapMark ~ "中"]);
    assert(wrapAnsi("cmd中", 4) == ["cmd", M ~ "中"]);
    assert(wrapAnsi("", 5) == [""]);
    assert(wrapBlock("a\nb", 5) == ["a", "b"]);
    auto ed = editorLines("› ", "hi"d, 2, 20);
    assert(ed == ["\x1b[1m› \x1b[0mhi\x1b[7m \x1b[27m"], ed[0]);
    // Mid-line the block overlays the character under it, adding no cell:
    // cursor one back over "any" must not render as "an y".
    ed = editorLines("› ", "any"d, 2, 20);
    assert(ed == ["\x1b[1m› \x1b[0man\x1b[7my\x1b[27m"], ed[0]);
    assert(visibleWidth(ed[0]) == 5);
    // On a newline the blank sits at the end of that row.
    ed = editorLines("› ", "ab\ncd"d, 2, 20);
    assert(ed.length == 2 && ed[0].canFind("ab\x1b[7m \x1b[27m"));
    {
        // A long token wraps with the prompt at the full width: no padding
        // lands inside it, so a copy keeps it intact.
        auto rows = editorLines("› ", "/abcdefghijklmnopqrstuv"d, 0, 10);
        import std.algorithm : all;
        foreach (r; rows[0 .. $ - 1]) assert(visibleWidth(dropSoftWraps(r)) == 10, r);
        auto lit = editorLines("› ", "a\uE003b"d, 0, 20);
        assert(lit[0].indexOf(verbatimMark) < 0, lit[0]);
    }
    ed = editorLines("› ", "abcdef"d, 0, 5);
    assert(ed.length == 2 && ed[0].canFind("\x1b[7ma\x1b[27m"));
    assert(compose(["t"], ["e"], "s") == ["t", "e", "s"]);
    assert(compose(["t"], ["e"], "a\ns") == ["t", "e", "a", "s"]);
    assert(queueIndicator(0, 40) is null && queueIndicator(2, 40).canFind("⏸2 queued"));
    assert(firstDiff(["a", "b"], ["a", "b"]) == -1 && firstDiff(["a", "b"], ["a", "c"]) == 1 && firstDiff(["a"], ["a", "b"]) == 1);
    assert(linePhysicalRows("abcdef", 3) == 2 && linePhysicalRows("", 3) == 1 && linePhysicalRows("ab中", 3) == 2);
    assert(physicalRows(["abcd", "x"], 3) == 3);

    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    r.render(["one", "two", "bar"], 10, 5);
    assert(screen.canFind("\x1b[3;1Hone\r\ntwo\r\nbar") && screen.canFind("\x1b[3J"));
    screen = null;
    r.render(["one", "TWO", "bar"], 10, 5);
    assert(screen == syncStart ~ "\x1b[4;1H\x1b[2KTWO\r\n\x1b[2Kbar" ~ syncEnd, screen);
    screen = null;
    r.render(["one", "TWO", "bar"], 10, 5);
    assert(!screen.length);
    // Growing appends from the change and lets the terminal scroll: the
    // screen and scrollback are not cleared, so a reader keeps their place.
    r.render(["one", "TWO", "x", "bar"], 10, 5);
    assert(screen == syncStart ~ "\x1b[5;1H\x1b[2Kx\r\n\x1b[2Kbar" ~ syncEnd, screen);
    screen = null;
    r.render(["one", "TWO", "x", "bar"], 12, 5);
    assert(screen.canFind("\x1b[2J"));

    Debouncer d = Debouncer(150);
    assert(d.ready(0) && !d.pending);
    d.record(1000);
    assert(!d.ready(1100) && d.ready(1150) && d.pending);
    d.clear();
    assert(!d.pending);

    Transcript t;
    t.feed("hello\nwor".representation);
    assert(t.lines == ["hello"] && t.cur == "wor");
    t.feed("ld\n\x1b[2mdim\x1b[0m\n".representation);
    assert(t.lines == ["hello", "world", "\x1b[2mdim\x1b[0m"]);
    t.feed("∴ Thinking: a\r\x1b[2K∴ Thinking: ab\r\x1b[2K∴ Thought\n".representation);
    assert(t.lines[$ - 1] == "∴ Thought");
    auto bytes = "é\n".representation;
    t.feed(bytes[0 .. 1]);
    t.feed(bytes[1 .. $]);
    assert(t.lines[$ - 1] == "é");
    assert(t.render(3)[0 .. 2] == ["hel", softWrapMark ~ "lo"]);
    t.feed("\x1b[H\x1b[2J\x1b[3Jfresh".representation);
    assert(!t.lines.length && t.render(10) == ["fresh"]);
    Transcript small;
    small.cap = 10;
    foreach (n; 0 .. 11) small.feed("x\n".representation);
    assert(small.lines.length == 9);
    // Generated marks fed through stdout (the renderer's own verbatim mark
    // on a code-block line) survive intake and still drive render().
    Transcript gen;
    gen.feed(cast(const(ubyte)[]) (verbatimMark ~ "abcdef\n"));
    assert(gen.lines == [verbatimMark ~ "abcdef"]);
    assert(gen.render(20) != ["\uFFFDabcdef"]);
    assert(!gen.render(20)[0].canFind("\uFFFD"));
}

// Wrapped rows reach the terminal through autowrap, so a copy has no newline.
unittest
{
    import std.algorithm : canFind;
    enum M = softWrapMark;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    // A 14-character command on a 6-column terminal: rows are joined by
    // writing them back to back (full rows wrap on their own), never \r\n.
    auto rows = wrapAnsi("rm -r /a/b/cde", 6);
    assert(rows == ["rm -r", M ~ "/a/b/c", M ~ "de"], rows[1]);
    r.render(rows ~ "status", 6, 10);
    // "rm -r" is padded to the edge so the terminal wraps into "/a/b/c".
    assert(screen.canFind("rm -r /a/b/cde\r\nstatus"), screen);
    assert(!screen.canFind(M));

    // A differential rewrite of a continuation row starts from its line.
    screen = null;
    r.render(["rm -r", M ~ "/a/b/c", M ~ "dX", "status"], 6, 10);
    assert(screen.canFind("\x1b[2Krm -r /a/b/cdX\x1b[K\r\n\x1b[2Kstatus"), screen);

    // An empty continuation (trailing spaces at the edge) can't autowrap: newline.
    screen = null;
    auto q = new FrameRenderer((string s) { screen ~= s; });
    q.render(["abc", M, "s"], 3, 10);
    assert(screen.canFind("abc\r\n\r\ns"), screen);
}

// Copilot review cases: separators at the edge, code by character, frames
// that weren't one row per entry, and a long line reaching into scrollback.
unittest
{
    import std.algorithm : canFind;
    enum M = softWrapMark;
    // `git status --short` at width 10: the space after "status" falls on the edge.
    auto rows = wrapAnsi("git status --short", 10);
    assert(rows == ["git status", M ~ " --short"], rows[1]);
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    r.render(rows ~ "s", 10, 6);
    assert(screen.canFind("git status --short\r\ns"), screen);

    // Code (verbatim) breaks by character with nothing dropped, even with an
    // indent or prefix on the first row; later rows have none.
    auto code = wrapAnsi("    " ~ verbatimMark ~ "rm -r /a b", 6);
    assert(code == ["    " ~ verbatimMark ~ "rm", M ~ " -r /a", M ~ " b"], code[0]);
    screen = null;
    auto c = new FrameRenderer((string s) { screen ~= s; });
    c.render(code ~ "s", 6, 6);
    assert(screen.canFind("    rm -r /a b\r\ns"), screen);

    // The previous frame had a row wider than the terminal: full redraw.
    screen = null;
    auto w = new FrameRenderer((string s) { screen ~= s; });
    w.render(["abcdef", "bar"], 3, 5);
    screen = null;
    w.render(["abc", "bar"], 3, 5);
    assert(screen.canFind("\x1b[2J"), screen);

    // A logical line taller than the screen updates its last rows without
    // touching the scrollback (no rewind past the top, no 3J).
    string[] tall = ["a1"];
    foreach (n; 0 .. 6) tall ~= M ~ "a2";
    screen = null;
    auto t = new FrameRenderer((string s) { screen ~= s; });
    t.render(tall ~ "s", 2, 4);
    screen = null;
    t.render(tall[0 .. $ - 1] ~ (M ~ "zz") ~ "s", 2, 4);
    assert(!screen.canFind("\x1b[3J") && screen.canFind("\x1b[1;1H"), screen);
    assert(screen.canFind("zz\r\n\x1b[2Ks"), screen);

    // A separator consumed by a wrap one cell short of the edge before a
    // wide glyph is emitted as a space: "cmd 中" copies with its words
    // apart, while "cmd中" stays joined.
    screen = null;
    auto sep = new FrameRenderer((string s) { screen ~= s; });
    sep.render(wrapAnsi("cmd 中", 4) ~ "s", 4, 6);
    assert(screen.canFind("cmd 中"), screen);
    assert(!screen.canFind(sepWrapMark) && !screen.canFind(M), screen);
    screen = null;
    auto nosep = new FrameRenderer((string s) { screen ~= s; });
    nosep.render(wrapAnsi("cmd中", 4) ~ "s", 4, 6);
    assert(screen.canFind("cmd中"), screen);

    // A differential rewrite of a separator-wrap row re-emits the space.
    screen = null;
    auto re = new FrameRenderer((string s) { screen ~= s; });
    re.render(["cmd", M ~ sepWrapMark ~ "中", "s"], 4, 6);
    screen = null;
    re.render(["cmd", M ~ sepWrapMark ~ "中x", "s"], 4, 6);
    assert(screen.canFind("cmd 中x"), screen);
}

// A styled logical line growing while its start sits in scrollback keeps its
// style: the clipped rewrite replays the SGR set by the off-screen rows.
unittest
{
    import std.algorithm : canFind;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    r.render(wrapAnsi("\x1b[36mabcdefghij\x1b[0m", 4) ~ "s", 4, 3);
    screen = null;
    r.render(wrapAnsi("\x1b[36mabcdefghijklmn\x1b[0m", 4) ~ "s", 4, 3);
    assert(screen.canFind("\x1b[1;1H\x1b[36m"), screen);
    // An unstyled continuation rewrite adds nothing.
    screen = null;
    auto p = new FrameRenderer((string s) { screen ~= s; });
    p.render(wrapAnsi("abcdefghij", 4) ~ "s", 4, 3);
    screen = null;
    p.render(wrapAnsi("abcdefghijklmn", 4) ~ "s", 4, 3);
    assert(!screen.canFind("\x1b[36m") && screen.canFind("\x1b[1;1H"), screen);
    // A row that starts its own logical line replays nothing.
    assert(activeStyle(["\x1b[31mx", "y"], 1) == "");
}

// A pure append past a full screen must scroll, not overwrite the bottom row:
// the previous bottom row moves into scrollback and the new rows land below it.
unittest
{
    import std.algorithm : canFind;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    // Fill the screen exactly, then append one row.
    r.render(["a", "b", "c", "d"], 20, 4);
    screen = null;
    r.render(["a", "b", "c", "d", "e"], 20, 4);
    // Positions at the bottom row (4), scrolls once, then writes "e" — never a
    // cursor move to a row past the bottom (which the terminal would clamp,
    // overwriting "d").
    assert(screen == syncStart ~ "\x1b[4;1H\r\n\x1b[2Ke" ~ syncEnd, screen);
    // Another append scrolls again.
    screen = null;
    r.render(["a", "b", "c", "d", "e", "f"], 20, 4);
    assert(screen == syncStart ~ "\x1b[4;1H\r\n\x1b[2Kf" ~ syncEnd, screen);
    // A burst of appends scrolls exactly once per new row (one CRLF before
    // each), never inserting a blank row between them.
    screen = null;
    r.render(["a", "b", "c", "d", "e", "f", "g", "h"], 20, 4);
    assert(screen == syncStart ~ "\x1b[4;1H\r\n\x1b[2Kg\r\n\x1b[2Kh" ~ syncEnd, screen);
    import std.algorithm : count;
    assert(screen.count("\r\n") == 2, screen);

    // The same append bug bit a frame shorter than the screen: the bottom row
    // is occupied (the frame is bottom-anchored), so an append still scrolls.
    screen = null;
    auto s = new FrameRenderer((string t) { screen ~= t; });
    s.render(["x", "y"], 20, 6);
    screen = null;
    s.render(["x", "y", "z"], 20, 6);
    assert(screen == syncStart ~ "\x1b[6;1H\r\n\x1b[2Kz" ~ syncEnd, screen);
}

// Rows already in the scrollback are never cleared or rewritten; a shorter
// frame leaves a gap above the editor instead of pulling rows back down.
unittest
{
    import std.algorithm : canFind;
    import std.format : format;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    string[] t;
    foreach (n; 0 .. 8) t ~= format("line %s", n);
    r.render(t ~ ["> edit", "more", "status"], 20, 4, t.length);
    // Transcript grows by a row: only the bottom of the screen is written.
    screen = null;
    r.render(t ~ ["line 8", "> edit", "more", "status"], 20, 4, t.length + 1);
    assert(!screen.canFind("\x1b[2J") && !screen.canFind("\x1b[3J"), screen);
    assert(screen.canFind("line 8\r\n"), screen);
    // The editor shrinks by a row: a blank row goes where the transcript ends.
    screen = null;
    r.render(t ~ ["line 8", "> e", "status"], 20, 4, t.length + 1);
    assert(!screen.canFind("\x1b[3J"), screen);
    assert(screen == syncStart ~ "\x1b[2;1H\x1b[2K\r\n\x1b[2K> e\r\n\x1b[2Kstatus" ~ syncEnd, screen);
    // Output fills the gap without scrolling.
    screen = null;
    r.render(t ~ ["line 8", "line 9", "> e", "status"], 20, 4, t.length + 2);
    assert(screen == syncStart ~ "\x1b[2;1H\x1b[2Kline 9\r\n\x1b[2K> e\r\n\x1b[2Kstatus" ~ syncEnd, screen);
    // A change to a row in the scrollback (a fold far back) redraws everything.
    screen = null;
    r.render(["CHANGED"] ~ t[1 .. $] ~ ["line 8", "line 9", "> e", "status"], 20, 4, t.length + 2);
    assert(screen.canFind("\x1b[3J"));
}

// A draft taller than the screen shrinking: the transcript's end is in the
// scrollback, so the gap opens on screen and nothing is cleared.
unittest
{
    import std.algorithm : canFind;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    auto t = ["t0", "t1"];
    auto d = ["d0", "d1", "d2", "d3", "d4", "d5"];
    r.render(t ~ d ~ ["status"], 20, 4, t.length);
    screen = null;
    r.render(t ~ d[0 .. 5] ~ ["status"], 20, 4, t.length);
    assert(!screen.canFind("\x1b[2J") && !screen.canFind("\x1b[3J"), screen);
    assert(screen == syncStart ~ "\x1b[1;1H\x1b[2K\r\n\x1b[2Kd3\r\n\x1b[2Kd4\r\n\x1b[2Kstatus" ~ syncEnd, screen);
}

// ---- Whose turn it is: the prompt glyph and hint (ui.rs prompt_glyph/prompt_hint) ----

/// Placeholder for the prompt glyph in an editor prompt (one cell). The frame
/// thread swaps it for a cyan spinner while a turn runs, or a green `›`.
enum glyphMark = "\uE000";
/// Placeholder the editor puts after the cursor of an empty editor; the frame
/// thread swaps it for the dim hint saying whose turn it is.
enum hintMark = "\uE001";
/// Placeholder for the prompt's `HH:MM:SS ` stamp: the mark plus eight spaces,
/// so the editor lays it out at the stamp's final width (9 cells). The frame
/// swaps it for the current wall time at every draw, so the stamp follows the
/// clock instead of freezing when the prompt was built. A caller with
/// timestamps off leaves it out.
enum stampMark = "\uE00A";
/// ditto: the whole 9-cell slot `decorate` replaces.
enum stampSlot = stampMark ~ "        ";

/// The dim `HH:MM:SS ` stamp for `wall`, 9 cells wide.
string promptStamp(TimeOfDay wall) pure
{
    return DIM ~ format("%02d:%02d:%02d", wall.hour, wall.minute, wall.second) ~ RESET ~ " ";
}

/// `row` with its (possibly clipped) stamp slot replaced by as many cells of
/// the stamp as the slot kept, so a narrow editor that cut the slot short still
/// shows the clipped time at the same width rather than the raw placeholder.
string fillStamp(string row, TimeOfDay wall) pure
{
    import std.string : indexOf;
    auto at = row.indexOf(stampMark);
    if (at < 0) return row;
    size_t end = at + stampMark.length, spaces = 0;
    while (spaces < stampSlot.length - stampMark.length && end < row.length && row[end] == ' ') { ++end; ++spaces; }
    if (spaces == stampSlot.length - stampMark.length) return row[0 .. at] ~ promptStamp(wall) ~ row[end .. $];
    auto plain = format("%02d:%02d:%02d ", wall.hour, wall.minute, wall.second);
    return row[0 .. at] ~ DIM ~ plain[0 .. spaces + 1] ~ RESET ~ row[end .. $];
}

unittest // a clipped stamp slot keeps its width and shows the clipped time (#479)
{
    auto t = TimeOfDay(3, 4, 5);
    foreach (w; 2 .. 12)
    {
        foreach (r; decorate(editorLines(stampSlot ~ glyphMark ~ " ", "hello"d, 0, w), false, 0, w, t))
        {
            assert(!r.canFind(stampMark));
            assert(visibleWidth(r) <= w);
        }
    }
    auto clipped = stampMark ~ "   ";
    auto r = fillStamp(clipped, t);
    assert(visibleWidth(r) == 4 && r.canFind("03:0"));
}

/// Frames of the busy spinner drawn in place of the prompt glyph.
immutable dchar[10] spinnerFrames = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
/// How long each spinner frame shows, in ms; the frame is redrawn this often.
enum long spinnerIntervalMs = 100;

/// The turn's working clock, in ms: when the current run began and the runs
/// already banked. The count shown is working time, not wall time: while a
/// picker (the `question` tool, the turn cap) waits for the user the clock is
/// paused, so the user's thinking time doesn't count as the agent's.
struct WorkClock
{
    long since = -1; /// start of the current run (-1: paused)
    long banked;     /// completed runs

    static WorkClock started(long now) pure nothrow { return WorkClock(now, 0); }

    long elapsed(long now) const pure nothrow
    {
        return banked + (since >= 0 ? saturatingSub(now, since) : 0);
    }

    /// Stop counting. Idempotent, so overlapping pauses never bank twice.
    void pause(long now) pure nothrow
    {
        if (since < 0) return;
        banked += saturatingSub(now, since);
        since = -1;
    }

    /// Count again from `now`, keeping what was banked. A resume without a
    /// pause leaves a running clock alone.
    void resume(long now) pure nothrow
    {
        if (since < 0) since = now;
    }
}

/// `4s`, `1m 05s`: whole seconds of the running turn.
string elapsedText(long ms) pure
{
    auto secs = ms / 1000;
    return secs < 60 ? format("%ss", secs) : format("%sm %02ds", secs / 60, secs % 60);
}

/// The prompt glyph: a cyan spinner while a turn runs (`busy`), a green `›`
/// while the harness waits for the user. A paused clock keeps its spinner.
string promptGlyph(bool busy, long elapsedMs) pure
{
    import std.conv : to;
    if (!busy) return "\x1b[38;5;114m›\x1b[39m";
    auto frame = spinnerFrames[elapsedMs < 0 ? 0 : (elapsedMs / spinnerIntervalMs) % spinnerFrames.length];
    return "\x1b[38;5;117m" ~ frame.to!string ~ "\x1b[39m";
}

/// The dim hint after the cursor of an empty editor: whose turn it is.
string promptHint(bool busy, long elapsedMs) pure
{
    return busy ? "working " ~ elapsedText(elapsedMs) ~ " · Enter steers, Ctrl-Enter queues, Esc Esc cancels"
        : "ready · type a message, /help for commands";
}

/// The editor rows with the glyph and hint placeholders filled in.
/// `wall` fills the stamp placeholder (`stampSlot`).
string[] decorate(const string[] rows, bool busy, long elapsedMs, size_t width, TimeOfDay wall = TimeOfDay.init) pure
{
    import std.algorithm : endsWith;
    import std.array : replace;
    string[] out_;
    foreach (i, r; rows)
    {
        string row = r.replace(glyphMark, promptGlyph(busy, elapsedMs));
        if (row.canFind(stampMark)) row = fillStamp(row, wall);
        if (row.endsWith(hintMark))
            row = fit(row[0 .. $ - hintMark.length] ~ " " ~ DIM ~ promptHint(busy, elapsedMs) ~ RESET, width);
        out_ ~= row;
    }
    return out_;
}

unittest // the prompt stamp follows the clock (#479)
{
    import std.algorithm : canFind;
    import core.time : seconds;
    auto t0 = TimeOfDay(3, 4, 5);
    auto rows = [stampSlot ~ glyphMark ~ " x"];
    auto a = decorate(rows, true, 0, 80, t0)[0], b = decorate(rows, true, 0, 80, t0 + 2.seconds)[0];
    assert(a.canFind("03:04:05") && b.canFind("03:04:07") && !a.canFind(stampMark));
    assert(visibleWidth(a) == visibleWidth(b) && visibleWidth(a) == visibleWidth(rows[0]));
    // Timestamps off: no slot, nothing drawn, same row as before.
    assert(decorate([glyphMark ~ " x"], true, 0, 80, t0)[0] == decorate([glyphMark ~ " x"], true, 0, 80)[0]);
}

// rust: ui.rs::waiting_for_user_input_does_not_count_as_working_time
unittest // the working clock pauses and resumes
{
    auto c = WorkClock.started(0);
    assert(c.elapsed(3000) == 3000);
    c.pause(3000);
    assert(c.elapsed(63_000) == 3000);
    c.resume(63_000);
    assert(c.elapsed(65_000) == 5000, "working resumes from the banked 3s, not the wall clock");
    c.pause(65_000);
    assert(elapsedText(c.elapsed(300_000)) == "5s");
}

unittest // pausing_and_resuming_the_work_clock_is_idempotent
{
    auto c = WorkClock.started(0);
    c.pause(2000);
    c.pause(9000);
    assert(c.elapsed(10_000) == 2000);
    c.resume(10_000);
    c.resume(12_000);
    assert(c.elapsed(13_000) == 5000);
}

// rust: ui.rs::prompt_glyph_and_hint_say_whose_turn_it_is
unittest // elapsed text, glyph and hint
{
    import std.algorithm : canFind;
    assert(elapsedText(4999) == "4s" && elapsedText(65_000) == "1m 05s");
    assert(promptGlyph(false, 0).canFind("›"));
    assert(promptGlyph(true, 0).canFind("⠋") && promptGlyph(true, 150).canFind("⠙"));
    assert(promptHint(true, 12_000) == "working 12s · Enter steers, Ctrl-Enter queues, Esc Esc cancels");
    assert(promptHint(false, 0)[0 .. 5] == "ready");
    assert(cellWidth('\uE000') == 1 && cellWidth('\uE001') == 1);
}

unittest // decorate fills the placeholders and keeps the row within the width
{
    import std.algorithm : canFind;
    auto rows = decorate([glyphMark ~ " x" ~ hintMark, "more"], true, 2000, 80);
    assert(!rows[0].canFind(glyphMark) && rows[0].canFind("working 2s"));
    assert(rows[1] == "more");
    assert(visibleWidth(decorate([glyphMark ~ " " ~ hintMark], false, 0, 10)[0]) <= 10);
}

// rust: ui.rs::a_paused_work_clock_freezes_the_prompt_and_resumes, ui.rs::the_prompt_spins_during_a_turn_and_shows_ready_after
unittest
{
    import std.algorithm : canFind;
    auto c = WorkClock.started(0);
    c.pause(65_000);
    auto frozen = decorate([glyphMark ~ " " ~ hintMark], true, c.elapsed(90_000), 80)[0];
    assert(frozen == decorate([glyphMark ~ " " ~ hintMark], true, c.elapsed(95_000), 80)[0], "a paused clock banks no wait");
    assert(frozen.canFind("working 1m 05s"), "the prompt still shows the working turn");
    c.resume(95_000);
    assert(c.elapsed(96_000) > 65_000, "resuming counts working time again");
    assert(decorate([glyphMark], true, 0, 80)[0].canFind("⠋"), "a turn spins the glyph");
    assert(decorate([glyphMark], false, 0, 80)[0].canFind("›"), "ready after the turn");
}

// rust: ui.rs::pausing_and_resuming_the_work_clock_is_idempotent
unittest
{
    auto c = WorkClock.started(0);
    c.pause(2000);
    c.pause(9000);
    assert(c.banked == 2000, "a second pause banks nothing");
    c.resume(9000);
    c.resume(30_000);
    assert(c.since == 9000, "a second resume doesn't restart the clock");
    assert(c.elapsed(31_000) == 24_000);
}

// rust: frame.rs::sanitize_rejects_malformed_sgr_parameters, frame.rs::unsafe_terminal_controls_are_stripped_from_layout
// rust: frame.rs::width_counts_terminal_cells_not_scalars, frame.rs::wrapping_preserves_ansi_but_not_its_width
// rust: frame.rs::tabs_are_expanded_so_rows_never_overflow_the_width
// rust: frame.rs::physical_row_helpers_count_native_wraps
// rust: frame.rs::line_physical_rows_counts_wide_glyphs_that_cannot_start_in_the_last_column
// rust: frame.rs::diffs_frames_line_by_line, frame.rs::debouncer_waits_for_quiet
unittest
{
    import std.algorithm : all, canFind;
    import std.array : replicate;
    assert(sanitize("prefix\x1b[\r31mOVERWRITE") == "prefixOVERWRITE");
    assert(sanitize("a\x1b[31\x08mb") == "ab" && sanitize("a\x1b[31 mb") == "ab");
    assert(sanitize("\x1b[1;38:5:200mhi\x1b[0m") == "\x1b[1;38:5:200mhi\x1b[0m");
    foreach (s; ["a\x1b[2Jb", "a\x1b[Hb", "a\rb", "a\x08b", "a\x07b"]) assert(sanitize(s) == "ab", s);
    assert(wrapAnsi(sanitize("evil\x1b[2K\x1b[1;1Hclear"), 40).all!(l => !l.canFind("\x1b") && !l.canFind("\r")));
    assert(visibleWidth("你好") == 4 && visibleWidth("e\u0301") == 1);
    assert(wrapAnsi("你好世界你好世界", 5).all!(l => visibleWidth(l) <= 5));
    assert(visibleWidth(fit("你好世界", 5)) <= 5);
    auto w = wrapAnsi("\x1b[32mhello world again\x1b[0m", 11);
    assert(w.length == 2 && w[0].canFind("\x1b[32m") && visibleWidth(w[0]) == 11);
    assert(visibleWidth(sanitize("\tx\ty")) == 17);
    assert(linePhysicalRows("", 10) == 1 && linePhysicalRows("1234567890", 10) == 1);
    assert(linePhysicalRows("12345678901", 10) == 2 && linePhysicalRows("x".replicate(25), 10) == 3);
    assert(linePhysicalRows("\x1b[2m12345\x1b[0m", 10) == 1);
    assert(physicalRows(["abc", "x".replicate(21), ""], 10) == 5);
    auto line = "1\u4e16\u4e16\u4e16\u4e16\u4e162\u4e16\u4e16\u4e16\u4e16";
    assert(visibleWidth(line) == 20 && linePhysicalRows(line, 10) == 3);
    assert(linePhysicalRows("\x1b[2m" ~ line ~ "\x1b[0m", 10) == 3 && linePhysicalRows("\u4e16", 1) == 1);
    assert(firstDiff(["one", "two", "three"], ["one", "TWO", "three"]) == 1);
    assert(firstDiff(["one", "two"], ["one", "two"]) < 0);
    assert(firstDiff(["one", "two"], ["one", "two", "three"]) == 2);
    auto d = Debouncer(40);
    assert(d.ready(0));
    d.record(0);
    assert(!d.ready(10) && d.ready(40));
}

unittest // browse mode reuses gutter-prefixed rows across renders (issue #633)
{
    import core.memory : GC;
    Transcript t;
    t.feed(("● bash ls\n" ~ foldMark("call_1", 1, "● bash ls\n    {}\n")).representation);
    foreach (i; 0 .. 2000) t.feed("plain line of transcript text\n".representation);
    assert(t.browse(true));
    auto a = t.render(80);
    immutable before = GC.stats().allocatedInCurrentThread;
    auto b = t.render(80);
    immutable spent = GC.stats().allocatedInCurrentThread - before;
    assert(a == b);
    // Every plain row is reused; only caret rows (folded items) are rebuilt.
    size_t reused;
    foreach (i; 0 .. a.length)
        if (a[i] is b[i]) reused++;
    assert(reused >= 2000, format("only %s of %s rows reused", reused, a.length));
    // Only the slice of row headers is new, not a copy of every row: an
    // uncached render spends ~97 KB here, a cached one ~33 KB.
    assert(spent < 64_000, format("%s", spent));
    assert(t.browse(false));
    t.render(80);
    assert(t.gutterCache is null, "dropped outside browse mode");
}

unittest // browse mode draws ▸/▾ carets in a gutter; a click on one toggles that item (issue #624)
{
    import std.algorithm : all, canFind, startsWith;
    void put(ref Transcript t, string s) { t.feed(s.representation); }
    Transcript t;
    put(t, "● bash ls\n" ~ foldMark("call_1", 1, "● bash ls\n    {\"command\": \"ls\"}\n"));
    put(t, "thinking…\n" ~ foldMark("", 1, "thought one\nthought two\n"));
    put(t, "  ⎿ a (+1 lines)\n" ~ foldMark("call_1", 1, "  ⎿ a\n    b\n"));
    put(t, "plain\n");
    assert(t.render(20) == ["● bash ls", "thinking…", "  ⎿ a (+1 lines)", "plain"], "no gutter outside browse mode");
    assert(t.browse(true));
    auto rows = t.render(20);
    assert(rows.length == 4 && rows.all!(r => visibleWidth(r) <= 20), format("%s", rows));
    assert(rows[0].canFind(caretClosed ~ "● bash") && rows[1].startsWith(caretClosed ~ "thinking"), format("%s", rows));
    assert(rows[2].canFind(gutterBlank ~ "  ⎿") && rows[3] == gutterBlank ~ "plain", format("%s", rows));
    assert(t.caretRows == [0, 1]);
    // A click off a caret does nothing; on the thought's caret it selects and expands it.
    assert(!t.browseClick(3) && !t.browseClick(2));
    assert(t.browseClick(1));
    assert(t.lines == ["● bash ls", "thought one", "thought two", "  ⎿ a (+1 lines)", "plain"], format("%s", t.lines));
    rows = t.render(20);
    assert(rows[1].canFind(caretOpen ~ "thought one") && rows[1].canFind("\x1b[7m"), format("%s", rows));
    assert(rows[2].canFind(gutterBlank ~ "thought two"));
    // Clicking again collapses it.
    assert(t.browseClick(1));
    assert(t.lines[1] == "thinking…");
    // Leaving browse mode drops the gutter and the carets.
    assert(t.browse(false));
    assert(t.render(20)[0] == "● bash ls" && t.caretRows.length == 0 && !t.browseClick(0));
    // Too narrow for a gutter: rows stay within the width, no carets.
    assert(t.browse(true));
    assert(t.render(2).all!(r => visibleWidth(r) <= 2) && t.caretRows.length == 0);
}

unittest // a highlighted wrapped, styled result keeps its style and the highlight on every row (issue #628)
{
    import std.algorithm : all, canFind;
    Transcript t;
    t.feed(("● bash ls\n" ~ foldMark("c", 1, "● bash ls\n    x\n")).representation);
    t.feed(("\x1b[2m  ⎿ aaaa bbbb cccc dddd eeee ffff\x1b[0m\n"
        ~ foldMark("c", 1, "  ⎿ a\n    b\n")).representation);
    assert(t.browse(true));
    auto rows = t.render(12);
    assert(rows.length > 2, format("%s", rows));
    foreach (r; rows[1 .. $])
    {
        assert(visibleWidth(r) <= 12, format("%s", rows));
        assert(r.canFind("\x1b[7m") && r.canFind("\x1b[2m"), format("row lost style or highlight: %s", rows));
    }
}

unittest // a compound reset on a highlighted wrapped result keeps reverse video in effect on every row (issue #628)
{
    import std.algorithm : canFind;
    Transcript t;
    t.feed(("● bash ls\n" ~ foldMark("c", 1, "● bash ls\n    x\n")).representation);
    t.feed(("\x1b[0;2m  ⎿ aaaa bbbb cccc dddd eeee ffff\x1b[0m\n"
        ~ foldMark("c", 1, "  ⎿ a\n    b\n")).representation);
    assert(t.browse(true));
    auto rows = t.render(12);
    assert(rows.length > 2, format("%s", rows));
    foreach (r; rows[1 .. $])
    {
        // The effective state at the row's last visible cell.
        import std.string : lastIndexOf;
        string body_ = r;
        while (body_.length && body_[$ - 1] == 'm' && body_.lastIndexOf("\x1b[") >= 0)
            body_ = body_[0 .. body_.lastIndexOf("\x1b[")];
        immutable st = openSgr(body_);
        assert(st.canFind("7") && st.canFind("2"), format("row lost style or highlight: %(%s|%)", rows));
    }
}

unittest // the renderer maps screen rows to drawn rows, bottom-anchored (issue #624)
{
    auto r = new FrameRenderer((string s) {});
    assert(r.drawnIndexAt(1).isNone, "nothing drawn yet");
    r.render(["a", "b"], 10, 4);
    assert(r.drawnIndexAt(1).isNone && r.drawnIndexAt(2).isNone);
    assert(r.drawnIndexAt(3).unwrap("drawn") == 0 && r.drawnRow(0) == "a");
    assert(r.drawnIndexAt(4).unwrap("drawn") == 1 && r.drawnIndexAt(5).isNone);
    r.render(["a", "b", "c", "d", "e"], 10, 4);
    assert(r.drawnIndexAt(1).unwrap("drawn") == 1 && r.drawnRow(4) == "e");
}

unittest // browse mode (issue #155): Up/Down move over items, Enter toggles one, Esc leaves
{
    import std.algorithm : canFind, count;
    void put(ref Transcript t, string s) { t.feed(s.representation); }
    Transcript t;
    assert(!t.browse(true), "nothing to browse");
    put(t, "● bash ls\n" ~ foldMark("call_1", 1, "● bash ls\n    {\"command\": \"ls\"}\n"));
    put(t, "thinking…\n" ~ foldMark("", 1, "thought one\nthought two\n"));
    put(t, "  ⎿ a (+1 lines)\n" ~ foldMark("call_1", 1, "  ⎿ a\n    b\n"));
    auto collapsed = t.lines.dup;
    assert(t.browse(true) && t.browsing);
    // The latest item is the call_1 pair (its head is the call, at the top).
    auto rows = t.render(80);
    assert(rows[0].canFind("\x1b[7m") && !rows[1].canFind("\x1b[7m") && rows[2].canFind("\x1b[7m"), format("%s", rows));
    // Down from the pair: the thought, then nothing further.
    assert(t.browseMove(false));
    assert(!t.browseMove(false));
    assert(t.render(80)[1].canFind("\x1b[7m"));
    assert(t.browseText() == "thought one\nthought two\n");
    assert(t.browseToggle());
    assert(t.lines == ["● bash ls", "thought one", "thought two", "  ⎿ a (+1 lines)"], format("%s", t.lines));
    assert(t.browseToggle());
    assert(t.lines == collapsed);
    // Up to the pair; toggling expands the call and its result together.
    assert(t.browseMove(true) && !t.browseMove(true));
    assert(t.browseText().canFind("\"command\"") && t.browseText().canFind("    b"));
    assert(t.browseToggle());
    assert(t.lines == ["● bash ls", "    {\"command\": \"ls\"}", "thinking…", "  ⎿ a", "    b"], format("%s", t.lines));
    assert(t.render(80).count!(r => r.canFind("\x1b[7m")) == 4);
    assert(t.browse(false) && !t.browsing && !t.browse(false));
    assert(!t.render(80).canFind!(r => r.canFind("\x1b[7m")));
    assert(!t.browseToggle() && !t.browseMove(true) && t.browseText() is null);
    t.clear();
    assert(!t.browsing);
}

unittest // browse mode: both directions visit interleaved items in one order; a half-open pair collapses
{
    void put(ref Transcript t, string s) { t.feed(s.representation); }
    Transcript t;
    put(t, "● call A\n" ~ foldMark("a", 1, "● call A\n    args\n"));
    put(t, "X…\n" ~ foldMark("", 1, "x1\nx2\n"));
    put(t, "  ⎿ A (+1)\n" ~ foldMark("a", 1, "  ⎿ A\n    more\n"));
    put(t, "Y…\n" ~ foldMark("", 1, "y1\ny2\n"));
    assert(t.browse(true));
    assert(t.browseText() == "y1\ny2\n");
    assert(t.browseMove(true) && t.browseText() == "x1\nx2\n", "Up from Y reaches X, not A");
    assert(t.browseMove(true) && t.browseText().canFind("args"));
    assert(!t.browseMove(true));
    assert(t.browseMove(false) && t.browseText() == "x1\nx2\n");
    assert(t.browseMove(false) && t.browseText() == "y1\ny2\n");
    // Only the result of pair A expanded: the toggle collapses it.
    assert(t.browseMove(true));
    assert(t.browseMove(true));
    assert(t.swap(2, true));
    assert(!t.folds[0].expanded && t.folds[2].expanded);
    assert(t.browseToggle());
    assert(!t.folds[0].expanded && !t.folds[2].expanded);
}

// rust: frame.rs::ctrl_o_toggles_the_latest_tool_call_and_result_in_place
// rust: frame.rs::ctrl_o_matches_the_call_by_id_not_adjacency
// rust: ui.rs::tool_result_inherits_expansion_from_its_call
unittest
{
    void put(ref Transcript t, string s) { t.feed(s.representation); }
    Transcript t;
    t.batch = 1;
    put(t, "● bash ls\n" ~ foldMark("call_1", 1, "● bash ls\n    {\n      \"command\": \"ls\"\n    }\n"));
    put(t, "● read a.rs\n" ~ foldMark("call_2", 1, "● read a.rs\n    {\"path\": \"a.rs\"}\n"));
    put(t, "interleaved command output\n");
    put(t, "  ⎿ file-a (+1 lines)\n" ~ foldMark("call_1", 1, expandedResult(true, "file-a\nfile-b", false)));
    auto collapsed = t.lines.dup;
    assert(collapsed.length == 4, format("%s", collapsed));
    assert(t.toggle());
    // call_1 and its result expand; call_2 and the output between are untouched.
    assert(t.lines == ["● bash ls", "    {", "      \"command\": \"ls\"", "    }", "● read a.rs",
        "interleaved command output", "  ⎿ file-a", "    file-b"], format("%s", t.lines));
    foreach (w; [12, 20, 80])
        foreach (l; t.render(w)) assert(visibleWidth(l) <= w);
    // The next press reaches further up: call_2.
    assert(t.toggle());
    assert(t.lines[4 .. 6] == ["● read a.rs", "    {\"path\": \"a.rs\"}"], format("%s", t.lines));
    // Everything is expanded: the next press collapses it all.
    assert(t.toggle());
    assert(t.lines == collapsed);
    // A result that arrives later expands with its already-expanded call.
    put(t, "● bash pwd\n" ~ foldMark("call_3", 1, "● bash pwd\n    {}\n"));
    assert(t.toggle());
    put(t, "  ⎿ /x (+1 lines)\n" ~ foldMark("call_3", 1, "  ⎿ /x\n    /y\n"));
    assert(t.lines[$ - 4 .. $] == ["● bash pwd", "    {}", "  ⎿ /x", "    /y"], format("%s", t.lines));
    assert(t.collapseAll());
    assert(t.lines[$ - 2 .. $] == ["● bash pwd", "  ⎿ /x (+1 lines)"]);
}

// rust: frame.rs::ctrl_o_toggles_the_latest_thinking_block
unittest
{
    Transcript t;
    assert(!t.toggle());
    auto mark = foldMark("", 1, "∴ Thought for 1.5s\n    first idea\n    second\n");
    // A mark split across reads still applies.
    t.feed(("∴ Thought for 1.5s\n" ~ mark[0 .. 9]).representation);
    t.feed(mark[9 .. $].representation);
    t.feed("after\n".representation);
    assert(t.lines == ["∴ Thought for 1.5s", "after"]);
    assert(t.toggle());
    assert(t.lines == ["∴ Thought for 1.5s", "    first idea", "    second", "after"]);
    // Other OSC sequences are dropped; a fold scrolled past the cap goes.
    t.feed("\x1b]0;title\x07x\n".representation);
    assert(t.lines[$ - 1] == "x");
    t.cap = 4;
    t.feed("a\nb\nc\n".representation);
    assert(!t.toggle());
}

// Ctrl-O expands in batches going up from the bottom, so folds scrolled off
// the screen expand too; once all are expanded it collapses them all.
unittest
{
    import std.algorithm : startsWith;
    Transcript t;
    t.batch = 3;
    foreach (i; 0 .. 7)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1, format("r%s\n  full %s\n", i, i))).representation);
    t.feed("answer\n".representation);
    size_t expanded() { size_t n; foreach (l; t.lines) n += l.startsWith("  full"); return n; }
    assert(t.toggle() && expanded == 3 && t.lines[$ - 3 .. $] == ["r6", "  full 6", "answer"]);
    assert(t.lines[0] == "r0", "the oldest stay collapsed");
    assert(t.toggle() && expanded == 6);
    assert(t.toggle() && expanded == 7 && t.lines[0 .. 2] == ["r0", "  full 0"]);
    assert(t.toggle() && expanded == 0 && t.lines.length == 8);
}

// Collapsing a mix of expanded and collapsed folds rebuilds the transcript
// in one pass: every fold's collapsed form returns at its own place, the
// lines between folds are untouched, and later folds still expand at their
// updated offsets (issue #248 review).
unittest
{
    import std.algorithm : startsWith;
    Transcript t;
    t.batch = 2;
    foreach (i; 0 .. 5)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1, format("r%s\n  full %s\n", i, i))).representation);
    t.feed("tail\n".representation);
    auto collapsed = t.lines.dup;
    // Expand the bottom two folds, then the next two: a mix of expanded
    // (c3, c4) and collapsed (c0..c2) folds with gaps.
    assert(t.toggle());
    assert(t.toggle());
    size_t expanded() { size_t n; foreach (l; t.lines) n += l.startsWith("  full"); return n; }
    assert(expanded == 4);
    assert(t.collapseAll());
    assert(t.lines == collapsed, format("%s", t.lines));
    assert(!t.collapseAll(), "already collapsed: nothing to do");
    // The folds still work afterwards: expansion lands at the right offsets.
    assert(t.toggle());
    assert(t.lines == ["r0", "r1", "r2", "r3", "  full 3", "r4", "  full 4", "tail"], format("%s", t.lines));
}

// The rendered markdown marks survive the stdout pipe into the transcript.
unittest
{
    import std.algorithm : canFind;
    import std.array : join;
    import nano.markdown : render;
    Transcript t;
    t.feed(cast(const(ubyte)[]) (render("```\nls -la /tmp\n```", 40) ~ "\n"));
    assert(t.lines.canFind!(l => l.canFind(verbatimMark)), t.lines.join("|"));
    foreach (l; t.render(40)) assert(!l.canFind("\uFFFD"), l);
}

// Fold texts live in the store, not in the transcript: a file by default,
// and in memory within a byte budget without one (the oldest are lost).
unittest
{
    FoldStore disk;
    if (disk.backedByFile)
    {
        auto a = disk.put("alpha"), b = disk.put("beta é");
        string s;
        assert(disk.get(b, s) && s == "beta é");
        assert(disk.get(a, s) && s == "alpha");
    }
    Transcript t;
    t.store.memoryOnly = true;
    t.store.budget = 20;
    t.batch = 10;
    foreach (i; 0 .. 4)
        t.feed((format("r%s\n", i) ~ foldMark("", 1, format("r%s\n  0123456\n", i))).representation);
    // Each text is 13 bytes: only the latest fits the budget.
    assert(t.toggle());
    assert(t.lines == ["r0", "r1", "r2", "r3", "  0123456"], format("%s", t.lines));
    assert(t.toggle(), "all that can expand is expanded: collapse");
    assert(t.lines == ["r0", "r1", "r2", "r3"]);
}

// Verbose expands the existing folds (the latest `verboseCap`) and every
// new one; leaving it collapses them.
unittest
{
    Transcript t;
    t.verboseCap = 2;
    foreach (i; 0 .. 3)
        t.feed((format("r%s\n", i) ~ foldMark("", 1, format("r%s\n  full\n", i))).representation);
    assert(t.setVerbose(true));
    assert(t.lines == ["r0", "r1", "  full", "r2", "  full"], format("%s", t.lines));
    t.feed(("r3\n" ~ foldMark("", 1, "r3\n  full\n")).representation);
    assert(t.lines[$ - 2 .. $] == ["r3", "  full"]);
    assert(!t.setVerbose(true));
    assert(t.setVerbose(false));
    assert(t.lines == ["r0", "r1", "r2", "r3"]);
}

// Refold marks (the frame side of ui.rs::trailing_thinking_merges_interleaved_reasoning_fragments).
unittest
{
    import std.conv : to;
    // Reasoning streamed after the answer started rewrites the reply's one
    // thinking block in place; the answer lines below it stay contiguous.
    Transcript t;
    t.feed(("∴ Thought for 1.0s · 6 chars\n" ~ foldMark("think-1", 1, "∴ Thought for 1.0s · 6 chars\n    first\n")).representation);
    t.feed("AB".representation);
    t.feed(refoldMark("think-1", "∴ Thought for 2.0s · 12 chars\n", "∴ Thought for 2.0s · 12 chars\n    first second\n").representation);
    t.feed("C\n".representation);
    assert(t.lines == ["∴ Thought for 2.0s · 12 chars", "ABC"], t.lines.to!string);
    assert(t.toggle());
    assert(t.lines == ["∴ Thought for 2.0s · 12 chars", "    first second", "ABC"], t.lines.to!string);
    // Refolding while expanded redraws the expanded form; collapsing again
    // shows the latest summary.
    t.feed(refoldMark("think-1", "∴ Thought for 3.0s\n", "∴ Thought for 3.0s\n    x\n    y\n").representation);
    assert(t.lines == ["∴ Thought for 3.0s", "    x", "    y", "ABC"], t.lines.to!string);
    assert(t.toggle());
    assert(t.lines == ["∴ Thought for 3.0s", "ABC"], t.lines.to!string);
    // An unknown id changes nothing.
    t.feed(refoldMark("nope", "z\n", "z\n").representation);
    assert(t.lines == ["∴ Thought for 3.0s", "ABC"]);
}

unittest
{
    import std.conv : to;
    // A refold whose fold was pruned by the line cap re-adds it at the end.
    Transcript t;
    t.cap = 10;
    t.feed(("∴ Thought\n" ~ foldMark("think-1", 1, "∴ Thought\n    a\n")).representation);
    foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
    t.feed(refoldMark("think-1", "∴ Thought more\n", "∴ Thought more\n    a b\n").representation);
    assert(t.lines[$ - 1] == "∴ Thought more", t.lines.to!string);
    assert(t.toggle());
    assert(t.lines[$ - 2 .. $] == ["∴ Thought more", "    a b"], t.lines.to!string);
    // clear() forgets pruned ids: a later refold for one changes nothing.
    t.feed(("∴ T2\n" ~ foldMark("think-2", 1, "∴ T2\n    b\n")).representation);
    foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
    t.clear();
    t.feed(refoldMark("think-2", "∴ T2 more\n", "∴ T2 more\n").representation);
    assert(t.lines.length == 0, t.lines.to!string);
}

unittest
{
    import std.conv : to;
    // A pruned refold arriving mid-line waits for the line to end.
    Transcript t;
    t.cap = 10;
    t.feed(("∴ Thought\n" ~ foldMark("think-1", 1, "∴ Thought\n    a\n")).representation);
    foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
    t.feed("AB".representation);
    t.feed(refoldMark("think-1", "∴ Thought more\n", "∴ Thought more\n    a b\n").representation);
    t.feed(refoldMark("think-1", "∴ Thought most\n", "∴ Thought most\n    a b c\n").representation);
    t.feed("C\n".representation);
    assert(t.render(80)[$ - 2 .. $] == ["ABC", "∴ Thought most"]);
    assert(t.toggle());
    assert(t.lines[$ - 2 .. $] == ["∴ Thought most", "    a b c"], t.lines.to!string);
}

unittest
{
    import std.conv : to;
    // A fold mark for the line that releases a deferred refold folds that
    // line, not the deferred one, and the two folds do not overlap.
    Transcript t;
    t.cap = 10;
    t.feed(("∴ Thought\n" ~ foldMark("think-1", 1, "∴ Thought\n    a\n")).representation);
    foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
    t.feed("AB".representation);
    t.feed(refoldMark("think-1", "∴ Thought more\n", "∴ Thought more\n    a b\n").representation);
    t.feed(("C\n" ~ foldMark("tool-1", 1, "ABC\n    out\n")).representation);
    assert(t.lines[$ - 2 .. $] == ["ABC", "∴ Thought more"], t.lines.to!string);
    auto tool = t.folds[$ - 2], think = t.folds[$ - 1];
    assert(tool.id == "tool-1" && t.lines[tool.start] == "ABC", t.folds.to!string);
    assert(think.id == "think-1" && think.start == tool.start + tool.length, t.folds.to!string);
    // Text after the line also lands after the deferred fold.
    t.feed("D\n".representation);
    assert(t.lines[$ - 2 .. $] == ["∴ Thought more", "D"], t.lines.to!string);
}

unittest
{
    import std.conv : to;
    // The same with the line and its fold mark in separate feeds and a
    // redraw between them: the redraw shows the deferred fold but does not
    // commit it ahead of the fold mark.
    Transcript t;
    t.cap = 10;
    t.feed(("∴ Thought\n" ~ foldMark("think-1", 1, "∴ Thought\n    a\n")).representation);
    foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
    t.feed("AB".representation);
    t.feed(refoldMark("think-1", "∴ Thought more\n", "∴ Thought more\n    a b\n").representation);
    t.feed("C\n".representation);
    auto shown = t.render(80);
    assert(shown[$ - 2 .. $] == ["ABC", "∴ Thought more"], shown.to!string);
    t.feed(foldMark("tool-1", 1, "ABC\n    out\n").representation);
    assert(t.lines[$ - 2 .. $] == ["ABC", "∴ Thought more"], t.lines.to!string);
    auto tool = t.folds[$ - 2], think = t.folds[$ - 1];
    assert(tool.id == "tool-1" && t.lines[tool.start] == "ABC", t.folds.to!string);
    assert(think.id == "think-1" && think.start == tool.start + tool.length, t.folds.to!string);
    assert(t.render(80)[$ - 2 .. $] == ["ABC", "∴ Thought more"]);
}

unittest
{
    import std.algorithm : canFind;
    import std.conv : to;
    // Raw model text (no markdown, e.g. NO_COLOR) cannot forge marks, even
    // split across chunks: control bytes become visible replacements.
    Transcript t;
    t.feed(("x\n" ~ foldMark("tool-1", 1, "x\n    real\n")).representation);
    auto forged = refoldMark("tool-1", "forged\n", "forged\n");
    foreach (part; [forged[0 .. 3], forged[3 .. $]]) t.feed(rawModelText(part).representation);
    t.feed("\n".representation);
    assert(t.lines[0] == "x" && !t.lines.canFind("forged"), t.lines.to!string);
    assert(rawModelText("a\tb\nc\x1b[2J\x07\r") == "a\tb\nc\uFFFD[2J\uFFFD");
}

unittest
{
    import std.conv : to;
    // A refold of a fold whose text is already in the store (settled):
    // the new expanded text replaces the stored one, collapsed and expanded,
    // and nothing of it stays in the transcript once settled again.
    foreach (memoryOnly; [false, true])
    {
        Transcript t;
        t.store.memoryOnly = memoryOnly;
        t.feed(("∴ T1\n" ~ foldMark("think-1", 1, "∴ T1\n    old\n") ~ "tail\n").representation);
        t.settle();
        assert(t.folds[0].stored && t.folds[0].fresh is null);
        // Collapsed: the summary is redrawn, the new text is stored on settle.
        t.feed(refoldMark("think-1", "∴ T2\n", "∴ T2\n    new\n").representation);
        assert(t.lines == ["∴ T2", "tail"], t.lines.to!string);
        t.settle();
        assert(t.folds[0].stored && t.folds[0].fresh is null);
        assert(t.toggle());
        assert(t.lines == ["∴ T2", "    new", "tail"], t.lines.to!string);
        // Expanded: the expanded text is redrawn and the collapsed stash updated.
        t.feed(refoldMark("think-1", "∴ T3\n", "∴ T3\n    newer\n    more\n").representation);
        assert(t.lines == ["∴ T3", "    newer", "    more", "tail"], t.lines.to!string);
        t.settle();
        assert(t.folds[0].stored && t.folds[0].fresh is null);
        assert(t.toggle());
        assert(t.lines == ["∴ T3", "tail"], t.lines.to!string);
        assert(t.toggle());
        assert(t.lines == ["∴ T3", "    newer", "    more", "tail"], t.lines.to!string);
        // The held total matches a recount after the refolds.
        size_t want;
        foreach (l; t.lines) want += t.lineCost(l);
        foreach (f; t.folds) foreach (c; f.collapsed) want += t.lineCost(c);
        assert(t.heldBytes == want);
    }
    {
        // A pruned stored fold re-added by a refold is stored on settle.
        Transcript t;
        t.cap = 10;
        t.feed(("∴ T\n" ~ foldMark("think-1", 1, "∴ T\n    a\n")).representation);
        t.settle();
        foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
        t.feed(refoldMark("think-1", "∴ T more\n", "∴ T more\n    a b\n").representation);
        t.settle();
        assert(t.folds[$ - 1].stored && t.folds[$ - 1].fresh is null);
        assert(t.toggle());
        assert(t.lines[$ - 2 .. $] == ["∴ T more", "    a b"], t.lines.to!string);
    }
}

unittest
{
    import std.conv : to;
    // Pruned-id bookkeeping is bounded.
    Transcript t;
    t.cap = 10;
    foreach (i; 0 .. 400)
        t.feed(("x\n" ~ foldMark("id-" ~ i.to!string, 1, "x\n    y\n")).representation);
    assert(t.prunedOrder.length <= t.maxPruned && t.prunedIds.length == t.prunedOrder.length);
}

// Repeated tall-editor shrinks with output between them: the second freeze
// must keep its logical prefix, so an unchanged render clears nothing.
unittest
{
    import std.algorithm : canFind;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    auto d = ["d0", "d1", "d2", "d3", "d4", "d5"];
    string[] t = ["t0", "t1"];
    r.render(t ~ d ~ ["status"], 20, 4, t.length);
    r.render(t ~ d[0 .. 2] ~ ["status"], 20, 4, t.length);
    t ~= "t2";
    r.render(t ~ d[0 .. 2] ~ ["status"], 20, 4, t.length);
    r.render(t ~ d ~ ["status"], 20, 4, t.length);
    r.render(t ~ d[0 .. 2] ~ ["status"], 20, 4, t.length);
    screen = null;
    r.render(t ~ d[0 .. 2] ~ ["status"], 20, 4, t.length);
    assert(!screen.canFind("\x1b[2J") && !screen.canFind("\x1b[3J"), screen);
    screen = null;
    t ~= "t3";
    r.render(t ~ d[0 .. 2] ~ ["status"], 20, 4, t.length);
    assert(!screen.canFind("\x1b[3J"), screen);
    assert(screen.canFind("t3"), screen);
}

// A soft-wrapped draft row at the top of the screen goes blank on a shrink:
// the row above keeps its terminal wrap flag, so a hard transcript line that
// later fills that row must redraw rather than join the old draft on copy.
unittest
{
    import std.algorithm : canFind;
    enum M = softWrapMark;
    string screen;
    auto r = new FrameRenderer((string s) { screen ~= s; });
    auto t = ["t0", "t1"];
    // top == 4: the continuation "c" is the top screen row.
    r.render(t ~ ["a", "b", M ~ "c", "e", "f", "status"], 20, 4, t.length);
    screen = null;
    r.render(t ~ ["a", "status"], 20, 4, t.length);
    assert(!screen.canFind("\x1b[3J"), screen);
    screen = null;
    r.render(t ~ ["new", "a", "status"], 20, 4, t.length + 1);
    assert(screen.canFind("\x1b[3J"), screen);
}

// Pruning past the cap drops a fold it cuts through whole, so no expanded
// remnant outlives its metadata; Ctrl-O skips unreadable folds without
// spending batch slots on them.
unittest
{
    import std.algorithm : canFind;
    Transcript t;
    t.cap = 10;
    t.setVerbose(true);
    t.feed(("r\n" ~ foldMark("c", 1, "r\n  a\n  b\n  c\n  d\n")).representation);
    foreach (i; 0 .. 7) t.feed(format("x%s\n", i).representation);
    // 12 lines > cap: the cut (at 3) runs through the fold (0 .. 5).
    assert(!t.lines.canFind("  d") && !t.lines.canFind("  c"), format("%s", t.lines));
    assert(t.folds.length == 0);
    assert(t.lines[0] == "x0", format("%s", t.lines));

    Transcript u;
    u.batch = 1;
    foreach (i; 0 .. 3)
        u.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1, format("r%s\n  full %s\n", i, i))).representation);
    u.settle();
    u.folds[2].lost = true;
    u.folds[1].lost = true;
    assert(u.toggle());
    assert(u.lines.canFind("  full 0"), format("%s", u.lines));
}

// The line cap does not bound expansion: Ctrl-O and verbose insert whole
// fold texts into `lines` without a completed line ever checking it, so an
// idle transcript could grow without bound. The byte cap collapses the
// oldest expanded folds once it is exceeded; their texts stay in the store,
// so a later Ctrl-O reads them back (issue #248 review).
unittest
{
    import std.algorithm : canFind;
    import std.array : replicate;
    Transcript t;
    t.byteCap = 1_024;
    t.store.memoryOnly = true;
    foreach (i; 0 .. 4)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1,
            format("r%s\n%s\n", i, "x".replicate(400)))).representation);
    t.settle();
    // Ctrl-O expands the newest batch first; the byte cap then collapses the
    // oldest ones, keeping the transcript under it.
    assert(t.toggle());
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
    assert(t.lines.canFind("x".replicate(400)), "the newest fold stays expanded");
    assert(!t.folds[0].expanded && !t.folds[1].expanded,
        "the oldest folds collapse first");
    // Nothing is lost: the sweep had reached the top, so the next press
    // collapses, and the one after re-expands the newest from the store.
    t.batch = 20;
    assert(t.toggle() && !t.folds[0].expanded, "the sweep collapses at the top");
    assert(t.toggle() && t.lines.canFind("x".replicate(400)),
        "and re-expands from the store on the next sweep");
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
    // Verbose expansion is bounded the same way.
    Transcript v;
    v.byteCap = 1_024;
    v.store.memoryOnly = true;
    foreach (i; 0 .. 4)
        v.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1,
            format("r%s\n%s\n", i, "y".replicate(400)))).representation);
    v.settle();
    assert(v.setVerbose(true));
    assert(v.bytesHeld() <= v.byteCap, format!"%s held"(v.bytesHeld()));
    // And a fold streaming in already expanded is bounded as it completes.
    Transcript w;
    w.byteCap = 1_024;
    w.store.memoryOnly = true;
    w.setVerbose(true);
    foreach (i; 0 .. 4)
        w.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1,
            format("r%s\n%s\n", i, "z".replicate(400)))).representation);
    // No trailing line: the cap is enforced as each automatic expansion
    // lands, not only when the next line ends (issue #248 review).
    assert(w.bytesHeld() <= w.byteCap, format!"%s held"(w.bytesHeld()));
    w.feed("tail\n".representation);
    assert(w.bytesHeld() <= w.byteCap, format!"%s held"(w.bytesHeld()));
}

// The byte cap must not trap fold navigation: when a batch's expansions push
// the transcript over budget, the cap collapses the oldest of them - and
// those folds must not be re-expanded by the next press, or the sweep would
// spin on the same folds and collapse-all would never come (issue #248
// review). The sweep's progress is the lowest fold it reached, so the press
// after the cap has collapsed the survivors finds nothing new and collapses,
// then the cycle restarts - it never spins.
unittest
{
    import std.algorithm : startsWith;
    import std.array : replicate;
    Transcript t;
    t.byteCap = 1_024;
    t.store.memoryOnly = true;
    t.batch = 4; // one press selects every fold; the cap keeps the newest two
    foreach (i; 0 .. 4)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1,
            format("r%s\n%s\n", i, "x".replicate(400)))).representation);
    t.settle();
    size_t expanded() { size_t n; foreach (l; t.lines) n += l.startsWith("x".replicate(400)); return n; }
    // The cap holds the newest two of the four 400-byte bodies expanded.
    assert(t.toggle() && expanded == 2, format!"%s expanded"(expanded));
    assert(t.lines[$ - 1] == "x".replicate(400), "the newest fold stays expanded");
    // The sweep reached the top (every fold was selected), so the next press
    // collapses the survivors instead of re-expanding the same folds.
    assert(t.toggle() && expanded == 0, "collapse-all is reached");
    // And the cycle restarts from the bottom rather than wedging.
    assert(t.toggle() && expanded == 2, "the cycle restarts");
    assert(t.toggle() && expanded == 0, "and collapses again");
}

// An unfinished OSC must not grow `pending` without bound; text after its
// terminator still lands.
unittest
{
    Transcript t;
    t.oscCap = 64;
    t.feed(cast(const(ubyte)[]) "\x1b]0;");
    foreach (_; 0 .. 1_000) t.feed(cast(const(ubyte)[]) "xxxxxxxxxxxxxxxx");
    assert(t.pending.length <= t.oscCap);
    t.feed(cast(const(ubyte)[]) "yy\x07after\n");
    assert(t.lines == ["after"], format!"%s"(t.lines));
    t.feed(cast(const(ubyte)[]) "\x1b]0;");
    foreach (_; 0 .. 100) t.feed(cast(const(ubyte)[]) "xxxxxxxxxxxxxxxx");
    t.feed(cast(const(ubyte)[]) "\x1b\\next\n");
    assert(t.lines == ["after", "next"], format!"%s"(t.lines));
}

// An ST split across reads (ESC last in one, `\\` first in the next) ends a
// discarded OSC and a fold mark alike; nothing after it is swallowed.
unittest
{
    // Discarded (over `oscCap`), split right after entering the discard.
    Transcript t;
    t.oscCap = 8;
    t.feed(cast(const(ubyte)[]) "\x1b]0;xxxxxxxxxxxx\x1b");
    t.feed(cast(const(ubyte)[]) "\\a\n");
    assert(t.lines == ["a"], format!"%s"(t.lines));
    // Split while already discarding.
    t.feed(cast(const(ubyte)[]) "\x1b]0;xxxxxxxxxxxx");
    t.feed(cast(const(ubyte)[]) "yyyy\x1b");
    t.feed(cast(const(ubyte)[]) "\\b\n");
    assert(t.lines == ["a", "b"], format!"%s"(t.lines));
    // A fold mark ended by a split ST still registers its fold.
    auto mark = foldMark("id", 1, "b\n    out\n");
    mark = mark[0 .. $ - 1] ~ "\x1b";
    t.feed(cast(const(ubyte)[]) mark);
    t.feed(cast(const(ubyte)[]) "\\c\n");
    assert(t.lines == ["a", "b", "c"], format!"%s"(t.lines));
    assert(t.toggle());
    assert(t.lines == ["a", "b", "    out", "c"], format!"%s"(t.lines));
}

// A fold mark far past `oscCap` (a large result), fed in the frame's
// 8 KiB reads, still registers its fold; one past `foldOscCap` is dropped
// without swallowing what follows it.
unittest
{
    import std.array : replicate;
    import std.algorithm : min;
    Transcript t;
    auto big = "r\n" ~ ("    " ~ "y".replicate(70) ~ "\n").replicate(500);
    auto stream = "r\n" ~ foldMark("tool-1", 1, big) ~ "after\n";
    for (size_t at = 0; at < stream.length; at += 8192)
        t.feed(cast(const(ubyte)[]) stream[at .. min(at + 8192, stream.length)]);
    assert(t.lines == ["r", "after"], format!"%s"(t.lines));
    assert(!t.foldOscBuf.length && !t.inFoldOsc);
    assert(t.toggle());
    assert(t.lines.length == 502, format!"%s"(t.lines.length));
    Transcript u;
    u.foldOscCap = 1024;
    for (size_t at = 0; at < stream.length; at += 8192)
        u.feed(cast(const(ubyte)[]) stream[at .. min(at + 8192, stream.length)]);
    assert(u.lines == ["r", "after"], format!"%s"(u.lines));
    assert(!u.foldOscBuf.length && !u.toggle());
}

// `bytesHeld` is a running total, not a walk: it must match a from-scratch
// recount after every mutation that moves bytes in or out (endLine's line
// and its drop past the line cap, swapIn's expand and collapse, collapseAll,
// clear), or the O(1) cap check drifts from what the transcript holds.
unittest
{
    import std.array : replicate;
    // The from-scratch recount `heldBytes` stands in for.
    size_t recount(ref Transcript t)
    {
        size_t n = t.cur.length;
        foreach (l; t.lines) n += Transcript.lineCost(l);
        foreach (ref f; t.folds)
            if (f.expanded)
                foreach (c; f.collapsed) n += Transcript.lineCost(c);
        return n;
    }

    Transcript t;
    t.store.memoryOnly = true;
    t.cap = 6; // small, so endLine's drop path runs
    assert(t.bytesHeld() == recount(t));
    foreach (i; 0 .. 4)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1,
            format("r%s\n%s\n", i, "x".replicate(40)))).representation);
    t.settle();
    assert(t.bytesHeld() == recount(t), "after streaming folds in");
    assert(t.toggle(), "expand a batch");
    assert(t.bytesHeld() == recount(t), "after expand");
    // The second press expands the rest; whether it leaves any expanded
    // depends on the byte cap, so collapse whatever is still open.
    t.toggle();
    assert(t.bytesHeld() == recount(t), "after expanding the rest");
    t.collapseAll();
    assert(t.bytesHeld() == recount(t), "after collapseAll");
    // Long plain lines push the oldest out past the line cap.
    foreach (i; 0 .. 20) t.feed((format("line%s\n", i)).representation);
    assert(t.bytesHeld() == recount(t), "after the line-cap drop");
    // The unfinished line is counted too, mid-feed and once it ends.
    t.feed("unfinished".representation);
    assert(t.bytesHeld() == recount(t), "the unfinished line is counted");
    t.feed("\n".representation);
    assert(t.bytesHeld() == recount(t), "and stays counted once finished");
    t.clear();
    assert(t.bytesHeld() == 0 && t.bytesHeld() == recount(t), "after clear");
}

// A discarded expanded fold's collapsed stash leaves the transcript with it:
// both were counted in `heldBytes`, so pruning only the displayed lines
// overcounts forever and eventually collapses valid expansions even when the
// transcript fits the budget (issue #248 review).
unittest
{
    import std.array : replicate;
    size_t recount(ref Transcript t)
    {
        size_t n = t.cur.length;
        foreach (l; t.lines) n += Transcript.lineCost(l);
        foreach (ref f; t.folds)
            if (f.expanded)
                foreach (c; f.collapsed) n += Transcript.lineCost(c);
        return n;
    }

    Transcript t;
    t.store.memoryOnly = true;
    t.cap = 4; // the line-cap drop runs while a fold is expanded
    t.feed(("r0\n" ~ foldMark("c0", 1, "r0\n" ~ "x".replicate(40) ~ "\n")).representation);
    t.settle();
    assert(t.toggle(), "the fold expands");
    assert(t.bytesHeld() == recount(t));
    foreach (i; 0 .. 6) t.feed((format("f%s\n", i)).representation);
    assert(t.folds.length == 0, "the expanded fold is pruned whole");
    assert(t.bytesHeld() == recount(t),
        "its collapsed stash leaves the accounting too");
}

// The byte cap bounds ordinary output too: with no fold left to collapse,
// the oldest lines go, and an unfinished line is truncated to its tail - the
// live end (issue #248 review).
unittest
{
    import std.array : replicate;
    Transcript t;
    t.byteCap = 1_024;
    t.store.memoryOnly = true;
    // One 2 KiB completed line, no folds anywhere.
    t.feed(("a".replicate(2_048) ~ "\n").representation);
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
    assert(t.lines.length == 0, "the over-cap line is dropped");
    // An unfinished line over the cap keeps its tail.
    t.feed("b".replicate(2_048).representation);
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
    assert(t.cur.length == t.byteCap, format!"%s"(t.cur.length));
    // And a mix: the newest lines stay.
    Transcript u;
    u.byteCap = 1_024;
    u.store.memoryOnly = true;
    foreach (i; 0 .. 8)
        u.feed((format("l%s:", i) ~ "y".replicate(200) ~ "\n").representation);
    assert(u.bytesHeld() <= u.byteCap, format!"%s held"(u.bytesHeld()));
    assert(u.lines[$ - 1][0 .. 3] == "l7:", "the newest line stays");
    // A cut that would run through a collapsed fold drops it whole, with its
    // metadata, so no remnant is left that can't be expanded.
    Transcript m;
    m.byteCap = 1_024;
    m.store.memoryOnly = true;
    // A collapsed fold, then plain output that overflows the cap past it.
    m.feed(("r0\n" ~ foldMark("c0", 1, "r0\n" ~ "z".replicate(60) ~ "\n")).representation);
    foreach (i; 0 .. 8)
        m.feed((format("p%s:", i) ~ "y".replicate(200) ~ "\n").representation);
    assert(m.bytesHeld() <= m.byteCap, format!"%s held"(m.bytesHeld()));
    // The fold is either whole or gone - never a partial remnant.
    foreach (ref f; m.folds)
        assert(f.start + f.length <= m.lines.length, "fold stays within the lines");
}

// Once a fold's expanded text alone exceeds the byte cap, a Ctrl-O press
// expands it and the cap immediately collapses it again. The press still
// reports the change, and the next press finds nothing new to expand and
// collapses (a no-op here), so repeated presses keep cycling expand ->
// collapse instead of spinning on the fold the cap keeps undoing (issue #248
// review).
unittest
{
    import std.array : replicate;
    import std.algorithm : canFind;
    import std.conv : to;
    Transcript t;
    t.byteCap = 1_024;
    t.store.memoryOnly = true;
    t.batch = 20; // one press reaches every fold
    // One fold whose expanded text (~2 KiB) exceeds the cap on its own.
    t.feed(("r0\n" ~ foldMark("c0", 1,
        "r0\n" ~ "x".replicate(2_000) ~ "\n")).representation);
    t.settle();
    // The press expands the fold and the cap collapses it straight back.
    assert(t.toggle(), "the press expands (then the cap undoes it)");
    assert(!t.folds[0].expanded, "the over-cap fold is collapsed again");
    // Repeated presses never wedge: they alternate expand -> collapse, and
    // the fold stays collapsed under the cap throughout. The loop ends on an
    // expand, so one more press collapses and restarts the sweep from the
    // bottom.
    foreach (press; 0 .. 4)
    {
        t.toggle();
        assert(!t.folds[0].expanded, "press " ~ press.to!string ~ " leaves it collapsed");
    }
    assert(!t.toggle(), "the sweep collapses and restarts");
    // And the text is not lost: with a larger cap the fold expands again.
    t.byteCap = 1 << 20;
    assert(t.toggle(), "with headroom the fold expands once more");
    assert(t.lines.canFind("x".replicate(2_000)));
}

// Truncating the unfinished line never cuts a UTF-8 character in half, and
// the kept tail is a fresh copy, not a slice pinning the oversized block
// (issue #248 review).
unittest
{
    import std.array : replicate;
    import std.utf : validate;
    Transcript t;
    t.byteCap = 1_024;
    t.store.memoryOnly = true;
    // "€" is 3 bytes; 1_025 of them put the cut mid-character.
    auto big = "€".replicate(1_025);
    t.feed(big.representation);
    validate(t.cur);
    assert(t.cur.length <= t.byteCap);
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
    assert(t.cur.length + 2 >= t.byteCap, "at most a partial character is lost");
}

// Dropping folds moves the Ctrl-O sweep floor with them, so the next press
// carries on from the same fold instead of re-expanding passed ones.
unittest
{
    Transcript t;
    t.store.memoryOnly = true;
    foreach (i; 0 .. 4)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1, "x\n")).representation);
    assert(t.folds.length == 4);
    t.sweepFloor = 2;
    // Lines above fold 1 go: folds 0 is dropped, the floor follows.
    t.pruneFolds(t.folds[1].start);
    assert(t.folds.length == 3);
    assert(t.sweepFloor == 1, format!"%s"(t.sweepFloor));
    t.sweepFloor = size_t.max;
    t.pruneFolds(t.folds[1].start);
    assert(t.sweepFloor == size_t.max);
}

// A line split across reads is charged once: 600 bytes then a newline
// keeps the row under a 1 KiB cap, exactly as one read would (issue #248
// review). An incomplete OSC still leaves the count exact and capped.
unittest
{
    import std.array : replicate;
    Transcript split, whole;
    split.byteCap = whole.byteCap = 1_024;
    split.feed("a".replicate(600).representation);
    split.feed("\n".representation);
    whole.feed(("a".replicate(600) ~ "\n").representation);
    assert(split.lines == whole.lines && split.lines.length == 1);
    assert(split.bytesHeld() == whole.bytesHeld());

    Transcript o;
    o.byteCap = 1_024;
    o.feed(("b".replicate(2_000) ~ "\x1b]9;unterminated").representation);
    assert(o.cur.length <= o.byteCap);
    assert(o.bytesHeld() <= o.byteCap, format!"%s held"(o.bytesHeld()));
}

// Row storage counts: many tiny rows are charged their slots, so they
// can't exceed the cap on text size alone (issue #248 review).
unittest
{
    Transcript t;
    t.byteCap = 1_024;
    t.cap = size_t.max;
    foreach (i; 0 .. 1_000) t.feed("x\n".representation);
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
    assert(t.lines.length * (1 + string.sizeof) <= t.byteCap);
}

// Byte-cap eviction of ordinary lines prunes down to a low-water mark, so
// once full, the transcript is not copied again on every new line: many
// lines pass before the next prune (issue #248 review).
unittest
{
    import std.array : replicate;
    Transcript t;
    t.byteCap = 64 * 1_024;
    t.store.memoryOnly = true;
    immutable row = "y".replicate(1_000) ~ "\n";
    size_t prunes, last = size_t.max;
    foreach (i; 0 .. 1_000)
    {
        t.feed(row.representation);
        assert(t.bytesHeld() <= t.byteCap);
        // A prune shows up as the line count going down.
        if (last != size_t.max && t.lines.length < last) prunes++;
        last = t.lines.length;
    }
    assert(prunes > 0 && prunes < 100, format!"%s prunes"(prunes));
}

// Ctrl-O keeps the batch it just expanded: older expansions are collapsed
// for the byte cap first, so every batch is shown on some press (issue #248
// review: folds 0/1 were collapsed at once and never seen).
unittest
{
    import std.array : replicate;
    Transcript t;
    t.byteCap = 1_024;
    t.store.memoryOnly = true;
    t.batch = 2;
    foreach (i; 0 .. 4)
        t.feed((format("r%s\n", i) ~ foldMark(format("c%s", i), 1,
            format("r%s\n%s\n", i, "x".replicate(400)))).representation);
    t.settle();
    assert(t.toggle() && t.folds[2].expanded && t.folds[3].expanded);
    assert(t.toggle());
    assert(t.folds[0].expanded && t.folds[1].expanded, "the requested batch shows");
    assert(!t.folds[2].expanded && !t.folds[3].expanded, "older expansions go first");
    assert(t.bytesHeld() <= t.byteCap, format!"%s held"(t.bytesHeld()));
}

// In verbose, a pruned fold re-added by a refold arrives expanded, at once
// or after a deferred line ends, within the byte cap (issue #248 review).
unittest
{
    import std.conv : to;
    foreach (deferredLine; [false, true])
    {
        Transcript t;
        t.cap = 10;
        t.store.memoryOnly = true;
        t.setVerbose(true); // no folds yet: false, but the mode is on
        t.feed(("∴ Thought\n" ~ foldMark("think-1", 1, "∴ Thought\n    a\n")).representation);
        foreach (i; 0 .. 12) t.feed((i.to!string ~ "\n").representation);
        if (deferredLine) t.feed("mid".representation);
        t.feed(refoldMark("think-1", "∴ Thought more\n", "∴ Thought more\n    a b\n").representation);
        // A deferred re-add lands when the next text follows the line end.
        if (deferredLine) t.feed("\nz".representation);
        assert(t.folds.length && t.folds[$ - 1].id == "think-1" && t.folds[$ - 1].expanded, t.lines.to!string);
        immutable at = t.folds[$ - 1].start;
        assert(t.lines[at .. at + 2] == ["∴ Thought more", "    a b"], t.lines.to!string);
        assert(t.bytesHeld() <= t.byteCap);
        t.settle();
        assert(t.collapseAll() && t.lines[t.folds[$ - 1].start] == "∴ Thought more", t.lines.to!string);
        assert(t.folds[$ - 1].length == 1);
    }
}

// Steady-state scrollback memory amplification (issue #310):
// - sanitize() and wrapAnsi() share the original backing string when lines fit
//   and need no sanitization, so Transcript.cache does not duplicate line text.
unittest
{
    import core.memory : GC;
    import std.array : replicate;

    // 1. Zero-copy sharing on clean fitting lines.
    string clean = "\x1b[32mhello world\x1b[0m";
    assert(sanitize(clean) is clean, "clean SGR line must not be copied");
    auto wrapped = wrapAnsi(clean, 80);
    assert(wrapped.length == 1 && wrapped[0] is clean, "fitting clean line must share backing string");

    // 2. Render-cache + FrameRenderer steady-state allocation stays lean.
    Transcript t;
    t.byteCap = 512 << 10; // 512 KiB transcript cap (small enough for the module's 1 s test budget)
    string row = "x".replicate(70) ~ "\n";
    foreach (_; 0 .. 10_000) t.feed(row.representation); // ~710 KiB fed -> capped at <= 512 KiB
    assert(t.bytesHeld() <= t.byteCap);

    auto beforeRender = GC.stats.allocatedInCurrentThread;
    auto rendered = t.render(80);
    auto renderAlloc = GC.stats.allocatedInCurrentThread - beforeRender;
    // All cached rows share their backing string with t.lines (no duplicate text).
    assert(t.cache.length == t.lines.length);
    foreach (i; 0 .. t.lines.length)
        assert(t.cache[i].length == 1 && t.cache[i][0] is t.lines[i]);
    // `t.render(80)` only allocates slice headers (cache + out_), not copies of
    // the ~512 KiB of line text: verify per-thread allocation stays under that.
    assert(renderAlloc < t.byteCap, format("expected < %s bytes for render, got %s bytes", t.byteCap, renderAlloc));

    auto r = new FrameRenderer((string s) {});
    // Render with a 30-row editor (exceeding height=24 so part of it scrolls off),
    // then shrink to 1 row to exercise the frozen scrollback path.
    string[] bigEditor;
    foreach (i; 0 .. 30) bigEditor ~= format("e%s", i);
    r.render(rendered ~ bigEditor, 80, 24, rendered.length);
    auto beforeShrink = GC.stats.allocatedInCurrentThread;
    r.render(rendered ~ ["e0"], 80, 24, rendered.length);
    auto shrinkAlloc = GC.stats.allocatedInCurrentThread - beforeShrink;
    assert(r.frozen > 0 && r.frozenText.length == rendered.length);
    // Repeated renders over the large frozen region stay cheap: comparing the
    // frozen slices allocates nothing proportional to the scrollback text.
    auto beforeRepeat = GC.stats.allocatedInCurrentThread;
    foreach (_; 0 .. 3) r.render(rendered ~ ["e0"], 80, 24, rendered.length);
    auto repeatAlloc = GC.stats.allocatedInCurrentThread - beforeRepeat;
    assert(repeatAlloc < 3 * t.byteCap, format("repeat renders allocated %s bytes", repeatAlloc));
    // Differential shrink copies only slice headers, never the text.
    assert(shrinkAlloc < t.byteCap, format("expected < %s bytes for shrink, got %s bytes", t.byteCap, shrinkAlloc));
}

unittest
{
    // Issue #624: after an editor shrink freezes history, drawn indices
    // and logical indices differ; logicalIndex maps them exactly, so a
    // click on one of two identical caret labels hits the right one.
    import std.format : format;
    auto r = new FrameRenderer((string s) {});
    string[] t = ["▸ x", "a", "▸ x"];
    string[] big;
    foreach (i; 0 .. 30) big ~= format("e%s", i);
    r.render(t ~ big, 80, 10, t.length);
    r.render(t ~ ["e0"], 80, 10, t.length);
    assert(r.frozen > 0);
    foreach (i; 0 .. r.frozen) assert(r.logicalIndex(i).isNone);
    r.render(t ~ ["▸ x", "e0"], 80, 10, t.length + 1);
    foreach (i; r.frozen .. r.prev.length)
        if (r.drawnRow(i) == "▸ x")
            assert(r.logicalIndex(i).unwrap("not frozen") == 3);
}
