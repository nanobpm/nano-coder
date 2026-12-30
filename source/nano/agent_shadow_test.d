/// Shadow events and the randomized holdout (issue #672), driven through the
/// agent: a suppressed reminder never reaches the model and leaves a record.
module nano.agent_shadow_test;
@safe:

version (unittest):

import std.algorithm : all, any, canFind, count, filter, map;
import std.array : array;
import std.conv : to;
import std.file : exists, readText, rmdirRecurse, tempDir;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.string : splitLines;
import nano.agent;
import nano.llm;
import nano.option : some, unwrap;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.reminders : ReminderKind, planStaleAfter, repeatMaxWarnings, repeatWarnAfter, suggestMemoryAfter, suggestPlanAfter;
import nano.reminder_stats : ReminderStats;
import nano.session : SessionLog, restore;
import nano.shadow : heldOut;
import nano.tools : ToolRegistry;
import mem = nano.memory;

private:

string freshDir(string name)
{
    auto dir = buildPath(tempDir, "nano-d-shadow-" ~ name);
    if (dir.exists) rmdirRecurse(dir);
    return dir;
}

mem.Store storeIn(string dir) { return new mem.Store(buildPath(dir, "memory"), null, 0); }

LLMResponse call(string id, string name, string args) { return LLMResponse("", "", [ToolCall.fromRaw(id, name, args)]); }

enum matching = `{"path":"/nonexistent/worker.log","token":"hunter2-argument"}`;

ToolRegistry probeTools()
{
    auto reg = new ToolRegistry;
    foreach (name; ["probe", "bash", "edit_file", mem.saveTool])
        reg.register(ToolDefinition(name, "", parseJSON(`{}`)), (JSONValue a) => "hunter2-output");
    return reg;
}

mem.Entry workerFact(mem.Store s, string kind = null)
{
    return s.saveWith(mem.Scope.user, "worker logs rotate daily", null, null, kind, ["worker.log"], true);
}

/// The events of the recall log, optionally of one kind.
JSONValue[] events(mem.Store s, string kind = null)
{
    auto path = buildPath(s.root, mem.recallLog);
    if (!path.exists) return null;
    return path.readText.splitLines.map!(l => parseJSON(l)).filter!(e => kind is null || e["event"].str == kind).array;
}

Agent agentWith(MockClient mock, mem.Store store, double holdout = 0)
{
    auto agent = new Agent(mock, probeTools, Policy.init, "sys");
    agent.memory = some(store);
    agent.reminderHoldout = holdout;
    return agent;
}

bool sawReminder(MockClient mock)
{
    return mock.seen.any!(ms => ms.any!(m => m.content.canFind("<system-reminder>")));
}

/// Every shadow tag on the agent's tool results.
string[] shadowTags(Agent a)
{
    string[] r;
    foreach (ref m; a.messages) r ~= m.shadows;
    return r;
}

unittest // each reason: the event is logged once, and the model sees no note
{
    foreach (mode; [mem.RecallMode.entity, mem.RecallMode.anchor])
        foreach (reason; ["muted", "disabled", "holdout"])
        {
            auto dir = freshDir("reason");
            scope (exit) if (dir.exists) rmdirRecurse(dir);
            auto store = storeIn(dir);
            auto fact = workerFact(store);
            if (reason == "muted")
                foreach (_; 0 .. mem.recallMuteAfterFires) mem.logRecall(store, "fired", fact.id, "probe", "old");
            const before = mem.recallStats(store).get(fact.id, [0, 0]);
            auto mock = new MockClient([call("c1", "probe", matching), call("c2", "probe", matching), LLMResponse("done")]);
            auto agent = agentWith(mock, store, reason == "holdout" ? 1 : 0);
            agent.memoryRecallMode = mode;
            if (reason == "disabled") agent.reminderKinds.set(ReminderKind.memoryRecall, false);
            auto log = new SessionLog(dir, "mock/m", "/w");
            agent.log = some(log);
            agent.run("look", new NullEvents);
            auto got = events(store, "shadow");
            assert(got.length == 1, format("%s: %s", reason, got));
            assert(got[0]["id"].str == fact.id && got[0]["tool"].str == "probe" && got[0]["session"].str == log.id
                && got[0]["reason"].str == reason, got[0].toString);
            assert(!sawReminder(mock), reason);
            assert(!readText(buildPath(store.root, mem.recallLog)).canFind("hunter2"), "no arguments or output");
            // Neither fired nor used, so no mute decision moves.
            assert(mem.recallStats(store).get(fact.id, [0, 0]) == before, reason);
            assert(!events(store, "used").length);
        }
}

