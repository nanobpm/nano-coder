/// The `session_settings` tool (issue #293): the agent reads and adjusts
/// its own session's compaction, within the allowlist, logged and shown.
module nano.agent_settings_test;
@safe:

version (unittest):

import std.algorithm : all, any, canFind, filter, map, startsWith;
import std.array : join;
import std.array : array;
import std.file : exists, readText, rmdirRecurse, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.string : lineSplitter;
import nano.agent;
import nano.llm;
import nano.option : some, unwrap;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.session : SessionLog;
import nano.tools : ToolRegistry;
import ctx = nano.context;
import nano.extract : extractHeader;

private:

LLMResponse call(string id, string args) { return LLMResponse("", "", [ToolCall.fromRaw(id, "session_settings", args)]); }

Agent logged(string name, MockClient mock)
{
    auto dir = buildPath(tempDir, "nano-d-agent-settings-" ~ name);
    if (dir.exists) rmdirRecurse(dir);
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("echo", "echo", parseJSON(`{"type":"object"}`)), (JSONValue a) => "pong");
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    auto log = new SessionLog(dir, "mock/m", "/w");
    log.append(agent.messages[0]);
    agent.log = some(log);
    return agent;
}

JSONValue[] records(Agent agent)
{
    JSONValue[] rs;
    foreach (line; readText(agent.log.unwrap("logged").path).lineSplitter) rs ~= parseJSON(line);
    return rs;
}

string[] settingsResults(MockClient mock)
{
    return mock.seen[$ - 1].filter!(m => m.role == Role.tool && m.toolName == "session_settings")
        .map!(m => m.content).array;
}

// get reports the effective settings; set changes this session's mode,
// logs it, and a second change inside the cooldown is refused.
unittest
{
    auto mock = new MockClient([call("g", `{"action":"get"}`),
        call("s1", `{"action":"set","key":"compaction_mode","value":"extract","reason":"huge logs ahead"}`),
        call("s2", `{"action":"set","key":"compaction_mode","value":"smart"}`), LLMResponse("ok")]);
    auto agent = logged("set", mock);
    agent.compactionMode = ctx.CompactionMode.smart;
    agent.harnessVersion = "9.9.9";
    assert(agent.offeredTools.any!(d => d.name == "session_settings"));
    agent.run("go", new NullEvents);
    auto rs = settingsResults(mock);
    assert(rs.length == 3, rs.join("|"));
    assert(rs[0].canFind(`"compaction_mode": "smart"`) && rs[0].canFind(`"context_window"`)
        && rs[0].canFind(`"nano_coder_version": "9.9.9"`), rs[0]);
    assert(rs[1].canFind("smart → extract for this session"), rs[1]);
    assert(rs[2].canFind("can change again"), rs[2]);
    assert(agent.compactionMode == ctx.CompactionMode.extract);
    assert(records(agent).any!(r => r["type"].str == "setting" && r["data"]["key"].str == "compaction_mode"
        && r["data"]["old"].str == "smart" && r["data"]["new"].str == "extract" && r["data"]["reason"].str == "huge logs ahead"));
}

// Security and cost settings are refused, and change nothing.
unittest
{
    auto mock = new MockClient([call("p", `{"action":"set","key":"permissions","value":"yolo"}`),
        call("m", `{"action":"set","key":"hooks","value":"x/y"}`), LLMResponse("ok")]);
    auto agent = logged("refuse", mock);
    agent.run("go", new NullEvents);
    auto tools = mock.seen[$ - 1].filter!(m => m.role == Role.tool).array;
    assert(tools.length == 2 && tools.all!(t => t.isError && t.content.canFind("can't be changed by the agent")));
    assert(!records(agent).any!(r => r["type"].str == "setting"));
}

