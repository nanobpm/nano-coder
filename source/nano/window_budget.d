/// The context-window budget (issue #651): which window a session works in
/// and where it came from, when auto-compaction is due, how many output
/// tokens a request asks for, and the usage anchor, compaction floor and
/// learned limits those rules read. Kept apart from the agent loop so its
/// decisions are testable without one; it does no I/O and holds no reference
/// to the client, the probe or the messages: the caller passes in the
/// capabilities, the model name, the configured `max_tokens` and the token
/// estimate.
module nano.window_budget;
@safe:
pure:

import nano.arith : clampToLong, saturatingAdd, saturatingSub, trySize;
import nano.option : orElse;
import nano.llm : Capabilities;
import ctx = nano.context;

/// A `context_window` from the configuration and which key set it.
struct ConfiguredWindow
{
    size_t tokens;
    string source;
}

/// The context-window budget an `Agent` holds (issue #651).
struct WindowBudget
{
    /// Compact automatically past `autoCompactThreshold` of the window.
    bool autoCompact = true;
    double autoCompactThreshold = 0.8;

    /// The configured `context_window` (0: none), and whether the top-level
    /// key or the provider's set it (`contextWindowSource`'s source).
    size_t configuredWindow;
    string configuredWindowSource = "context_window in config";

    /// Learned from a context-overflow error (0: none).
    size_t learnedWindow;
    /// An output cap learned from a provider error (0 = none); /model resets it.
    long learnedMaxOutput;

    /// Usage-anchored estimate: messages[0 .. calibLen] cost `calibTokens`.
    size_t calibLen, calibTokens;
    /// Tokens right after the last compaction: no auto-compaction until the
    /// context has grown a tenth of the window past it (no compaction loops).
    size_t compactFloor;

    /// `autoCompactThreshold` clamped to the effective 0.1–0.99 range
    /// (a NaN falls back to the 0.8 default). Every reader that reports or
    /// acts on the threshold goes through this, so a configured out-of-range
    /// value can never yield a negative or overflowing token count.
    double effectiveAutoCompactThreshold() const pure nothrow @nogc
    {
        auto t = autoCompactThreshold;
        if (t != t) return 0.8;
        return t < 0.1 ? 0.1 : t > 0.99 ? 0.99 : t;
    }

    /// Set the configured window; an empty source keeps the previous one.
    void setConfiguredWindow(ConfiguredWindow w) pure nothrow @nogc
    {
        configuredWindow = w.tokens;
        if (w.source.length) configuredWindowSource = w.source;
    }

    /// The context window and where it came from: configured, reported by
    /// the endpoint, known for `model`, or the default; a learned window
    /// replaces it only when strictly lower. The source text is shown to the
    /// user.
    ConfiguredWindow contextWindowSource(const ref Capabilities caps, string model) const pure
    {
        ConfiguredWindow w;
        if (configuredWindow) w = ConfiguredWindow(configuredWindow, configuredWindowSource);
        else if (caps.window) w = ConfiguredWindow(caps.window, "reported by the endpoint (" ~ caps.windowSource ~ ")");
        else if (const m = ctx.windowForModel(model)) w = ConfiguredWindow(m, "known for the model name");
        else w = ConfiguredWindow(ctx.defaultContextWindow, "default");
        if (learnedWindow && learnedWindow < w.tokens) w = ConfiguredWindow(learnedWindow, "learned from a context-overflow error");
        return w;
    }

    /// `contextWindowSource` without building its source text.
    size_t contextWindow(const ref Capabilities caps, string model) const pure
    {
        size_t w = configuredWindow ? configuredWindow
            : caps.window ? caps.window
            : ctx.windowForModel(model) ? ctx.windowForModel(model)
            : ctx.defaultContextWindow;
        return learnedWindow && learnedWindow < w ? learnedWindow : w;
    }

    /// The output budget for a configured `max_tokens` (0: unset) before the
    /// learned cap: the configured value, the endpoint's cap, a known cap for
    /// `model`, or the large default.
    long baseMaxTokensFor(long configured, const ref Capabilities caps, string model) const pure
    {
        return configured > 0 ? configured
            : caps.maxOutput ? clampToLong(caps.maxOutput)
            : ctx.outputLimitForModel(model) ? clampToLong(ctx.outputLimitForModel(model))
            : ctx.defaultMaxOutputTokens;
    }

    /// `baseMaxTokensFor`, never above a cap learned from an error.
    long effectiveMaxTokensFor(long configured, const ref Capabilities caps, string model) const pure
    {
        const base = baseMaxTokensFor(configured, caps, model);
        return learnedMaxOutput > 0 && learnedMaxOutput < base ? learnedMaxOutput : base;
    }

