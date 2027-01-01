/// The frame renderer's terminal side (ui.rs frame mode): fd 1 and 2 point
/// at a pipe whose bytes become the transcript, the line editor draws
/// through `draw`/`commit`, and every change re-renders the frame (the
/// transcript, the editor rows, then the status line) on the saved tty.
module nano.frameui;

@safe:

import std.string : representation;
import nano.clock : monoNow, wallNow;
import std.datetime.date : TimeOfDay;

/// The local wall time of day for the prompt stamp (`nano.clock`, so tests fake it).
private TimeOfDay wallTime()
{
    auto t = wallNow;
    return TimeOfDay(t.hour, t.minute, t.second);
}

import nano.option : NotNull;
import nano.frame;
import nano.lineedit : reportKeys, writeFd, ttyOut, terminalWidth, terminalHeight;
import nano.option : Option, ifSome, unwrap, none, some;
import nano.safeio : Shared, closeFd, dup2Fd, dupFd, lineBufferStdout, pipeFds, pollFds, readFd_ = readFd, setNonBlocking, stdErr, stdOut, Chan, Isolated, spawnDaemon;
import std.sumtype : SumType, match;

/// The status line at a width ("" for none). A plain function: the frame
/// thread calls it, so it may only read `shared` state.
alias StatusFn = string function(size_t width) @safe;

// Requests to the frame thread. The ones that change the transcript or the
// terminal wait for `done`, so output the caller writes afterwards can't
// overtake them.
private struct Draw { immutable(string)[] rows; }
private struct Commit { string line; Chan!bool done; }
private struct Redraw {}
private struct Clear { Chan!bool done; }
private struct Suspend { Chan!bool done; }
private struct Resume { Chan!bool done; }
private struct Close { Chan!(immutable(string)[]) lines; }
private struct Busy { bool on; }
private struct WorkPause { bool paused; }
private struct Toggle {}
private struct Verbose { bool on; }
private struct Browse { bool on; ulong seq; }
private struct BrowseMove { bool up; ulong seq; }
private struct BrowseToggle { ulong seq; }
private struct BrowseText { Chan!string text; }
private struct BrowseClick { size_t row; }

/// Browse mode as the key-reader thread sees it, without waiting on the
/// frame thread (which may sit in a write to a stalled terminal): the
/// reader numbers each browse request (`sent`) and predicts its outcome;
/// the frame thread publishes the outcome of the last one it served
/// (`seen`). Until the frame catches up, the prediction stands.
private struct BrowseCell
{
    ulong sent, seen;
    bool predicted, actual;

    /// Browse mode is on, as far as the reader can know right now.
    bool on() const pure nothrow @nogc { return seen == sent ? actual : predicted; }
}

unittest
{
    BrowseCell c;
    assert(!c.on);
    c.sent = 1; c.predicted = true;
    assert(c.on, "a pending enter is predicted on");
    c.seen = 1; c.actual = false;
    assert(!c.on, "the frame's answer wins once it served the request");
}
private struct Hold { bool on; Chan!bool done; }
private struct Status { string bytes; }
private alias Request = SumType!(Draw, Commit, Redraw, Clear, Suspend, Resume, Close, Busy, WorkPause, Toggle, Verbose, Hold, Status,
    Browse, BrowseMove, BrowseToggle, BrowseText, BrowseClick);

/// The frame renderer, as seen from other threads: a sendable handle to the
/// thread that owns the transcript and the renderer (an actor). Copies
/// refer to the same frame; `FrameUi.init` is "no frame".
struct FrameUi
{
    private Chan!Request requests;
    private int tty = -1, writeEnd = -1, wake = -1;
    private Shared!BrowseCell browseCell;

    /// Whether this is a running frame.
    bool opCast(B : bool)() pure const { return !!requests; }