// compact_now compacts before the next request (extract: no summary call),
// and the replace record says the agent asked for it.
unittest
{
    auto mock = new MockClient([LLMResponse("", "", [ToolCall.fromRaw("e", "echo", `{}`)]),
        call("c", `{"action":"compact_now","mode":"extract","reason":"done with the logs"}`), LLMResponse("continued")]);
    auto agent = logged("compact", mock);
    agent.run("go", new NullEvents);
    assert(mock.seen.length == 3, "no summary request for extract");
    auto last = mock.seen[$ - 1];
    assert(last.any!(m => m.role == Role.user && m.content.startsWith(ctx.smartSummaryPrefix) && m.content.canFind(extractHeader)));
    assert(records(agent).any!(r => r["type"].str == "replace" && r["data"]["mode"].str == "extract"
        && r["data"]["trigger"].str == "agent"));
    assert(records(agent).any!(r => r["type"].str == "setting" && r["data"]["key"].str == "compact_now"));
    assert(agent.compactionMode == ctx.CompactionMode.standard, "compact_now does not change the session mode");
}

// Turning the tool off (as sub-agents do) withdraws it.
unittest
{
    auto agent = logged("off", new MockClient([]));
    agent.settingsTools = false;
    assert(!agent.offeredTools.any!(d => d.name == "session_settings"));
}

// issue #297: a `session_settings` compaction-mode change also writes a
// `settings` record, so a resume restores it.
unittest
{
    auto mock = new MockClient([call("s", `{"action":"set","key":"compaction_mode","value":"extract"}`), LLMResponse("ok")]);
    auto agent = logged("settings-record", mock);
    agent.run("go", new NullEvents);
    assert(records(agent).any!(r => r["type"].str == "settings" && r["data"]["compaction_mode"].str == "extract"));
}

// issue #297: a model switch writes a `settings` record with the new
// provider/model, so a resume restores it; restoring with `logChange = false`
// does not append a duplicate record.
unittest
{
    import nano.session : SessionSettings, restore;
    auto agent = logged("model-record", new MockClient([]));
    SessionSettings prior;
    prior.contextWindow = 50_000;
    agent.logSettings(prior);
    auto other = new MockClient([]);
    agent.useClient(other, ConfiguredWindow.init);
    assert(records(agent).any!(r => r["type"].str == "settings"
        && "model" in r["data"] && r["data"]["model"].str == "mock/mock"
        && "context_window" in r["data"] && r["data"]["context_window"].integer == 0));
    auto before = records(agent).length;
    agent.useClient(new MockClient([]), ConfiguredWindow.init, false);
    assert(records(agent).length == before, "restore switch does not write a duplicate settings record");
    // Restoring the log sees the cleared override (`contextWindow == 0`), not the prior 50_000.
    auto path = agent.log.unwrap("logged").path;
    auto r = restore(path);
    assert(r.settings.model == "mock/mock");
    assert(r.settings.contextWindow == 0);
}

// issue #297: a model switch records the concrete window it made live, so a
// resume restores that window rather than re-resolving the config.
unittest
{
    import nano.session : restore;
    auto agent = logged("model-window", new MockClient([]));
    agent.useClient(new MockClient([]), ConfiguredWindow(32_000, "provider context_window"));
    assert(restore(agent.log.unwrap("logged").path).settings.contextWindow == 32_000);
}

// issue #297: a model switch whose settings write fails changes nothing: the
// old client and window stay live.
unittest
{
    auto agent = logged("model-write-fails", new MockClient([]));
    auto old = agent.client;
    agent.budget.setConfiguredWindow(ConfiguredWindow(40_000, "context_window in config"));
    agent.log.unwrap("logged").failNextWrite = true;
    import std.exception : assertThrown;
    assertThrown(agent.useClient(new MockClient([]), ConfiguredWindow(32_000, "provider context_window")));
    assert(agent.client is old);
    assert(agent.configuredWindow == 40_000);
}

// issue #297: `/subagents off` mid-turn writes a `settings` record, so a
// resume restores the switch.
unittest
{
    auto mock = new MockClient([LLMResponse("ok")]);
    auto agent = logged("subagents-record", mock);
    agent.control.requestSubagents(false);
    agent.run("go", new NullEvents);
    assert(!agent.subagentsOn);
    assert(records(agent).any!(r => r["type"].str == "settings" && "subagents" in r["data"]
        && r["data"]["subagents"].boolean == false));
}

