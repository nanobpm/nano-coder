/// The agent's `process` tool (issue #490): the result's logged fields, the
/// bash background hint, the session's end on `/restart`, and a resume that
/// adopts a live process. Real processes: listed in scripts/slow-tests.
module nano.agent_process_test;
@safe:

version (unittest):
private:

import core.time : msecs;
import std.algorithm : canFind;
import std.file : exists, rmdirRecurse, tempDir, readText;
import std.json : parseJSON, JSONValue, JSONType;
import std.path : buildPath;
import std.process : thisProcessID;
import std.format : format;
import nano.agent;
import nano.llm;
import nano.option : some;
import nano.permissions : Policy;
import nano.session : SessionLog, restore;
import nano.tools : ToolRegistry;
import nano.providers.mock : MockClient;

string freshDir(string tag)
{
    auto dir = buildPath(tempDir, format("nano-agent-proc-%s-%s", tag, thisProcessID));
    if (exists(dir)) rmdirRecurse(dir);
    return dir;
}

LLMResponse call(string id, string name, string args)
{
    return LLMResponse("", "", [ToolCall.fromRaw(id, name, args)]);
}

unittest // a process call logs {"process": {action, id}}; restart stops it and logs process_cleanup
{
    auto dir = freshDir("restart");
    scope (exit) if (exists(dir)) rmdirRecurse(dir);
    auto mock = new MockClient([call("p1", "process", `{"action":"start","command":"sleep 30","name":"srv"}`),
        LLMResponse("started")]);
    auto agent = new Agent(mock, new ToolRegistry, Policy.init, "sys");
    agent.enableProcessTool(imported!"nano.sandbox".SandboxConfig.init, false);
    agent.processes.grace = 300.msecs;
    agent.processes.peek = 20.msecs;
    auto log = new SessionLog(dir, "mock/m", "/w");
    log.append(agent.messages[0]);
    agent.log = some(log);
    agent.run("start a server", new NullEvents);
    auto res = agent.messages[3];
    assert(res.role == Role.tool && res.content.canFind("Started process 1 (srv)"), res.content);
    assert(res.extra["process"]["action"].str == "start" && res.extra["process"]["id"].integer == 1);
    assert(agent.processes.items[0].state == imported!"nano.bgproc".ProcState.running);
    auto path = log.path;
    // The registry is in the log, so a resume finds the process again.
    assert(restore(path).processes["items"][0]["name"].str == "srv");
    agent.restart("sys", typeof(agent.log).init);
    assert(!agent.processes.items.length);
    auto text = readText(path);
    assert(text.canFind(`"process_cleanup":{"kept":0,"stopped":1}`), text);
    assert(agent.takeProcessNotes.canFind("Stopped 1 background process."));
}

unittest // a bash command that backgrounds something gets the hint, tagged as a reminder kind
{
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("bash", "", parseJSON(`{}`)), (JSONValue a) => "ok");
    auto mock = new MockClient([call("b1", "bash", `{"command":"python3 -m http.server &"}`),
        call("b2", "bash", `{"command":"make && make test"}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.enableProcessTool(imported!"nano.sandbox".SandboxConfig.init, false);
    agent.run("serve", new NullEvents);
    auto first = agent.messages[3], second = agent.messages[5];
    assert(first.content.canFind(imported!"nano.bgproc".backgroundHint) && first.reminders.canFind("background_hint"), first.content);
    assert(!second.content.canFind(imported!"nano.bgproc".backgroundHint) && !second.reminders.canFind("background_hint"));
}

unittest // a resume reports a process still alive from the previous run, to the user and the model
{
    auto dir = freshDir("resume");
    scope (exit) if (exists(dir)) rmdirRecurse(dir);
    auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, "sys");
    agent.enableProcessTool(imported!"nano.sandbox".SandboxConfig.init, true);
    agent.processes.peek = 20.msecs;
    auto log = new SessionLog(dir, "mock/m", "/w");
    log.append(agent.messages[0]);
    agent.log = some(log);
    agent.processesCommand(""); // no processes: lists none
    assert(agent.processesCommand("") == "No background processes.");
    // Started with keep, so the session's end leaves it running.
    agent.processes.start("sleep 30", "kept", dir, true);
    agent.processesCommand(""); // persists nothing new, but refreshes
    agent.endSessionProcesses();
    auto notes = agent.takeProcessNotes;
    assert(notes.length == 2 && notes[0].canFind("Kept 1") && notes[1].canFind("kept"), notes[0]);
    // The kept child itself: killed here, reaped when this test process exits.
    auto keptPid = parseJSON(readText(log.path).findLastProcesses)["items"][0]["pid"].integer;
    imported!"nano.safeio".killPid(-imported!"std.conv".to!int(keptPid), 9);

    // A process from the previous run that is no longer this process's
    // child (a session leader whose parent exited).
    import std.process : execute;
    import std.string : strip;
    import std.conv : to;
    auto pr = execute(["perl", "-e", `use POSIX; if (fork) { exit 0 } POSIX::setsid(); $| = 1; print "$$\n"; `
        ~ `close STDOUT; close STDERR; exec "sleep", "30"`]);
    assert(pr.status == 0, pr.output);
    auto pid = pr.output.strip.to!int;
    long st;
    foreach (_; 0 .. 50)
    {
        st = imported!"nano.safeio".processStartTime(pid);
        if (st) break;
        imported!"nano.clock".sleepFor(5.msecs);
    }
    log.processes(parseJSON(format(`{"last_id":1,"items":[{"id":1,"pid":%s,"start_time":%s,"state":"running",`
        ~ `"name":"srv","command":"sleep 30"}]}`, pid, st)));

    auto resumed = new Agent(new MockClient([]), new ToolRegistry, Policy.init, "sys");
    resumed.enableProcessTool(imported!"nano.sandbox".SandboxConfig.init, true);
    resumed.processes.grace = 300.msecs;
    auto r = restore(log.path);
    resumed.loadRestored(r, some(new SessionLog(log.path)));
    auto rn = resumed.takeProcessNotes;
    assert(rn.length == 2 && rn[0].canFind("still running") && rn[1].canFind("srv"), rn[0]);
    assert(resumed.messages[$ - 1].content.canFind("still running") && resumed.messages[$ - 1].hookContext);
    assert(resumed.processesCommand("stop x").canFind("Usage"));
    assert(resumed.processesCommand("stop 9").canFind("No process 9"));
    assert(resumed.processesCommand("stop 1").canFind("Stopped process 1"));
}

/// The latest `processes` record's registry in a log's text.
string findLastProcesses(string text)
{
    import std.string : lineSplitter;
    string last;
    foreach (l; text.lineSplitter)
        if (l.canFind(`"type":"processes"`)) last = l;
    return parseJSON(last)["data"]["processes"].toString;
}