unittest // reminders = false suppresses memories and the other kinds alike
{
    auto dir = freshDir("all-off");
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto store = storeIn(dir);
    workerFact(store);
    auto mock = new MockClient([call("c1", "probe", matching), LLMResponse("done")]);
    auto agent = agentWith(mock, store);
    agent.remindersEnabled = false;
    agent.run("look", new NullEvents);
    assert(events(store).length == 1 && events(store)[0]["reason"].str == "disabled");
    assert(!sawReminder(mock));
}

unittest // a match by entity alone fires in entity mode and is entity_only in anchor mode
{
    foreach (mode; [mem.RecallMode.entity, mem.RecallMode.anchor])
    {
        auto dir = freshDir("entity-only");
        scope (exit) if (dir.exists) rmdirRecurse(dir);
        auto store = storeIn(dir);
        mem.SaveOptions o;
        o.entities = ["host:merlin"];
        auto fact = store.saveFact(mem.Scope.user, "the big machine needs a reboot weekly", null, null, null, null, false, o).entry;
        auto mock = new MockClient([call("c1", "bash", `{"command":"ssh merlin uptime"}`),
            call("c2", "bash", `{"command":"ssh merlin df"}`), LLMResponse("done")]);
        auto agent = agentWith(mock, store);
        agent.memoryRecallMode = mode;
        agent.run("look", new NullEvents);
        auto got = events(store);
        assert(got.length == 1 && got[0]["id"].str == fact.id, got.to!string);
        if (mode == mem.RecallMode.entity) assert(got[0]["event"].str == "fired" && sawReminder(mock));
        else assert(got[0]["event"].str == "shadow" && got[0]["reason"].str == "entity_only" && !sawReminder(mock));
    }
}

unittest // a muted memory takes no shown memory's place, and its log is bounded per input
{
    auto dir = freshDir("budget");
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto store = storeIn(dir);
    mem.SaveOptions o;
    o.distinct = true;
    foreach (i; 0 .. mem.recallNotesPerTurn * 3)
    {
        auto e = store.saveFact(mem.Scope.user, format("noisy fact number %s", i), null, null, null, ["worker.log"], true, o).entry;
        foreach (_; 0 .. mem.recallMuteAfterFires) mem.logRecall(store, "fired", e.id, "probe", "old");
    }
    auto good = store.saveFact(mem.Scope.user, "worker logs rotate daily", null, null, null, ["worker.log"], true, o).entry;
    LLMResponse[] script;
    foreach (i; 0 .. 6) script ~= call("c" ~ i.to!string, "probe", matching);
    auto mock = new MockClient(script ~ LLMResponse("done"));
    auto agent = agentWith(mock, store);
    agent.run("look", new NullEvents);
    assert(agent.messages.any!(m => m.role == Role.tool && m.content.canFind(good.id)), "the live memory is still shown");
    const n = events(store, "shadow").length;
    assert(n > 0 && n <= mem.recallNotesPerTurn, n.to!string);
}

unittest // the holdout never touches a rule
{
    auto dir = freshDir("rule");
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto store = storeIn(dir);
    auto rule = workerFact(store, "rule");
    auto mock = new MockClient([call("c1", "probe", matching), LLMResponse("done")]);
    auto agent = agentWith(mock, store, 1);
    agent.run("look", new NullEvents);
    assert(!events(store, "shadow").length && events(store, "fired").length == 1);
    assert(mock.seen[$ - 1].any!(m => m.content.canFind(rule.id)));
}

