/// What the sub-agent pool does with a child's messages, how each way of
/// ending one leaves it, how often a result is delivered and what stays
/// bounded (issue #654), beyond what `subagent_test` and `subagent_bg_test`
/// cover. The children wait in their model call until they are aborted, and
/// the test puts messages in the channel in their name, so nothing here
/// depends on thread timing.
module nano.subagent_behaviour_test;
@safe:

version (unittest):

import core.time : Duration, msecs, seconds;
import std.algorithm : canFind, count;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import nano.agent;
import nano.claude_hooks : HookManager, HookOutcome = Outcome;
import nano.clock : FakeClock, monoNow, since, sleepFor, wallNow;
import nano.control : Cancelled, cancelRequested, cancelledToolResult;
import nano.llm;
import nano.option : Option, some, unwrap;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.secretmask : KnownSecret;
import nano.session : SessionLog;
import nano.subagent;
import nano.tools : ToolRegistry;

private:

// ---- how the tests reach the agent's sub-agent state ----

ref SubSlot slot(Agent a, size_t i) { return a.subPool.slots[i]; }
size_t slotCount(Agent a) { return a.subPool.slots.length; }
void post(Agent a, SubMsg m) { a.subPool.up.put(m); }
string waitFor(Agent a, string args) { return a.waitSubagents(parseJSON(args)); }
string cancelAt(Agent a, size_t i, string reason) { return a.cancelSubagent(i, reason); }

// ---- scripted children ----

/// Waits in its model call until it is aborted or the turn is cancelled.
final class Hanging : MockClient
{
    this() { super([]); }
    override LLMResponse chat(const ref ChatRequest req, StreamSink sink)
    {
        auto start = monoNow;
        while (!cancelRequested)
        {
            if (monoNow - start > 5.seconds) assert(0, "never stopped");
            sleepFor(1.msecs);
        }
        throw new Cancelled;
    }
}

enum childKey = "Kq7vZ2mPx9LwRtChild";

final class Scripts : SubClientFactory
{
    ChildBudget budget(string spec) const { return ChildBudget.init; }
    LLMClient make(string spec, out string keyName, out string key) const
    {
        LLMClient reports(string text)
        {
            return new MockClient([LLMResponse("", "", [ToolCall.fromRaw("o", "report_outcome",
                JSONValue(["status": "completed", "summary": text]).toString)])]);
        }
        switch (spec)
        {
            case "mock/hang": return new Hanging;
            case "mock/quick": return reports("quick report");
            case "mock/leak":
                keyName = "provider:child";
                key = childKey;
                return reports("the key is " ~ childKey);
            default: assert(0, "no script for " ~ spec);
        }
    }
}

ToolCall child(string id, string model, bool background)
{
    return ToolCall.fromRaw(id, "agent", JSONValue(["task": JSONValue("task of " ~ id), "model": JSONValue(model),
        "background": JSONValue(background)]).toString);
}

ToolCall bg(string id, string model = "mock/hang") { return child(id, model, true); }
ToolCall blocking(string id, string model = "mock/hang") { return child(id, model, false); }

/// Records the progress reports, and the rows of the last one.
final class Rows : NullEvents
{
    size_t reports;
    string[] last;
    override void subagents(const(SubProgress)[] all)
    {
        reports++;
        last = null;
        foreach (ref p; all) last ~= p.handle ~ (p.done ? " done" : "");
    }
}

/// Records the ids of the calls the hooks see; can fail to run.
final class Recorder : HookManager
{
    string[] ids;
    bool broken;
    this() { super(null, null); }
    override HookOutcome runPreToolUse(string tool, JSONValue args, string id)
    {
        if (broken) throw new Exception("the hook cannot start");
        ids ~= id;
        return HookOutcome.init;
    }
}

final class Fixture
{
    Agent agent;
    Rows rows;
    string dir;

    this(size_t cap = 4, LLMResponse[] script = null, ToolRegistry reg = new ToolRegistry)
    {
        reg.register(ToolDefinition("grep", "search", parseJSON(`{"type":"object"}`)), (JSONValue a) => "found it");
        agent = new Agent(new MockClient(script), reg, Policy.init, "sys");
        agent.subagentClients = new immutable Scripts;
        agent.subagentMaxConcurrency = cap;
        rows = new Rows;
    }

