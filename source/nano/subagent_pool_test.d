/// The sub-agent pool on its own, without an `Agent` (issue #654). A child
/// here is a thread that returns at once: the test sends every message in its
/// name, `done` included, so nothing waits on real time or thread timing.
module nano.subagent_pool_test;
@safe:

version (unittest):

import core.time : Duration, msecs, seconds;
import std.algorithm : canFind;
import std.format : format;
import nano.clock : FakeClock, monoNow, since, sleepFor, wallNow;
import nano.control : cancelledToolResult, loopStoppedToolResult;
import nano.llm : TokenUsage;
import nano.option : Option, unwrap;
import nano.safeio : Chan, Join, spawn;
import nano.secretmask : KnownSecret;
import nano.subagent;
import nano.subagent_pool;
import nano.tools.files : ReadState;

private:

/// What a child returns: 100 input tokens in all.
SubResult childResult(immutable SubSpec spec)
{
    SubResult r;
    r.report = "report of " ~ spec.task;
    r.inputTokens = 100;
    r.turns = 2;
    r.logPath = "log of " ~ spec.task;
    return r;
}

/// A pool and a host that records what the pool asks of it.
struct World
{
    SubagentPool pool;
    PoolHost host;
    bool cancelled, broken;
    /// What happened, in order.
    string[] events;
    /// The ids aborted when the first child ended.
    string[] abortedAtFirstEnd;
    ulong inputTokens;
    size_t lost;
    /// Runs on each progress report.
    void delegate() @safe onReport;
    /// The read state of each forwarded call.
    Option!ReadState[] reads;

    size_t launch(bool background)
    {
        auto seq = pool.nextSeq;
        immutable spec = SubSpec(seq, format("call%s", seq), format("task%s", seq));
        pool.add(spec.callId, spec.task, spec, background);
        return seq;
    }

    ref SubSlot slot(size_t seq) return { return pool.slots[pool.slotOf(seq)]; }

    string[] states() const
    {
        string[] s;
        size_t forgotten;
        foreach (ref i; pool.snapshot(forgotten)) s ~= i.id ~ " " ~ i.state;
        return s;
    }

    string[] aborted() const
    {
        string[] ids;
        foreach (ref s; pool.slots) if (s.abort.aborted) ids ~= s.id;
        return ids;
    }

    void send(size_t seq, SubKind kind, string name = null, long input = 0)
    {
        SubMsg m;
        m.slot = seq;
        m.kind = kind;
        m.name = name;
        m.args = `{"path":"a.txt"}`;
        m.spent.inputTokens = input;
        pool.up.put(m);
    }

    void end(size_t[] seqs...) { foreach (q; seqs) send(q, SubKind.done); }

    /// Child `talker` sends one message after another, `step` apart in fake
    /// time; each child in `ending` ends once it is aborted.
    void chatter(size_t talker, Duration step, size_t[] ending...)
    {
        auto left = ending.dup;
        auto self = &this;
        onReport = () {
            size_t[] still;
            foreach (q; left)
            {
                if (self.slot(q).abort.aborted) self.end(q);
                else still ~= q;
            }
            left = still;
            sleepFor(step);
            self.send(talker, SubKind.progress);
        };
        send(talker, SubKind.progress);
    }
}

World* world(size_t cap)
{
    auto w = new World;
    w.pool.beginReply();
    w.host = PoolHost(cap,
        () => w.cancelled,
        (immutable SubSpec spec, Chan!SubMsg up, Chan!ToolReply down, SubAbort abort) {
            w.events ~= format("start %s", spec.slot);
            return spawn(&childResult, spec);
        },
        (ref const SubMsg call, string callId, Option!ReadState reads, ref ToolReply rep) {
            if (w.broken) throw new Exception("no hook");
            w.events ~= format("%s %s", call.name, callId);
            w.reads ~= reads;
            rep.isError = false;
            rep.text = "ran";
        },
        () => [immutable KnownSecret("k", "Zq8wN3vT6yKpSecret")].idup,
        (TokenUsage added, size_t lost) { w.inputTokens += added.inputTokens; w.lost += lost; },
        (ref const SubSlot s) {
            if (!w.events.canFind!(e => e.length > 5 && e[0 .. 5] == "ended")) w.abortedAtFirstEnd = w.aborted;
            w.events ~= "ended " ~ s.id;
        },
        () { w.events ~= "report"; if (w.onReport !is null) w.onReport(); });
    return w;
}

FakeClock fakeTime() { return FakeClock.install(wallNow()); }

