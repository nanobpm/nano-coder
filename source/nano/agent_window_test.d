/// The context-window budget as `Agent` decides it today (issue #651): the
/// window and its source, when auto-compaction is due, the output budget,
/// the `max_tokens` sent, and which events reset the usage anchor, the
/// compaction floor and the learned values. Recorded before the budget moved
/// into `nano.window_budget`; the expected values must not change.
module nano.agent_window_test;
@safe:

version (unittest):

import std.json : JSONValue;
import nano.agent;
import nano.llm;
import nano.option : Option, none;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.session : Restored, SessionLog;
import nano.tools : ToolRegistry;
import ctx = nano.context;

/// A mock that reports `name` as its model, for the model-name tables.
private class NamedMock : MockClient
{
    string name;
    this(string name, LLMResponse[] script = null) pure
    {
        super(script);
        this.name = name;
    }
    override string modelName() pure const { return name; }
}

private Agent agentFor(LLMClient c)
{
    return new Agent(c, new ToolRegistry, Policy.init, "system");
}

// The window and its source for every combination of configured,
// endpoint-reported, model-name and default window, with a learned window
// absent, lower, equal and higher.
unittest
{
    struct Base { size_t configured, endpoint; string model; size_t want; string source; }
    static immutable Base[] bases = [
        Base(50_000, 60_000, "claude-x", 50_000, "provider context_window"),
        Base(50_000, 60_000, "llama", 50_000, "provider context_window"),
        Base(50_000, 0, "claude-x", 50_000, "provider context_window"),
        Base(50_000, 0, "llama", 50_000, "provider context_window"),
        Base(0, 60_000, "claude-x", 60_000, "reported by the endpoint (max_model_len)"),
        Base(0, 60_000, "llama", 60_000, "reported by the endpoint (max_model_len)"),
        Base(0, 0, "claude-x", 200_000, "known for the model name"),
        Base(0, 0, "llama", 128_000, "default"),
    ];
    enum learnedSource = "learned from a context-overflow error";
    foreach (b; bases)
    {
        // learned: absent, lower, equal, higher.
        size_t[4] learned = [0, b.want - 1_000, b.want, b.want + 1_000];
        foreach (i, l; learned)
        {
            auto agent = agentFor(new NamedMock(b.model));
            agent.budget.setConfiguredWindow(ConfiguredWindow(b.configured, "provider context_window"));
            agent.capabilities.window = b.endpoint;
            agent.capabilities.windowSource = "max_model_len";
            agent.learnedWindow = l;
            string source;
            const w = agent.contextWindow(source);
            if (i == 1)
                assert(w == b.want - 1_000 && source == learnedSource, b.model);
            else
                assert(w == b.want && source == b.source, b.model ~ " " ~ source);
            assert(agent.contextWindow == w);
        }
    }
    // An empty source keeps the previous one.
    auto agent = agentFor(new MockClient([]));
    string source;
    agent.budget.setConfiguredWindow(ConfiguredWindow(1_000, ""));
    assert(agent.contextWindow(source) == 1_000 && source == "context_window in config");
}

/// An agent for the threshold table: a configured `window` (or a prompt cap
/// of `window` when `promptCap`), `threshold` and `maxTokens` as the budget.
private Agent thresholdAgent(size_t window, double threshold, long maxTokens, bool promptCap = false)
{
    auto agent = agentFor(new MockClient([]));
    if (promptCap)
    {
        agent.capabilities.window = window;
        agent.capabilities.windowSource = "Copilot /models max_prompt_tokens";
        agent.capabilities.promptCap = true;
        agent.capabilities.totalWindow = window + 20_000;
    }
    else agent.configuredWindow = window;
    agent.budget.autoCompactThreshold = threshold;
    agent.maxTokens = maxTokens;
    return agent;
}

