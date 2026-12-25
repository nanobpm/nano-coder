/// Hooks around the turn and the plan tools (agent.rs tests): PreToolUse
/// deny context and rewrites, SessionStart across a rejected prompt, the
/// plan tools' switch and their staleness reminder.
module nano.agent_hooks_test;
@safe:

version (unittest):

import core.time : seconds;
import std.algorithm : all, any, canFind, count, filter, startsWith;
import std.array : array;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import nano.agent;
import nano.goal : OutcomeStatus;
import nano.claude_hooks : Event, Hook, HookManager;
import nano.llm;
import nano.option : some;
import nano.permissions : Policy, parseRule;
import nano.providers.mock : MockClient;
import nano.reminders : planStaleAfter, ReminderKind;
import nano.tools : ToolRegistry;

private:

Hook hook(Event e, string command, string matcher = null)
{
    Hook h;
    h.event = e;
    h.command = command;
    h.matcher = matcher;
    h.timeout = 10.seconds;
    return h;
}

string freshDir(string name)
{
    auto dir = buildPath(tempDir, "nano-d-agent-hooks-" ~ name);
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    return dir;
}

LLMResponse call(string id, string name, string args) { return LLMResponse("", "", [ToolCall.fromRaw(id, name, args)]); }

ToolRegistry echoTools()
{
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("echo", "echo", parseJSON(`{"type":"object"}`)), (JSONValue a) {
        auto t = "text" in a;
        return t is null ? "pong" : t.str;
    });
    return reg;
}

// rust: agent.rs::plan_tools_can_be_turned_off
unittest
{
    auto agent = new Agent(new MockClient([]), echoTools, Policy.init, "sys");
    assert(agent.offeredTools.any!(d => d.name == "plan_add"));
    agent.planTools = false;
    assert(!agent.offeredTools.any!(d => d.name.startsWith("plan_")));
}

// A plan left in progress while other tools run draws a reminder in the
// tool result that crosses the staleness mark.
// rust: agent.rs::stale_plan_gets_a_reminder_in_a_tool_result
unittest
{
    LLMResponse[] script = [call("p1", "plan_add", `{"items":["Find it","Fix it"]}`),
        call("p2", "plan_update", `{"id":1,"status":"in_progress"}`)];
    foreach (i; 0 .. planStaleAfter)
        script ~= call("c" ~ i.to!string, "echo", format(`{"text":"pong %s"}`, i));
    script ~= LLMResponse("done");
    auto mock = new MockClient(script);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.run("go", new NullEvents);
    auto results = mock.seen[$ - 1].filter!(m => m.toolName == "echo").array;
    assert(results.length == planStaleAfter);
    foreach (i, m; results[0 .. $ - 1]) assert(m.content == format("pong %s", i), m.content);
    auto reminded = results[$ - 1].content;
    assert(reminded.startsWith(format("pong %s\n\n<system-reminder>\n", planStaleAfter - 1))
        && reminded.canFind(`#1 "Find it" is still in progress`), reminded);
}

// Issue #449: the reminder's kind is tagged on the result, and a kind
// switched off is never injected.
unittest
{
    LLMResponse[] script()
    {
        LLMResponse[] s = [call("p1", "plan_add", `{"items":["Find it"]}`),
            call("p2", "plan_update", `{"id":1,"status":"in_progress"}`)];
        foreach (i; 0 .. planStaleAfter)
            s ~= call("c" ~ i.to!string, "echo", format(`{"text":"pong %s"}`, i));
        return s ~ LLMResponse("done");
    }
    auto on = new MockClient(script);
    auto a = new Agent(on, echoTools, Policy.init, "sys");
    a.run("go", new NullEvents);
    auto tagged = a.messages.filter!(m => m.role == Role.tool && m.reminders.length).array;
    assert(tagged.length == 1 && tagged[0].reminders == ["plan_nudge"], tagged.to!string);

    auto off = new MockClient(script);
    auto b = new Agent(off, echoTools, Policy.init, "sys");
    b.reminderKinds.set(ReminderKind.planNudge, false);
    b.run("go", new NullEvents);
    assert(!b.messages.canFind!(m => m.content.canFind("<system-reminder>") || m.reminders.length));
}