unittest // the cap, the start order, and a replacement that starts before the report
{
    auto w = world(2);
    foreach (_; 0 .. 4) w.launch(true);
    assert(w.pool.startQueued(w.host));
    assert(!w.pool.startQueued(w.host));
    assert(w.states == ["sub-1 running", "sub-2 running", "sub-3 queued", "sub-4 queued"]);
    w.end(2);
    w.pool.poll(w.host);
    assert(w.events == ["start 1", "start 2", "ended sub-2", "start 3", "report"]);
    assert(w.states == ["sub-1 running", "sub-2 done", "sub-3 running", "sub-4 queued"]);
}

unittest // a cap of 0 counts as 1; the numbers and the channel outlive a reply
{
    auto w = world(0);
    w.launch(true);
    w.launch(true);
    w.pool.startQueued(w.host);
    assert(w.states == ["sub-1 running", "sub-2 queued"]);
    w.pool.beginReply();
    assert(w.launch(false) == 3);
    w.end(1);
    w.pool.poll(w.host);
    assert(w.states == ["sub-1 done", "sub-2 running", "sub-3 queued"]);
    w.pool.forgetHistory();
    assert(w.pool.nextSeq == 4);
}

unittest // once cancelled, a queued child never starts
{
    auto w = world(1);
    w.launch(false);
    w.cancelled = true;
    assert(!w.pool.startQueued(w.host));
    assert(!w.events.length);
    assert(w.slot(1).state == "cancelled" && w.slot(1).result.truncatedReason == "cancelled");
    assert(w.slot(1).result.report == "(cancelled before the sub-agent started)");
}

unittest // waiting for one child serves the others
{
    auto w = world(1);
    w.launch(false);
    w.launch(false);
    w.end(1, 2);
    const i = w.pool.awaitEnd(2, w.host);
    assert(w.pool.slots[i].id == "sub-2" && w.slot(1).finished);
    assert(w.slot(2).result.report == "report of task2" && w.slot(2).logPath == "log of task2");
}

unittest // a tool call: the refusals in order, and the secrets in every reply
{
    auto w = world(1);
    w.launch(true);
    w.pool.startQueued(w.host);
    ToolReply ask(string tool)
    {
        w.send(1, SubKind.tool, tool);
        w.pool.poll(w.host);
        ToolReply r;
        assert(w.slot(1).down.tryTake(r));
        assert(r.parentKnown.length == 1);
        return r;
    }
    auto ok = ask("grep");
    assert(!ok.isError && ok.text == "ran");
    assert(w.events[$ - 1] == "grep call1.1");
    const refused = ask("bash");
    assert(refused.isError && refused.text == "bash is not available to a read-only sub-agent");
    w.slot(1).abort.abort();
    assert(ask("bash").text == loopStoppedToolResult);
    w.cancelled = true;
    assert(ask("bash").text == cancelledToolResult);
    assert(w.events[$ - 1] == "grep call1.1");
}

unittest // read_file gets its child's own read state; other tools get none
{
    auto w = world(2);
    w.launch(true);
    w.launch(true);
    w.pool.startQueued(w.host);
    foreach (q; [1, 2, 1]) w.send(q, SubKind.tool, "read_file");
    w.send(1, SubKind.tool, "grep");
    w.pool.poll(w.host);
    auto state(size_t i) { return w.reads[i].unwrap("each read_file has one"); }
    assert(w.reads.length == 4 && !w.reads[0].isNone && !w.reads[1].isNone && w.reads[3].isNone);
    assert(state(0) is state(2) && state(0) !is state(1));
}

unittest // a failed dispatch closes the child's reply channel, so it can't block
{
    auto w = world(1);
    w.launch(true);
    w.pool.startQueued(w.host);
    w.broken = true;
    w.send(1, SubKind.tool, "grep");
    w.pool.poll(w.host);
    ToolReply r;
    assert(w.slot(1).down.take(r) && r.isError && r.text == "grep failed: no hook");
    assert(!w.slot(1).down.take(r));
}

unittest // usage counts once: each snapshot's increase, then what the result adds
{
    auto w = world(1);
    w.launch(true);
    w.pool.startQueued(w.host);
    foreach (n; [30, 30, 70]) w.send(1, SubKind.progress, null, n);
    w.pool.poll(w.host);
    assert(w.inputTokens == 70);
    w.end(1);
    w.pool.poll(w.host);
    assert(w.inputTokens == 100 && w.lost == 0);
    assert(w.events[$ - 2 .. $] == ["ended sub-1", "report"]);
}

/// Three running (1 and 2 blocking, 3 background) and two queued (4
/// blocking, 5 background).
World* mixed()
{
    auto w = world(3);
    foreach (background; [false, false, true, false, true]) w.launch(background);
    w.pool.startQueued(w.host);
    assert(w.states == ["sub-1 running", "sub-2 running", "sub-3 running", "sub-4 queued", "sub-5 queued"]);
    return w;
}

