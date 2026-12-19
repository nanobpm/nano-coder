/// Issue #463: secrets in tool output are masked before the model and the
/// session record see them, the model is told, and the kinds are recorded;
/// plan text is masked too.
module nano.agent_secrets_test;
@safe:

version (unittest):

import std.algorithm : canFind, filter;
import std.array : array, split;
import std.json : JSONValue, parseJSON;
import nano.agent;
import nano.llm;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.secretmask : KnownSecret;
import nano.tools : ToolRegistry;

private:

LLMResponse call(string id, string name, string args) { return LLMResponse("", "", [ToolCall.fromRaw(id, name, args)]); }

ToolRegistry catTools()
{
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("cat", "cat", parseJSON(`{"type":"object"}`)),
        (JSONValue a) => `{"name":"Workforce","github":{"token":"q8Zr2LmNpXwV7tY1"}} key=Zk3pQ9vLm2Xw`);
    return reg;
}

unittest // a tool result is masked, the model is told, and the kinds are tagged
{
    auto mock = new MockClient([call("c1", "cat", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2Xw")];
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "cat").array;
    assert(res.length == 1);
    auto text = res[0].content;
    assert(!text.canFind("q8Zr2LmNpXwV7tY1") && !text.canFind("Zk3pQ9vLm2Xw"), text);
    assert(text.canFind(`"token":"[redacted:token]"`) && text.canFind("key=[redacted:MY_KEY]"), text);
    assert(text.canFind("2 values redacted"), text);
    assert(res[0].redactions == ["known_value/MY_KEY", "key_name/token"], imported!"std.conv".to!string(res[0].redactions));
}

unittest // with [secrets] mask = false, output is left as it is
{
    auto mock = new MockClient([call("c1", "cat", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.secretMask.enabled = false;
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "cat").array;
    assert(res[0].content.canFind("q8Zr2LmNpXwV7tY1") && !res[0].redactions.length);
}

unittest // a plan item the agent writes is masked before it is stored
{
    auto mock = new MockClient([call("p1", "plan_add", `{"items":["log in with GITHUB_TOKEN=q8Zr2LmNpXwV"]}`), LLMResponse("done")]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.run("go", new NullEvents);
    assert(agent.plan.items.length == 1 && agent.plan.items[0].title == "log in with GITHUB_TOKEN=[redacted:github_token]",
        agent.plan.items[0].title);
}

unittest // a secret the output cut would split is masked before the cut
{
    import std.array : replicate;
    auto reg = new ToolRegistry;
    // The 80-byte limit's head ends mid-token: masked after the cut, the
    // token's start would reach the model.
    reg.register(ToolDefinition("cat", "cat", parseJSON(`{"type":"object"}`)),
        (JSONValue a) => "x".replicate(30) ~ " key=Zk3pQ9vLm2XwAbCdEf " ~ "y".replicate(400));
    auto mock = new MockClient([call("c1", "cat", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2XwAbCdEf")];
    agent.toolOutputLimit = 60; // head = 40 bytes: 30 x, " key=", "Zk3pQ"
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "cat").array;
    assert(!res[0].content.canFind("Zk3p"), res[0].content);
}

unittest // a store-writing call is masked in the saved assistant message too, not only where it runs
{
    auto mock = new MockClient([call("p1", "plan_add", `{"items":["log in with GITHUB_TOKEN=q8Zr2LmNpXwV"]}`), LLMResponse("done")]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.run("go", new NullEvents);
    // The request after the call replays the assistant message with its arguments.
    auto replies = mock.seen[$ - 1].filter!(m => m.toolCalls.length).array;
    assert(replies.length == 1);
    auto args = replies[0].toolCalls[0].arguments.toString;
    assert(!args.canFind("q8Zr2LmNpXwV") && args.canFind("[redacted:github_token]"), args);
    assert(agent.plan.items[0].title == "log in with GITHUB_TOKEN=[redacted:github_token]");
}

unittest // secrets a tool masked before paging still reach the note, record and stats
{
    import nano.secretmask : Redaction;
    Agent agent;
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("page", "page", parseJSON(`{"type":"object"}`)), (JSONValue a) {
        agent.notePreRedactions([Redaction("token_shape", "github_token")]);
        return "page with [redacted:github_token]";
    });
    auto mock = new MockClient([call("c1", "page", `{}`), LLMResponse("done")]);
    agent = new Agent(mock, reg, Policy.init, "sys");
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "page").array;
    assert(res.length == 1 && res[0].redactions == ["token_shape/github_token"],
        imported!"std.conv".to!string(res[0].redactions));
    assert(res[0].content.canFind("1 value redacted"), res[0].content);
    // Outside a call, a note is dropped rather than kept for a later one.
    agent.notePreRedactions([Redaction("token_shape", "x")]);
}

unittest // issue #467: a value seen once as `"password": …` is masked later when printed bare
{
    auto reg = new ToolRegistry;
    int n;
    reg.register(ToolDefinition("cat", "cat", parseJSON(`{"type":"object"}`)),
        (JSONValue a) => n++ == 0 ? `{"password": "Qz7vLm2pXw9tR4"}` : "nwf:Qz7vLm2pXw9tR4");
    auto mock = new MockClient([call("c1", "cat", `{}`), call("c2", "cat", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "cat").array;
    assert(res.length == 2);
    assert(!res[1].content.canFind("Qz7vLm2pXw9tR4"), res[1].content);
    assert(res[1].redactions == ["known_value/seen:secret"], imported!"std.conv".to!string(res[1].redactions));
    // Sub-agents get the learned value with the rest of the mask.
    assert(agent.secretMask.frozen.known.canFind!(k => k.value == "Qz7vLm2pXw9tR4"));
}

unittest // issue #467: values seeded from a credential file are masked, and never reach the record
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import nano.secretseed : SeedWatch;
    auto p = buildPath(tempDir, "nano-coder-agent-seed-test.json");
    write(p, `{"env": {"CAMUNDA_BASIC_AUTH_USERNAME": "nwf", "CAMUNDA_BASIC_AUTH_PASSWORD": "Hq3Lm9pXw2Zt"}}`);
    scope (exit) remove(p);
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("jq", "jq", parseJSON(`{"type":"object"}`)), (JSONValue a) => "nwf:Hq3Lm9pXw2Zt");
    auto mock = new MockClient([call("c1", "jq", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.secretSeeds = SeedWatch([p]);
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "jq").array;
    assert(!res[0].content.canFind("Hq3Lm9pXw2Zt"), res[0].content);
    // The record holds only the kind, named after the file, never the value.
    foreach (r; res[0].redactions) assert(!r.canFind("Hq3Lm9pXw2Zt"));
    assert(res[0].redactions == ["known_value/file:" ~ imported!"std.path".baseName(p)],
        imported!"std.conv".to!string(res[0].redactions));
}

unittest // issue #467: values a tool or sub-agent masked before finishCall are learned
{
    auto agent = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    // Outside a call the redactions are dropped, but the values are still learned.
    agent.notePreRedactions(null, ["Wq8rTz5nLp3vKx7"]);
    assert(agent.secretMask.frozen.known.canFind!(k => k.value == "Wq8rTz5nLp3vKx7"));
}

unittest // issue #467: a following watch (ACP, app startup) initialises its paths on the first refresh
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import nano.secretseed : SeedWatch;
    auto p = buildPath(tempDir, "nano-coder-agent-seed-follow-test.env");
    write(p, "API_TOKEN=Zk4vQm8rTx2pLw9n\n");
    scope (exit) remove(p);
    auto agent = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    agent.secretSeeds = SeedWatch.following((string ws) => [p], null);
    assert(!agent.secretSeeds.paths.length);
    agent.refreshSecretSeeds();
    assert(agent.secretSeeds.paths == [p]);
    assert(agent.secretMask.frozen.known.canFind!(k => k.value == "Zk4vQm8rTx2pLw9n"));
}

/// Records what the frame is shown for each tool result.
class FrameSpy : NullEvents
{
    string frame;
    override void toolEnd(const ref ToolCall c, string res, bool err) pure { frame ~= res; }
}

unittest // issue #491: a declared secret reaches its command by name; echoing it is masked everywhere
{
    import std.process : environment;
    import nano.named_secrets : parseSecretSpecs;
    import nano.result : unwrap;
    import nano.session : messageRecord;
    import nano.toml : parseToml;
    import nano.tools.bash : SecretUse, bashDefinition = definition, bashExecute = execute;
    import nano.sandbox : SandboxConfig;
    enum value = "gw-pass-4911-zQ8xLm";
    environment["NANO_AGENT_SECRET_TEST"] = value;
    scope (exit) environment.remove("NANO_AGENT_SECRET_TEST");
    auto specs = parseSecretSpecs(parseToml("[secrets.gw]\nenv = \"NANO_AGENT_SECRET_TEST\"\nallow = [\"echo *\"]\n")
        .unwrap("valid TOML")["secrets"]).unwrap("valid");
    Agent agent;
    SecretUse use = { specs: specs, onResolved: (string n, string v) => agent.registerDeclaredSecret(n, v),
        onUsed: (const string[] ns, const imported!"nano.secretmask".Redaction[] rs) { agent.noteSecretsUsed(ns, rs); } };
    auto reg = new ToolRegistry;
    reg.register(bashDefinition(), (JSONValue a) => bashExecute(a, 10, SandboxConfig.init, use));
    auto mock = new MockClient([
        call("b1", "bash", `{"command":"echo \"pw=$SECRET_GW\"","secrets":["gw"]}`),
        call("b2", "bash", `{"command":"echo \"other=[${SECRET_GW-}]\""}`),
        call("b3", "bash", `{"command":"cat /etc/hosts","secrets":["gw"]}`),
        LLMResponse("done")]);
    agent = new Agent(mock, reg, Policy.init, "sys");
    auto ev = new FrameSpy;
    agent.run("go", ev);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "bash").array;
    assert(res.length == 3);
    assert(res[0].content.canFind("pw=[redacted:declared:gw]"), res[0].content);
    assert(res[0].secretsUsed == ["gw"] && res[0].declaredSecretMasked == 1);
    assert(res[1].content.canFind("other=[]") && !res[1].secretsUsed.length, res[1].content);
    assert(res[2].isError && res[2].content.canFind("allow globs") && !res[2].secretsUsed.length, res[2].content);
    foreach (ref m; agent.messages) assert(!messageRecord(m).toString.canFind(value));
    foreach (ref m; mock.seen[$ - 1]) assert(!m.content.canFind(value));
    assert(!ev.frame.canFind(value) && ev.frame.canFind("redacted:declared:gw"), ev.frame);
}

unittest // issue #491: promoting a value already known from a seed file is charged to the declared budget
{
    Agent agent = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    agent.secretMask.enabled = true;
    import std.format : format;
    import std.array : replicate;
    // Values known under another label, each relabelled as declared.
    string why;
    foreach (i; 0 .. 40)
    {
        auto v = format("%02d", i) ~ "x".replicate(32 * 1024);
        agent.secretMask.addKnown("file:cred", v);
        why = agent.registerDeclaredSecret("gw", v);
        if (why !is null) break;
    }
    assert(why !is null, "relabelled values bypassed the declared budget");
    // Re-registering a value already declared is free.
    auto again = "keep-" ~ "y".replicate(16);
    auto fresh = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    assert(fresh.registerDeclaredSecret("a", again) is null);
    assert(fresh.registerDeclaredSecret("a", again) is null, "re-registering is charged");
}

unittest // issue #491: retainedSecrets follows `[secrets] mask` and `allow`
{
    Agent agent = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    agent.secretMask.enabled = true;
    agent.secretMask.addKnown("env:A", "value-aaaa-1111");
    agent.secretMask.addKnown("env:B", "value-bbbb-2222");
    agent.secretMask.allow = ["value-bbbb-2222"];
    auto r = agent.retainedSecrets();
    assert(r.length == 1 && r[0].name == "env:A");
    agent.secretMask.enabled = false;
    assert(agent.retainedSecrets().length == 0);
}

unittest // review round 8 (#491): learnSecretsFrom learns a full credential a known prefix sits inside
{
    import nano.secretmask : maskSecrets;
    auto agent = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("declared:gw", "Qz7vLm2p")];
    agent.learnSecretsFrom(`{"password":"Qz7vLm2pXw9tR4"}`);
    auto bare = maskSecrets("copy: Qz7vLm2pXw9tR4", agent.secretMask).text;
    assert(!bare.canFind("Xw9tR4"), bare);
}

unittest // review round 6 (#494): a known prefix can't hide a longer token from learning
{
    import std.algorithm : canFind;
    import nano.secretmask : maskSecrets;
    auto agent = new Agent(new MockClient([LLMResponse("done")]), new ToolRegistry, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("declared:gw", "ghp_abcd")];
    enum tok = "ghp_abcdEFGH1234ijklMNOP5678qrstUVWX90yz";
    auto found = agent.learnSecretsFrom("token " ~ tok ~ "\n");
    assert(found.canFind(tok), imported!"std.conv".to!string(found));
    assert(!maskSecrets("copy " ~ tok, agent.secretMask).text.canFind("EFGH1234"));
}

// Issue #492: the bash tool's generated setuid hint is recognised before a
// redaction note (or other annotation) is appended, so it is still tagged
// when on and dropped when `reminders.setuid_blocked = false`.
unittest
{
    import nano.reminders : ReminderKind;
    import nano.sandbox : setuidHint;
    auto hint = setuidHint("/bin/ps");
    ToolRegistry bashTools()
    {
        auto reg = new ToolRegistry;
        reg.register(ToolDefinition("bash", "bash", parseJSON(`{"type":"object"}`)),
            (JSONValue a) => "key=Zk3pQ9vLm2Xw\nbash: /bin/ps: Operation not permitted\n\nExit code: 1\n\n" ~ hint);
        return reg;
    }
    foreach (on; [true, false])
    {
        auto mock = new MockClient([call("c1", "bash", `{}`), LLMResponse("done")]);
        auto agent = new Agent(mock, bashTools, Policy.init, "sys");
        agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2Xw")];
        agent.reminderKinds.set(ReminderKind.setuidBlocked, on);
        agent.run("go", new NullEvents);
        auto res = mock.seen[$ - 1].filter!(m => m.toolName == "bash").array;
        assert(res.length == 1);
        auto text = res[0].content;
        assert(text.canFind("value redacted"), text);
        assert(text.canFind(hint) == on, text);
        assert(res[0].reminders.canFind("setuid_blocked") == on, imported!"std.conv".to!string(res[0].reminders));
    }
}

// Issue #492: the detached setuid hint carries a program path copied from
// the output; a known secret in that path is masked like the diagnostic.
unittest
{
    import nano.reminders : ReminderKind;
    import nano.sandbox : setuidHint;
    auto hint = setuidHint("/opt/Zk3pQ9vLm2Xw/ps");
    ToolRegistry bashTools()
    {
        auto reg = new ToolRegistry;
        reg.register(ToolDefinition("bash", "bash", parseJSON(`{"type":"object"}`)),
            (JSONValue a) => "bash: /opt/Zk3pQ9vLm2Xw/ps: Operation not permitted\n\nExit code: 1\n\n" ~ hint);
        return reg;
    }
    auto mock = new MockClient([call("c1", "bash", `{}`), LLMResponse("done")]);
    auto agent = new Agent(mock, bashTools, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2Xw")];
    agent.reminderKinds.set(ReminderKind.setuidBlocked, true);
    agent.run("go", new NullEvents);
    auto res = mock.seen[$ - 1].filter!(m => m.toolName == "bash").array;
    assert(res.length == 1);
    auto text = res[0].content;
    assert(!text.canFind("Zk3pQ9vLm2Xw"), text);
    assert(text.canFind("/opt/[redacted:MY_KEY]/ps"), text);
    assert(res[0].reminders.canFind("setuid_blocked"), imported!"std.conv".to!string(res[0].reminders));
}

unittest // a sub-agent's reply is masked before its session log keeps it (issue #473)
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-reply");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("the key is Zk3pQ9vLm2Xw")]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2Xw")];
    agent.maskOwnReplies = true;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind("Zk3pQ9vLm2Xw") && text.canFind("[redacted:MY_KEY]"), text);
}

unittest // without maskOwnReplies (the main agent) its replies are logged as written
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-own-reply");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("plain words")]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    assert(readText(log.path).canFind("plain words"));
}

unittest // a sub-agent's tool arguments, reasoning and outcome are masked in its log, not live (issue #473)
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-outcome");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto mock = new MockClient([LLMResponse("", "thinking of Zk3pQ9vLm2Xw", [ToolCall.fromRaw("o1", "report_outcome",
        `{"status":"completed","summary":"the key is Zk3pQ9vLm2Xw"}`)])]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2Xw")];
    agent.maskOwnReplies = true;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind("Zk3pQ9vLm2Xw") && text.canFind("[redacted:MY_KEY]"), text);
    // The live call keeps its exact arguments and reasoning for the provider.
    auto live = agent.messages.filter!(m => m.toolCalls.length).array;
    assert(live.length && live[0].toolCalls[0].arguments["summary"].str.canFind("Zk3pQ9vLm2Xw"));
    assert(live[0].thinking.canFind("Zk3pQ9vLm2Xw"));
}

