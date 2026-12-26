/// Real-process tests of `NANO_AGENT_ID` (nano.agentid, issue #660): what
/// the bash tool, background processes and hooks of an agent see for a named,
/// unnamed, unsaved, renamed, launcher-set, nested and sanitised session,
/// also while another agent is running. Listed in scripts/serial-tests: it
/// sets the process-wide launcher id and environment.
module nano.agentid_test;

@safe:

version (unittest):
private:

import core.time : msecs, seconds;
import std.algorithm : canFind;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment, thisProcessID;
import std.string : strip;

import nano.agent;
import nano.agentid;
import nano.claude_hooks : Event, Hook, HookManager;
import nano.llm;
import nano.option : Option, some;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.session : SessionLog;
import nano.tools : ToolRegistry;

enum show = `echo "id=[$NANO_AGENT_ID] copy=[$NANO_CODER_AGENT_ID]"`;

string freshDir(string tag)
{
    auto dir = buildPath(tempDir, format("nano-agentid-%s-%s", tag, thisProcessID));
    if (exists(dir)) rmdirRecurse(dir);
    mkdirRecurse(dir);
    return dir;
}

/// An agent with the real bash and process tools; `interleave` runs inside
/// each bash call, before its command starts.
Agent make(void delegate() @safe interleave = null)
{
    import bash = nano.tools.bash;
    import nano.sandbox : SandboxConfig;
    auto reg = new ToolRegistry;
    Agent agent;
    reg.register(bash.definition(), (JSONValue a) {
        if (interleave !is null) interleave();
        return bash.execute(a, 10, SandboxConfig.init, bash.SecretUse.init, () => agent.agentId);
    });
    agent = new Agent(new MockClient([]), reg, Policy.init, "sys");
    agent.enableProcessTool(SandboxConfig.init, false);
    agent.processes.grace = 300.msecs;
    agent.processes.peek = 200.msecs;
    return agent;
}

/// Run a turn that calls bash and process, with sync and async hooks writing
/// to `dir`; every command must have seen `want`.
void check(Agent agent, string dir, string want)
{
    Hook hook(Event e, string file, bool async_ = false)
    {
        Hook h;
        h.event = e;
        // Written aside and renamed, so a reader never sees half a file.
        h.command = format("%s > %s.tmp; mv %s.tmp %s", show, file, file, file);
        h.timeout = 10.seconds;
        h.async_ = async_;
        return h;
    }
    foreach (f; ["session", "pre", "async"])
        if (exists(buildPath(dir, f))) imported!"std.file".remove(buildPath(dir, f));
    agent.useHooks(new HookManager([hook(Event.sessionStart, "session"), hook(Event.preToolUse, "pre"),
        hook(Event.userPromptSubmit, "async", true)], dir), false);
    agent.client = new MockClient([
        LLMResponse("", "", [ToolCall.fromRaw("b1", "bash", JSONValue(["command": show]).toString),
            ToolCall.fromRaw("p1", "process", JSONValue(["action": "start", "command": show ~ "; sleep 5"]).toString)]),
        LLMResponse("done")]);
    immutable before = agent.messages.length;
    agent.run("go", new NullEvents);
    immutable line = "id=[" ~ want ~ "] copy=[" ~ want ~ "]";
    size_t seen;
    foreach (ref m; agent.messages[before .. $])
        if (m.role == Role.tool)
        {
            seen++;
            assert(m.content.canFind(line), m.toolName ~ ": " ~ m.content);
        }
    assert(seen == 2);
    agent.processes.endSession();
    {
        import nano.claude_hooks : runningAsyncHooks;
        import nano.clock : monoNow, sleepFor;
        immutable end = monoNow + 10.seconds;
        while (!exists(buildPath(dir, "async")) && monoNow < end) sleepFor(5.msecs);
    }
    foreach (f; ["session", "pre", "async"])
        assert(readText(buildPath(dir, f)).strip == line, f ~ ": " ~ readText(buildPath(dir, f)));
}