    /// Takes over the terminal: fd 1 and 2 now feed the transcript. Returns
    /// `FrameUi.init` if it can't.
    static FrameUi install(StatusFn status)
    {
        stdOut.flush();
        stdErr.flush();
        int[2] p, w;
        if (pipeFds(p) != 0) return FrameUi.init;
        if (pipeFds(w) != 0) { closeFd(p[0]); closeFd(p[1]); return FrameUi.init; }
        immutable tty = dupFd(1);
        auto f = new FrameState(new FrameRenderer((string s) { writeFd(tty, s); }));
        f.status = status;
        f.tty = tty;
        f.readFd = p[0];
        f.wakeFd = w[0];
        setNonBlocking(f.readFd);
        setNonBlocking(f.wakeFd);
        dup2Fd(p[1], 1);
        dup2Fd(p[1], 2);
        // Emergency notes to the tty and bounded writes to the new fd 2
        // must never block behind the frame writer (issue #499).
        import nano.safeio : prepareBoundedWrites;
        prepareBoundedWrites(tty);
        prepareBoundedWrites(2);
        ttyOut = f.tty;
        // Line-buffered: a pipe would otherwise hold whole blocks back.
        lineBufferStdout();
        writeFd(f.tty, "\x1b[?25l");
        f.render();
        auto ui = FrameUi(Chan!Request.make, f.tty, p[1], w[1], Shared!BrowseCell.make);
        f.browseCell = ui.browseCell;
        // Isolated: `f` was built just above, and only the frame thread keeps it.
        spawnDaemon(&frameThread, Isolated!FrameState.assumeIsolated(f), ui.requests);
        return ui;
    }

    private void send(Request r)
    {
        requests.put(r);
        writeFd(wake, "w");
    }

    private void sendWait(Request delegate(Chan!bool) @safe make)
    {
        auto done = Chan!bool.make;
        send(make(done));
        bool ok;
        done.take(ok);
    }

    /// Gives the terminal back (fd 1 and 2 to the tty) and returns the
    /// transcript's lines.
    string[] uninstall()
    {
        stdOut.flush();
        stdErr.flush();
        auto reply = Chan!(immutable(string)[]).make;
        send(Request(Close(reply)));
        immutable(string)[] lines;
        reply.take(lines);
        dup2Fd(tty, 1);
        dup2Fd(tty, 2);
        ttyOut = 1;
        closeFd(writeEnd);
        closeFd(wake);
        closeFd(tty);
        writeFd(1, "\x1b[?25h\r\n");
        return lines.dup;
    }

    /// Gives fd 1 and 2 back to the tty, restores the terminal settings and
    /// shows the cursor, without waiting on the frame thread: for a forced
    /// exit while a turn is stuck, followed by `quickExitProcess`.
    ///
    /// It never touches stdio: a thread blocked writing to the full capture
    /// pipe holds its stream lock even after `dup2`, so any flush here (or
    /// the flush `exit(3)` does) could hang the exit.
    void releaseForExit()
    {
        import nano.lineedit : leaveKeyMode;
        dup2Fd(tty, 1);
        dup2Fd(tty, 2);
        ttyOut = 1;
        // The reset goes to the saved tty, which has a non-blocking shadow;
        // fd 1 has none, so a write there could block (issue #499).
        leaveKeyMode(0, tty);
        // Mouse reporting too: a frame stalled in browse mode never serves
        // the request that would turn it off.
        writeFd(tty, mouseOffSeq ~ "\x1b[?25h\x1b[?2004l\r\n");
    }

    /// Writes `line` straight to the saved terminal, bypassing the capture
    /// pipe, so an emergency notice (the forced-exit path) cannot block on a
    /// frame thread that stopped draining it. Best effort.
    void emergencyNote(string line)
    {
        import nano.safeio : writeBoundedFd, forcedExitWriteWaitMs;
        // Bounded even before forced exit: the key reader that writes this
        // must stay free to read the next Ctrl-C (issue #499).
        writeBoundedFd(tty, "\r\n" ~ line ~ "\r\n", forcedExitWriteWaitMs);
    }

    /// Hands the real terminal to a child (a pager) until `resume`.
    void suspend()
    {
        stdOut.flush();
        stdErr.flush();
        sendWait((Chan!bool d) => Request(Suspend(d)));
        dup2Fd(tty, 1);
        dup2Fd(tty, 2);
        reportKeys(false, tty);
        writeFd(tty, "\x1b[?25h");
    }