unittest // review round 3 (issue #473): secret-named argument fields and replay blocks stay out of a child's log
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import std.json : JSONValue;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-keyed");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto r = LLMResponse("", "plain thought", [ToolCall.fromRaw("o1", "report_outcome",
        `{"status":"completed","summary":"ok","password":"Ux7qPz9wLm2Kr"}`)]);
    r.thinkingBlocks = [JSONValue(["thinking": "Zk3pQ9vLm2Xw", "signature": "sig"])];
    auto mock = new MockClient([r]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.secretMask.known = [KnownSecret("MY_KEY", "Zk3pQ9vLm2Xw")];
    agent.maskOwnReplies = true;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind("Ux7qPz9wLm2Kr"), text);
    assert(!text.canFind("Zk3pQ9vLm2Xw"), text);
    auto live = agent.messages.filter!(m => m.toolCalls.length).array;
    assert(live.length && live[0].thinkingBlocks.length, "live replay blocks kept");
    assert(live[0].toolCalls[0].arguments["password"].str == "Ux7qPz9wLm2Kr");
}

unittest // review round 5 (issue #473): a secret-named argument's value is masked in every field of the log copy
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-repeat");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    // The value appears in the text, the reasoning and an argument visited
    // before the secret-named one.
    auto mock = new MockClient([LLMResponse("using Hq7tLm2Zx9Wv", "try Hq7tLm2Zx9Wv", [ToolCall.fromRaw("o1", "report_outcome",
        `{"a_note":"Hq7tLm2Zx9Wv","status":"completed","summary":"ok","password":"Hq7tLm2Zx9Wv"}`)])]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.maskOwnReplies = true;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind("Hq7tLm2Zx9Wv"), text);
}