    /// Start a reply's `agent` calls, as the turn loop does.
    void launch(ToolCall[] calls...)
    {
        auto r = LLMResponse("", "", calls.dup);
        agent.resetSubagents(rows);
        agent.launchSubagents(r, 0);
    }

    void persist(string name)
    {
        dir = buildPath(tempDir, "nano-subagent-behaviour-" ~ name ~ "-" ~ monoNow.ticks.to!string);
        agent.log = some(new SessionLog(dir, "mock/m", "/w"));
    }

    void cleanup()
    {
        agent.stopSubagents();
        agent.control.startTurn();
        if (dir.length && dir.exists) rmdirRecurse(dir);
    }

    string control(string tool, string args) { return agent.runSubControl(tool, parseJSON(args)); }

    string[] states()
    {
        string[] s;
        size_t forgotten;
        foreach (ref i; agent.subagentSnapshot(forgotten)) s ~= i.id ~ " " ~ i.state;
        return s;
    }

    /// Sub-agent `seq` sends a message, and another each time one is handled,
    /// `step` apart, until `until`. Counts the handled ones in `handled`.
    void chatter(size_t seq, Duration step, bool delegate() @safe until)
    {
        handled = 0;
        agent.onSubagentsChanged = () {
            handled++;
            if (until()) return;
            sleepFor(step); // fake time
            post(agent, progressOf(seq));
        };
        post(agent, progressOf(seq));
    }
    size_t handled;
}

SubMsg progressOf(size_t seq, long input = 0)
{
    SubMsg m;
    m.slot = seq;
    m.kind = SubKind.progress;
    m.spent.inputTokens = input;
    return m;
}

SubMsg toolOf(size_t seq, string name, string args)
{
    SubMsg m;
    m.slot = seq;
    m.kind = SubKind.tool;
    m.name = name;
    m.args = args;
    return m;
}

// ---- starting ----

// Handles and forwarded call ids are numbered for the life of the agent,
// not of a session; a concurrency of 0 counts as 1; slots start in order.
unittest
{
    auto f = new Fixture(0);
    scope (exit) f.cleanup();
    auto hooks = new Recorder;
    f.agent.hooks = some!HookManager(hooks);
    f.launch(bg("b1"), bg("b2"));
    assert(f.states == ["sub-1 running", "sub-2 queued"], f.states.to!string);
    hooks.ids = null;
    foreach (_; 0 .. 2) post(f.agent, toolOf(1, "grep", `{"pattern":"x"}`));
    f.agent.pollSubagents();
    assert(hooks.ids == ["b1.1", "b1.2"], hooks.ids.to!string);
    f.agent.leaveSessionSubagents();
    assert(!f.states.length, "the next session doesn't list them");
    f.agent.subagentMaxConcurrency = 2;
    f.launch(bg("c1"), bg("c2"), bg("c3"));
    assert(f.states == ["sub-3 running", "sub-4 running", "sub-5 queued"], f.states.to!string);
    hooks.ids = null;
    post(f.agent, toolOf(3, "grep", `{"pattern":"x"}`));
    f.agent.pollSubagents();
    assert(hooks.ids == ["c1.3"], hooks.ids.to!string);
}

// A queued sub-agent is not started once the turn is cancelled, although a
// slot is free.
unittest
{
    auto f = new Fixture(1);
    scope (exit) f.cleanup();
    f.launch(bg("b1"), bg("b2"));
    f.agent.control.cancel();
    while (!slot(f.agent, 0).finished) { f.agent.pollSubagents(); sleepFor(1.msecs); }
    auto s = slot(f.agent, 1);
    assert(s.finished && !s.started && !s.delivered);
    assert(s.result.report == "(cancelled before the sub-agent started)" && s.result.truncatedReason == "cancelled"
        && s.result.cancelled && s.result.truncated);
}

// ---- a child's messages ----