unittest // the end of a reply: the blocking ones only, and a queued background one may start
{
    auto w = mixed();
    w.end(1, 2);
    w.pool.endReply(w.host);
    assert(w.abortedAtFirstEnd == ["sub-1", "sub-2"]);
    assert(w.states == ["sub-1 done", "sub-2 done", "sub-3 running", "sub-4 cancelled", "sub-5 running"]);
    assert(w.pool.slots.length == 2 && !w.aborted.length && w.pool.active);
}

unittest // the end of a cancelled reply: every one, and nothing counts as delivered
{
    auto w = mixed();
    w.cancelled = true;
    w.end(1, 2, 3);
    w.pool.endReply(w.host);
    assert(w.abortedAtFirstEnd == ["sub-1", "sub-2", "sub-3"]);
    assert(w.states == ["sub-1 done", "sub-2 done", "sub-3 done", "sub-4 cancelled", "sub-5 cancelled"]);
    assert(w.pool.slots.length == 2 && !w.pool.active && w.pool.resultsReady);
    assert(!w.slot(3).delivered && !w.slot(5).delivered);
}

unittest // leaving the session: every one, the background results handed over once
{
    auto w = mixed();
    w.end(1, 2, 3);
    string[] handed;
    w.pool.stopAll(w.host, (ref const SubSlot s) { handed ~= s.id; });
    assert(w.abortedAtFirstEnd == ["sub-1", "sub-2", "sub-3"]);
    assert(handed == ["sub-3", "sub-5"]);
    assert(w.states == ["sub-1 done", "sub-2 done", "sub-3 done", "sub-4 cancelled", "sub-5 cancelled"]);
    assert(!w.pool.slots.length && !w.pool.resultsReady);
    w.pool.forgetHistory();
    assert(!w.states.length);
}

unittest // agent_cancel: that one, in time to report; its result is delivered
{
    auto clock = fakeTime();
    auto w = mixed();
    w.end(3);
    w.pool.cancel(3, "enough", w.host);
    auto s = w.slot(3);
    assert(s.abort.wrapping && !s.abort.aborted && s.delivered);
    assert(s.state == "cancelled" && s.result.report == "report of task3");
    assert(s.result.truncatedReason == "cancelled by the parent: enough");
    assert(!w.slot(1).finished && !w.slot(1).abort.wrapping);
    // Its place went to sub-4; sub-5, still queued, keeps its own reason.
    assert(w.slot(4).started && !w.slot(5).started);
    w.pool.cancel(5, "enough", w.host);
    assert(w.slot(5).delivered && w.slot(5).result.truncatedReason == "cancelled");
}

unittest // agent_cancel cuts a child off after 5 s, however much a sibling sends
{
    auto clock = fakeTime();
    auto w = mixed();
    w.chatter(1, 100.msecs, 3);
    auto t = monoNow;
    w.pool.cancel(3, "enough", w.host);
    assert(since(t) >= 5.seconds && since(t) <= 5.seconds + 200.msecs, format("%s", since(t)));
    assert(w.slot(3).result.report == "(no report: it did not report within 5s and was cut off)");
    assert(w.slot(3).result.truncatedReason == "cancelled by the parent: enough");
    assert(w.aborted == ["sub-3"]);
}

unittest // /subagents stop all: one grace period for all, and the results still to deliver
{
    auto clock = fakeTime();
    auto w = mixed();
    string why;
    auto seqs = w.pool.stoppable("all", why);
    assert(seqs == [1, 2, 3, 4, 5] && !why.length);
    w.chatter(1, 100.msecs, 1, 2, 3);
    auto t = monoNow;
    assert(w.pool.stopByUser(seqs, "stopped", w.host) == ["sub-1", "sub-2", "sub-3", "sub-4", "sub-5"]);
    assert(since(t) >= 5.seconds && since(t) <= 5.seconds + 500.msecs, format("%s", since(t)));
    foreach (ref s; w.pool.slots)
    {
        assert(s.state == "cancelled" && s.result.truncatedReason == "cancelled by the user" && !s.delivered);
        assert(!s.started || s.abort.wrapping);
    }
    assert(w.slot(2).result.report == "(no report: it did not report within 5s and was cut off)");
    assert(w.slot(5).result.report == "(cancelled before the sub-agent started)");
    assert(w.pool.resultsReady);
}

unittest // what /subagents stop says when there is nothing to stop
{
    auto w = world(1);
    string why;
    assert(!w.pool.stoppable("all", why).length && why == "No sub-agent is running.");
    assert(!w.pool.stoppable("sub-9", why).length && why == "No sub-agent sub-9 (/subagents lists them).");
    w.launch(true);
    w.launch(false);
    assert(w.pool.stoppable("sub-1", why) == [1] && !why.length);
    w.end(1, 2);
    w.pool.awaitEnd(2, w.host);
    w.pool.endReply(w.host);
    // One is still in a slot, the other only in the history.
    foreach (id; ["sub-1", "sub-2"])
        assert(!w.pool.stoppable(id, why).length && why == id ~ " already ended (done); nothing to stop.");
}