/// A run that makes the plan, memory and loop reminders eligible.
Agent loopingRun(double holdout, out MockClient mock, void delegate(Agent) @safe setup = null)
{
    LLMResponse[] script;
    foreach (i; 0 .. suggestMemoryAfter) script ~= call("d" ~ i.to!string, "probe", format(`{"n":%s}`, i));
    script ~= call("p1", "plan_add", `{"items":["Find it"]}`);
    foreach (i; 0 .. planStaleAfter) script ~= call("s" ~ i.to!string, "probe", format(`{"m":%s}`, i));
    foreach (i; 0 .. repeatWarnAfter + repeatMaxWarnings) script ~= call("r" ~ i.to!string, "probe", `{"same":1}`);
    mock = new MockClient(script ~ LLMResponse("done"));
    auto agent = new Agent(mock, probeTools, Policy.init, "sys");
    agent.reminderHoldout = holdout;
    if (setup !is null) setup(agent);
    agent.run("go", new NullEvents);
    return agent;
}

unittest // probability 0 holds back nothing; 1 holds back every kind but the safeguards
{
    MockClient mock;
    auto shown = loopingRun(0, mock);
    string[] fired;
    foreach (ref m; shown.messages) fired ~= m.reminders;
    foreach (k; ["plan_suggest", "memory_save", "plan_nudge", "loop_warning", "loop_hard_stop"])
        assert(fired.canFind(k), k ~ " not in " ~ fired.to!string);
    assert(!shadowTags(shown).length, shadowTags(shown).to!string);

    auto held = loopingRun(1, mock);
    fired = null;
    foreach (ref m; held.messages) fired ~= m.reminders;
    assert(fired == ["loop_hard_stop"], fired.to!string);
    auto tags = shadowTags(held);
    foreach (k; ["plan_suggest", "memory_save", "plan_nudge", "loop_warning"])
        assert(tags.canFind(k ~ "/holdout"), k ~ " not in " ~ tags.to!string);
    assert(!sawReminder(mock) || mock.seen[$ - 1].count!(m => m.content.canFind("<system-reminder>")) <= 1);
    // The existing stats count what fired, not the shadows.
    ReminderStats st;
    st.addSession(held.messages);
    auto kinds = st.toJson["kinds"];
    assert(kinds.toString.canFind("loop_hard_stop"), kinds.toString);
    ReminderStats plain;
    auto bare = held.messages.dup;
    foreach (ref m; bare) m.shadows = null;
    plain.addSession(bare);
    assert(st.toJson == plain.toJson, "shadows leave the stats alone");
}

unittest // a kind switched off is tagged as disabled, on the result it would have joined
{
    MockClient mock;
    auto agent = loopingRun(0, mock, (Agent a) {
        a.reminderKinds.set(ReminderKind.planSuggest, false);
        a.reminderKinds.set(ReminderKind.planNudge, false);
        a.reminderKinds.set(ReminderKind.memorySave, false);
    });
    auto tags = shadowTags(agent);
    foreach (k; ["plan_suggest", "plan_nudge", "memory_save"])
        assert(tags.count(k ~ "/disabled") == 1, tags.to!string);
    auto at = agent.messages.filter!(m => m.shadows.canFind("plan_suggest/disabled")).array;
    assert(at[0].toolName == "probe" && !at[0].content.canFind("<system-reminder>"));
}

unittest // verify_before_complete: a safeguard under holdout, a shadow when off
{
    foreach (on; [true, false])
    {
        auto done = `{"status":"completed","summary":"ok"}`;
        auto mock = new MockClient([call("e1", "edit_file", `{"path":"a"}`), call("o1", "report_outcome", done),
            call("o2", "report_outcome", done)]);
        auto agent = new Agent(mock, probeTools, Policy.init, "sys");
        agent.reminderHoldout = 1;
        agent.verifyBeforeComplete = on;
        agent.run("go", new NullEvents);
        auto first = agent.messages.filter!(m => m.toolName == "report_outcome").array[0];
        assert(first.reminders.canFind("verify_before_complete") == on, first.reminders.to!string);
        assert(first.shadows.canFind("verify_before_complete/disabled") == !on, first.shadows.to!string);
        assert(first.reminders.length + first.shadows.length == 1);
        assert(first.isError == on);
    }
}