unittest // review round 7 (issue #473): a full learning budget still masks the record's own keyed values; member names are masked
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    import nano.secretmask : maxLearnedBytes;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-budget");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    enum v = "Qw7Rt" ~ "Yu9Pk3Lz";
    auto mock = new MockClient([LLMResponse("using " ~ v, "try " ~ v, [ToolCall.fromRaw("o1", "report_outcome",
        `{"a_note":"` ~ v ~ `","status":"completed","summary":"ok","password":"` ~ v ~ `","map":{"Hj4Kx8Mn2Bv6":"a","Hj4Kx8Mn2Bv6Q":"b"}}`)])]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.maskOwnReplies = true;
    agent.secretMask.known = [KnownSecret("K1", "Hj4Kx8Mn2Bv6"), KnownSecret("K2", "Hj4Kx8Mn2Bv6Q")];
    agent.secretMask.learnedBytes = maxLearnedBytes;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind(v), text);
    assert(!text.canFind("Hj4Kx8Mn2Bv6"), text);
}

unittest // review round 9 (issue #473): short keyed values and outcome repeats are masked in the log; the live reply is kept
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-short");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    enum v = "Zp4" ~ "Rm8q"; // seven bytes: below the session-wide minimum
    auto mock = new MockClient([LLMResponse("using " ~ v, "try " ~ v, [ToolCall.fromRaw("o1", "report_outcome",
        `{"status":"completed","summary":"set to ` ~ v ~ `","password":"` ~ v ~ `"}`)])]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.maskOwnReplies = true;
    agent.secretMask.learnedBytes = size_t.max / 2; // the learning budget is full
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind(v), text);
    assert(agent.messages[2].content == "using " ~ v, agent.messages[2].content);    // The runner folds these into the mask of the report it returns.
    assert(agent.outcomeSecretValues == [v], "outcome values kept for the sub-agent report");
    import nano.secretmask : maskSecrets, KnownSecret, recordLocalPrefix;
    auto mo = agent.secretMask;
    foreach (x; agent.outcomeSecretValues) mo.known ~= KnownSecret(recordLocalPrefix ~ "secret", x);
    assert(!maskSecrets("set to " ~ v, mo).text.canFind(v));
}