    /// A cap learned from a provider error is what lowers the output budget
    /// now (shown as the reason in `/settings`).
    bool learnedCapBinding(long configured, const ref Capabilities caps, string model) const pure
    {
        return learnedMaxOutput > 0 && learnedMaxOutput < baseMaxTokensFor(configured, caps, model);
    }

    /// The endpoint's prompt-only cap is in force (Copilot `max_prompt_tokens`).
    bool promptCapped(const ref Capabilities caps) const pure nothrow @nogc
    {
        return !configuredWindow && caps.promptCap && caps.window
            && (!learnedWindow || learnedWindow >= caps.window);
    }

    /// The combined prompt + output window to enforce alongside a prompt cap (0 = none).
    size_t combinedWindow(const ref Capabilities caps) const pure nothrow @nogc
    {
        auto a = caps.totalWindow;
        if (a && learnedWindow) return a < learnedWindow ? a : learnedWindow;
        return a ? a : learnedWindow;
    }

    /// Past the auto-compaction threshold (or too close to the window for the
    /// output reservation) at `tokens`, with the output budget `outputBase`
    /// already resolved. Never when `autoCompact` is off, and not before the
    /// context has grown a tenth of the window past the compaction floor.
    bool overThresholdWith(size_t tokens, size_t outputBase, const ref Capabilities caps, string model) const pure
    {
        if (!autoCompact) return false;
        auto threshold = effectiveAutoCompactThreshold;
        auto window = contextWindow(caps, model);
        auto outputReserve = outputBase < ctx.minOutputReserve ? outputBase : ctx.minOutputReserve;
        auto capped = promptCapped(caps);
        // A prompt-only cap: output doesn't use up the window, so only the
        // estimation margin is set aside from it.
        auto reserved = capped ? ctx.outputMargin(window)
            : saturatingAdd(outputReserve, ctx.outputMargin(window));
        double limit = window * threshold;
        auto headroom = saturatingSub(window, reserved);
        if (headroom && headroom < limit) limit = headroom;
        if (capped)
        {
            // The combined prompt + output window still has to hold the output.
            auto combined = combinedWindow(caps);
            auto room = saturatingSub(combined, saturatingAdd(outputReserve, ctx.outputMargin(combined)));
            if (combined && room < limit) limit = room;
        }
        return tokens > limit && tokens > saturatingAdd(compactFloor, window / 10);
    }

    /// `max_tokens` for the next request: the output budget `maxTokens`
    /// (raised to at least 1) lowered so the prompt of `estimate` tokens
    /// plus the output fits the window, or the combined window when the
    /// prompt cap is in force (sent as is when there is none). Never below 1.
    long requestMaxTokens(long maxTokens, size_t estimate, const ref Capabilities caps, string model) const pure
    {
        if (maxTokens < 1) maxTokens = 1;
        if (promptCapped(caps))
        {
            auto combined = combinedWindow(caps);
            if (!combined) return maxTokens;
            auto usedC = saturatingAdd(estimate, ctx.outputMargin(combined));
            long roomC = clampToLong(saturatingSub(combined, usedC));
            auto c = maxTokens < roomC ? maxTokens : roomC;
            return c < 1 ? 1 : c;
        }
        auto window = contextWindow(caps, model);
        auto used = saturatingAdd(estimate, ctx.outputMargin(window));
        long room = clampToLong(saturatingSub(window, used));
        auto n = maxTokens < room ? maxTokens : room;
        return n < 1 ? 1 : n;
    }

    /// Anchor the estimate to a reply's reported usage: the first `len`
    /// messages (including the reply about to be pushed) cost its input plus
    /// output tokens. A reply reporting no input tokens leaves it unchanged.
    /// The nonnegative operands are converted separately and summed with
    /// saturation: a malformed pair such as long.max + 1 would overflow the
    /// signed addition, and the clamped anchor only makes later estimates
    /// read high.
    void anchorToUsage(size_t len, long inputTokens, long outputTokens) pure nothrow @nogc
    {
        if (inputTokens <= 0) return;
        calibLen = len;
        calibTokens = saturatingAdd(trySize(inputTokens).orElse(size_t(0)), trySize(outputTokens).orElse(size_t(0)));
    }

    /// Drop the usage anchor (the text it counted changed).
    void dropAnchor() pure nothrow @nogc { calibLen = calibTokens = 0; }

    /// Learn a window from a context-overflow error: at least 1,000 tokens.
    void learnWindow(size_t tokens) pure nothrow @nogc { learnedWindow = tokens > 1_000 ? tokens : 1_000; }

    /// Learn an output cap from a provider's output-limit rejection.
    void learnOutputCap(long cap) pure nothrow @nogc { learnedMaxOutput = cap; }