// issue #297: mid-turn `/thinking` writes a `settings` record distinguishing
// `"default"` from `"reset"`, and both round-trip via `sessionSetting`.
unittest
{
    import std.conv : to;
    import nano.result : unwrap;
    import nano.thinking : Thinking, sessionSetting, sessionSettingValue;
    auto mock = new MockClient([LLMResponse("ok"), LLMResponse("ok"), LLMResponse("ok")]);
    auto agent = logged("thinking-record", mock);
    agent.control.requestThinking("high");
    agent.run("go1", new NullEvents);
    assert(!agent.sessionThinking.isNull && agent.sessionThinking.get == Thinking.of("high"));
    agent.control.requestThinking("default");
    agent.run("go2", new NullEvents);
    assert(!agent.sessionThinking.isNull && agent.sessionThinking.get == Thinking.init);
    agent.control.requestThinking("reset");
    agent.run("go3", new NullEvents);
    assert(agent.sessionThinking.isNull);
    string[] loggedThinking;
    foreach (r; records(agent))
        if (r["type"].str == "settings" && "thinking" in r["data"])
            loggedThinking ~= r["data"]["thinking"].str;
    assert(loggedThinking == ["high", "default", "reset"], loggedThinking.to!string);
    // Round-trip check via sessionSetting + sessionSettingValue.
    foreach (v; ["high", "off", "default", "reset"])
    {
        auto parsed = sessionSetting(v);
        assert(!parsed.isErr);
        assert(sessionSettingValue(parsed.unwrap("isOk")) == v);
    }
    assert(sessionSetting("default").unwrap("ok").isNull == false);
    assert(sessionSetting("reset").unwrap("ok").isNull == true);
    assert(sessionSetting("bad level!").isErr);
}

// A restored model or thinking level the model does not support brings the
// warning `/model` or `/thinking` would show, not a silent change (issue #297).
unittest
{
    import nano.thinking : Thinking;
    auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, "sys");
    assert(agent.restoreWarnings(false, false).length == 0);
    agent.sessionThinking = Thinking.of("xhigh");
    auto w = agent.thinking().warning;
    assert(w.length, "the mock model has no xhigh level");
    assert(agent.restoreWarnings(false, true) == [w]);
    assert(agent.restoreWarnings(true, false).canFind(w));
    assert(agent.restoreWarnings(false, false).length == 0, "nothing restored, nothing to warn about");
}

// Phase 2 (issue #361): auto_compact_threshold within bounds, verbosity
// through the UI's delegates, both logged.
unittest
{
    auto mock = new MockClient([call("t", `{"action":"set","key":"auto_compact_threshold","value":"0.6"}`),
        call("b", `{"action":"set","key":"auto_compact_threshold","value":"0.1"}`),
        call("v", `{"action":"set","key":"verbosity","value":"quiet","reason":"less noise"}`), LLMResponse("ok")]);
    auto agent = logged("phase2", mock);
    string verb = "normal";
    agent.verbosityNow = () => verb;
    agent.setVerbosityName = (string v) { verb = v; };
    agent.run("go", new NullEvents);
    auto rs = settingsResults(mock);
    assert(rs[0].canFind("0.8 → 0.6"), rs[0]);
    assert(rs[1].canFind("from 0.5 to 0.95"), rs[1]);
    assert(rs[2].canFind("normal → quiet"), rs[2]);
    import std.math : isClose;
    assert(agent.budget.autoCompactThreshold.isClose(0.6) && verb == "quiet");
    assert(records(agent).any!(r => r["type"].str == "settings" && ("auto_compact_threshold" in r["data"]) !is null));
    assert(records(agent).any!(r => r["type"].str == "setting" && r["data"]["key"].str == "verbosity"));
}

// Without the UI's delegates (ACP, tests) verbosity is refused.
unittest
{
    auto mock = new MockClient([call("v", `{"action":"set","key":"verbosity","value":"quiet"}`), LLMResponse("ok")]);
    auto agent = logged("noverb", mock);
    agent.run("go", new NullEvents);
    assert(settingsResults(mock)[0].canFind("no terminal UI"));
}