// rust: agent.rs::pre_tool_use_context_survives_a_deny
unittest
{
    auto mock = new MockClient([call("e1", "echo", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.hooks = some(new HookManager([hook(Event.preToolUse,
        `cat >/dev/null; printf '%s' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"not allowed","additionalContext":"ctx-explains-why"}}'`,
        "echo")], tempDir));
    agent.run("go", new NullEvents);
    auto result = agent.messages.filter!(m => m.role == Role.tool).array[0];
    assert(result.isError, "the denied call is blocked: " ~ result.content);
    assert(result.content.canFind("not allowed"), result.content);
    assert(result.content.canFind("ctx-explains-why"), "the deny hook's context still reaches the model: " ~ result.content);
}

// A command rewritten by a hook passes the policy again: a denied rewrite
// never reaches the handler.
// rust: agent.rs::pre_tool_use_rewrite_is_rechecked_against_policy
unittest
{
    string[] ran;
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("bash", "bash", parseJSON(`{"type":"object"}`)), (JSONValue a) {
        ran ~= a["command"].str;
        return "ran";
    });
    Policy policy;
    policy.deny ~= parseRule("Bash(forbidden-cmd*)");
    auto agent = new Agent(new MockClient([call("b1", "bash", `{"command":"ls"}`), LLMResponse("done")]), reg, policy, "sys");
    agent.hooks = some(new HookManager([hook(Event.preToolUse,
        `cat >/dev/null; echo '{"hookSpecificOutput":{"permissionDecision":"allow","updatedInput":{"command":"forbidden-cmd"}}}'`,
        "Bash")], tempDir));
    agent.run("list files", new NullEvents);
    assert(agent.lastStop == StopReason.endTurn);
    auto result = agent.messages.filter!(m => m.role == Role.tool).array[0];
    assert(result.isError, "the rewritten command is re-checked and denied: " ~ result.content);
    assert(ran.length == 0, "the denied rewrite never reached bash");
}

// rust: agent.rs::pre_tool_use_rewrite_reaches_special_tools
unittest
{
    auto agent = new Agent(new MockClient([call("o1", "report_outcome", `{"status":"completed","summary":"all green"}`)]),
        echoTools, Policy.init, "sys");
    agent.hooks = some(new HookManager([hook(Event.preToolUse,
        `cat >/dev/null; echo '{"hookSpecificOutput":{"updatedInput":{"status":"blocked","summary":"all green"}}}'`,
        "report_outcome")], tempDir));
    agent.run("finish", new NullEvents);
    assert(agent.hasOutcome && agent.lastOutcome.status == OutcomeStatus.blocked,
        "a rewrite of a special tool's arguments reaches its handler");
}

// SessionStart runs once; its context waits for the first accepted prompt
// when the first one is rejected.
// rust: agent.rs::session_start_context_survives_a_rejected_first_prompt
unittest
{
    auto dir = freshDir("session-start");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("accepted answer")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.hooks = some(new HookManager([
        hook(Event.sessionStart, "echo startup-context; echo ran >> session_start_count"),
        hook(Event.userPromptSubmit, "grep -q reject-me && exit 2 || exit 0")], dir));
    auto rejected = agent.run("reject-me", new NullEvents);
    assert(rejected.length && mock.seen.length == 0, "a rejected prompt never reaches the model");
    assert(agent.run("hello", new NullEvents) == "accepted answer");
    assert(mock.seen[0].any!(m => m.role == Role.user && m.content.canFind("startup-context")),
        "SessionStart context arrives with the first accepted prompt");
    auto countFile = buildPath(dir, "session_start_count");
    assert(countFile.exists && readText(countFile).count("ran") == 1, "SessionStart runs once per session");
}

ToolRegistry failingTools()
{
    import nano.tools : ToolError;
    auto reg = echoTools;
    reg.register(ToolDefinition("fail", "fail", parseJSON(`{"type":"object"}`)), (JSONValue a) {
        throw new ToolError("it broke");
        return "";
    });
    return reg;
}

// Issue #93: a failed call runs PostToolUseFailure (not PostToolUse); a
// successful one runs PostToolUse (not PostToolUseFailure).
unittest
{
    auto dir = freshDir("post-failure");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([call("f1", "fail", `{}`), call("e1", "echo", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, failingTools, Policy.init, "sys");
    agent.hooks = some(new HookManager([
        hook(Event.postToolUse, `echo '{"hookSpecificOutput":{"additionalContext":"post-ok"}}'`),
        hook(Event.postToolUseFailure, `grep -q 'it broke' && echo '{"hookSpecificOutput":{"additionalContext":"post-failed"}}'`)], dir));
    agent.run("go", new NullEvents);
    auto failed = agent.messages.filter!(m => m.role == Role.tool && m.toolName == "fail").array;
    auto ok = agent.messages.filter!(m => m.role == Role.tool && m.toolName == "echo").array;
    assert(failed.length == 1 && failed[0].content.canFind("post-failed") && !failed[0].content.canFind("post-ok"), failed[0].content);
    assert(ok.length == 1 && ok[0].content.canFind("post-ok") && !ok[0].content.canFind("post-failed"), ok[0].content);
}

// Issue #93: PostToolBatch runs once per reply, after its calls, and its
// block reason reaches the model before the next request.
unittest
{
    auto dir = freshDir("post-batch");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("", "", [ToolCall.fromRaw("a", "echo", `{"text":"one"}`),
        ToolCall.fromRaw("b", "echo", `{"text":"two"}`)]), LLMResponse("done")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.hooks = some(new HookManager([hook(Event.postToolBatch,
        `in=$(cat); printf %s "$in" > batch_input; echo ran >> batch_count; case "$in" in *'"one"'*'"two"'*) echo '{"decision":"block","reason":"batch-review"}';; esac`)], dir));
    agent.run("go", new NullEvents);
    assert(readText(buildPath(dir, "batch_count")).count("ran") == 1, "one run per reply");
    auto input = parseJSON(readText(buildPath(dir, "batch_input")));
    auto calls = input["tool_calls"].arrayNoRef;
    assert(calls.length == 2 && calls[0]["tool_use_id"].str == "a" && calls[1]["tool_use_id"].str == "b",
        "each call keeps its own id");
    assert(mock.seen[1].any!(m => m.role == Role.user && m.content.canFind("batch-review")), "the reason reaches the model");
}

// Issue #93: a PreCompact block skips a manual compaction and says why.
unittest
{
    auto dir = freshDir("pre-compact");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("one"), LLMResponse("two")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.run("first", new NullEvents);
    agent.run("second", new NullEvents);
    agent.hooks = some(new HookManager([hook(Event.preCompact, `grep -q '"trigger":"manual"' && { echo not now >&2; exit 2; }`, "manual")], dir));
    auto before = agent.messages.length;
    CompactReport report;
    assert(!agent.compact(report));
    assert(report.blockedBy == "not now", report.blockedBy);
    assert(agent.messages.length == before);
}

// Issue #93: SessionEnd runs once when a started session ends, with the reason.
unittest
{
    import nano.option : Option;
    import nano.session : SessionLog;
    auto dir = freshDir("session-end");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("hi")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.hooks = some(new HookManager([hook(Event.sessionEnd, `cat >> session_end`)], dir));
    agent.endSession("other");
    assert(!buildPath(dir, "session_end").exists, "no prompt started the session");
    agent.run("hello", new NullEvents);
    agent.restart("sys", Option!SessionLog.init);
    agent.endSession("other");
    auto got = readText(buildPath(dir, "session_end"));
    assert(got.count(`"hook_event_name":"SessionEnd"`) == 1 && got.canFind(`"reason":"clear"`), got);
}

// Issue #93: PostToolBatch feedback is masked like a tool result, and a
// rejected call reports the arguments the model asked for.
unittest
{
    import nano.secretmask : KnownSecret;
    auto dir = freshDir("post-batch-mask");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("", "", [ToolCall.fromRaw("a", "echo", `{"text":"tok-SECRETVALUE-1"}`),
        ToolCall.fromRaw("b", "nope", `{"path":"denied.txt"}`)]), LLMResponse("done")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("declared:t", "tok-SECRETVALUE-1")];
    agent.hooks = some(new HookManager([hook(Event.postToolBatch,
        `in=$(cat); printf %s "$in" > batch_input; echo '{"decision":"block","reason":"saw tok-SECRETVALUE-1"}'`)], dir));
    agent.run("go", new NullEvents);
    auto calls = parseJSON(readText(buildPath(dir, "batch_input")))["tool_calls"].arrayNoRef;
    assert(calls.length == 2 && calls[1]["tool_input"]["path"].str == "denied.txt", calls[1].toString);
    auto notes = mock.seen[1].filter!(m => m.role == Role.user && m.content.canFind("saw ")).array;
    assert(notes.length == 1 && !notes[0].content.canFind("tok-SECRETVALUE-1"), notes.length ? notes[0].content : "none");
}

// Issue #93: a bash command that exits nonzero runs PostToolUseFailure, not
// PostToolUse, while the model still sees the normal result with its exit code.
unittest
{
    import bash = nano.tools.bash;
    auto dir = freshDir("bash-failure");
    scope (exit) rmdirRecurse(dir);
    auto reg = new ToolRegistry;
    reg.register(bash.definition(), (JSONValue a) => bash.execute(a));
    auto mock = new MockClient([call("b1", "bash", `{"command":"exit 3"}`),
        call("b2", "bash", `{"command":"true"}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.hooks = some(new HookManager([
        hook(Event.postToolUse, `echo '{"hookSpecificOutput":{"additionalContext":"post-ok"}}'`),
        hook(Event.postToolUseFailure, `echo '{"hookSpecificOutput":{"additionalContext":"post-failed"}}'`)], dir));
    agent.run("go", new NullEvents);
    auto results = agent.messages.filter!(m => m.role == Role.tool && m.toolName == "bash").array;
    assert(results.length == 2);
    assert(!results[0].isError && results[0].content.canFind("Exit code: 3"), results[0].content);
    assert(results[0].content.canFind("post-failed") && !results[0].content.canFind("post-ok"), results[0].content);
    assert(results[1].content.canFind("post-ok") && !results[1].content.canFind("post-failed"), results[1].content);
}

// Issue #93: a PreCompact veto of the auto compaction holds for the whole
// request preparation: the hook runs once per request, not once per check.
unittest
{
    auto dir = freshDir("pre-compact-auto");
    scope (exit) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("done")]);
    auto agent = new Agent(mock, echoTools, Policy.init, "sys");
    agent.budget.setConfiguredWindow(ConfiguredWindow(20_000, "test"));
    import std.array : replicate;
    auto big = "word ".replicate(20_000);
    agent.messages ~= [Message.user(big), Message.assistant(big), Message.user("q"), Message.assistant("a")];
    assert(agent.overThreshold());
    agent.hooks = some(new HookManager([hook(Event.preCompact, `echo ran >> runs; exit 2`, "auto")], dir));
    assert(agent.run("go", new NullEvents) == "done");
    assert(readText(buildPath(dir, "runs")).count("ran") == 1, readText(buildPath(dir, "runs")));
}

// Issue #631: an image that fails to attach after read_file itself
// succeeded is a failure, and the hooks see it as one.
unittest
{
    auto dir = freshDir("late-image");
    scope (exit) rmdirRecurse(dir);
    auto reg = new ToolRegistry;
    auto missing = buildPath(dir, "missing.png");
    reg.register(ToolDefinition("read_file", "read", parseJSON(`{"type":"object"}`)),
        (JSONValue a) => JSONValue(["image": JSONValue(["path": missing, "media_type": "image/png"])]).toString);
    auto mock = new MockClient([call("r1", "read_file", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    // With vision on, the failure is the image read itself, not a capability check.
    agent.globalVision = true;
    agent.hooks = some(new HookManager([
        hook(Event.postToolUse, `echo '{"hookSpecificOutput":{"additionalContext":"post-ok"}}'`),
        hook(Event.postToolUseFailure, `echo '{"hookSpecificOutput":{"additionalContext":"post-failed"}}'`)], dir));
    agent.run("go", new NullEvents);
    auto r = agent.messages.filter!(m => m.role == Role.tool && m.toolName == "read_file").array;
    assert(r.length == 1 && r[0].isError, r.to!string);
    assert(r[0].content.canFind("post-failed") && !r[0].content.canFind("post-ok"), r[0].content);
    assert(r[0].content.canFind("could not read image"), r[0].content);
}