// A forwarded call is refused, first match wins: the turn is cancelled, the
// child is aborted, the tool isn't forwardable. Every reply, a refusal too,
// carries the secrets the parent knows now.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"));
    f.agent.secretMask.known ~= KnownSecret("LATE_KEY", "learned-after-launch");
    ToolReply ask(string name)
    {
        // First in the channel: the child sends nothing before it is stopped.
        ToolReply r;
        assert(slot(f.agent, 0).down.tryTake(r), "no reply to " ~ name);
        assert(r.parentKnown.canFind!(k => k.value == "learned-after-launch"), "the reply to " ~ name);
        return r;
    }
    post(f.agent, toolOf(1, "grep", `{"pattern":"x"}`));
    post(f.agent, toolOf(1, "bash", `{"command":"ls"}`));
    f.agent.pollSubagents();
    auto ok = ask("grep");
    assert(!ok.isError && ok.text == "found it", ok.text);
    auto no = ask("bash");
    assert(no.isError && no.text == "bash is not available to a read-only sub-agent", no.text);
    assert(slot(f.agent, 0).recent == ["grep(pattern=x)"], "a refused call is not a recent one");

    post(f.agent, toolOf(1, "bash", `{"command":"ls"}`));
    slot(f.agent, 0).abort.abort();
    f.agent.pollSubagents();
    auto aborted = ask("bash");
    assert(aborted.isError && aborted.text == loopStoppedToolResult, aborted.text);
}

// ditto: a cancelled turn comes before an aborted child.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"));
    post(f.agent, toolOf(1, "bash", `{"command":"ls"}`));
    slot(f.agent, 0).abort.abort();
    f.agent.control.cancel();
    f.agent.pollSubagents();
    ToolReply r;
    assert(slot(f.agent, 0).down.tryTake(r) && r.isError && r.text == cancelledToolResult, r.text);
}

// A call that can't be dispatched (its hook fails to run) closes the child's
// reply channel: the child wakes and never blocks on a later reply.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"));
    auto hooks = new Recorder;
    hooks.broken = true;
    f.agent.hooks = some!HookManager(hooks);
    post(f.agent, toolOf(1, "grep", `{"pattern":"x"}`));
    f.agent.pollSubagents();
    ToolReply r;
    assert(slot(f.agent, 0).down.take(r) && r.isError && r.text == "grep failed: the hook cannot start", r.text);
    assert(!slot(f.agent, 0).down.take(r), "closed");
}

// Each child reads files on a read state of its own, kept between its reads;
// the parent's next read is on the parent's again.
unittest
{
    import nano.tools.files : ReadState, registerFiles = register;
    import std.string : representation;
    auto dir = buildPath(tempDir, "nano-subagent-behaviour-read-" ~ monoNow.ticks.to!string);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto path = buildPath(dir, "f.txt");
    write(path, "one\n");
    auto args = JSONValue(["path": path]).toString;
    auto parentState = new ReadState;
    auto reg = new ToolRegistry;
    registerFiles(reg, parentState);
    auto f = new Fixture(4, [LLMResponse("", "", [ToolCall.fromRaw("r", "read_file", args)]), LLMResponse("done")], reg);
    scope (exit) f.cleanup();
    f.launch(bg("b1"), bg("b2"));
    post(f.agent, toolOf(1, "read_file", args));
    f.agent.pollSubagents();
    auto first = slot(f.agent, 0).readState.unwrap("it read a file");
    assert(slot(f.agent, 1).readState.isNone);
    ToolReply r;
    assert(slot(f.agent, 0).down.tryTake(r) && !r.isError && r.effectivePath == path, r.text);
    post(f.agent, toolOf(2, "read_file", args));
    post(f.agent, toolOf(1, "read_file", args));
    f.agent.pollSubagents();
    assert(slot(f.agent, 0).readState.unwrap("set") is first && slot(f.agent, 1).readState.unwrap("set") !is first);
    assert(!parentState.staleRead(path, "changed\n".representation), "the parent saw none of these");
    assert(f.agent.run("read it", new NullEvents) == "done");
    assert(parentState.staleRead(path, "changed\n".representation), "the parent's own read is recorded");
}

// A repeated progress snapshot adds nothing, a later one only the difference.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"), bg("b2"));
    foreach (m; [progressOf(1, 100), progressOf(1, 100), progressOf(2, 30), progressOf(1, 150)]) post(f.agent, m);
    f.agent.pollSubagents();
    assert(f.agent.meter.sessionInputTokens == 180, f.agent.meter.sessionInputTokens.to!string);
}

// ---- ending ----

