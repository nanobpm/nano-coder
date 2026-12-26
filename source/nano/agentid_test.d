/// Real-process tests of `NANO_AGENT_ID` (nano.agentid, issue #660): what
/// the bash tool and background processes see for a named, unnamed,
/// renamed, launcher-set, nested and sanitised session. Listed in
/// scripts/serial-tests: it sets the process-wide id and environment.
module nano.agentid_test;

@safe:

import std.algorithm : canFind;
import std.format : format;
import std.json : JSONValue;
import std.string : strip;

import nano.agentid;

private enum show = `echo "id=[$NANO_AGENT_ID]"`;

/// What the bash tool's command sees.
private string viaBash()
{
    import nano.tools.bash : execute;
    return execute(JSONValue(["command": show]));
}

/// What a background process sees, from its log.
private string viaProcess()
{
    import core.time : msecs;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import nano.bgproc : ProcessTable;
    auto dir = buildPath(tempDir, format("nano-agentid-%s", thisProcessID));
    mkdirRecurse(dir);
    scope (exit) if (exists(dir)) rmdirRecurse(dir);
    ProcessTable t;
    t.logDir = buildPath(dir, "logs");
    t.grace = 300.msecs;
    t.peek = 200.msecs;
    auto r = t.execute(JSONValue(["action": "start", "command": show ~ "; sleep 5"]), dir);
    t.endSession();
    return r;
}

private void both(string want)
{
    auto b = viaBash(), p = viaProcess();
    assert(b.canFind("id=[" ~ want ~ "]"), b);
    assert(p.canFind("id=[" ~ want ~ "]"), p);
}

unittest
{
    setLauncherForTest(null);
    scope (exit) { setLauncherForTest(null); publishAgentId(null, null); }

    // Unnamed: the session id.
    publishAgentId(null, "sess-1");
    both("nano-coder:sess-1");
    // Named, then renamed: commands started later get the new value.
    publishAgentId("perf", "sess-1");
    both("nano-coder:perf");
    publishAgentId("perf2", "sess-1");
    both("nano-coder:perf2");
    // Sanitised.
    publishAgentId("a b$c", "sess-1");
    both("nano-coder:a-b-c");

    // Nested: a parent session's id in this process's environment is
    // replaced by this session's.
    import std.process : environment;
    environment[agentIdVar] = "nano-coder:parent";
    environment[inheritedMarkerVar] = "nano-coder:parent";
    scope (exit) { environment.remove(agentIdVar); environment.remove(inheritedMarkerVar); }
    assert(launcherAgentId(environment[agentIdVar], environment[inheritedMarkerVar]) is null);
    publishAgentId(null, "child");
    both("nano-coder:child");

    // Launcher-set: kept, whatever the session's name.
    setLauncherForTest(launcherAgentId("worker:7", ""));
    publishAgentId("perf", "sess-1");
    both("worker:7");
}