unittest // saved: from the session id or the handle, sanitised; nested and launcher-set
{
    auto dir = freshDir("saved");
    scope (exit) rmdirRecurse(dir);
    setLauncherForTest(null);
    scope (exit) setLauncherForTest(null);
    auto agent = make();
    agent.log = some(new SessionLog(buildPath(dir, "s"), "mock/m", "/w", "sess-1"));
    scope (exit) foreach (l; agent.log) l.close();
    check(agent, dir, "nano-coder:sess-1");
    agent.name = "perf";
    check(agent, dir, "nano-coder:perf");
    agent.name = "a b$c";
    check(agent, dir, "nano-coder:a-b-c");

    // Nested: a parent session's id in this process's environment is replaced.
    environment[agentIdVar] = "nano-coder:parent";
    environment[inheritedMarkerVar] = "nano-coder:parent";
    scope (exit) { environment.remove(agentIdVar); environment.remove(inheritedMarkerVar); }
    setLauncherForTest(launcherAgentId(environment[agentIdVar], environment[inheritedMarkerVar]));
    agent.name = null;
    check(agent, dir, "nano-coder:sess-1");

    // Launcher-set: kept, whatever the session's name.
    setLauncherForTest(launcherAgentId("worker:7", ""));
    agent.name = "perf";
    check(agent, dir, "worker:7");
}

unittest // not saved: an id of its own, stable within the session, new after a restart
{
    import std.algorithm : startsWith;
    auto dir = freshDir("unsaved");
    scope (exit) rmdirRecurse(dir);
    setLauncherForTest(null);
    auto agent = make();
    immutable id = agent.agentId;
    assert(id.startsWith("nano-coder:sess-"), id);
    check(agent, dir, id);
    assert(agent.agentId == id);
    agent.restart("sys", Option!SessionLog.init);
    assert(agent.agentId.startsWith("nano-coder:sess-") && agent.agentId != id, agent.agentId);
}

unittest // another agent running between the call and its launch doesn't change the id
{
    auto dir = freshDir("sub");
    scope (exit) rmdirRecurse(dir);
    setLauncherForTest(null);
    size_t ran;
    auto parent = make(() {
        auto child = new Agent(new MockClient([LLMResponse("ok")]), new ToolRegistry, Policy.init, "sub");
        child.name = "child";
        child.run("task", new NullEvents);
        ran++;
    });
    parent.name = "parent";
    check(parent, dir, "nano-coder:parent");
    assert(ran == 1);
}

unittest // the id changing between two calls of a turn reaches the second call's hooks
{
    auto dir = freshDir("drift");
    scope (exit) rmdirRecurse(dir);
    setLauncherForTest(null);
    size_t calls;
    Agent agent;
    agent = make(() { if (calls++ == 0) agent.name = "renamed"; });
    agent.name = "before";
    Hook pre;
    pre.event = Event.preToolUse;
    pre.command = format("%s >> pre", show);
    pre.timeout = 10.seconds;
    agent.useHooks(new HookManager([pre], dir), false);
    agent.client = new MockClient([
        LLMResponse("", "", [ToolCall.fromRaw("b1", "bash", JSONValue(["command": show]).toString),
            ToolCall.fromRaw("b2", "bash", JSONValue(["command": show]).toString)]),
        LLMResponse("done")]);
    agent.run("go", new NullEvents);
    import std.string : splitLines;
    auto lines = readText(buildPath(dir, "pre")).splitLines;
    assert(lines.length == 2, readText(buildPath(dir, "pre")));
    assert(lines[0] == "id=[nano-coder:before] copy=[nano-coder:before]", lines[0]);
    assert(lines[1] == "id=[nano-coder:renamed] copy=[nano-coder:renamed]", lines[1]);
}

/// A mock that runs `during` inside its last scripted request.
class RenamingClient : MockClient
{
    void delegate() @safe during;
    this(LLMResponse[] script, void delegate() @safe during) { super(script); this.during = during; }
    override LLMResponse chat(const ref ChatRequest req, StreamSink sink)
    {
        if (script.length == 1) during();
        return super.chat(req, sink);
    }
}

unittest // the id changing during the final request reaches the Stop hooks that end the turn
{
    auto dir = freshDir("stopdrift");
    scope (exit) rmdirRecurse(dir);
    setLauncherForTest(null);
    auto agent = make();
    agent.name = "before";
    Hook stop;
    stop.event = Event.stop;
    stop.command = format("%s >> stop", show);
    stop.timeout = 10.seconds;
    agent.useHooks(new HookManager([stop], dir), false);
    agent.client = new RenamingClient([LLMResponse("done")], () { agent.name = "renamed"; });
    agent.run("go", new NullEvents);
    immutable got = readText(buildPath(dir, "stop")).strip;
    assert(got == "id=[nano-coder:renamed] copy=[nano-coder:renamed]", got);
}