    void resume()
    {
        stdOut.flush();
        stdErr.flush();
        dup2Fd(writeEnd, 1);
        dup2Fd(writeEnd, 2);
        reportKeys(true, tty);
        writeFd(tty, "\x1b[?25l");
        sendWait((Chan!bool d) => Request(Resume(d)));
    }

    /// The editor's rows (null hides them).
    void draw(const string[] rows) { send(Request(Draw(rows.idup))); }

    /// A line the editor leaves behind (a submitted prompt, a picker answer).
    void commit(string line)
    {
        stdOut.flush();
        sendWait((Chan!bool d) => Request(Commit(line, d)));
    }

    /// A turn starts (`true`: the prompt shows a spinner and the working
    /// time) or ends (back to `›` and the ready hint).
    void busy(bool on) { send(Request(Busy(on))); }

    /// Stops (or restarts) the working clock while a picker waits for the
    /// user; the spinner stays.
    void pauseWork(bool paused) { send(Request(WorkPause(paused))); }

    /// Re-renders (the status changed).
    void redraw() { send(Request(Redraw())); }

    /// Ctrl-O: expands the next batch of folds (`foldMark`) going up from
    /// the bottom, or collapses them all once every one is expanded.
    void toggleExpand() { send(Request(Toggle())); }

    /// Browse mode (issue #155): enters it on the latest expandable item
    /// (`on`) or leaves it.
    void browse(bool on) { send(Request(Browse(on, nextBrowseSeq(some(on))))); }

    /// Browse mode: moves the selection to the previous (`up`) or next item.
    void browseMove(bool up) { send(Request(BrowseMove(up, nextBrowseSeq(Option!bool(none))))); }

    /// Browse mode: expands or collapses the selected item.
    void browseToggle() { send(Request(BrowseToggle(nextBrowseSeq(Option!bool(none))))); }

    /// Browse mode: a left click on 1-based screen row `row` (issue #624);
    /// on an item's caret it selects that item and expands or collapses it.
    void browseClick(size_t row) { send(Request(BrowseClick(row))); }

    /// Numbers the next browse request and records its predicted outcome
    /// (`on`, or unchanged when absent).
    private ulong nextBrowseSeq(Option!bool on)
    {
        return browseCell.update!ulong((ref BrowseCell c) {
            if (c.seen == c.sent) c.predicted = c.actual;
            c.sent++;
            on.ifSome((bool v) { c.predicted = v; });
            return c.sent;
        });
    }

    /// Browse mode: the selected item's full text (for a pager); empty when
    /// nothing is selected.
    string browseText()
    {
        auto reply = Chan!string.make;
        send(Request(BrowseText(reply)));
        string text;
        reply.take(text);
        return text;
    }

    /// Whether browse mode is still on: pruning the selected item ends it
    /// without a key, so the editor asks after each browse key to keep its
    /// key routing in step. Never waits on the frame thread (a stalled
    /// terminal must not block Ctrl-C or Esc Esc on the key reader): it
    /// answers from what the frame last published, or the predicted
    /// outcome of browse requests the frame has not served yet.
    bool browsing() { return browseCell.get.on; }

    /// The saved terminal fd (fd 1 is the capture pipe while installed).
    int terminalFd() const pure nothrow @nogc { return tty; }

    /// Verbose on: expands the existing folds and every new one; off
    /// collapses them.
    void setVerbose(bool on) { send(Request(Verbose(on))); }
    /// Holds (`true`) or releases (`false`) rendering: while held, output
    /// still collects in the transcript but nothing reaches the terminal;
    /// the release reads what is waiting and renders it in one frame. A
    /// bulk write (the resume replay) then appears at once instead of
    /// visibly scrolling past frame by frame.
    void hold(bool on)
    {
        stdOut.flush();
        stdErr.flush();
        sendWait((Chan!bool d) => Request(Hold(on, d)));
    }

    /// Writes a terminal status report (`nano.progstatus`, OSC 7501) to the
    /// terminal between two renders, so it never lands inside another
    /// escape sequence. Dropped while a child (a pager) owns the terminal.
    void report(string bytes) { send(Request(Status(bytes))); }

    /// Empties the transcript (`/restart`).
    void clear()
    {
        stdOut.flush();
        sendWait((Chan!bool d) => Request(Clear(d)));
    }
}