// The end of a reply stops its blocking children only. A queued background
// one takes the free slot meanwhile, and running ones keep the observer.
unittest
{
    auto f = new Fixture(2);
    scope (exit) f.cleanup();
    f.launch(bg("b1"), blocking("k1"), blocking("k2"), bg("b2"));
    assert(f.states == ["sub-1 running", "sub-2 running", "sub-3 queued", "sub-4 queued"], f.states.to!string);
    string[] ended;
    f.agent.onSubagentsChanged = () {
        foreach (i; 0 .. slotCount(f.agent))
        {
            auto s = slot(f.agent, i);
            if (s.finished) ended ~= s.id ~ ": " ~ s.result.truncatedReason ~ (s.delivered ? " (delivered)" : "");
        }
    };
    f.agent.finishSubagents();
    assert(ended == ["sub-2: stopped by the parent", "sub-3: cancelled"], ended.to!string);
    assert(f.states == ["sub-1 running", "sub-2 cancelled", "sub-3 cancelled", "sub-4 running"], f.states.to!string);
    assert(slotCount(f.agent) == 2 && !slot(f.agent, 0).abort.aborted && !slot(f.agent, 1).abort.aborted);
    auto before = f.rows.reports;
    post(f.agent, progressOf(1));
    f.agent.pollSubagents();
    assert(f.rows.reports == before + 1, "a background child still reports after the reply");
}

// The end of a cancelled reply stops all of them; every one is told before
// the first is waited for, and the background results are still to deliver.
unittest
{
    auto f = new Fixture(3);
    scope (exit) f.cleanup();
    f.launch(bg("b1"), blocking("k1"), bg("b2"), bg("b3"), blocking("k2"));
    size_t checks;
    f.agent.onSubagentsChanged = () {
        checks++;
        foreach (i; 0 .. slotCount(f.agent))
        {
            auto s = slot(f.agent, i);
            assert(s.started ? s.abort.aborted : s.finished, s.id ~ " was not told");
        }
    };
    f.agent.control.cancel();
    f.agent.finishSubagents();
    assert(checks == 3, "one report per child that ran");
    assert(!f.agent.subagentsActive && slotCount(f.agent) == 3);
    foreach (i; 0 .. 3)
    {
        auto s = slot(f.agent, i);
        assert(s.background && s.state == "cancelled" && !s.delivered);
        // The child's own reason: it may notice the cancel or the abort first.
        assert(s.result.truncatedReason == "cancelled" || (s.started && s.result.truncatedReason == "stopped by the parent"),
            s.result.truncatedReason);
    }
    assert(!slot(f.agent, 2).started);
    assert(f.agent.backgroundResultsReady);
}

// Leaving a session stops all of them, and logs each background result as
// "stopped", masked; a blocking one is not logged.
unittest
{
    auto f = new Fixture(2);
    f.persist("leave");
    scope (exit) f.cleanup();
    f.agent.secretMask.known = [KnownSecret("SUB_KEY", "before the sub-agent")];
    f.launch(bg("b1"), blocking("k1"), bg("b2"));
    size_t checks;
    f.agent.onSubagentsChanged = () {
        checks++;
        foreach (i; 0 .. slotCount(f.agent))
        {
            auto s = slot(f.agent, i);
            assert(s.started ? s.abort.aborted : s.finished, s.id ~ " was not told");
        }
    };
    f.agent.stopSubagents();
    assert(checks >= 2 && !f.agent.subagentsActive && !slotCount(f.agent));
    assert(f.states == ["sub-1 cancelled", "sub-2 cancelled", "sub-3 cancelled"], f.states.to!string);
    assert(!f.agent.backgroundResultsReady, "logged ones are not delivered again");
    import std.string : lineSplitter;
    string[] ids;
    foreach (line; readText(f.agent.log.unwrap("persisted").path).lineSplitter)
    {
        auto j = parseJSON(line);
        if (j["type"].str != "subagent") continue;
        assert(j["data"]["event"].str == "stopped");
        ids ~= j["data"]["id"].str;
        auto text = j["data"]["text"].str;
        if (ids[$ - 1] == "sub-1") assert(text.canFind("[truncated: stopped by the parent"), text);
        else assert(text.canFind("[redacted:SUB_KEY]") && !text.canFind("before the sub-agent"), text);
    }
    assert(ids == ["sub-1", "sub-3"], ids.to!string);
}

