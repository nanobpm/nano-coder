/// Replay (ACP session/load) after compaction (agent.rs tests): the real
/// pre-compaction turns are shown in place of the synthetic summary, across
/// repeated and mid-turn compactions and a resume from the log.
module nano.agent_replay_test;
@safe:

version (unittest):

import std.algorithm : canFind, count, filter, map;
import std.array : array, replicate;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import nano.agent;
import nano.llm;
import nano.option : Option, some;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.session : SessionLog, restore;
import nano.tools : ToolRegistry;

private:

const(string)[] users(const(Message)[] ms) { return ms.filter!(m => m.role == Role.user).map!(m => m.content).array; }

Agent agentWith(LLMResponse[] script)
{
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("big", "big", parseJSON(`{"type":"object"}`)), (JSONValue a) => "x".replicate(8_000));
    return new Agent(new MockClient(script), reg, Policy.init, "sys");
}

bool compactNow(Agent agent)
{
    CompactReport report;
    return agent.compact(report);
}

// rust: agent.rs::replay_history_replays_every_user_message
unittest
{
    auto agent = agentWith([]);
    agent.messages ~= [Message.user("same"), Message.assistant("first answer"), Message.user("same")];
    assert(users(agent.replayMessages) == ["same", "same"]);
}

// After a compaction the replay shows the real turn, every time, and never
// the summary; a reset drops the stash. (Rust resets it by replacing the
// system prompt; D's analogue is the session restart.)
// rust: agent.rs::replay_history_after_compaction_restores_real_turns_not_summary
unittest
{
    auto agent = agentWith([LLMResponse("done"), LLMResponse("SUMMARY: pinged once")]);
    agent.run("ping", new NullEvents);
    assert(compactNow(agent));
    assert(agent.messages.canFind!(m => m.role == Role.user && m.content.canFind("SUMMARY")));
    assert(!users(agent.messages).canFind("ping"));
    foreach (_; 0 .. 2)
    {
        auto shown = users(agent.replayMessages);
        assert(shown.canFind("ping") && !shown.canFind!(t => t.canFind("SUMMARY")), shown[0]);
    }
    agent.restart("fresh prompt", Option!SessionLog.init);
    assert(!users(agent.replayMessages).canFind("ping"), "a reset does not resurrect the stash");
}

// rust: agent.rs::replay_after_repeated_compaction_preserves_the_original_turns
unittest
{
    auto agent = agentWith([LLMResponse("r1"), LLMResponse("SUMMARY: one"), LLMResponse("r2"), LLMResponse("SUMMARY: two")]);
    agent.run("ping", new NullEvents);
    assert(compactNow(agent));
    agent.run("pong", new NullEvents);
    assert(compactNow(agent));
    assert(!users(agent.messages).canFind("ping") && !users(agent.messages).canFind("pong"));
    auto shown = users(agent.replayMessages);
    assert(shown.canFind("ping") && shown.canFind("pong"), "both compactions' turns are kept");
    assert(!shown.canFind!(t => t.canFind("SUMMARY")), "no summary is shown");
}

// An input folded mid-turn is restated after the summary; the replay shows it once.
// rust: agent.rs::replay_after_mid_turn_compaction_shows_the_folded_input_once
unittest
{
    auto agent = agentWith([LLMResponse("", "", [ToolCall.fromRaw("b1", "big", `{}`)]), LLMResponse("SUMMARY"),
        LLMResponse("done")]);
    agent.configuredWindow = 3_000;
    agent.budget.autoCompactThreshold = 0.5;
    agent.run("go", new NullEvents);
    assert(users(agent.messages).canFind!(t => t.canFind("SUMMARY")), "the turn compacted");
    assert(users(agent.replayMessages).count("go") == 1, "the folded input is replayed once");
}

// The stash and the restated index survive a resume from the log, a
// repeated compaction logging only its delta.
unittest
{
    auto dir = buildPath(tempDir, "nano-d-agent-replay");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = agentWith([LLMResponse("r1"), LLMResponse("SUMMARY: one"), LLMResponse("r2"), LLMResponse("SUMMARY: two")]);
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    log.append(agent.messages[0]);
    agent.run("ping", new NullEvents);
    assert(compactNow(agent));
    agent.run("pong", new NullEvents);
    assert(compactNow(agent));
    auto r = restore(log.path);
    assert(r.replayStash.length == agent.replayStash.length, "the stash is rebuilt from the log");
    assert(users(r.replayStash) == ["ping", "pong"]);
}

