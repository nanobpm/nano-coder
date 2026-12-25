/// Main-agent usage persisted to the session log (issue #378), end to end:
/// a logged Agent's compactions, condensations, retried and interrupted
/// requests each write their `usage` record exactly once, so the log's
/// trajectory totals equal the agent's own counters.
module nano.agent_usage_log_test;
@safe:

version (unittest):

import std.conv : to;
import std.file : exists, readText, rmdirRecurse, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.string : lineSplitter;
import nano.agent;
import nano.clock : monoNow;
import nano.llm;
import nano.option : some, unwrap;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.session : SessionLog;
import nano.tools : ToolRegistry;
import ctx = nano.context;
import dag = nano.summary_dag;
import traj = nano.trajectory;

private:

/// A logged agent over `client`, in a fresh directory.
Agent logged(string name, LLMClient client, out string dir)
{
    dir = buildPath(tempDir, "nano-usage-log-" ~ name ~ "-" ~ monoNow.ticks.to!string);
    if (dir.exists) rmdirRecurse(dir);
    auto agent = new Agent(client, new ToolRegistry, Policy.init, "sys");
    auto log = new SessionLog(dir, "mock/m", "/w");
    log.append(agent.messages[0]);
    agent.log = some(log);
    return agent;
}

/// The log's `usage` records' data, in order.
JSONValue[] usageRecords(Agent agent)
{
    JSONValue[] rs;
    foreach (line; readText(agent.log.unwrap("logged").path).lineSplitter)
    {
        auto r = parseJSON(line);
        if (r["type"].str == "usage") rs ~= r["data"];
    }
    return rs;
}

/// The log's trajectory totals match the agent's counters exactly (nothing
/// counted twice or missed), and its `uncounted` fields sum to the agent's.
void assertExactlyOnce(Agent agent)
{
    auto t = traj.load(agent.log.unwrap("logged").path).totals;
    assert(t.main.inputTokens == agent.meter.sessionInputTokens,
        t.main.inputTokens.to!string ~ " != " ~ agent.meter.sessionInputTokens.to!string);
    assert(t.main.outputTokens == agent.meter.sessionOutputTokens,
        t.main.outputTokens.to!string ~ " != " ~ agent.meter.sessionOutputTokens.to!string);
    ulong uncounted;
    foreach (r; usageRecords(agent))
        if (auto u = "uncounted" in r) uncounted += u.integer;
    assert(uncounted == agent.meter.uncountedRequests, uncounted.to!string ~ " != " ~ agent.meter.uncountedRequests.to!string);
}

LLMResponse used(LLMResponse r, long input, long output)
{
    r.usage = TokenUsage(input, output);
    return r;
}

// Retried stream attempts of a successful request: one `retried` record with
// their usage and usage-free attempts.
unittest
{
    auto mock = new class MockClient
    {
        this() { super([]); }
        override LLMResponse chat(const ref ChatRequest req, StreamSink sink)
        {
            auto r = used(LLMResponse("done"), 20, 5);
            r.retried = RetrySpend(TokenUsage(30, 2), 2);
            return r;
        }
    };
    string dir;
    auto agent = logged("retried-ok", mock, dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    assert(agent.run("go", new NullEvents) == "done");
    auto rs = usageRecords(agent);
    assert(rs.length == 1 && rs[0]["source"].str == "retried", rs.to!string);
    assert(rs[0]["input_tokens"].integer == 30 && rs[0]["uncounted"].integer == 2, rs.to!string);
    assertExactlyOnce(agent);
}

// Retried attempts of a request that then fails are persisted too.
unittest
{
    import std.exception : collectException;
    import nano.http : RequestException;
    auto mock = new class MockClient
    {
        this() { super([]); }
        override LLMResponse chat(const ref ChatRequest req, StreamSink sink)
        {
            auto e = new RequestException("chat: network unavailable");
            e.retried = RetrySpend(TokenUsage(4, 0), 1);
            throw e;
        }
    };
    string dir;
    auto agent = logged("retried-fail", mock, dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    assert(collectException(agent.run("go", new NullEvents)) !is null);
    auto rs = usageRecords(agent);
    assert(rs.length >= 1 && rs[0]["source"].str == "retried" && rs[0]["input_tokens"].integer == 4, rs.to!string);
    assertExactlyOnce(agent);
}

// Interrupted requests: one with reported usage records it, one without
// records `uncounted: 1` and zero tokens.
unittest
{
    import nano.http : StreamInterrupted;
    int n;
    auto mock = new class MockClient
    {
        this() { super([]); }
        override LLMResponse chat(const ref ChatRequest req, StreamSink sink)
        {
            n++;
            if (n == 1)
            {
                auto e = new StreamInterrupted("dropped after usage");
                e.usage = TokenUsage(40, 7);
                throw e;
            }
            if (n == 2) throw new StreamInterrupted("dropped before usage");
            return used(LLMResponse("done"), 1, 1);
        }
    };
    string dir;
    auto agent = logged("interrupted", mock, dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    assert(agent.run("go", new NullEvents) == "done");
    auto rs = usageRecords(agent);
    assert(rs.length == 2, rs.to!string);
    assert(rs[0]["source"].str == "interrupted" && rs[0]["input_tokens"].integer == 40
        && rs[0]["output_tokens"].integer == 7 && "uncounted" !in rs[0], rs.to!string);
    assert(rs[1]["source"].str == "interrupted" && rs[1]["input_tokens"].integer == 0
        && rs[1]["uncounted"].integer == 1, rs.to!string);
    assertExactlyOnce(agent);
}

// Compaction summaries and layered condensations each persist their usage.
unittest
{
    size_t summaries, condensations;
    auto mock = new class MockClient
    {
        this() { super([]); }
        override LLMResponse chat(const ref ChatRequest req, StreamSink sink)
        {
            import std.algorithm : startsWith;
            auto sys = req.messages.length ? req.messages[0].content : "";
            if (sys == dag.condenseSystemPrompt)
            {
                ++condensations;
                return used(LLMResponse("CONDENSED"), 70, 9);
            }
            if (sys.startsWith(ctx.summarySystemPrompt))
            {
                ++summaries;
                return used(LLMResponse("SUMMARY: work done in this span with many words"), 300, 40);
            }
            return used(LLMResponse("answer"), 10, 2);
        }
    };
    string dir;
    auto agent = logged("compaction", mock, dir);
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    agent.compactionSummaryDag = true;
    agent.summaryDagBudgetBytes = 100;
    foreach (i; 0 .. 5)
    {
        agent.run("step " ~ i.to!string, new NullEvents);
        auto mode = ctx.CompactionMode.smart;
        CompactReport report;
        assert(agent.compact(report, CompactTrigger.manual, &mode));
    }
    assert(summaries >= 1 && condensations >= 1, "both kinds of call were made");
    size_t compactionRecords;
    foreach (r; usageRecords(agent)) if (r["source"].str == "compaction") ++compactionRecords;
    assert(compactionRecords == summaries + condensations, compactionRecords.to!string);
    assertExactlyOnce(agent);
}