// `agent_cancel` leaves its siblings alone, is the delivery of the result,
// and keeps "cancelled" as the reason of a queued one.
unittest
{
    auto f = new Fixture(2);
    scope (exit) f.cleanup();
    f.launch(bg("b1"), bg("b2"), bg("b3"), bg("b4"));
    auto queued = f.control(cancelTool, `{"id":"sub-3","reason":"no need"}`);
    assert(queued.canFind("Background sub-agent sub-3 (task of b3) ended: cancelled:\n(cancelled before the sub-agent started)")
        && queued.canFind("[truncated: cancelled;"), queued);
    assert(f.states == ["sub-1 running", "sub-2 running", "sub-3 cancelled", "sub-4 queued"], f.states.to!string);
    assert(!slot(f.agent, 0).abort.wrapping && !slot(f.agent, 1).abort.wrapping);
    assert(slot(f.agent, 2).delivered && !f.agent.backgroundResultsReady);
    assert(f.control(cancelTool, `{"id":"sub-3","reason":"again"}`) == "sub-3 already ended (cancelled); nothing to cancel.");
    {
        auto clock = FakeClock.install(wallNow);
        auto start = monoNow;
        auto cut = f.control(cancelTool, `{"id":"sub-1","reason":"stuck"}`);
        assert(cut.canFind("[truncated: cancelled by the parent: stuck;"), cut);
        assert(since(start) >= 5.seconds && since(start) < 6.seconds);
    }
    assert(f.states == ["sub-1 cancelled", "sub-2 running", "sub-3 cancelled", "sub-4 running"], f.states.to!string);
}

// `/subagents stop all`: one grace period for all, "cancelled by the user"
// for queued ones too, and the background results still reach the model.
unittest
{
    auto f = new Fixture(2);
    scope (exit) f.cleanup();
    f.launch(bg("b1"), bg("b2"), bg("b3"));
    {
        auto clock = FakeClock.install(wallNow);
        auto start = monoNow;
        auto said = f.agent.stopSubagentsByUser("all");
        assert(said == "Stopped sub-1, sub-2, sub-3; each one's report reaches the agent as a cancelled result.", said);
        assert(since(start) >= 5.seconds && since(start) < 6.seconds, since(start).toString);
    }
    foreach (i; 0 .. 3)
    {
        auto s = slot(f.agent, i);
        assert(s.result.truncatedReason == "cancelled by the user" && s.state == "cancelled" && !s.delivered);
        assert(s.result.report == (i < 2 ? "(no report: it did not report within 5s and was cut off)"
            : "(cancelled before the sub-agent started)"), s.result.report);
    }
    string notice;
    assert(f.agent.takeBackgroundResults(notice).count("Background sub-agent") == 3);
    assert(notice == "[background sub-agents sub-1, sub-2, sub-3 finished]", notice);
}

// Siblings that never stop sending don't extend a wait, which is at most an
// hour, nor a grace period. (These calls skip the tool's own first poll, which
// serves every waiting message.)
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"), bg("b2"));
    auto clock = FakeClock.install(wallNow);
    Duration waited(string args)
    {
        auto start = monoNow;
        auto said = waitFor(f.agent, args);
        assert(said.canFind("still running: sub-1 [running]"), said);
        return since(start);
    }
    f.chatter(2, 1.seconds, () => f.handled >= 100);
    auto t = waited(`{"ids":["sub-1"],"timeout_s":7}`);
    assert(t >= 7.seconds && t < 8.seconds && f.handled < 100, t.toString);
    f.agent.onSubagentsChanged = null;
    f.agent.pollSubagents();
    f.chatter(2, 600.seconds, () => f.handled >= 100);
    t = waited(`{"ids":["sub-1"],"timeout_s":99999}`);
    assert(t >= 3600.seconds && t < 4200.seconds && f.handled < 100, t.toString);
    f.agent.onSubagentsChanged = null;
    f.agent.pollSubagents();
    f.chatter(2, 1.seconds, () => slot(f.agent, 0).abort.aborted || f.handled >= 100);
    auto start = monoNow;
    auto cut = cancelAt(f.agent, 0, "stuck");
    assert(cut.canFind("did not report within 5s and was cut off"), cut);
    assert(since(start) >= 5.seconds && since(start) < 6.seconds && f.handled < 100, since(start).toString);
}

// A cancelled turn ends a wait at once.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"));
    auto clock = FakeClock.install(wallNow);
    auto start = monoNow;
    f.agent.onSubagentsChanged = () { f.agent.control.cancel(); };
    post(f.agent, progressOf(1));
    auto said = waitFor(f.agent, `{"ids":["sub-1"],"timeout_s":60}`);
    assert(said.canFind("still running: sub-1") && since(start) < 1.seconds, said);
}

// ---- results and bounds ----

