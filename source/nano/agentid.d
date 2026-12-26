/// The `NANO_AGENT_ID` nano-coder gives the processes it starts (the bash
/// tool, background processes and hooks), so a tool they call can say which
/// session is calling (issue #660).
///
/// The id is `nano-coder:<handle>` when the session has a `/name`, else
/// `nano-coder:<session id>`, sanitised to `[A-Za-z0-9._:/@-]` and at most
/// 128 characters. A value a launcher set before nano-coder started is kept.
/// One inherited from a parent nano-coder is not: nano-coder also exports
/// `NANO_CODER_AGENT_ID`, a copy of the id it gave; at startup an
/// `NANO_AGENT_ID` equal to that copy came from a parent session and is
/// replaced, while any other value came from a launcher and is kept.
///
/// This is a label, not a credential: nothing may use it for permission
/// decisions.
module nano.agentid;
@safe:

import core.atomic : atomicLoad;
import nano.safeio : Locked;

/// The variable child processes read.
enum agentIdVar = "NANO_AGENT_ID";
/// The copy nano-coder exports beside it, to recognise an inherited value.
enum inheritedMarkerVar = "NANO_CODER_AGENT_ID";
/// The longest id passed on, in characters (bytes: they are all ASCII).
enum maxAgentIdLength = 128;

/// `raw` with every character outside `[A-Za-z0-9._:/@-]` replaced by `-`
/// (one per byte of a multi-byte character), cut to `maxAgentIdLength`.
string sanitizeAgentId(string raw) pure nothrow
{
    import std.ascii : isAlphaNum;
    auto n = raw.length < maxAgentIdLength ? raw.length : maxAgentIdLength;
    auto r = new char[n];
    foreach (i; 0 .. n)
    {
        immutable c = raw[i];
        r[i] = c < 0x80 && (isAlphaNum(c) || c == '.' || c == '_' || c == ':' || c == '/' || c == '@' || c == '-')
            ? c : '-';
    }
    return r.idup;
}

/// The id a session derives: from its handle when it has one, else from its id.
string deriveAgentId(string handle, string sessionId) pure nothrow
{
    return sanitizeAgentId("nano-coder:" ~ (handle.length ? handle : sessionId));
}

/// The launcher-set id to keep from the environment nano-coder started in,
/// or null: none was set, or it was inherited from a parent nano-coder
/// (equal to the `marker` copy that parent exported).
string launcherAgentId(string envValue, string marker) pure nothrow
{
    if (!envValue.length) return null;
    if (marker.length && marker == envValue) return null;
    return sanitizeAgentId(envValue);
}

private struct State
{
    string launcher; // kept as is when set
    string current;  // the derived id, else null
}

private shared Locked!State state;

shared static this()
{
    import std.process : environment;
    state = new shared Locked!State(State(launcherAgentId(environment.get(agentIdVar, ""),
        environment.get(inheritedMarkerVar, ""))));
}

/// Record this session's handle and id: commands started from now on get
/// the id they derive (unless a launcher set one).
void publishAgentId(string handle, string sessionId)
{
    immutable id = handle.length || sessionId.length ? deriveAgentId(handle, sessionId) : null;
    atomicLoad(state).update((ref State s) { s.current = id; });
}

/// The id to give a child process, or null when there is none yet.
string currentAgentId()
{
    auto s = atomicLoad(state).get();
    return s.launcher.length ? s.launcher : s.current;
}

/// Add `NANO_AGENT_ID` (and its marker copy) to `env`, a child's
/// environment overrides. Overrides any inherited value.
void addAgentIdEnv(ref string[string] env)
{
    if (auto id = currentAgentId())
    {
        env[agentIdVar] = id;
        env[inheritedMarkerVar] = id;
    }
}

/// Tests: replace the launcher id read at startup.
package void setLauncherForTest(string launcher)
{
    atomicLoad(state).update((ref State s) { s.launcher = launcher; });
}

unittest
{
    assert(deriveAgentId("perf", "sess-1") == "nano-coder:perf");
    assert(deriveAgentId(null, "sess-1") == "nano-coder:sess-1");
    assert(sanitizeAgentId("a b$c/é@x") == "a-b-c/--@x");
    import std.array : replicate;
    assert(deriveAgentId("x".replicate(300), null).length == maxAgentIdLength);
    assert(launcherAgentId("", "") is null);
    assert(launcherAgentId("worker:7", "") == "worker:7");
    assert(launcherAgentId("worker:7", "nano-coder:parent") == "worker:7", "a launcher inside a session is kept");
    assert(launcherAgentId("nano-coder:parent", "nano-coder:parent") is null, "a parent session's id is not");
    assert(launcherAgentId("w x", "") == "w-x");
}