/// Whether the editor rows carry the live prompt stamp placeholder.
private bool hasStamp(const string[] rows) pure
{
    import std.algorithm : any, canFind;
    return rows.any!(r => r.canFind(stampMark));
}

unittest
{
    assert(hasStamp([stampSlot ~ glyphMark]) && !hasStamp([glyphMark ~ " x"]));
}

/// The frame thread: owns `state`, serves `requests`, follows the pipe and
/// the terminal size until `Close`.
private void frameThread(Isolated!FrameState state, Chan!Request requests)
{
    import core.sys.posix.poll : pollfd, POLLIN;
    auto f = state.unwrap;
    bool pipeOpen = true;
    for (;;)
    {
        pollfd[2] ps = [pollfd(f.wakeFd, POLLIN, 0), pollfd(pipeOpen ? f.readFd : -1, POLLIN, 0)];
        pollFds(ps[], 50);
        if (ps[0].revents)
        {
            ubyte[64] buf;
            while (readFd_(f.wakeFd, buf[]) > 0) {}
        }
        if (serveRequests(f, requests))
        {
            closeFd(f.readFd);
            closeFd(f.wakeFd);
            return;
        }
        if (pipeOpen && ps[1].revents)
        {
            pipeOpen = f.drain();
            // A prune can end browsing: say so before a render can block.
            f.publishBrowse(f.browseSeq);
            f.render();
        }
        f.tick();
    }
}

/// Serves every request waiting in `requests`; true once `Close` arrived.
/// Editor draws, redraws and busy changes only mark the frame dirty, and
/// the batch renders once at the end: key auto-repeat sends a draw per
/// key, faster than a long transcript renders, and rendering each one
/// queued them up, so the cursor kept moving after the key was released.
/// Requests that need their render before replying (commit, hold, clear,
/// resume, close) still render in place, which also clears `dirty`.
private bool serveRequests(FrameState f, Chan!Request requests)
{
    Request r;
    while (requests.tryTake(r))
    {
        bool closed = r.match!(
            (Draw d) { f.editorRows = d.rows; f.dirty = true; return false; },
            (Commit c) {
                f.drain();
                f.editorRows = null;
                import std.array : replace;
                // A committed prompt keeps the ready glyph, not a spinner frame.
                auto line = c.line.replace(glyphMark, promptGlyph(false, 0))
                    .replace(stampSlot, promptStamp(wallTime));
                f.transcript.feed((line ~ "\n").representation);
                f.render();
                c.done.put(true);
                return false;
            },
            (Redraw _) { f.dirty = true; return false; },
            (Status st) { if (!f.paused) writeFd(f.tty, st.bytes); return false; },
            (Hold h) {
                f.drain();
                f.held = h.on;
                if (!h.on) f.render();
                h.done.put(true);
                return false;
            },
            (Toggle _) {
                f.drain();
                if (f.transcript.toggle()) f.render();
                return false;
            },
            (Browse b) {
                f.drain();
                immutable changed = f.transcript.browse(b.on);
                f.publishBrowse(b.seq);
                if (changed) f.render();
                return false;
            },
            (BrowseMove m) {
                // Held Up/Down queues a move per key: mark dirty so the
                // batch renders once, not once per move (issue #628).
                immutable changed = f.transcript.browseMove(m.up);
                f.publishBrowse(m.seq);
                if (changed) f.dirty = true;
                return false;
            },
            (BrowseToggle t) {
                f.drain();
                immutable changed = f.transcript.browseToggle();
                f.publishBrowse(t.seq);
                if (changed) f.render();
                return false;
            },
            (BrowseText b) { b.text.put(f.transcript.browseText()); return false; },
            (BrowseClick c) {
                f.drain();
                if (f.click(c.row)) f.render();
                return false;
            },
            (Verbose v) {
                f.drain();
                if (f.transcript.setVerbose(v.on)) f.render();
                return false;
            },
            (Clear c) {
                f.drain();
                f.transcript.clear();
                f.renderer.invalidate();
                f.render();
                c.done.put(true);
                return false;
            },
            (Suspend c) { f.drain(); f.mouse(false); f.paused = true; c.done.put(true); return false; },
            (Resume c) {
                f.paused = false;
                f.renderer.invalidate();
                f.render();
                c.done.put(true);
                return false;
            },
            (Busy b) {
                f.busy = b.on;
                if (b.on) f.clock = WorkClock.started(FrameState.nowMs());
                f.dirty = true;
                return false;
            },
            (WorkPause p) {
                if (p.paused) f.clock.pause(FrameState.nowMs());
                else f.clock.resume(FrameState.nowMs());
                return false;
            },
            (Close c) {
                f.drain();
                f.render();
                f.mouse(false);
                f.paused = true;
                auto lines = f.transcript.lines.idup;
                if (f.transcript.cur.length) lines ~= f.transcript.cur.idup;
                c.lines.put(lines);
                return true;
            },
        );
        if (closed) return true;
    }
    // Output a request drained may have pruned the selection.
    f.publishBrowse(f.browseSeq);
    if (f.dirty) f.render();
    return false;
}