// Thinking: lowering is free; raising headless (no one to confirm) is refused.
unittest
{
    import nano.thinking : Thinking;
    auto mock = new Gpt5([call("u", `{"action":"set","key":"thinking","value":"high"}`),
        call("d", `{"action":"set","key":"thinking","value":"low"}`), LLMResponse("ok")]);
    auto agent = logged("thinking", mock);
    agent.sessionThinking = Thinking.of("medium");
    agent.run("go", new NullEvents);
    auto rs = settingsResults(mock);
    assert(rs[0].canFind("did not allow"), rs[0]);
    assert(rs[1].canFind("→ low"), rs[1]);
    assert(!agent.sessionThinking.isNull && agent.sessionThinking.get.toString == "low");
    assert(records(agent).any!(r => r["type"].str == "settings" && r["data"]["thinking"].str == "low"));
}

// Raising thinking asks the user; a Yes applies it.
unittest
{
    import nano.question : Answer, Answered, QuestionBroker;
    import nano.safeio : spawn;
    import nano.clock : sleepFor;
    import std.datetime : msecs;
    auto mock = new MockClient([call("u", `{"action":"set","key":"thinking","value":"high"}`), LLMResponse("ok")]);
    auto agent = logged("thinking-yes", mock);
    agent.questions = QuestionBroker.make;
    agent.questions.interactive = true;
    static void answer(QuestionBroker b, string a)
    {
        while (b.pending is null) sleepFor(1.msecs);
        b.resolve(Answer(Answered([a])));
    }
    auto yes = spawn(&answer, agent.questions, "Yes");
    agent.run("go", new NullEvents);
    yes.join();
    assert(settingsResults(mock)[0].canFind("→ high"), settingsResults(mock)[0]);
    assert(agent.sessionThinking.get.toString == "high");
}

// Model: only configured models; headless refuses by default, and with
// session_settings_headless_model allows only a model no dearer.
unittest
{
    import nano.config : ProviderConfig, ModelSettings;
    ProviderConfig[string] providers;
    ProviderConfig p;
    ModelSettings cheap, dear, current;
    cheap.cost = 0.5;
    dear.cost = 3;
    current.cost = 1;
    p.models = ["cheap": cheap, "dear": dear, "mock": current];
    providers["mock"] = p;
    auto mock = new MockClient([call("x", `{"action":"set","key":"model","value":"mock/unknown"}`),
        call("h", `{"action":"set","key":"model","value":"mock/cheap"}`), LLMResponse("ok")]);
    auto agent = logged("model-headless", mock);
    agent.providerLookup = (string name) => name in providers;
    string switched;
    agent.onModelRequest = (string spec) { switched = spec; };
    agent.run("go", new NullEvents);
    auto rs = settingsResults(mock);
    assert(rs[0].canFind("not a configured model"), rs[0]);
    assert(rs[1].canFind("headless run can't switch"), rs[1]);
    assert(!switched.length);

    auto mock2 = new MockClient([call("d", `{"action":"set","key":"model","value":"mock/dear"}`),
        call("c", `{"action":"set","key":"model","value":"cheap"}`), LLMResponse("ok")]);
    auto agent2 = logged("model-allowed", mock2);
    agent2.providerLookup = (string name) => name in providers;
    agent2.headlessModelSwitch = true;
    auto cheapClient = new Probed("cheap", [LLMResponse("ok")], false);
    agent2.onModelRequest = (string spec) { switched = spec; agent2.useClient(cheapClient, ConfiguredWindow.init); };
    agent2.run("go", new NullEvents);
    rs = settingsResults(cheapClient); // the switched-to model saw the whole history
    assert(rs[0].canFind("may cost more"), rs[0]);
    assert(rs[1].canFind("mock/mock → mock/cheap") && rs[1].canFind("active now"), rs[1]);
    assert(switched == "mock/cheap");
}