    /// A compaction replaced the messages the anchor counted: clear its
    /// length and return the old one, for `restoreAnchorLength` should the
    /// compaction fail before it is persisted.
    size_t foldAnchor() pure nothrow @nogc
    {
        const len = calibLen;
        calibLen = 0;
        return len;
    }

    /// Undo `foldAnchor` (a compaction failed before it was persisted).
    void restoreAnchorLength(size_t len) pure nothrow @nogc { calibLen = len; }

    /// A compaction finished at `tokensAfter` tokens: the new floor.
    void recordCompaction(size_t tokensAfter) pure nothrow @nogc { compactFloor = tokensAfter; }

    /// Another conversation (a resumed or a new session): no anchor, no floor.
    void resetConversation() pure nothrow @nogc
    {
        calibLen = calibTokens = 0;
        compactFloor = 0;
    }

    /// Another model: what was learned about the old one doesn't apply.
    void resetModel() pure nothrow @nogc
    {
        learnedWindow = 0;
        learnedMaxOutput = 0;
    }
}

unittest
{
    WindowBudget b;
    Capabilities caps;
    ConfiguredWindow w(string model) { return b.contextWindowSource(caps, model); }
    assert(w("llama") == ConfiguredWindow(128_000, "default"));
    assert(w("claude-x") == ConfiguredWindow(200_000, "known for the model name"));
    caps.window = 60_000;
    caps.windowSource = "max_model_len";
    assert(w("claude-x") == ConfiguredWindow(60_000, "reported by the endpoint (max_model_len)"));
    b.setConfiguredWindow(ConfiguredWindow(50_000, "provider context_window"));
    assert(w("claude-x") == ConfiguredWindow(50_000, "provider context_window"));
    b.setConfiguredWindow(ConfiguredWindow(40_000, ""));
    assert(w("x") == ConfiguredWindow(40_000, "provider context_window"));
    foreach (l; [40_000UL, 50_000UL]) { b.learnedWindow = l; assert(w("x") == ConfiguredWindow(40_000, "provider context_window")); }
    b.learnedWindow = 39_999;
    assert(w("x") == ConfiguredWindow(39_999, "learned from a context-overflow error"));
    assert(b.contextWindow(caps, "x") == 39_999);
}

unittest
{
    WindowBudget b;
    foreach (t, want; [0.1: 0.1, 0.05: 0.1, -1.0: 0.1, 0.5: 0.5, 0.99: 0.99, 1.5: 0.99])
    {
        b.autoCompactThreshold = t;
        assert(b.effectiveAutoCompactThreshold == want);
    }
    b.autoCompactThreshold = double.nan;
    assert(b.effectiveAutoCompactThreshold == 0.8);
}

unittest
{
    // When to compact: threshold, output reserve, floor, off.
    WindowBudget b;
    Capabilities caps;
    b.configuredWindow = 10_000;
    assert(!b.overThresholdWith(8_000, 1_000, caps, "") && b.overThresholdWith(8_001, 1_000, caps, ""));
    b.autoCompactThreshold = 0.99;
    assert(!b.overThresholdWith(8_800, 1_000, caps, "") && b.overThresholdWith(8_801, 1_000, caps, ""));
    b.configuredWindow = 1_000_000;
    assert(!b.overThresholdWith(975_904, 8_192, caps, "") && b.overThresholdWith(975_905, 8_192, caps, ""));
    assert(!b.overThresholdWith(975_905, 4_095, caps, "") && b.overThresholdWith(975_906, 4_095, caps, ""));
    b.recordCompaction(900_000);
    assert(!b.overThresholdWith(975_905, 4_095, caps, "") && b.overThresholdWith(1_000_001, 4_095, caps, ""));
    b.recordCompaction(size_t.max);
    assert(!b.overThresholdWith(size_t.max, 4_095, caps, ""));
    b.recordCompaction(0);
    b.autoCompact = false;
    assert(!b.overThresholdWith(size_t.max, 0, caps, ""));
    // A prompt-only cap: only the margin is set aside from it.
    WindowBudget p;
    caps.window = 100_000;
    caps.promptCap = true;
    p.autoCompactThreshold = 0.99;
    assert(!p.overThresholdWith(93_905, 8_192, caps, "") && !p.overThresholdWith(98_000, 8_192, caps, ""));
    assert(p.overThresholdWith(98_001, 8_192, caps, ""));
    // A combined window still reserves the output: 102,000 - 4,096 - 2,040.
    caps.totalWindow = 102_000;
    assert(!p.overThresholdWith(95_864, 8_192, caps, "") && p.overThresholdWith(95_865, 8_192, caps, ""));
    // A combined window too small for the reserve: always due past the floor.
    caps.totalWindow = 1_000;
    assert(p.overThresholdWith(10_001, 8_192, caps, ""));
    // A learned window below the prompt cap ends it: output is reserved again.
    caps.totalWindow = 0;
    p.learnedWindow = 50_000;
    assert(!p.promptCapped(caps));
    assert(!p.overThresholdWith(44_904, 8_192, caps, "") && p.overThresholdWith(44_905, 8_192, caps, ""));
}