/// Turns mouse reporting (button presses, SGR coordinates) on or off.
enum mouseOnSeq = "\x1b[?1000h\x1b[?1006h", mouseOffSeq = "\x1b[?1006l\x1b[?1000l";

/// The caret row of `lines` (carets at `carets`) that drawn row text
/// `row` stands for, given the renderer's logical index `logical` for it:
/// the row must be a caret row and its text must match, or the click hit
/// something else (an editor row, a stale frame). `size_t.max` when not.
size_t caretRowFor(const string[] lines, const size_t[] carets, string row, size_t logical) pure nothrow @nogc
{
    if (logical >= lines.length || lines[logical] != row) return size_t.max;
    foreach (c; carets)
        if (c == logical) return c;
    return size_t.max;
}

unittest
{
    // Duplicate labels: only the exact logical row counts, never the nearest match.
    assert(caretRowFor(["a", "▸ x", "b", "▸ x"], [1, 3], "▸ x", 3) == 3);
    assert(caretRowFor(["a", "▸ x", "b", "▸ x"], [1, 3], "▸ x", 1) == 1);
    assert(caretRowFor(["a", "▸ x", "b", "▸ x"], [1, 3], "▸ x", 2) == size_t.max);
    assert(caretRowFor(["a", "▸ x"], [1], "a", 0) == size_t.max);
    assert(caretRowFor(["a", "▸ x"], [1], "▸ x", 5) == size_t.max);
}

/// The frame's state, owned by the frame thread.
private final class FrameState
{
    int tty = -1, readFd = -1, wakeFd = -1;
    Transcript transcript;
    immutable(string)[] editorRows;
    NotNull!FrameRenderer renderer;
    bool paused;
    /// Rendering held for a bulk write (`FrameUi.hold`).
    bool held;
    size_t lastW, lastH;
    Debouncer debounce = Debouncer(150);

    this(FrameRenderer renderer) pure nothrow { this.renderer = renderer; }
    StatusFn status;
    /// A turn is running: the prompt shows the spinner and `clock`.
    bool busy;
    WorkClock clock;
    long lastRenderMs;
    /// A render is due at the end of the current request batch
    /// (`serveRequests`).
    bool dirty;
    /// Where browse mode is published for the key reader (`BrowseCell`),
    /// and the number of the last browse request served.
    Shared!BrowseCell browseCell;
    ulong browseSeq;

    /// Publishes browse mode after serving browse request `seq` (or after
    /// output that may have pruned the selection, with the last one).
    void publishBrowse(ulong seq)
    {
        browseSeq = seq;
        if (!browseCell) return;
        immutable on = transcript.browsing;
        browseCell.update((ref BrowseCell c) { c.seen = seq; c.actual = on; });
    }

    void render()
    {
        if (paused || held) return;
        dirty = false;
        auto w = terminalWidth(tty), h = terminalHeight(tty);
        lastW = w;
        lastH = h;
        debounce.clear();
        auto now = nowMs();
        lastRenderMs = now;
        auto lines = transcript.render(w);
        auto rows = decorate(editorRows, busy, clock.elapsed(now), w, wallTime);
        renderer.render(compose(lines, rows, status is null ? "" : status(w)), w, h, lines.length);
        // Kept only while browsing, for `click`: the next render replaces it.
        shown = transcript.browsing ? lines : null;
        mouse(transcript.browsing);
    }