// `overThresholdAt` at the limit and one token above it.
unittest
{
    struct Row { size_t window; double threshold; long output; bool promptCap; size_t limit; }
    static immutable Row[] rows = [
        // A small window: the threshold, the output reserve or the floor bind.
        Row(10_000, 0.8, 1_000, false, 8_000),
        Row(10_000, 0.99, 1_000, false, 8_800),
        Row(10_000, 0.1, 1_000, false, 1_000),
        // A large window.
        Row(200_000, 0.8, 1_000, false, 160_000),
        Row(200_000, 0.99, 1_000, false, 195_000),
        Row(200_000, 0.1, 1_000, false, 20_000),
        // Out of range and NaN thresholds are clamped (NaN: 0.8).
        Row(200_000, 1.5, 1_000, false, 195_000),
        Row(200_000, -1.0, 1_000, false, 20_000),
        Row(200_000, 0.05, 1_000, false, 20_000),
        Row(200_000, double.nan, 1_000, false, 160_000),
        // Output budgets below, at and above the 4,096 reserve.
        Row(1_000_000, 0.99, 4_095, false, 975_905),
        Row(1_000_000, 0.99, 4_096, false, 975_904),
        Row(1_000_000, 0.99, 8_192, false, 975_904),
        Row(1_000_000, 0.8, 8_192, false, 800_000),
        // A prompt-only cap: output isn't reserved from it, only the margin.
        Row(100_000, 0.8, 1_000, true, 80_000),
        Row(100_000, 0.99, 1_000, true, 98_000),
        Row(100_000, 0.99, 8_192, true, 98_000),
        // A total window of the same size reserves output.
        Row(100_000, 0.99, 8_192, false, 93_904),
    ];
    foreach (r; rows)
    {
        auto agent = thresholdAgent(r.window, r.threshold, r.output, r.promptCap);
        assert(!agent.overThresholdAt(r.limit), "at the limit");
        assert(agent.overThresholdAt(r.limit + 1), "one above");
        agent.budget.autoCompact = false;
        assert(!agent.overThresholdAt(r.limit + 1) && !agent.overThresholdAt(size_t.max), "off");
    }
}

// The compaction floor: 0, a compaction's result, and `size_t.max`.
unittest
{
    auto mock = new MockClient([LLMResponse("one"), LLMResponse("two"), LLMResponse("SUMMARY")]);
    auto agent = agentFor(mock);
    agent.configuredWindow = 200_000;
    agent.maxTokens = 1_000;
    agent.budget.autoCompact = false;
    agent.run("first", new NullEvents);
    agent.run("second", new NullEvents);
    assert(agent.budget.compactFloor == 0);
    agent.budget.autoCompact = true;
    assert(!agent.overThresholdAt(160_000) && agent.overThresholdAt(160_001));

    CompactReport rep;
    assert(agent.compact(rep));
    assert(agent.budget.compactFloor == rep.tokensAfter);
    // A moderate floor above the threshold: due only a tenth of the window past it.
    agent.budget.compactFloor = 150_000;
    assert(!agent.overThresholdAt(170_000) && agent.overThresholdAt(170_001));
    // A floor of `size_t.max` saturates: never due.
    agent.budget.compactFloor = size_t.max;
    assert(!agent.overThresholdAt(size_t.max));
}

// The output budget from each source, with and without a learned cap.
unittest
{
    struct Row { long configured; size_t endpoint; string model; long want; }
    static immutable Row[] rows = [
        Row(5_000, 7_000, "gpt-4o-mini", 5_000),
        Row(0, 7_000, "gpt-4o-mini", 7_000),
        Row(0, 0, "gpt-4o-mini", 16_384),
        Row(0, 0, "llama", 32_768),
    ];
    foreach (r; rows)
    {
        auto agent = agentFor(new NamedMock(r.model));
        agent.maxTokens = r.configured;
        agent.capabilities.maxOutput = r.endpoint;
        assert(agent.effectiveMaxTokens == r.want && !agent.learnedCapBinding);
        // A learned cap applies only when above 0 and strictly lower.
        agent.learnedMaxOutput = r.want - 1;
        assert(agent.effectiveMaxTokens == r.want - 1 && agent.learnedCapBinding);
        agent.learnedMaxOutput = r.want;
        assert(agent.effectiveMaxTokens == r.want && !agent.learnedCapBinding);
        agent.learnedMaxOutput = r.want + 1;
        assert(agent.effectiveMaxTokens == r.want && !agent.learnedCapBinding);
        agent.learnedMaxOutput = -1;
        assert(agent.effectiveMaxTokens == r.want && !agent.learnedCapBinding);
    }
}

/// The `max_tokens` the first request of a one-reply turn sends, and the
/// estimate of the prompt it went with.
private long sentMaxTokens(Agent agent, MockClient mock, out size_t estimate)
{
    agent.budget.autoCompact = false;
    agent.run("go", new NullEvents);
    // The request carried the system prompt and "go", not the reply.
    auto all = agent.messages;
    agent.messages = all[0 .. 2];
    estimate = agent.estimateContextTokens();
    agent.messages = all;
    return mock.maxTokensSeen[0];
}