unittest // a result is delivered once, by whichever way asks first
{
    auto w = world(2);
    w.launch(true);
    w.launch(true);
    w.pool.startQueued(w.host);
    w.end(1);
    w.pool.poll(w.host);
    assert(w.pool.resultsReady);
    string[] got;
    void deliver(ref const SubSlot s) { got ~= s.id; }
    assert(w.pool.claim(1, &deliver).canFind("report of task1"));
    assert(w.pool.claim(1, &deliver).canFind("sub-1: its result was already delivered. sub-1 [done, delivered]"));
    assert(w.pool.claim(2, &deliver).canFind("still running: sub-2 [running]"));
    assert(got == ["sub-1"] && !w.pool.resultsReady);
    w.end(2);
    w.pool.poll(w.host);
    foreach (_; 0 .. 2) w.pool.deliverFinished(&deliver);
    assert(got == ["sub-1", "sub-2"]);
    assert(w.pool.claim(2, &deliver).canFind("already delivered"));
    assert(got.length == 2);
}

unittest // a wait ends on time while a sibling keeps sending, on a cancel, and once all ended
{
    auto clock = fakeTime();
    auto w = world(3);
    foreach (_; 0 .. 3) w.launch(true);
    w.pool.startQueued(w.host);
    w.chatter(1, 100.msecs);
    auto t = monoNow;
    w.pool.awaitAll([2, 3], 2, w.host);
    assert(since(t) >= 2.seconds && since(t) <= 2.seconds + 100.msecs, format("%s", since(t)));
    assert(!w.slot(2).finished);
    // At most an hour, whatever is asked.
    w.onReport = null;
    t = monoNow;
    w.pool.awaitAll([2, 3], long.max, w.host);
    assert(since(t) >= maxWaitSecs.seconds && since(t) <= maxWaitSecs.seconds + 1.seconds);
    w.end(2, 3);
    t = monoNow;
    w.pool.awaitAll([2, 3], 60, w.host);
    assert(since(t) < 1.seconds && w.slot(2).finished && w.slot(3).finished);
    w.cancelled = true;
    w.pool.awaitAll([1], 60, w.host);
    assert(since(t) < 1.seconds && !w.slot(1).finished);
}

unittest // the bounds: recent calls, delivered slots and what they hold, the history
{
    auto w = world(1);
    w.launch(true);
    w.pool.startQueued(w.host);
    foreach (_; 0 .. recentCalls + 2) w.send(1, SubKind.tool, "read_file");
    w.pool.poll(w.host);
    assert(w.slot(1).recent.length == recentCalls && !w.slot(1).readState.isNone);
    enum total = keepDelivered + keepHistory + 5;
    foreach (n; 1 .. total + 1)
    {
        if (n > 1) w.launch(true);
        w.pool.startQueued(w.host);
        w.end(n);
        w.pool.poll(w.host);
        w.pool.deliverFinished((ref const SubSlot s) {});
        w.pool.prune();
        if (n == 1)
            assert(!w.slot(1).recent.length && w.slot(1).readState.isNone && !w.slot(1).result.report.length);
    }
    assert(w.pool.slots.length == keepDelivered);
    size_t forgotten;
    auto all = w.pool.snapshot(forgotten);
    assert(forgotten == 5 && all.length == keepDelivered + keepHistory);
    foreach (i, ref s; all) assert(s.seq == i + 6);
}

unittest // the list is in launch order, whatever order they finished in
{
    auto w = world(3);
    foreach (_; 0 .. 3) w.launch(true);
    w.pool.startQueued(w.host);
    string[] got;
    foreach (q; [3, 1])
    {
        w.end(q);
        w.pool.poll(w.host);
    }
    w.end(2);
    w.pool.stopAll(w.host, (ref const SubSlot s) { got ~= s.id; });
    assert(got == ["sub-1", "sub-2", "sub-3"]);
    assert(w.states == ["sub-1 done", "sub-2 done", "sub-3 done"]);
}

unittest // a progress row for each started child; a finished one's last row comes once
{
    auto w = world(2);
    foreach (_; 0 .. 3) w.launch(true);
    w.pool.startQueued(w.host);
    assert(w.pool.progressRows.length == 2);
    w.end(1);
    w.pool.poll(w.host);
    auto rows = w.pool.progressRows;
    assert(rows.length == 3 && rows[0].handle == "sub-1" && rows[0].done && !rows[2].done);
    rows = w.pool.progressRows;
    assert(rows.length == 2 && rows[0].handle == "sub-2");
}
