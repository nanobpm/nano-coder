/// Issue #463: secrets in tool output are masked before the model and the
/// session record see them, the model is told, and the kinds are recorded;
/// plan text is masked too.
module nano.agent_secrets_test;
@safe:

version (unittest):

import std.algorithm : canFind, filter;
import std.array : array;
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