// The `max_tokens` actually sent, prompt-capped and not, including when no
// room is left.
unittest
{
    enum long budget = 16_384;
    size_t est;
    // Not prompt-capped, ample room: sent as is.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 200_000;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == budget);
    }
    // Not prompt-capped, little room: the room in the window.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 3_000;
        agent.maxTokens = budget;
        const sent = sentMaxTokens(agent, mock, est);
        assert(sent == 3_000 - (est + 60));
    }
    // No room left: 1.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 1;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 1);
    }
    // A configured window wins over a prompt cap: not prompt-capped.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 3_000;
        agent.capabilities.window = 100;
        agent.capabilities.promptCap = true;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 3_000 - (est + 60));
    }
    // Prompt-capped, no combined window: sent as is, however small the cap.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.capabilities.window = 100;
        agent.capabilities.promptCap = true;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == budget);
    }
    // Prompt-capped with an advertised total: the room in the total.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.capabilities.window = 100;
        agent.capabilities.promptCap = true;
        agent.capabilities.totalWindow = 3_000;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 3_000 - (est + 60));
    }
    // Prompt-capped with a learned window at or above the cap: the lower of
    // the total and the learned window.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.capabilities.window = 100;
        agent.capabilities.promptCap = true;
        agent.capabilities.totalWindow = 5_000;
        agent.learnedWindow = 2_000;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 2_000 - (est + 40));
    }
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.capabilities.window = 100;
        agent.capabilities.promptCap = true;
        agent.learnedWindow = 100;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 1, "the learned window is the combined one, and full");
    }
    // Prompt-capped with no room in the combined window: 1.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.capabilities.window = 100;
        agent.capabilities.promptCap = true;
        agent.capabilities.totalWindow = 1;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 1);
    }
    // A learned window below the prompt cap ends the prompt cap: the room
    // in the learned window.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.capabilities.window = 100_000;
        agent.capabilities.promptCap = true;
        agent.learnedWindow = 3_000;
        agent.maxTokens = budget;
        assert(sentMaxTokens(agent, mock, est) == 3_000 - (est + 60));
    }
    // A learned output cap lowers what is sent.
    {
        auto mock = new MockClient([LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 200_000;
        agent.maxTokens = budget;
        agent.learnedMaxOutput = 2_000;
        assert(sentMaxTokens(agent, mock, est) == 2_000);
    }
}

private LLMResponse withUsage(string text, long input, long output)
{
    auto r = LLMResponse(text);
    r.usage.inputTokens = input;
    r.usage.outputTokens = output;
    return r;
}


// The anchor: set from a reply reporting input tokens, to the message count
// including the reply; input and output are added with saturation.
unittest
{
    auto mock = new MockClient([withUsage("a", 0, 50), withUsage("b", 300, 20), withUsage("c", long.max, long.max)]);
    auto agent = agentFor(mock);
    agent.run("one", new NullEvents);
    assert(agent.budget.calibLen == 0 && agent.budget.calibTokens == 0, "no input tokens: no anchor");
    agent.run("two", new NullEvents);
    assert(agent.budget.calibLen == agent.messages.length && agent.budget.calibTokens == 320);
    bool calibrated;
    agent.estimateContextTokens(calibrated);
    assert(calibrated);
    agent.run("three", new NullEvents);
    assert(agent.budget.calibLen == agent.messages.length && agent.budget.calibTokens == size_t(long.max) * 2);
}

/// An agent anchored to usage, with a floor, a learned window and a learned
/// output cap.
private Agent primed()
{
    auto mock = new MockClient([withUsage("a", 300, 20), LLMResponse("SUMMARY"), withUsage("b", 400, 30)]);
    auto agent = agentFor(mock);
    agent.configuredWindow = 200_000;
    agent.run("one", new NullEvents);
    CompactReport rep;
    assert(agent.compact(rep));
    agent.run("two", new NullEvents);
    assert(agent.budget.calibLen && agent.budget.calibTokens == 430 && agent.budget.compactFloor == rep.tokensAfter);
    agent.learnedWindow = 90_000;
    agent.learnedMaxOutput = 9_000;
    return agent;
}

// Which events reset the anchor, the floor and the learned values.
unittest
{
    // A compaction clears the anchor's length only and sets the floor.
    {
        auto agent = primed();
        const tokens = agent.budget.calibTokens;
        CompactReport rep;
        agent.messages ~= Message.user("more");
        agent.messages ~= Message.assistant("reply");
        assert(agent.compact(rep));
        assert(agent.budget.calibLen == 0 && agent.budget.calibTokens == tokens);
        assert(agent.budget.compactFloor == rep.tokensAfter);
        assert(agent.learnedWindow == 90_000 && agent.learnedMaxOutput == 9_000);
    }
    // Starting a new session: anchor and floor cleared, learned kept.
    {
        auto agent = primed();
        agent.restart("system", Option!SessionLog.init);
        assert(agent.budget.calibLen == 0 && agent.budget.calibTokens == 0 && agent.budget.compactFloor == 0);
        assert(agent.learnedWindow == 90_000 && agent.learnedMaxOutput == 9_000);
    }
    // Resuming a session: the same.
    {
        auto agent = primed();
        Restored r;
        agent.loadRestored(r, Option!SessionLog.init);
        assert(agent.budget.calibLen == 0 && agent.budget.calibTokens == 0 && agent.budget.compactFloor == 0);
        assert(agent.learnedWindow == 90_000 && agent.learnedMaxOutput == 9_000);
    }
    // A changed system prompt: anchor cleared, floor and learned kept.
    {
        auto agent = primed();
        const floor = agent.budget.compactFloor;
        agent.installSystem("another system", null);
        assert(agent.budget.calibLen == 0 && agent.budget.calibTokens == 0 && agent.budget.compactFloor == floor);
        assert(agent.learnedWindow == 90_000 && agent.learnedMaxOutput == 9_000);
    }
    // The same system text changes nothing.
    {
        auto agent = primed();
        const len = agent.budget.calibLen;
        agent.installSystem(agent.messages[0].content, null);
        assert(agent.budget.calibLen == len);
    }
    // Switching plan mode: anchor cleared, floor and learned kept.
    {
        import nano.mode : AgentMode;
        auto agent = primed();
        const floor = agent.budget.compactFloor;
        agent.control.mode = AgentMode.plan;
        agent.syncModePrompt((bool plan) => plan ? "plan system" : "system");
        assert(agent.budget.calibLen == 0 && agent.budget.calibTokens == 0 && agent.budget.compactFloor == floor);
        assert(agent.learnedWindow == 90_000 && agent.learnedMaxOutput == 9_000);
    }
    // Switching models: learned cleared, anchor and floor kept.
    {
        auto agent = primed();
        const len = agent.budget.calibLen, tokens = agent.budget.calibTokens, floor = agent.budget.compactFloor;
        agent.useClient(new MockClient([]), ConfiguredWindow(50_000, "provider context_window"), false);
        assert(agent.learnedWindow == 0 && agent.learnedMaxOutput == 0);
        assert(agent.budget.calibLen == len && agent.budget.calibTokens == tokens && agent.budget.compactFloor == floor);
        assert(agent.configuredWindow == 50_000);
    }
}

// Learning from a context overflow: the size in the error, else 9/10 of the
// estimate, at least 1,000. An output cap learned while summarizing stays
// local to that compaction.
unittest
{
    {
        auto mock = new MockClient([LLMResponse("!error:context_length_exceeded: maximum context length is 50000 tokens"),
            LLMResponse("SUMMARY"), LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 200_000;
        agent.messages ~= Message.user("earlier");
        agent.messages ~= Message.assistant("reply");
        assert(agent.run("go", new NullEvents) == "done");
        assert(agent.learnedWindow == 50_000);
    }
    {
        auto mock = new MockClient([LLMResponse("!error:context_length_exceeded"), LLMResponse("SUMMARY"),
            LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 200_000;
        agent.messages ~= Message.user("earlier");
        agent.messages ~= Message.assistant("reply");
        assert(agent.run("go", new NullEvents) == "done");
        assert(agent.learnedWindow > 1_000 && agent.learnedWindow < 2_000, "9/10 of the estimate");
    }
    {
        auto mock = new MockClient([LLMResponse("!error:context_length_exceeded: maximum context length is 500 tokens"),
            LLMResponse("SUMMARY"), LLMResponse("done")]);
        auto agent = agentFor(mock);
        agent.configuredWindow = 200_000;
        agent.messages ~= Message.user("earlier");
        agent.messages ~= Message.assistant("reply");
        assert(agent.run("go", new NullEvents) == "done");
        assert(agent.learnedWindow == 1_000, "at least 1,000");
    }
}