unittest // review round 11 (issue #473): a secret in an unknown tool's name and a reply-local value repeated by the outcome
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-round11");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    enum v = "Qw7" ~ "Ty3k";
    enum tool = "tool_" ~ v;
    auto mock = new MockClient([
        LLMResponse("", "", [ToolCall.fromRaw("t1", "cat", `{"path":"x","password":"` ~ v ~ `"}`),
            ToolCall.fromRaw("t2", tool, `{}`),
            ToolCall.fromRaw("o1", "report_outcome", `{"status":"completed","summary":"used ` ~ v ~ `"}`)])]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.maskOwnReplies = true;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    auto text = readText(log.path);
    assert(!text.canFind(v), text);
    assert(agent.messages[2].toolCalls[1].name == tool, "the live name is kept");
}

unittest // review round 12 (issue #473): a tool result quoting a value the reply's record-local mask covered
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    auto dir = buildPath(tempDir, "nano-d-secrets-round12");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    enum v = "Hj5" ~ "Nb2w"; // below the session-wide minimum: masked only record-locally
    auto mock = new MockClient([
        LLMResponse("", "", [ToolCall.fromRaw("t1", "cat", `{"path":"` ~ v ~ `","password":"` ~ v ~ `"}`)]),
        LLMResponse("done")]);
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("cat", "cat", parseJSON(`{"type":"object"}`)),
        (JSONValue a) => "no such file: " ~ a["path"].str);
    auto agent = new Agent(mock, reg, Policy.init, "sys");
    agent.maskOwnReplies = true;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    import std.algorithm.searching : canFind;
    bool liveHas;
    foreach (ref m; agent.messages) liveHas |= m.content.canFind(v);
    assert(liveHas, "the live result is kept unmasked");
    auto text = readText(log.path);
    assert(!text.canFind(v), text);
}

