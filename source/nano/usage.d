/// The session's usage counters: what the model calls cost so far, for the
/// status line, `/cost`, ACP and a parent agent's totals. Kept apart from the
/// agent loop so the arithmetic is testable without one.
module nano.usage;
@safe:
pure:

import nano.llm : TokenUsage;

/// Running usage totals of one session, and the last reply's own usage.
struct UsageMeter
{
    /// The usage of the last successful turn reply: what sizes the context.
    /// Set by the agent loop, not by `recordUsage`, which also counts retried,
    /// aborted, summary and sub-agent requests.
    TokenUsage lastUsage;
    /// Session token totals.
    ulong sessionInputTokens, sessionOutputTokens;
    /// Whether any provider reported AI Credits this session.
    bool hasSessionAic;
    /// AI Credits used this session; meaningful once `hasSessionAic`.
    double sessionAic = 0;
    /// How many model calls (sub-agents included) reported AI Credits this
    /// session, so a turn reporting zero credits is told apart from one reporting none.
    ulong aicReports;
    /// Model requests interrupted (cancelled or a broken stream) before the
    /// provider reported usage: left out of the totals, never estimated.
    size_t uncountedRequests;

    /// Add one request's reported usage to the session totals. `lastUsage`
    /// is left alone: not every counted request sizes the context.
    void recordUsage(TokenUsage u) pure nothrow @nogc
    {
        sessionInputTokens += u.inputTokens;
        sessionOutputTokens += u.outputTokens;
        if (u.hasAic)
        {
            hasSessionAic = true;
            sessionAic += u.aic;
            aicReports++;
        }
    }

    /// Zero the session totals, as a new or resumed session starts counting
    /// from scratch. `lastUsage` survives: a caller that also drops the
    /// conversation clears it separately.
    void resetSessionCounters() pure nothrow @nogc
    {
        sessionInputTokens = 0;
        sessionOutputTokens = 0;
        hasSessionAic = false;
        sessionAic = 0;
        aicReports = 0;
        uncountedRequests = 0;
    }
}

// Without AI Credits only the token totals move.
unittest
{
    UsageMeter m;
    m.recordUsage(TokenUsage(10, 5, 3));
    m.recordUsage(TokenUsage(20, 1));
    assert(m.sessionInputTokens == 30 && m.sessionOutputTokens == 6);
    assert(!m.hasSessionAic && m.sessionAic == 0 && m.aicReports == 0);
    assert(m.uncountedRequests == 0 && m.lastUsage == TokenUsage.init);
}

// AI Credits add up over the calls that report them; the others don't count.
unittest
{
    UsageMeter m;
    m.recordUsage(TokenUsage(10, 5, 0, true, 0.25));
    m.recordUsage(TokenUsage(10, 5));
    m.recordUsage(TokenUsage(10, 5, 0, true, 0.5));
    assert(m.hasSessionAic && m.sessionAic == 0.75 && m.aicReports == 2);
    assert(m.sessionInputTokens == 30 && m.sessionOutputTokens == 15);
}

// A call reporting zero credits is still a report.
unittest
{
    UsageMeter m;
    m.recordUsage(TokenUsage(1, 1, 0, true, 0));
    assert(m.hasSessionAic && m.sessionAic == 0 && m.aicReports == 1);
}

// Uncounted requests stay out of the totals, and recording leaves them alone.
unittest
{
    UsageMeter m;
    m.uncountedRequests += 2;
    assert(m.sessionInputTokens == 0 && m.sessionOutputTokens == 0 && m.aicReports == 0);
    m.recordUsage(TokenUsage(7, 2));
    assert(m.uncountedRequests == 2 && m.sessionInputTokens == 7);
}

// A reset zeroes every session total but keeps the last reply's usage.
unittest
{
    UsageMeter m;
    m.lastUsage = TokenUsage(100, 9);
    m.recordUsage(TokenUsage(100, 9, 0, true, 1.5));
    m.uncountedRequests = 3;
    m.resetSessionCounters();
    UsageMeter fresh = { lastUsage: TokenUsage(100, 9) };
    assert(m == fresh);
}