    /// The transcript rows of the last render while browsing (`click`).
    string[] shown;
    /// Mouse reporting is on (`mouse`).
    bool mouseOn;

    /// Turns mouse reporting on or off (issue #624): on only in browse
    /// mode, so normal use keeps the terminal's own wheel scrolling and
    /// text selection. SGR encoding (1006) reports any row number.
    void mouse(bool on)
    {
        if (on == mouseOn || tty < 0) return;
        mouseOn = on;
        writeFd(tty, on ? mouseOnSeq : mouseOffSeq);
    }

    /// A left click on 1-based screen row `y` while browsing: toggles the
    /// item whose caret is drawn there. True when the transcript changed.
    bool click(size_t y)
    {
        if (!transcript.browsing) return false;
        auto at = renderer.drawnIndexAt(y);
        if (at.isNone) return false;
        immutable i = at.unwrap("checked above");
        auto logical = renderer.logicalIndex(i);
        if (logical.isNone) return false;
        return transcript.browseClick(caretRowFor(shown, transcript.caretRows,
            renderer.drawnRow(i), logical.unwrap("checked above")));
    }

    /// Reads what's waiting in the pipe into the transcript; false at EOF.
    bool drain()
    {
        ubyte[8192] buf;
        for (;;)
        {
            auto n = readFd_(readFd, buf[]);
            // Fold texts go to the store, out of memory, after every read so
            // a long drain holds none of them.
            if (n > 0) { transcript.feed(buf[0 .. n]); transcript.settle(); continue; }
            return n != 0;
        }
    }

    static long nowMs()
    {
        import core.time : MonoTime;
        return monoNow.ticks / (MonoTime.ticksPerSecond / 1000);
    }

    /// Watches the size; a burst of changes renders once, 150 ms after the last.
    void tick()
    {
        if (paused) return;
        auto w = terminalWidth(tty), h = terminalHeight(tty);
        if (w != lastW || h != lastH)
        {
            lastW = w;
            lastH = h;
            debounce.record(nowMs());
        }
        if (debounce.pending && debounce.ready(nowMs())) render();
        // Keep the spinner and the working time moving while a turn runs,
        // even when no output arrives.
        else if (busy && nowMs() - lastRenderMs >= spinnerIntervalMs) render();
        // An idle prompt's live stamp (`stampSlot`) moves once a second.
        else if (!busy && nowMs() - lastRenderMs >= 1000 && hasStamp(editorRows)) render();
    }
}

unittest
{
    // A held frame renders nothing; the release draws the collected output once.
    string[] outs;
    auto f = new FrameState(new FrameRenderer((string s) { outs ~= s; }));
    f.held = true;
    foreach (i; 0 .. 50)
    {
        f.transcript.feed("line\n".representation);
        f.render();
    }
    assert(outs.length == 0, "a held frame writes nothing to the terminal");
    f.held = false;
    f.render();
    assert(outs.length == 1, "the release renders once");
}

unittest
{
    // Key auto-repeat: a burst of editor draws queued while the frame thread
    // was busy renders once, with the newest rows, not once per key.
    string[] outs;
    auto f = new FrameState(new FrameRenderer((string s) { outs ~= s; }));
    auto requests = Chan!Request.make;
    foreach (i; 0 .. 100)
    {
        import std.conv : to;
        requests.put(Request(Draw(["> " ~ i.to!string])));
    }
    assert(!serveRequests(f, requests));
    assert(outs.length == 1, "a burst of draws renders once");
    assert(f.editorRows == ["> 99"], "the newest draw wins");
    assert(!f.dirty);

    // Nothing waiting: nothing rendered.
    assert(!serveRequests(f, requests));
    assert(outs.length == 1);
}