unittest // background_hint and setuid_blocked are held back too
{
    auto reg = new ToolRegistry;
    auto hint = imported!"nano.sandbox".setuidHint("/bin/ps");
    reg.register(ToolDefinition("bash", "", parseJSON(`{}`)),
        (JSONValue a) => "bash: /bin/ps: Operation not permitted\n\nExit code: 1\n\n" ~ hint);
    auto mock = new MockClient([call("b1", "bash", `{"command":"ps; python3 -m http.server &"}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.enableProcessTool(imported!"nano.sandbox".SandboxConfig.init, false);
    agent.reminderHoldout = 1;
    agent.run("serve", new NullEvents);
    assert(shadowTags(agent) == ["setuid_blocked/holdout", "background_hint/holdout"], shadowTags(agent).to!string);
    assert(!sawReminder(mock) && !mock.seen[$ - 1].any!(m => m.content.canFind(hint)));
}

unittest // the choice is per session and id, stable within the session and across a resume
{
    auto dir = freshDir("resume");
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto store = storeIn(dir);
    auto fact = workerFact(store);
    // Memory ids are random, so pick the sessions by the arm they fall in:
    // both are exercised every time, and the few fires stay below the mute
    // threshold.
    enum perArm = 3;
    static assert(perArm * 2 < mem.recallMuteAfterFires);
    foreach (held; [false, true])
        foreach (id; sessionsWhere(perArm, (string id) => heldOut(id, fact.id, 0.5) == held))
        {
            auto log = new SessionLog(dir, "mock/m", "/w", id);
            auto sys = Message.system("sys");
            log.append(sys);
            auto first = agentWith(new MockClient([call("c1", "probe", matching), LLMResponse("done")]), store, 0.5);
            first.log = some(log);
            const before = events(store).length;
            first.run("look", new NullEvents);
            auto r = restore(log.path);
            auto second = agentWith(new MockClient([call("c2", "probe", matching), LLMResponse("done")]), store, 0.5);
            assert(second.loadRestored(r, some(new SessionLog(log.path))).length == 0);
            // Out of the recall window, so the memory is eligible once more.
            second.recallState = mem.Recall.init;
            second.run("look again", new NullEvents);
            auto got = events(store)[before .. $].filter!(e => e["event"].str != "used").array;
            assert(got.length == 2 && got.all!(e => e["session"].str == id
                && e["event"].str == (held ? "shadow" : "fired")), got.to!string);
        }
}

/// The first `n` session ids that satisfy `pred`.
string[] sessionsWhere(size_t n, scope bool delegate(string) @safe pred)
{
    string[] r;
    for (size_t i = 0; r.length < n; i++)
    {
        const id = "holdout-session-" ~ i.to!string;
        if (pred(id)) r ~= id;
    }
    return r;
}

unittest // a log recovered under a new id mid-session, and its resume, keep the session's choices
{
    import std.algorithm : endsWith;
    import std.file : remove, write;
    foreach (held; [false, true])
    {
        auto dir = freshDir("recovered");
        scope (exit) if (dir.exists) rmdirRecurse(dir);
        auto store = storeIn(dir);
        auto fact = workerFact(store);
        // A session whose recovery id, hashed as it is, would switch arms.
        const id = sessionsWhere(1, (string id) => heldOut(id, fact.id, 0.5) == held
            && heldOut(id ~ ".recovered-1", fact.id, 0.5) != held)[0];
        auto log = new SessionLog(dir, "mock/m", "/w", id);
        log.warn = (string) {};
        auto sys = Message.system("sys");
        log.append(sys);
        auto agent = agentWith(new MockClient([call("c1", "probe", matching), LLMResponse("done"),
            call("c2", "probe", matching), LLMResponse("done")]), store, 0.5);
        agent.log = some(log);
        agent.run("look", new NullEvents);
        // Something else takes the log's path: the next write recovers.
        remove(log.path);
        write(log.path, "{\"type\":\"session\",\"data\":{}}\n");
        agent.recallState = mem.Recall.init;
        agent.run("look again", new NullEvents);
        assert(log.id.endsWith(".recovered-1"), log.id);
        auto r = restore(log.path);
        auto resumed = agentWith(new MockClient([call("c3", "probe", matching), LLMResponse("done")]), store, 0.5);
        assert(resumed.loadRestored(r, some(new SessionLog(log.path))).length == 0);
        resumed.recallState = mem.Recall.init;
        resumed.run("once more", new NullEvents);
        auto got = events(store).filter!(e => e["event"].str != "used").array;
        assert(got.length == 3 && got.all!(e => e["event"].str == (held ? "shadow" : "fired")), got.to!string);
    }
}

unittest // an interrupted input keeps its shadow budget across a compacted log's resume
{
    import std.exception : assertThrown;
    foreach (mode; [mem.RecallMode.entity, mem.RecallMode.anchor])
    {
        auto dir = freshDir("resume-budget");
        scope (exit) if (dir.exists) rmdirRecurse(dir);
        auto store = storeIn(dir);
        mem.SaveOptions o;
        o.distinct = true;
        foreach (i; 0 .. mem.recallNotesPerTurn * 3)
        {
            auto e = store.saveFact(mem.Scope.user, format("noisy fact number %s", i), null, null, null, ["worker.log"], true, o).entry;
            foreach (_; 0 .. mem.recallMuteAfterFires) mem.logRecall(store, "fired", e.id, "probe", "old");
        }
        auto first = agentWith(new MockClient([call("c1", "probe", matching), LLMResponse("!error:interrupted")]), store);
        first.memoryRecallMode = mode;
        assertThrown(first.run("look", new NullEvents, true, "in-1"));
        assert(events(store, "shadow").length == mem.recallNotesPerTurn);
        // What a mid-turn compaction logs before the process dies.
        auto log = new SessionLog(dir, "mock/m", "/w");
        log.input("in-1", "look");
        log.replace(first.messages, 0, 0, "standard", null, null, &first.pending);
        auto second = agentWith(new MockClient([call("c2", "probe", matching), LLMResponse("done")]), store);
        second.memoryRecallMode = mode;
        auto r = restore(log.path);
        assert(second.loadRestored(r, some(new SessionLog(log.path))).length == 0);
        assert(second.run("look", new NullEvents, true, "in-1") == "done");
        assert(events(store, "shadow").length == mem.recallNotesPerTurn, "the resumed input has no budget left");
        // The next input has its own.
        second.client = new MockClient([call("c3", "probe", matching), LLMResponse("done")]);
        second.run("look again", new NullEvents);
        assert(events(store, "shadow").length == mem.recallNotesPerTurn * 2);
    }
}

unittest // a resume inside the recall window logs no second shadow, and the kind tags survive it
{
    auto dir = freshDir("resume-window");
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto store = storeIn(dir);
    workerFact(store);
    auto log = new SessionLog(dir, "mock/m", "/w");
    auto sys = Message.system("sys");
    log.append(sys);
    LLMResponse[] script = [call("c1", "probe", matching)];
    foreach (i; 0 .. suggestPlanAfter) script ~= call("d" ~ i.to!string, "probe", format(`{"n":%s}`, i));
    auto first = agentWith(new MockClient(script ~ LLMResponse("done")), store, 1);
    first.log = some(log);
    first.run("look", new NullEvents);
    assert(shadowTags(first).canFind("plan_suggest/holdout"), shadowTags(first).to!string);
    auto second = agentWith(new MockClient([call("c2", "probe", matching), LLMResponse("done")]), store, 1);
    auto r = restore(log.path);
    assert(second.loadRestored(r, some(new SessionLog(log.path))).length == 0);
    assert(shadowTags(second) == shadowTags(first));
    second.run("look again", new NullEvents);
    assert(events(store, "shadow").length == 1);
}