// The replacement starts before the report that shows its predecessor done.
unittest
{
    auto f = new Fixture(1);
    scope (exit) f.cleanup();
    f.launch(bg("b1", "mock/quick"), bg("b2"));
    bool seen;
    f.agent.onSubagentsChanged = () {
        if (!slot(f.agent, 0).finished) return;
        seen = true;
        assert(slot(f.agent, 1).started, "no replacement yet");
        assert(f.rows.last == ["sub-1 done", "sub-2"], f.rows.last.to!string);
    };
    while (!f.agent.backgroundResultsReady) sleepFor(1.msecs);
    f.agent.onSubagentsChanged = null;
    assert(seen);
}

// A result is delivered once, whichever way comes first. Afterwards its
// report, recent calls and read state are released.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1", "mock/quick"), bg("b2", "mock/quick"));
    post(f.agent, toolOf(2, "grep", `{"pattern":"x"}`));
    auto first = f.control(waitTool, `{"ids":["sub-1"],"timeout_s":30}`);
    assert(first.canFind("Background sub-agent sub-1 (task of b1) finished:\nquick report"), first);
    auto again = f.control(waitTool, `{"ids":["sub-1"],"timeout_s":30}`);
    assert(again.canFind("sub-1: its result was already delivered. sub-1 [done, delivered]")
        && !again.canFind("quick report"), again);
    while (f.agent.subagentsActive) { f.agent.pollSubagents(); sleepFor(1.msecs); }
    string notice;
    auto text = f.agent.takeBackgroundResults(notice);
    assert(text.canFind("sub-2") && !text.canFind("sub-1") && notice == "[background sub-agent sub-2 finished]", text);
    assert(f.agent.takeBackgroundResults(notice) is null && !f.agent.backgroundResultsReady);
    foreach (i; 0 .. 2)
    {
        auto s = slot(f.agent, i);
        assert(s.delivered && s.result.report is null && s.recent is null && s.readState.isNone);
    }
}

// What a child masked with its own key is counted where its result is
// delivered: in the reminder's text and in `agent_wait`'s result.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1", "mock/leak"));
    while (!f.agent.backgroundResultsReady) sleepFor(1.msecs);
    string notice;
    auto text = f.agent.takeBackgroundResults(notice);
    assert(!text.canFind(childKey) && text.canFind("1 value redacted"), text);

    auto g = new Fixture(4, [LLMResponse("", "", [bg("b1", "mock/leak")]),
        LLMResponse("", "", [ToolCall.fromRaw("w", waitTool, `{"ids":["sub-1"],"timeout_s":30}`)]), LLMResponse("done")]);
    scope (exit) g.cleanup();
    // Not ready before the wait: a finished one would come as a reminder.
    g.agent.subagentMaxConcurrency = 1;
    assert(g.agent.run("go", new NullEvents) == "done");
    string all;
    foreach (ref m; g.agent.messages) all ~= m.content ~ "\n";
    assert(!all.canFind(childKey) && all.count("1 value redacted") == 1, all);
}

// Bounds: 3 recent calls per child; 200 entries of history, the older ones
// counted, in launch order.
unittest
{
    auto f = new Fixture(1);
    scope (exit) f.cleanup();
    ToolCall[] calls = [bg("b1")];
    foreach (i; 0 .. 205) calls ~= blocking(format("k%s", i));
    f.launch(calls);
    foreach (i; 0 .. 5) post(f.agent, toolOf(1, "grep", format(`{"pattern":"p%s"}`, i)));
    f.agent.pollSubagents();
    assert(slot(f.agent, 0).recent == ["grep(pattern=p2)", "grep(pattern=p3)", "grep(pattern=p4)"]);
    f.agent.finishSubagents();
    size_t forgotten;
    auto all = f.agent.subagentSnapshot(forgotten);
    assert(forgotten == 5 && all.length == 201, format("%s %s", forgotten, all.length));
    assert(all[0].id == "sub-1" && all[1].id == "sub-7" && all[$ - 1].id == "sub-206");
}

// The snapshot handles no message, and the channel outlives a reply: what a
// background child sent on it earlier still arrives.
unittest
{
    auto f = new Fixture;
    scope (exit) f.cleanup();
    f.launch(bg("b1"));
    post(f.agent, progressOf(1, 40));
    f.agent.finishSubagents();
    f.launch(bg("b2"));
    size_t forgotten;
    f.agent.subagentSnapshot(forgotten);
    assert(f.agent.meter.sessionInputTokens == 0, "the snapshot handled a message");
    f.agent.pollSubagents();
    assert(f.agent.meter.sessionInputTokens == 40);
}