// The stash keeps only log references for large folded tool outputs (a long
// session would otherwise hold every one); the replay reads them back, and
// the log's replace record still holds them whole (issue #248).
unittest
{
    auto dir = buildPath(tempDir, "nano-d-agent-replay-slim");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = agentWith([LLMResponse("", "", [ToolCall.fromRaw("b1", "big", `{}`)]), LLMResponse("done"),
        LLMResponse("SUMMARY: one")]);
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    log.append(agent.messages[0]);
    agent.run("go", new NullEvents);
    assert(compactNow(agent));
    auto stashed = agent.replayStash.filter!(m => m.role == Role.tool).array;
    assert(stashed.length == 1 && !stashed[0].content.length, "the output is not held in memory");
    auto shown = agent.replayMessages.filter!(m => m.role == Role.tool).array;
    assert(shown.length == 1 && shown[0].content == "x".replicate(8_000), "the replay reads it from the log");
    // A resume slims it the same way (issue #263): the log's direct record
    // holds the same text, and the resumed agent's replay reads it back.
    auto r = restore(log.path);
    auto restored = r.replayStash.filter!(m => m.role == Role.tool).array;
    assert(restored.length == 1 && !restored[0].content.length, "a resume does not hold it either");
    auto resumed = agentWith([]);
    resumed.loadRestored(r, some(new SessionLog(log.path)));
    shown = resumed.replayMessages.filter!(m => m.role == Role.tool).array;
    assert(shown.length == 1 && shown[0].content == "x".replicate(8_000), "the resumed replay reads it from the log");
    // A load without a log (`--no-session`) keeps it: nothing could read it back.
    auto unslim = restore(log.path, false);
    assert(!unslim.replayStashSlim.canFind(true));
    auto noLog = agentWith([]);
    noLog.loadRestored(unslim, Option!SessionLog.init);
    shown = noLog.replayMessages.filter!(m => m.role == Role.tool).array;
    assert(shown.length == 1 && shown[0].content == "x".replicate(8_000), "a log-less load replays it in full");
    // Without a log nothing replays it: the stash drops it.
    auto plain = agentWith([LLMResponse("", "", [ToolCall.fromRaw("b1", "big", `{}`)]), LLMResponse("done"),
        LLMResponse("SUMMARY: one")]);
    plain.run("go", new NullEvents);
    assert(compactNow(plain));
    assert(!plain.replayStash.filter!(m => m.role == Role.tool).front.content.length);
    assert(users(plain.replayMessages).canFind("go"), "the turn itself still replays");
}

// A new session after a resume (ACP `session/new`, `/restart`) resets the
// restored-session provenance: a `restoredLineFloor` left over from the
// loaded session would stop every later compaction from slimming this
// session's large tool outputs, keeping them in memory for good (issue #248
// review).
unittest
{
    auto dir = buildPath(tempDir, "nano-d-agent-restart-slim");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = agentWith([LLMResponse("", "", [ToolCall.fromRaw("b1", "big", `{}`)]), LLMResponse("done"),
        LLMResponse("SUMMARY: one")]);
    // Simulate a resumed session: a restored conversation whose log lines
    // are all at or below the floor `loadRestored` computes.
    import nano.session : Restored;
    Restored r;
    auto restoredMsg = Message.user("old turn");
    restoredMsg.logLine = 7;
    r.conversation = [restoredMsg];
    agent.loadRestored(r, Option!SessionLog.init);
    assert(agent.restoredLineFloor == 7);
    // The new session (what ACP `session/new` now does through `restart`).
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.restart("sys", some(log));
    assert(!agent.restoredLineFloor, "the new session has no restored provenance");
    agent.run("go", new NullEvents);
    assert(compactNow(agent));
    auto stashed = agent.replayStash.filter!(m => m.role == Role.tool).array;
    assert(stashed.length == 1 && !stashed[0].content.length,
        "a leftover floor would keep the new session's output in memory");
}

// A slimmed stash entry references its log, not the log's path at slimming
// time: when a later write finds the log replaced and moves the writer to a
// recovery file (`SessionLog.recoverReplaced`), the replay must follow it —
// the stale path names a foreign file, whose lines replay empty or unrelated
// output (issue #248 review).
unittest
{
    import std.file : remove, rename, write_file = write;
    auto dir = buildPath(tempDir, "nano-d-agent-replay-recovery");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = agentWith([LLMResponse("", "", [ToolCall.fromRaw("b1", "big", `{}`)]), LLMResponse("done"),
        LLMResponse("SUMMARY: one"), LLMResponse("after")]);
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    log.append(agent.messages[0]);
    agent.run("go", new NullEvents);
    assert(compactNow(agent));
    auto stashed = agent.replayStash.filter!(m => m.role == Role.tool).array;
    assert(stashed.length == 1 && !stashed[0].content.length, "the output is not held in memory");
    // The log is replaced by a foreign file (not a prefix of ours): the next
    // write moves this session to a recovery log beside it.
    auto original = log.path;
    remove(original);
    write_file(original, "{\"type\":\"session\",\"data\":{}}\n");
    agent.run("after", new NullEvents);
    assert(log.path != original, "the writer moved to a recovery log");
    // The replay reads the slimmed output from the recovery log, not the
    // foreign file at the stale path.
    auto shown = agent.replayMessages.filter!(m => m.role == Role.tool).array;
    assert(shown.length == 1 && shown[0].content == "x".replicate(8_000),
        shown.length ? shown[0].content[0 .. 40] : "no tool message");
}