unittest
{
    // The output budget and the learned cap.
    WindowBudget b;
    Capabilities caps;
    assert(b.effectiveMaxTokensFor(0, caps, "llama") == 32_768);
    assert(b.effectiveMaxTokensFor(0, caps, "gpt-4o-mini") == 16_384);
    caps.maxOutput = 7_000;
    assert(b.effectiveMaxTokensFor(0, caps, "gpt-4o-mini") == 7_000);
    assert(b.effectiveMaxTokensFor(5_000, caps, "gpt-4o-mini") == 5_000 && !b.learnedCapBinding(5_000, caps, ""));
    b.learnOutputCap(4_999);
    assert(b.effectiveMaxTokensFor(5_000, caps, "") == 4_999 && b.learnedCapBinding(5_000, caps, ""));
    b.learnOutputCap(5_000);
    assert(b.effectiveMaxTokensFor(5_000, caps, "") == 5_000 && !b.learnedCapBinding(5_000, caps, ""));
    b.learnOutputCap(-1);
    assert(b.effectiveMaxTokensFor(5_000, caps, "") == 5_000 && !b.learnedCapBinding(5_000, caps, ""));
}

unittest
{
    // The max_tokens sent.
    WindowBudget b;
    Capabilities caps;
    b.configuredWindow = 3_000;
    assert(b.requestMaxTokens(16_384, 1_000, caps, "") == 3_000 - 1_060);
    assert(b.requestMaxTokens(100, 1_000, caps, "") == 100);
    assert(b.requestMaxTokens(0, 1_000, caps, "") == 1 && b.requestMaxTokens(-5, 1_000, caps, "") == 1);
    assert(b.requestMaxTokens(16_384, 5_000, caps, "") == 1);
    // Prompt-capped: the combined window, or as is when there is none.
    b.configuredWindow = 0;
    caps.window = 100;
    caps.promptCap = true;
    assert(b.promptCapped(caps) && b.combinedWindow(caps) == 0);
    assert(b.requestMaxTokens(16_384, 1_000, caps, "") == 16_384);
    caps.totalWindow = 3_000;
    assert(b.requestMaxTokens(16_384, 1_000, caps, "") == 3_000 - 1_060);
    b.learnedWindow = 2_000;
    assert(b.combinedWindow(caps) == 2_000 && b.requestMaxTokens(16_384, 1_000, caps, "") == 2_000 - 1_040);
    caps.totalWindow = 0;
    assert(b.combinedWindow(caps) == 2_000);
    caps.totalWindow = 1;
    assert(b.requestMaxTokens(16_384, 1_000, caps, "") == 1);
    // A learned window below the cap ends it.
    b.learnedWindow = 99;
    assert(!b.promptCapped(caps));
    b.learnedWindow = 0;
    b.configuredWindow = 5_000;
    assert(!b.promptCapped(caps));
}

unittest
{
    // The anchor, learning and the resets.
    WindowBudget b;
    b.anchorToUsage(5, 0, 50);
    assert(b.calibLen == 0 && b.calibTokens == 0);
    b.anchorToUsage(5, 300, 20);
    assert(b.calibLen == 5 && b.calibTokens == 320);
    b.anchorToUsage(7, long.max, long.max);
    assert(b.calibLen == 7 && b.calibTokens == size_t(long.max) * 2);
    const saved = b.foldAnchor();
    assert(saved == 7 && b.calibLen == 0 && b.calibTokens == size_t(long.max) * 2);
    b.restoreAnchorLength(saved);
    assert(b.calibLen == 7);
    b.recordCompaction(1_234);
    b.learnWindow(10);
    b.learnOutputCap(900);
    assert(b.learnedWindow == 1_000 && b.learnedMaxOutput == 900);
    b.learnWindow(50_000);
    assert(b.learnedWindow == 50_000);
    b.dropAnchor();
    assert(b.calibLen == 0 && b.calibTokens == 0 && b.compactFloor == 1_234);
    b.anchorToUsage(3, 10, 0);
    b.resetModel();
    assert(b.learnedWindow == 0 && b.learnedMaxOutput == 0 && b.calibLen == 3 && b.compactFloor == 1_234);
    b.learnWindow(5_000);
    b.resetConversation();
    assert(b.calibLen == 0 && b.calibTokens == 0 && b.compactFloor == 0 && b.learnedWindow == 5_000);
}