/// A scripted client named `mock/<model>` that probes its capabilities,
/// failing the probe when `fails` (issue #361 review).
class Probed : MockClient, CapabilityProbe
{
    string model;
    bool fails;
    int probes;
    this(string model, LLMResponse[] script, bool fails) { super(script); this.model = model; this.fails = fails; }
    override string modelName() pure const { return model; }
    Capabilities probeCapabilities(bool window = true, bool strict = false)
    {
        probes++;
        if (fails) throw new Exception("endpoint unreachable");
        Capabilities c;
        c.maxOutput = 4_321;
        return c;
    }
}

/// A headless agent on `mock/mock` allowed to switch to the cheaper `mock/cheap`.
Agent cheapSwitchAgent(string name, MockClient mock)
{
    import nano.config : ProviderConfig, ModelSettings;
    ProviderConfig[string] providers;
    ProviderConfig p;
    ModelSettings cheap, current;
    cheap.cost = 0.5;
    current.cost = 1;
    p.models = ["cheap": cheap, "mock": current];
    providers["mock"] = p;
    auto agent = logged(name, mock);
    agent.providerLookup = (string n) => n in providers;
    agent.headlessModelSwitch = true;
    return agent;
}

// A model switch is applied before the tool reports it: the new model is
// active when the result says so, already probed, and the next request
// goes to it (issue #361 review).
unittest
{
    auto mock = new MockClient([call("c", `{"action":"set","key":"model","value":"mock/cheap"}`)]);
    auto agent = cheapSwitchAgent("model-active", mock);
    auto next = new Probed("cheap", [LLMResponse("from cheap")], false);
    agent.onModelRequest = (string spec) { agent.useClient(next, ConfiguredWindow.init); };
    assert(agent.run("go", new NullEvents) == "from cheap");
    auto r = settingsResults(next)[0];
    assert(r.canFind("active now"), r);
    assert(agent.client is next && next.probes == 1, "probed once, before use");
    assert(agent.capabilities.maxOutput == 4_321, "the probe's capabilities are live");
    assert(agent.control.takeModelRequest() is null, "nothing left queued");
}

// A switch whose capability probe fails keeps the old model, and the tool
// says why; a switch whose client can't be built does the same.
unittest
{
    auto mock = new MockClient([call("c", `{"action":"set","key":"model","value":"mock/cheap"}`), LLMResponse("ok")]);
    auto agent = cheapSwitchAgent("model-probe-fails", mock);
    auto next = new Probed("cheap", [], true);
    agent.onModelRequest = (string spec) {
        try agent.useClient(next, ConfiguredWindow.init);
        catch (Exception e) {} // reported by the tool, as the app's handlers report it
    };
    assert(agent.run("go", new NullEvents) == "ok");
    auto r = settingsResults(mock)[0];
    assert(r.canFind("the model stays mock/mock") && r.canFind("capability probe failed: endpoint unreachable"), r);
    assert(agent.client is mock, "the old model stays");
    assert(next.probes == 1);

    auto mock2 = new MockClient([call("c", `{"action":"set","key":"model","value":"mock/cheap"}`), LLMResponse("ok")]);
    auto agent2 = cheapSwitchAgent("model-build-fails", mock2);
    agent2.onModelRequest = (string spec) {}; // the build failed and was reported
    assert(agent2.run("go", new NullEvents) == "ok");
    r = settingsResults(mock2)[0];
    assert(r.canFind("the model stays mock/mock") && r.canFind("could not be built"), r);
    assert(agent2.client is mock2);
}

/// A client whose capability endpoint never answers: its probe polls the
/// cancellation (as the HTTP client does) while fake time passes.
class Hangs : MockClient, CapabilityProbe
{
    import core.time : seconds;
    int polls;
    this() { super([]); }
    override string modelName() pure const { return "cheap"; }
    Capabilities probeCapabilities(bool window = true, bool strict = false)
    {
        import nano.control : cancelRequested, Cancelled;
        import nano.clock : sleepFor;
        while (!cancelRequested())
        {
            assert(++polls < 1_000_000, "the switch verification is unbounded");
            sleepFor(1.seconds);
        }
        throw new Cancelled;
    }
}