unittest // queued browse moves render once per batch, at the final selection (issue #628)
{
    import std.algorithm : canFind;
    string[] outs;
    auto f = new FrameState(new FrameRenderer((string s) { outs ~= s; }));
    import std.conv : to;
    foreach (i; 0 .. 5)
        f.transcript.feed(("● bash ls\n" ~ foldMark("c" ~ i.to!string, 1, "● bash ls\n    x\n")).representation);
    assert(f.transcript.browse(true));
    auto requests = Chan!Request.make;
    foreach (i; 0 .. 4) requests.put(Request(BrowseMove(true, i + 1)));
    assert(!serveRequests(f, requests));
    assert(outs.length == 1, "a burst of moves renders once");
    assert(!f.dirty && f.browseSeq == 4);
    // A move that changes nothing (already at the top) renders nothing.
    requests.put(Request(BrowseMove(true, 5)));
    assert(!serveRequests(f, requests));
    assert(outs.length == 1);
}

unittest // the framed path stamps the live prompt with the (fake) clock while the agent works (#481)
{
    import std.algorithm : canFind;
    import std.datetime.systime : SysTime;
    import std.datetime.date : DateTime;
    import std.datetime.timezone : LocalTime;
    import core.time : seconds;
    import nano.clock : FakeClock;
    auto clock = FakeClock.install(SysTime(DateTime(2026, 1, 2, 3, 4, 5), LocalTime()));
    string[] outs;
    auto f = new FrameState(new FrameRenderer((string s) { outs ~= s; }));
    auto requests = Chan!Request.make;
    requests.put(Request(Busy(true)));
    requests.put(Request(Draw([stampSlot ~ glyphMark ~ " x"])));
    assert(!serveRequests(f, requests));
    assert(outs.length == 1 && outs[$ - 1].canFind("03:04:05") && !outs[$ - 1].canFind(stampMark));
    // The turn runs on: the spinner tick redraws the stamp at the new time.
    clock.advance(2.seconds);
    f.tick();
    assert(outs.length == 2 && outs[$ - 1].canFind("03:04:07"), "the busy prompt's stamp follows the clock");
    // Enter commits the line with the time it was sent, not a placeholder.
    clock.advance(1.seconds);
    auto c = Commit(stampSlot ~ glyphMark ~ " x", Chan!bool.make);
    requests.put(Request(c));
    assert(!serveRequests(f, requests));
    assert(f.transcript.lines.canFind!(l => l.canFind("03:04:08")));
}

unittest // browse state never waits on the frame thread: a stalled terminal keeps the key reader live (issue #155)
{
    import std.algorithm : canFind;
    auto requests = Chan!Request.make;
    auto ui = FrameUi(requests, -1, -1, -1, Shared!BrowseCell.make);
    // The frame thread is stalled (nobody serves `requests`): the reader
    // still gets an answer, the predicted one.
    assert(!ui.browsing);
    ui.browse(true);
    assert(ui.browsing, "a pending enter reads as on");
    ui.browseMove(true);
    assert(ui.browsing, "a pending move keeps the prediction");

    // The frame serves them while its terminal write blocks: a browsing()
    // from inside the write (where a waiting query would deadlock) answers.
    bool[] duringWrite;
    auto f = new FrameState(new FrameRenderer((string s) { duringWrite ~= ui.browsing; }));
    f.browseCell = ui.browseCell;
    f.transcript.feed(("● bash ls\n" ~ foldMark("c1", 1, "● bash ls\n    x\n")).representation);
    assert(!serveRequests(f, requests));
    assert(duringWrite.length && duringWrite[$ - 1], "answered during the write");
    assert(ui.browsing && f.transcript.browsing);

    // Nothing to browse: the frame's answer replaces the prediction.
    auto empty = new FrameState(new FrameRenderer((string s) {}));
    empty.browseCell = ui.browseCell;
    ui.browse(false);
    assert(!ui.browsing);
    ui.browse(true);
    assert(ui.browsing);
    assert(!serveRequests(empty, requests));
    assert(!ui.browsing, "an enter with nothing to browse ends up off");
    // Output that prunes the selection is published without a browse key.
    ui.browse(true);
    assert(!serveRequests(f, requests));
    assert(ui.browsing && f.transcript.browsing);
    f.transcript.clear();
    assert(!serveRequests(f, requests));
    assert(!ui.browsing, "a pruned selection is published");
}