unittest // issue #577: a compaction summary repeating a value only the reply's record-local mask covered is masked in the log
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    import nano.secretmask : maxLearnedBytes;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-compact");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    enum v = "Mv4Tq" ~ "Xp8Ln2Rw";
    auto mock = new MockClient([
        LLMResponse("", "", [ToolCall.fromRaw("o1", "report_outcome",
            `{"status":"completed","summary":"ok","password":"` ~ v ~ `"}`)]),
        LLMResponse("The run used " ~ v ~ " and finished.", "", null)]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.maskOwnReplies = true;
    // A full learning budget: only the record-local context masks `v`.
    agent.secretMask.learnedBytes = maxLearnedBytes;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    CompactReport report;
    assert(agent.compact(report));
    assert(agent.messages.canFind!(m => m.content.canFind(v)), "the live summary keeps the value");
    auto text = readText(log.path);
    assert(!text.canFind(v), text);
    assert(!text.canFind(v), text);
}

unittest // issue #577: a second compaction folding the first summary keeps masking a reply's keyed argument
{
    import std.file : exists, rmdirRecurse, tempDir, readText;
    import std.path : buildPath;
    import nano.option : some;
    import nano.session : SessionLog;
    import nano.secretmask : maxLearnedBytes;
    auto dir = buildPath(tempDir, "nano-d-secrets-child-compact2");
    if (dir.exists) rmdirRecurse(dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    enum v = "Mv4Tq" ~ "Xp8Ln2Rw";
    auto mock = new MockClient([
        LLMResponse("", "", [ToolCall.fromRaw("c1", "cat", `{"path":"x","password":"` ~ v ~ `"}`)]),
        LLMResponse("done", "", null),
        LLMResponse("Summary: the run used " ~ v ~ ".", "", null),
        LLMResponse("again done", "", null),
        LLMResponse("Summary two: still " ~ v ~ ".", "", null)]);
    auto agent = new Agent(mock, catTools, Policy.init, "sys");
    agent.maskOwnReplies = true;
    // A full learning budget: only the record-local context masks `v`.
    agent.secretMask.learnedBytes = maxLearnedBytes;
    auto log = new SessionLog(dir, "mock/m", "/w");
    agent.log = some(log);
    agent.run("go", new NullEvents);
    CompactReport report;
    assert(agent.compact(report));
    agent.run("more", new NullEvents);
    assert(agent.compact(report));
    assert(agent.messages.canFind!(m => m.content.canFind(v)), "the live summary keeps the value");
    auto text = readText(log.path);
    assert(!text.canFind(v), text);
}