// A switch to a model whose endpoint never answers times out at the
// verification deadline (fake time), fails, and keeps the old model
// (issue #361 review).
unittest
{
    import core.time : seconds;
    import std.datetime.systime : SysTime;
    import nano.clock : FakeClock, monoNow;
    import nano.control : pastCancelDeadline;
    auto clock = FakeClock.install(SysTime(0));
    auto mock = new MockClient([call("c", `{"action":"set","key":"model","value":"mock/cheap"}`), LLMResponse("ok")]);
    auto agent = cheapSwitchAgent("model-probe-hangs", mock);
    agent.switchVerifyDeadline = 7.seconds;
    auto next = new Hangs;
    agent.onModelRequest = (string spec) {
        try agent.useClient(next, ConfiguredWindow.init);
        catch (Exception e) {} // reported by the tool, as the app's handlers report it
    };
    const start = monoNow;
    assert(agent.run("go", new NullEvents) == "ok");
    auto r = settingsResults(mock)[0];
    assert(r.canFind("the model stays mock/mock") && r.canFind("timed out"), r);
    assert(agent.client is mock, "the old model stays");
    assert(next.polls >= 7 && next.polls <= 8, "stopped at the deadline");
    assert(monoNow - start < 60.seconds);
    assert(!pastCancelDeadline, "the deadline is cleared after the switch");
}

/// A scripted OpenAI-kinded `gpt-5` double, whose thinking has no `off`.
class Gpt5 : MockClient, imported!"nano.config".KindedClient
{
    this(LLMResponse[] script) { super(script); }
    override string modelName() pure const { return "gpt-5"; }
    imported!"nano.config".ProviderKind kind() const { return imported!"nano.config".ProviderKind.openai; }
}

// An `off` (or alias) the model can't do resolves to its default, so it is
// refused, not taken as a free lowering (issue #361 review).
unittest
{
    import nano.thinking : Thinking;
    auto mock = new Gpt5([call("o", `{"action":"set","key":"thinking","value":"off"}`),
        call("n", `{"action":"set","key":"thinking","value":"none"}`), LLMResponse("ok")]);
    auto agent = logged("thinking-nooff", mock);
    agent.sessionThinking = Thinking.of("low");
    agent.run("go", new NullEvents);
    auto rs = settingsResults(mock);
    assert(rs[0].canFind("can't turn thinking off"), rs[0]);
    assert(rs[1].canFind("can't turn thinking off"), rs[1]);
    assert(agent.sessionThinking.get.toString == "low");
}

// A level the model clamps (`max` → `high` on gpt-5) is stored as asked, so
// it needs confirmation even though what is sent doesn't rise; and asking for
// the clamped level replaces the stored `max` (issue #361 review).
unittest
{
    import nano.thinking : Thinking;
    auto mock = new Gpt5([call("m", `{"action":"set","key":"thinking","value":"max"}`), LLMResponse("ok")]);
    auto agent = logged("thinking-clamp", mock);
    agent.sessionThinking = Thinking.of("high");
    agent.run("go", new NullEvents);
    assert(settingsResults(mock)[0].canFind("did not allow"), settingsResults(mock)[0]);
    assert(agent.sessionThinking.get.toString == "high");

    auto mock2 = new Gpt5([call("h", `{"action":"set","key":"thinking","value":"high"}`), LLMResponse("ok")]);
    auto agent2 = logged("thinking-unclamp", mock2);
    agent2.sessionThinking = Thinking.of("max");
    agent2.run("go", new NullEvents);
    assert(settingsResults(mock2)[0].canFind("→ high"), settingsResults(mock2)[0]);
    assert(agent2.sessionThinking.get.toString == "high");
}

// A model on a disabled provider is not a switch target (issue #361 review).
unittest
{
    import nano.config : ProviderConfig, ModelSettings;
    ProviderConfig[string] providers;
    ProviderConfig p, off;
    ModelSettings cheap, current;
    cheap.cost = 0.5;
    current.cost = 1;
    p.models = ["mock": current];
    off.models = ["cheap": cheap];
    off.disabled = true;
    providers["mock"] = p;
    providers["off"] = off;
    auto mock = new MockClient([call("x", `{"action":"set","key":"model","value":"off/cheap"}`), LLMResponse("ok")]);
    auto agent = logged("model-disabled", mock);
    agent.providerLookup = (string name) => name in providers;
    agent.headlessModelSwitch = true;
    string switched;
    agent.onModelRequest = (string spec) { switched = spec; };
    agent.run("go", new NullEvents);
    assert(settingsResults(mock)[0].canFind("not a configured model"), settingsResults(mock)[0]);
    assert(!switched.length);
}

/// A client without a capability probe whose model list fails (an unreachable endpoint).
class Unlisted : MockClient
{
    this() { super([]); }
    override string[] listModels() pure { throw new Exception("endpoint unreachable"); }
}

// A strict switch never skips endpoint verification: a client that can't
// probe is checked through its model list, and refused when that fails
// (issue #361 review).
unittest
{
    auto mock = new MockClient([call("c", `{"action":"set","key":"model","value":"mock/cheap"}`), LLMResponse("ok")]);
    auto agent = cheapSwitchAgent("model-no-probe", mock);
    auto next = new Unlisted;
    agent.onModelRequest = (string spec) {
        try agent.useClient(next, ConfiguredWindow.init);
        catch (Exception e) {} // reported by the tool, as the app's handlers report it
    };
    assert(agent.run("go", new NullEvents) == "ok");
    auto r = settingsResults(mock)[0];
    assert(r.canFind("the model stays mock/mock") && r.canFind("endpoint unreachable"), r);
    assert(agent.client is mock);
}

/// A probe-less client named `mock/cheap` whose model list answers.
class Listed : MockClient
{
    this(LLMResponse[] script) { super(script); }
    override string modelName() pure const { return "cheap"; }
}

// A client without a capability probe (Anthropic) whose model list answers is
// accepted by a strict switch.
unittest
{
    auto mock = new MockClient([call("c", `{"action":"set","key":"model","value":"mock/cheap"}`), LLMResponse("ok")]);
    auto agent = cheapSwitchAgent("model-list-ok", mock);
    auto next = new Listed([LLMResponse("ok")]);
    string switchError = "not attempted";
    agent.onModelRequest = (string spec) {
        try { agent.useClient(next, ConfiguredWindow.init); switchError = null; }
        catch (Exception e) switchError = e.msg; // asserted below
    };
    assert(agent.run("go", new NullEvents) == "ok");
    assert(switchError is null, "the switch succeeded: " ~ switchError);
    auto r = settingsResults(next)[0];
    assert(r.canFind("active now") && !r.canFind("the model stays"), r);
    assert(agent.client is next, "the new model is active");
}

// The allowlist holds only models the user configured: a preset's built-in
// default_model is refused unless the user's config sets it (issue #361 review).
unittest
{
    import nano.config : presets;
    import std.json : parseJSON;
    auto providers = presets();
    auto mock = new MockClient([call("x", `{"action":"set","key":"model","value":"github-copilot/gpt-4.1"}`),
        LLMResponse("ok")]);
    auto agent = logged("model-builtin-default", mock);
    agent.providerLookup = (string name) => name in providers;
    agent.onModelRequest = (string spec) {};
    agent.run("go", new NullEvents);
    assert(settingsResults(mock)[0].canFind("not a configured model"), settingsResults(mock)[0]);

    providers["github-copilot"].merge(parseJSON(`{"default_model":"gpt-4.1"}`));
    auto mock2 = new MockClient([call("x", `{"action":"set","key":"model","value":"github-copilot/gpt-4.1"}`),
        LLMResponse("ok")]);
    auto agent2 = logged("model-configured-default", mock2);
    agent2.providerLookup = (string name) => name in providers;
    agent2.onModelRequest = (string spec) {};
    agent2.run("go", new NullEvents);
    assert(!settingsResults(mock2)[0].canFind("not a configured model"), settingsResults(mock2)[0]);
}
