/// Agent Client Protocol server (`--acp`): JSON-RPC 2.0, one message per
/// line on stdin and stdout. Port of src/acp.rs.
///
/// Methods: `initialize`, `session/new`, `session/load`, `session/prompt`,
/// `session/set_name` (issue #300: `{name}` sets the handle, null clears it)
/// and `session/cancel`. Over ACP, prompts can run the slash commands
/// `/tools`, `/settings` and `/model <spec>`; any other `/…` prompt is
/// rejected rather than sent to the model, and `//…` sends a prompt that
/// starts with `/`. Turn progress goes out as `session/update` notifications.
///
/// A reader thread parses stdin. While a turn runs, it routes each message
/// itself, as Rust's `select!` does: `session/cancel` cancels the turn,
/// plain prompts steer it, and anything else is deferred until the turn ends.
/// Steers that miss the turn are queued as prompts in the position they
/// arrived (or dropped, with a `cancelled` reply, if the turn was cancelled).
module nano.acp;

@safe:
import nano.safeio : jsonText, jsonPretty;
import nano.clock : stdTimeNow;
import nano.arith : saturatingSub;
import nano.option : Option, some, none, match, ifSome, NotNull;

import nano.safeio : spawnDaemon, stdErr, stdOut, Shared, JoinHandle;

import std.json;
import std.format : format;
import std.string : strip, startsWith, indexOf;
import std.algorithm : canFind;
import core.atomic : atomicLoad, atomicStore;
import core.sync.mutex : Mutex;
import nano.agent;
import nano.claude_hooks : HookManager;
import nano.control;
import nano.llm;
import nano.session;
import nano.plan : Plan;

enum int protocolVersion = 1;

import nano.paths : debugQuote;
import nano.commands : isCommand;
import nano.thinking : wireValue, sessionSetting, label;
import nano.result : orThrow, unwrapErr, resultUnwrap = unwrap;
import nano.option : unwrap;
import peers = nano.peers;
import nano.queue : MessageQueue;
import nano.temperature : label;
import std.array : join;

/// Commands `handle` services over ACP. Reaching the slash fallback with one
/// of these means only its arguments were not accepted.
immutable string[] acpCommandRoots = ["/compact", "/settings", "/tools", "/plan", "/providers", "/model", "/subagents"];

JSONValue rpcResult(JSONValue id, JSONValue result) pure
{
    JSONValue m = ["jsonrpc": JSONValue("2.0")];
    m["id"] = id;
    m["result"] = result;
    return m;
}

JSONValue rpcError(JSONValue id, long code, string message) pure
{
    JSONValue m = ["jsonrpc": JSONValue("2.0")];
    m["id"] = id;
    m["error"] = JSONValue(["code": JSONValue(code), "message": JSONValue(message)]);
    return m;
}

private JSONValue get(JSONValue v, string key) pure
{
    if (v.type != JSONType.object) return JSONValue(null);
    if (auto p = key in v) return *p;
    return JSONValue(null);
}

private string getStr(JSONValue v, string key) pure
{
    auto x = get(v, key);
    return x.type == JSONType.string ? x.str : null;
}

/// The text of a `session/prompt`: its text content blocks, joined.
string promptText(JSONValue params) pure
{
    string out_;
    auto p = get(params, "prompt");
    if (p.type == JSONType.array)
        foreach (item; p.arrayNoRef) if (auto t = getStr(item, "text")) out_ ~= t;
    return out_;
}

/// A `//…` line is a prompt that starts with `/`: the text with one `/`
/// removed. null for other lines.
string unescapePrompt(string line) pure
{
    import std.string : stripLeft;
    auto t = line.stripLeft;
    return t.startsWith("//") ? t[1 .. $] : null;
}

/// Reject a slash prompt no command handled (a non-null note), or return
/// the turn text in `text`.
string enforceSlashInvariant(ref string text) pure
{
    auto trimmed = text.strip;
    if (isCommand(trimmed))
    {
        import nano.commands : rejection;
        // An unknown command gets its did-you-mean; a known one reaches here
        // only when ACP doesn't service it (or not with these arguments).
        if (auto r = rejection(trimmed)) return r;
        auto sp = trimmed.indexOf(' ');
        auto word = sp > 0 ? trimmed[0 .. sp] : trimmed;
        if (acpCommandRoots.canFind(word)) return format("Can't run %s over ACP", debugQuote(trimmed));
        return format("Can't run %s: this command is not available over ACP", word);
    }
    if (auto u = unescapePrompt(trimmed)) text = u;
    return null;
}

/// ACP `PromptResponse.usage` for one turn: the tokens the provider reported
/// between the turn's start and end (input, output), summed over its model
/// calls. A null JSON value when the provider reported nothing (the field is
/// optional in ACP). Counters reset mid-turn by /clear never go negative.
///
/// Extension: when a provider reported AI Credits during the turn (the
/// session's count of credit reports changed, so a reported zero still
/// counts), the credits used are added as `usage._meta.aic` so
/// standard ACP clients ignore them. Sub-agent credits are included, as
/// finished sub-agents roll their usage into the session counters.
JSONValue turnUsage(const ulong[2] before, const ulong[2] after, const AicTotal aicBefore = AicTotal.init,
    const AicTotal aicAfter = AicTotal.init) pure
{
    auto input = saturatingSub(after[0], before[0]);
    auto output = saturatingSub(after[1], before[1]);
    immutable credits = aicAfter.reports != aicBefore.reports;
    if (input == 0 && output == 0 && !credits) return JSONValue(null);
    auto usage = JSONValue(["inputTokens": input, "outputTokens": output, "totalTokens": input + output]);
    if (credits)
    {
        // A /clear mid-turn resets the session total: count what follows it.
        immutable delta = aicAfter.reports > aicBefore.reports && aicAfter.aic >= aicBefore.aic
            ? aicAfter.aic - aicBefore.aic : aicAfter.aic;
        usage["_meta"] = JSONValue(["aic": delta]);
    }
    return usage;
}

/// A session's AI Credits total and how many model calls reported credits.
struct AicTotal
{
    /// The number of credit reports so far.
    ulong reports;
    /// The credits used.
    double aic = 0;
}

// rust: acp.rs::turn_usage_is_the_delta_of_the_session_counters
unittest
{
    assert(turnUsage([1_000, 50], [13_087, 54]) == JSONValue(["inputTokens": 12_087UL, "outputTokens": 4UL, "totalTokens": 12_091UL]));
    assert(turnUsage([10, 5], [10, 5]).type == JSONType.null_, "nothing reported, no usage field");
    assert(turnUsage([10, 5], [3, 7]) == JSONValue(["inputTokens": 0UL, "outputTokens": 2UL, "totalTokens": 2UL]));
}

// AI Credits: the turn's delta under `_meta.aic`, omitted when none reported.
unittest
{
    import std.math : isClose;
    // No provider reported credits: no `_meta`.
    assert("_meta" !in turnUsage([0, 0], [10, 2], AicTotal(), AicTotal()));
    // First credits this session.
    auto u = turnUsage([0, 0], [10, 2], AicTotal(), AicTotal(1, 0.25));
    assert(u["inputTokens"].get!ulong == 10 && isClose(u["_meta"]["aic"].get!double, 0.25));
    // The delta over an earlier total.
    u = turnUsage([10, 2], [30, 4], AicTotal(1, 0.25), AicTotal(2, 0.75));
    assert(isClose(u["_meta"]["aic"].get!double, 0.5));
    // No credit report this turn (the session total is sticky): omitted.
    assert("_meta" !in turnUsage([10, 2], [30, 4], AicTotal(1, 0.25), AicTotal(1, 0.25)));
    // An explicit zero report: included as 0.
    u = turnUsage([10, 2], [30, 4], AicTotal(1, 0.25), AicTotal(2, 0.25));
    assert(u["_meta"]["aic"].get!double == 0);
    // Credits with no tokens: usage still carries the three counts (ACP requires them).
    u = turnUsage([10, 2], [10, 2], AicTotal(1, 0.25), AicTotal(2, 0.5));
    assert(u["totalTokens"].get!ulong == 0 && isClose(u["_meta"]["aic"].get!double, 0.25));
    // Reset mid-turn by /clear: counts what follows.
    u = turnUsage([10, 2], [5, 1], AicTotal(3, 0.75), AicTotal(1, 0.1));
    assert(isClose(u["_meta"]["aic"].get!double, 0.1));
}

// A turn whose credits come only from a sub-agent: its usage rolls into the
// parent's session counters, so the turn's usage reports it.
unittest
{
    import std.math : isClose;
    import nano.subagent : SubResult;
    SubResult r;
    r.hasAic = true;
    r.aic = 0.4;
    auto tu = r.usage;
    auto u = turnUsage([100, 10], [400, 40], AicTotal(),
        AicTotal(tu.hasAic ? 1 : 0, tu.aic));
    assert(u["totalTokens"].get!ulong == 330 && isClose(u["_meta"]["aic"].get!double, 0.4));
}

/// Whether `msg` is a JSON-RPC 2.0 request or notification.
bool isJsonRpcRequest(JSONValue msg) pure
{
    return getStr(msg, "jsonrpc") == "2.0" && getStr(msg, "method") !is null;
}

enum DuringTurn { cancel, steer, subagents, defer }

/// How a message arriving mid-turn is routed; `steerText` is set for steer,
/// and is "on" or "off" for subagents (`/subagents on|off` without --save,
/// applied from the turn's next model request).
DuringTurn classifyDuringTurn(JSONValue msg, string active, out string steerText) pure
{
    auto params = get(msg, "params");
    auto requested = getStr(params, "sessionId");
    bool forActive = requested is null || requested == active;
    auto method = getStr(msg, "method");
    if (method == "session/cancel" && forActive) return DuringTurn.cancel;
    if (method == "session/prompt" && forActive)
    {
        auto text = promptText(params);
        auto trimmed = text.strip;
        if (!trimmed.length) return DuringTurn.defer;
        auto u = unescapePrompt(trimmed);
        if (isCommand(trimmed))
        {
            import nano.turn_commands : splitCmd, timing, Timing;
            auto p = splitCmd(trimmed);
            if (p[0] == "/subagents" && timing(trimmed) == Timing.nextStep)
            {
                steerText = p[1];
                return DuringTurn.subagents;
            }
            return DuringTurn.defer;
        }
        steerText = u !is null ? u : text;
        return DuringTurn.steer;
    }
    return DuringTurn.defer;
}

/// The ACP tool kind, for client display.
string toolKind(string name) pure
{
    switch (name)
    {
    case "bash": return "execute";
    case "read_file": return "read";
    case "grep", "glob": return "search";
    case "write_file", "edit_file", "apply_patch": return "edit";
    case "plan_add", "plan_update", "plan_show", "report_outcome": return "think";
    default: return "other";
    }
}

private JSONValue textBlock(string t) pure { return JSONValue(["type": JSONValue("text"), "text": JSONValue(t)]); }

/// What the server needs from the host program.
struct Host
{
    /// The system prompt for a session in `cwd`.
    string delegate(string cwd) systemPrompt;
    /// Build a client for `provider/model`; throws on a bad spec.
    LLMClient delegate(string spec) makeClient;
    /// Session logs live here; null disables session/load and logging.
    string sessionDir;
    string version_;
    /// Load the user hooks for a session in `cwd` (null = no hooks).
    HookManager delegate(string cwd) loadHooks;
    /// `_meta` for session/new and session/load: loaded instruction files,
    /// on-demand rules, skills and warnings (called after `systemPrompt`).
    JSONValue delegate() sessionMeta;
    /// Configured and preset provider names, for `/providers`.
    string[] delegate() providerNames;
    /// The system prompt for `cwd` rendered for plan or normal mode, so a
    /// loaded session's restored mode gets matching guidance (null: keep the
    /// prompt `systemPrompt` rendered).
    string delegate(string cwd, bool plan) modeSystemPrompt;
    /// The mode `systemPrompt` renders for (the startup `--plan`).
    bool plan;
    /// Whether a saved `provider/model` names a provider still configured
    /// (null: assume it does).
    bool delegate(string spec) savedModelKnown;
    /// The canonical `provider/model` form of a verbatim model spec (a bare
    /// model or alias in a session header). Null: the spec as given.
    string delegate(string spec) canonicalModel;
    /// The configured context window for a model spec's provider (null: the
    /// startup window).
    ConfiguredWindow delegate(string spec) windowFor;
    /// The provider's own context window for a model spec, ignoring the
    /// top-level one: what a session's `context_window = 0` ("from
    /// provider/model") restores. Null: the startup window.
    ConfiguredWindow delegate(string spec) providerWindowFor;
    /// Told the window a loaded session restores (`recorded` >= 0; 0 or
    /// `fromProvider`: the provider's own), so the host's config, and the
    /// sub-agent budgets frozen from it, follow the live window. Null: none.
    void delegate(long recorded, bool fromProvider) sessionWindowRestored;
    /// Told a session reset (new or load), before the next window is
    /// resolved, so the host drops a previous session's window override and
    /// re-freezes sub-agent budgets from its startup config. Null: none.
    void delegate() sessionWindowReset;
    /// The configured `model` and `system_prompt`, for `/settings`.
    string configModel, configSystemPrompt;
    /// The effective sandbox mode and its source, for `/settings` (#118).
    string sandboxMode, sandboxSource;
    /// Write `subagents = on` to the user config (`/subagents on|off --save`);
    /// returns where it saved or why it could not (starting "could not").
    /// Null: --save is refused.
    string delegate(bool on) saveSubagents;
    /// "Updated X → Y" and what changed (#282), sent once as an info notice
    /// after the first session/new or session/load; null for none.
    string releaseNotice;
    /// Inter-session messages (issue #272): this session listens and offers
    /// `session_send`; incoming messages are shown to the client as user
    /// input with the label. ACP opt-in only (`--session-messages` or
    /// `acp_session_messages`, issue #347), never the interactive
    /// `session_messages`: see `acpSessionMessages`.
    bool sessionMessages;
    /// Ask the client before accepting an incoming message
    /// (`session_messages_confirm`, default true). ACP has no question
    /// channel, so a message under confirm is declined with a note.
    bool sessionMessagesConfirm = true;
    /// Called before each prompt's turn: picks up between-turn changes
    /// (edited skills) and rebuilds the system prompt if they changed it.
    /// Returns a notice for the client (sent as `_nano/notice`, outside the
    /// model's context), or null when nothing changed.
    string delegate() beforePrompt;
    /// Keep the state `systemPrompt` replaces (skills, instructions, output
    /// style); the result puts it back as it was, reading no files. Null:
    /// there is none.
    void delegate() @safe delegate() @safe keepPromptState;
    /// The output style in use (issue #90), recorded in each session's log.
    /// Null: none is recorded.
    string delegate() outputStyle;
    /// Why a session in this directory can't start, when `--output-style`
    /// names a style it doesn't have, or null. Asked before anything changes.
    string delegate(string cwd) checkOutputStyle;
    /// `--name` (issue #300): the handle a new or loaded session takes.
    string name;
}

/// Input id for idempotent prompts: `messageId`, or `_meta.inputId`.
string inputId(JSONValue params) pure
{
    if (params.type != JSONType.object) return null;
    auto v = "messageId" in params.objectNoRef;
    if (v is null)
        if (auto m = "_meta" in params.objectNoRef)
            if (m.type == JSONType.object) v = "inputId" in m.objectNoRef;
    return v !is null && v.type == JSONType.string && v.str.length ? v.str : null;
}

unittest
{
    assert(inputId(parseJSON(`{"messageId": "m1", "_meta": {"inputId": "i"}}`)) == "m1");
    assert(inputId(parseJSON(`{"_meta": {"inputId": "i"}}`)) == "i");
    assert(inputId(parseJSON(`{"messageId": ""}`)) is null);
    assert(inputId(parseJSON(`{}`)) is null);
}

/// Message routing shared by the stdin reader thread and the turn loop: a
/// sendable handle (copies share one state). Messages wait as JSON text;
/// during a turn, cancels and steers bypass the queue.
struct AcpRouter
{
    import nano.safeio : Shared;
    private static struct State
    {
        immutable(string)[] items; /// queued messages, as JSON text
        bool eof, turnActive, sawValid, poked;
        string sessionId;
        immutable(size_t)[] steerMarks; /// queue length when each steer arrived
    }
    private Shared!State state;
    private NotNull!(shared TurnControl) control;

    /// Routing for `control` (the agent's).
    static AcpRouter make(shared TurnControl control) { return AcpRouter(Shared!State.make, NotNull!(shared TurnControl)(atomicLoad(control))); }

    /// Route one input line. Returns a reply to send at once (a cancel's
    /// result), or null.
    string receive(string line)
    {
        auto l = line.strip;
        if (!l.length) return null;
        JSONValue msg;
        try msg = parseJSON(l);
        catch (Exception e)
        {
            auto seen = state.get.sawValid;
            stdErr.writeln(seen ? "ACP parse error: " ~ e.msg
                : "input doesn't look like ACP JSON-RPC (expected JSON-RPC 2.0, one message per line): " ~ e.msg);
            return null;
        }
        immutable valid = isJsonRpcRequest(msg);
        auto ctl = atomicLoad(control);
        return state.update!string((ref State st) {
            if (valid) st.sawValid = true;
            if (st.turnActive)
            {
                string steerText;
                final switch (classifyDuringTurn(msg, st.sessionId, steerText))
                {
                case DuringTurn.cancel:
                    ctl.cancel();
                    auto id = get(msg, "id");
                    return id.type != JSONType.null_ ? rpcResult(id, JSONValue(string[string].init)).toString : null;
                case DuringTurn.steer:
                    st.steerMarks ~= st.items.length;
                    ctl.steer(Steer(steerText, get(msg, "id")));
                    return null;
                case DuringTurn.subagents:
                    ctl.requestSubagents(steerText == "on");
                    auto sid = get(msg, "id");
                    if (sid.type == JSONType.null_) return null;
                    JSONValue b = ["stopReason": "end_turn"];
                    b["queued"] = true;
                    b["text"] = "Sub-agents " ~ steerText ~ " queued; applies from the agent's next model request";
                    return rpcResult(sid, b).toString;
                case DuringTurn.defer:
                    break;
                }
            }
            st.items ~= l;
            return null;
        });
    }

    /// Input has ended.
    void close() { state.update((ref State st) { st.eof = true; }); }

    /// The next queued message (waits); false at end of input.
    bool pop(out JSONValue m)
    {
        bool woken;
        while (pop(m, woken)) if (!woken) return true;
        return false;
    }

    /// As `pop`, but also returns (with `woken` set and no message) when
    /// `wake` was called, so the caller can handle a peer delivery.
    bool pop(out JSONValue m, out bool woken)
    {
        bool w;
        auto text = state.await!string((ref const State st) => st.items.length || st.eof || st.poked, (ref State st) {
            if (st.poked && !st.items.length && !st.eof) { st.poked = false; w = true; return ""; }
            st.poked = false;
            if (!st.items.length) return string.init;
            auto t = st.items[0];
            st.items = st.items[1 .. $];
            return t;
        });
        if (w) { woken = true; return true; }
        if (text is null) return false;
        m = parseJSON(text);
        return true;
    }

    /// Wake a waiting `pop` (a peer delivery is ready).
    void wake() { state.update((ref State st) { st.poked = true; }); }

    /// Whether any valid JSON-RPC request arrived.
    bool sawValid() { return state.get.sawValid; }

    /// The session cancels and steers are matched against.
    void sessionId(string id) { state.update((ref State st) { st.sessionId = id; }); }

    /// A turn starts: cancels and steers now go to it.
    void startTurn()
    {
        auto ctl = atomicLoad(control);
        state.update((ref State st) {
            ctl.startTurn();
            st.steerMarks = null;
            st.turnActive = true;
        });
    }

    /// The turn ended: messages queue again. `finish` runs under the lock,
    /// so no message is routed meanwhile; it gets the queue (parsed), the
    /// steer marks and the session, and returns whether it changed the queue.
    void endTurn(scope bool delegate(ref JSONValue[] items, const(size_t)[] marks, string session) @safe finish)
    {
        state.update((ref State st) {
            st.turnActive = false;
            JSONValue[] items;
            foreach (t; st.items) items ~= parseJSON(t);
            if (!finish(items, st.steerMarks, st.sessionId)) return;
            immutable(string)[] back;
            foreach (m; items) back ~= m.jsonText;
            st.items = back;
        });
    }
}

/// The stdin reader (runs via `spawn`): routes each line, writing an
/// immediate reply straight to stdout.
private void readAcpStdin(AcpRouter router)
{
    // FdLineReader, not std.stdio: see its comment.
    auto input = FdLineReader(0);
    for (string line; (line = input.next()) !is null;)
        if (auto reply = router.receive(line)) writeStdoutLine(reply);
    // The client is gone: no one will read a running command's result, so
    // don't let it outlive the connection (issue #436).
    import nano.procreap : killLiveAtShutdown;
    killLiveAtShutdown();
    router.close();
}

/// One message to stdout (each line whole: `File` locks per call).
private void writeStdoutLine(string l)
{
    stdOut.writeln(l);
    stdOut.flush();
}

final class AcpServer : AgentEvents
{
    mixin AgentEventDefaults;
    private NotNull!Agent agent;
    private Host host;
    private void delegate(string line) writeLine_;
    private NotNull!Mutex outLock;
    private AcpRouter router;
    private string sessionId_;
    private size_t messageSeq;
    private bool releaseNoticeSent;
    // Defaults captured at server construction so `session/load` resets
    // runtime settings left by an earlier session before applying the loaded
    // session's `settings` records.
    private bool defaultSubagentsOn;
    private imported!"nano.context".CompactionMode defaultCompactionMode;
    private bool defaultAutoCompact;
    private double defaultAutoCompactThreshold;
    private ConfiguredWindow defaultConfiguredWindow;
    /// Inter-session messages (issue #272): the router draining the
    /// listener, and the listener itself (zero or one).
    private peers.PeerRouter peerRouter;
    private peers.PeerListener[] peerListener;
    /// Dials the configured machines while messages are on (issue #663).
    /// Kept over session changes: a link belongs to the machine.
    private imported!"nano.remotes".Remotes links;
    private bool linked;

    /// `writeLine` gets one JSON message per call (defaults to stdout).
    this(Agent agent, Host host, void delegate(string) @safe writeLine = null)
    {
        this.agent = agent;
        // The ACP orchestrator runs its own verification (Rust #158).
        agent.verifyBeforeComplete = false;
        defaultSubagentsOn = agent.subagentsOn;
        defaultCompactionMode = agent.compactionMode;
        defaultAutoCompact = agent.budget.autoCompact;
        defaultAutoCompactThreshold = agent.budget.autoCompactThreshold;
        defaultConfiguredWindow = ConfiguredWindow(agent.configuredWindow, agent.budget.configuredWindowSource);
        this.host = host;
        outLock = new Mutex;
        router = AcpRouter.make(agent.control.nonNull);
        peerRouter = peers.PeerRouter.make(agent.control.nonNull);
        peerRouter.confirm(host.sessionMessagesConfirm);
        peerRouter.confirmUnavailable(true);
        peerQueue = MessageQueue.make;
        agent.messaging.messagesOn = host.sessionMessages;
        writeLine_ = writeLine !is null ? writeLine : (string l) => writeStdoutLine(l);
        agent.onPlanChanged = () {
            JSONValue u = ["sessionUpdate": "plan"];
            u["entries"] = agent.plan.acpEntries;
            u["_meta"] = JSONValue(["plan": agent.plan.toJSON]);
            update(u);
        };
    }

    void send(JSONValue msg) { writeOut(msg.jsonText); }

    /// A bash "still running" heartbeat: a `session/update` the supervising
    /// worker sees on the JSON-RPC stream. It is not part of the model's
    /// context or any tool result — pure liveness, no token cost.
    void heartbeat(string line)
    {
        update(JSONValue(["sessionUpdate": JSONValue("agent_thought_chunk"), "content": textBlock(line)]));
    }

    /// The release notice, once per process: a `_nano/notice` notification
    /// (`level: "info"`), outside the model's context and the session log.
    private void sendReleaseNotice()
    {
        if (releaseNoticeSent || !host.releaseNotice.length) return;
        releaseNoticeSent = true;
        notify("_nano/notice", JSONValue(["sessionId": JSONValue(sessionId), "level": JSONValue("info"),
            "text": JSONValue(host.releaseNotice)]));
    }

    /// An info `_nano/notice` for between-turn changes (e.g. skills
    /// refreshed); nothing for empty text.
    private void sendNotice(string text)
    {
        if (!text.length) return;
        notify("_nano/notice", JSONValue(["sessionId": JSONValue(sessionId), "level": JSONValue("info"),
            "text": JSONValue(text)]));
    }

    private void writeOut(string line)
    {
        outLock.lock();
        scope (exit) outLock.unlock();
        writeLine_(line);
    }

    void notify(string method, JSONValue params)
    {
        JSONValue m = ["jsonrpc": JSONValue("2.0"), "method": JSONValue(method)];
        m["params"] = params;
        send(m);
    }

    private void update(JSONValue u)
    {
        JSONValue p = ["sessionId": sessionId is null ? JSONValue(null) : JSONValue(sessionId)];
        p["update"] = u;
        notify("session/update", p);
    }

    // ---- AgentEvents: progress becomes session/update ----

    void text(bool reasoning, string chunk) pure {}
    void usage(TokenUsage u) pure {}

    void userMessage(string t)
    {
        update(userChunk(t, agent.echoSender));
    }

    /// Echo input that came from another session (issue #347): a
    /// `user_message_chunk` whose `_meta.peer.fromSession` names the sender,
    /// so the client can tell it from its own user's input.
    private void peerUserMessage(string t, string senderId)
    {
        update(peerUserChunk(t, senderId));
    }

    /// Nothing to retract over ACP: the client has the streamed chunks.
    void responseRestarted() pure {}
    void generationStart() pure {}

    void assistantMessage(string t, string reasoning)
    {
        if (reasoning.length)
            update(JSONValue(["sessionUpdate": JSONValue("agent_thought_chunk"), "content": textBlock(reasoning)]));
        if (t.length)
            update(JSONValue(["sessionUpdate": JSONValue("agent_message_chunk"),
                "messageId": JSONValue(format("msg-%s", ++messageSeq)), "content": textBlock(t)]));
    }

    void toolStart(const ref ToolCall call)
    {
        if (call.name == "bash") takeBashUsage(); // also clear stale data before a denied call
        JSONValue u = ["sessionUpdate": JSONValue("tool_call"), "toolCallId": JSONValue(call.id),
            "title": JSONValue(call.name), "kind": JSONValue(toolKind(call.name)), "status": JSONValue("in_progress")];
        u["rawInput"] = parseJSON(call.arguments.jsonText);
        update(u);
    }

    private import nano.tools.bash : BashUsage, takeBashUsage;
    void toolEnd(const ref ToolCall call, string result, bool isError)
    {
        toolUpdate(call.id, result, isError, call.name == "bash" ? takeBashUsage() : BashUsage.init);
    }

    /// Sub-agent progress: an in-progress update on each `agent` call
    /// (a `tool_call` upsert, as later calls haven't started on the client).
    void subagents(const imported!"nano.subagent".SubProgress[] all)
    {
        import nano.subagent : progressLine;
        foreach (ref p; all)
        {
            // A call whose final result already went out keeps its terminal
            // status: a late progress note must not flip it back to
            // in_progress (a cancelled call would appear to run forever).
            if (p.callId in terminalCalls) continue;
            subCalls[p.callId] = true;
            if (p.done)
            {
                terminalCalls[p.callId] = true;
                update(JSONValue(["sessionUpdate": JSONValue("tool_call_update"), "toolCallId": JSONValue(p.callId),
                    "status": JSONValue("completed"),
                    "content": JSONValue([JSONValue(["type": JSONValue("content"), "content": textBlock(progressLine(p))])])]));
                continue;
            }
            update(JSONValue(["sessionUpdate": JSONValue("tool_call"), "toolCallId": JSONValue(p.callId),
                "title": JSONValue("agent"), "kind": JSONValue(toolKind("agent")), "status": JSONValue("in_progress"),
                "content": JSONValue([JSONValue(["type": JSONValue("content"), "content": textBlock(progressLine(p))])])]));
        }
    }

    /// Calls whose final tool result (or done progress) went out; later
    /// progress for them is dropped.
    private bool[string] terminalCalls;
    /// The current turn's sub-agent calls (those that reported progress):
    /// only they are tracked in terminalCalls. Both are cleared per turn.
    private bool[string] subCalls;

    private void toolUpdate(string id, string output, bool isError, BashUsage usage = BashUsage.init)
    {
        if (id in subCalls) terminalCalls[id] = true;
        auto u = JSONValue(["sessionUpdate": JSONValue("tool_call_update"), "toolCallId": JSONValue(id),
            "status": JSONValue(isError ? "failed" : "completed"), "rawOutput": JSONValue(output),
            "content": JSONValue([JSONValue(["type": JSONValue("content"), "content": textBlock(output)])])]);
        if (usage.child.measured)
        {
            auto res = JSONValue(["version": 1L, "wallUs": usage.wallUs,
                "userUs": usage.child.userUs, "systemUs": usage.child.systemUs,
                "maxRssBytes": usage.child.maxRssBytes]);
            // Time-integrated tree RSS (issue #601): an optional addition
            // that leaves the version 1 fields as they were.
            foreach (m; usage.memory)
                res["memorySample"] = JSONValue(["version": JSONValue(1L), "rssMiBMs": JSONValue(m.rssMiBMs),
                    "coveredMs": JSONValue(m.coveredMs), "sampleCount": JSONValue(m.sampleCount),
                    "intervalMs": JSONValue(m.intervalMs), "scope": JSONValue("process-tree"),
                    "partial": JSONValue(m.partial)]);
            u["_meta"] = JSONValue(["resources": res]);
        }
        update(u);
    }

    // ---- input ----

    /// Feed one input line (as the reader thread does for each stdin line).
    void receive(string line)
    {
        if (auto reply = router.receive(line)) writeOut(reply);
    }

    /// Input has ended.
    void close() { router.close(); }

    /// Run until input ends. Returns whether any valid JSON-RPC request arrived.
    bool run()
    {
        scope (exit) links.close();
        scope (exit) stopPeerListener();
        // Close peer listeners inherited across exec (issue #349).
        peers.closeOrphanedPeerFds(peers.peersDir());
        JSONValue msg;
        for (;;)
        {
            // Peer messages: the pump thread routes them (mid-turn ones
            // steer the running turn) and wakes `pop` when an idle one
            // waits; it becomes a turn (shown to the client as user input
            // with the label). ACP has no confirm channel, so routing
            // refuses messages under confirm before answering the sender.
            peers.Inbound inbound;
            if (peerRouter.takeWaiting(inbound))
            {
                if (inbound.needsConfirm)
                {
                    peers.settle(inbound, false,
                        "the ACP session can't ask its user to confirm; it accepts only sends without confirm, and only if its own session_messages_confirm is off (and, from another machine, that machine is trusted)");
                    continue;
                }
                peerUserMessage(inbound.labelled, inbound.pm.senderId);
                peers.settle(inbound, true);
                subCalls = null;
                terminalCalls = null;
                agent.takenInput = inbound.pm.taken;
                runTurn(JSONValue.init, inbound.labelled, null, true, inbound.pm.senderId, inbound.pm.hop, inbound.pm.thread);
                subCalls = null;
                terminalCalls = null;
                continue;
            }
            bool woken;
            if (!router.pop(msg, woken)) break;
            if (!woken) handle(msg);
        }
        return router.sawValid;
    }

    /// The queue mid-turn peer deliveries take their `/queue` ids from (ACP
    /// has no interactive queue; ids are only for the wire note).
    private MessageQueue peerQueue;

    /// Serve stdin on a reader thread until it ends.
    bool serveStdio()
    {
        spawnDaemon(&readAcpStdin, router);
        return run();
    }

    private string sessionId() pure { return sessionId_; }
    private void sessionId(string id) { sessionId_ = id; router.sessionId(id); }

    // ---- handling ----

    private void handle(JSONValue msg)
    {
        auto id = get(msg, "id");
        bool hasId = id.type != JSONType.null_;
        auto params = get(msg, "params");
        auto method = getStr(msg, "method");
        void reply(JSONValue r) { if (hasId) send(r); }
        switch (method)
        {
        case "initialize":
            reply(rpcResult(id, JSONValue([
                "protocolVersion": JSONValue(protocolVersion),
                "agentInfo": JSONValue(["name": "nano-coder", "version": host.version_]),
                "agentCapabilities": JSONValue(["loadSession": JSONValue(host.sessionDir !is null),
                    "tools": JSONValue(true), "hooks": JSONValue(false), "compact": JSONValue(true),
                    "_meta": JSONValue(["planSeed": JSONValue(agent.planTools)])]),
            ])));
            return;
        case "session/new":
            if (auto e = enterSession(params, {
                Plan seed;
                bool seeded;
                if (params.type == JSONType.object)
                    if (auto m = "_meta" in params.objectNoRef)
                        if (m.type == JSONType.object)
                            if (auto p = "plan" in m.objectNoRef)
                                if (p.type != JSONType.null_)
                                {
                                    // A bad plan fails the request, as below.
                                    seed = Plan.fromJSON(*p).orThrow!(e => new Exception(e));
                                    seeded = true;
                                }
                newSession();
                if (seeded)
                {
                    // The client already showed the model the plan (e.g. in a resume prompt).
                    auto inPrompt = "planInPrompt" in params["_meta"].objectNoRef;
                    agent.setPlan(seed, !(inPrompt !is null && inPrompt.type == JSONType.true_));
                }
                auto meta = sessionMeta();
                if (!agent.plan.empty) meta["plan"] = agent.plan.toJSON;
                reply(rpcResult(id, JSONValue(["sessionId": JSONValue(sessionId), "_meta": meta])));
                sendReleaseNotice();
            })) reply(rpcError(id, e.code, e.why));
            return;
        case "session/load":
            auto want = getStr(params, "sessionId");
            if (want is null) { reply(rpcError(id, -32602, "session/load requires params.sessionId")); return; }
            if (auto e = enterSession(params, {
                loadSession_(want);
                reply(rpcResult(id, JSONValue(["sessionId": JSONValue(sessionId), "_meta": sessionMeta()])));
                sendReleaseNotice();
            })) reply(rpcError(id, e.code, e.why));
            return;
        case "session/set_name":
        {
            // Issue #300: set (a string) or clear (null or "") the active
            // session's handle, as `/name` does in the REPL.
            if (sessionId is null) { reply(rpcError(id, -32602, "no active session; call session/new or session/load first")); return; }
            auto requested = getStr(params, "sessionId");
            if (requested !is null && requested != sessionId)
            {
                reply(rpcError(id, -32602, format("session %s is not active (active: %s)", debugQuote(requested), sessionId)));
                return;
            }
            string handle;
            auto n = params.type == JSONType.object ? "name" in params.objectNoRef : null;
            if (n is null) { reply(rpcError(id, -32602, "params.name is required: a string, or null to clear")); return; }
            if (n.type == JSONType.string) handle = n.str;
            else if (n.type != JSONType.null_) { reply(rpcError(id, -32602, "params.name must be a string or null")); return; }
            // The prompt it rebuilds would be another directory's.
            if (workspaceLost) { reply(rpcError(id, -32603, workspaceLostWhy)); return; }
            string why;
            // A backstop: a failed rename is an error reply, never a dead server.
            if (auto e = failure({ why = renameSession(handle); })) { reply(rpcError(id, -32603, e)); return; }
            if (why !is null) { reply(rpcError(id, -32602, why)); return; }
            reply(rpcResult(id, JSONValue(["sessionId": JSONValue(sessionId),
                "name": agent.name.length ? JSONValue(agent.name) : JSONValue(null)])));
            return;
        }
        case "session/cancel":
            // Nothing is running; a notification gets no reply.
            reply(rpcResult(id, JSONValue(string[string].init)));
            return;
        case "session/prompt":
            auto requested = getStr(params, "sessionId");
            if (requested !is null && requested != sessionId)
            {
                reply(rpcError(id, -32602, format("session %s is not active (active: %s); call session/load first",
                    debugQuote(requested), sessionId is null ? "none" : sessionId)));
                return;
            }
            if (sessionId is null)
                if (auto e = enterSession(JSONValue.init, &newSession)) { reply(rpcError(id, e.code, e.why)); return; }
            auto text = promptText(params);
            auto r = command(text.strip, id);
            if (r.type != JSONType.null_) { reply(r); return; }
            if (auto note = enforceSlashInvariant(text))
            {
                reply(rpcResult(id, JSONValue(["stopReason": "end_turn", "response": note])));
                return;
            }
            // Terminal-status bookkeeping covers one turn's sub-agent
            // calls; release the previous turn's.
            subCalls = null;
            terminalCalls = null;
            runTurn(id, text, inputId(params));
            subCalls = null;
            terminalCalls = null;
            return;
        default:
            if (hasId && method !is null) reply(rpcError(id, -32601, "method not found: " ~ method));
        }
    }

    private JSONValue sessionMeta()
    {
        auto meta = host.sessionMeta !is null ? host.sessionMeta() : JSONValue(string[string].init);
        // The session's handle (issue #300), when it has one.
        if (agent.name.length) meta["name"] = agent.name;
        return meta;
    }

    /// Set (empty: clear) the active session's handle and put it in the
    /// system prompt; null on success, else why not.
    private string renameSession(string handle)
    {
        import std.file : getcwd;
        if (auto why = agent.setName(handle)) return why;
        reinstallPrompt();
        return null;
    }

    /// Re-render the system prompt (handle included) for the session's
    /// current mode, not the startup one.
    private void reinstallPrompt()
    {
        import std.file : getcwd;
        import nano.mode : AgentMode;
        if (host.modeSystemPrompt !is null)
        {
            immutable plan = agent.control.mode == AgentMode.plan;
            agent.installSystem(host.modeSystemPrompt(getcwd(), plan), agent.indexShown);
            agent.promptPlan = plan;
        }
        else if (host.systemPrompt !is null)
            agent.installSystem(host.systemPrompt(getcwd()), agent.indexShown);
    }

    /// Slash commands available over ACP; JSONValue.init when `text` isn't one.
    private JSONValue command(string text, JSONValue id)
    {
        if (text == "/compact" || text.startsWith("/compact "))
        {
            import nano.commands : parseCompactArgs;
            import nano.context : CompactionMode, modeName;
            // Its hooks would run in another directory.
            if (workspaceLost) return rpcError(id, -32603, workspaceLostWhy);
            CompactionMode mode;
            string focus;
            bool hasMode = parseCompactArgs(text["/compact".length .. $], mode, focus);
            CompactReport rep;
            bool done;
            // Manual: the reply reports it, so skip the auto-compaction notice.
            auto notice = agent.onCompacted;
            agent.onCompacted = null;
            scope (exit) agent.onCompacted = notice;
            // A cancel left from an earlier turn must not stop this one.
            agent.control.nonNull.startTurn();
            try done = agent.compact(rep, CompactTrigger.manual, hasMode ? new CompactionMode(mode) : null, focus.length ? focus : null);
            catch (Exception e) return rpcError(id, -32603, e.msg);
            if (!done)
            {
                JSONValue nb = ["stopReason": JSONValue("end_turn"), "compacted": JSONValue(false)];
                if (rep.blockedBy !is null) nb["blockedBy"] = rep.blockedBy;
                return rpcResult(id, nb);
            }
            JSONValue b = ["stopReason": JSONValue("end_turn"), "compacted": JSONValue(true)];
            b["before"] = rep.messagesBefore;
            b["after"] = rep.messagesAfter;
            b["tokensBefore"] = rep.tokensBefore;
            b["tokensAfter"] = rep.tokensAfter;
            b["summarized"] = rep.summarized;
            b["mode"] = modeName(rep.mode);
            b["fallback"] = rep.fallback is null ? JSONValue(null) : JSONValue(rep.fallback);
            b["truncated"] = rep.truncated;
            return rpcResult(id, b);
        }
        if (text == "/plan")
        {
            JSONValue b = ["stopReason": JSONValue("end_turn"), "plan": agent.plan.toJSON];
            b["text"] = agent.plan.render(true, size_t.max);
            return rpcResult(id, b);
        }
        if (text == "/providers")
        {
            import std.algorithm : sort;
            string[] names = host.providerNames !is null ? host.providerNames() : null;
            names.sort();
            return rpcResult(id, JSONValue(["stopReason": JSONValue("end_turn"), "providers": JSONValue(names)]));
        }
        if (text == "/tools")
        {
            JSONValue[] names;
            foreach (d; agent.offeredTools) names ~= JSONValue(d.name);
            return rpcResult(id, JSONValue(["stopReason": JSONValue("end_turn"), "tools": JSONValue(names)]));
        }
        if (text == "/settings")
        {
            import std.math : isNaN;
            JSONValue s = ["provider": agent.client.providerName, "provider_model": agent.client.modelName];
            s["model"] = host.configModel;
            s["sandbox"] = host.sandboxMode;
            s["sandbox_source"] = host.sandboxSource;
            auto temp = agent.temperatureNow;
            s["temperature"] = isNaN(temp.effective) ? JSONValue(null) : JSONValue(temp.effective);
            s["temperature_source"] = label(temp.source);
            auto th = agent.thinking();
            s["thinking"] = wireValue(th);
            s["thinking_source"] = label(th.source);
            s["max_tokens"] = agent.effectiveMaxTokens;
            s["system_prompt"] = host.configSystemPrompt is null ? JSONValue(null) : JSONValue(host.configSystemPrompt);
            s["session_id"] = sessionId is null ? JSONValue(null) : JSONValue(sessionId);
            return rpcResult(id, JSONValue(["stopReason": JSONValue("end_turn"), "settings": s]));
        }
        if (text.startsWith("/model ") && host.makeClient !is null)
        {
            auto spec = text[7 .. $].strip;
            LLMClient c;
            ConfiguredWindow w;
            try
            {
                c = host.makeClient(spec);
                w = host.windowFor !is null ? host.windowFor(spec) : defaultConfiguredWindow;
            }
            catch (Exception e) return rpcError(id, -32602, e.msg);
            // Through `useClient` so the previous client's configured window,
            // learned window and max output are reset, the new model probed,
            // and the `settings` record logged for resume (#297).
            agent.useClient(c, w, true);
            auto temp = agent.temperatureNow;
            auto th = agent.thinking();
            JSONValue body_ = ["stopReason": "end_turn", "provider": agent.client.providerName,
                "model": agent.client.modelName];
            import std.math : isNaN;
            body_["temperature"] = isNaN(temp.effective) ? JSONValue(null) : JSONValue(temp.effective);
            body_["temperature_source"] = label(temp.source);
            body_["thinking"] = wireValue(th);
            body_["thinking_source"] = label(th.source);
            string[] warnings;
            if (temp.warning.length) warnings ~= temp.warning;
            if (th.warning.length) warnings ~= th.warning;
            if (warnings.length) body_["warning"] = warnings.join("\n");
            return rpcResult(id, body_);
        }
        if (text == "/subagents" || text.startsWith("/subagents "))
        {
            import nano.subagent : parseToggle, statusText;
            auto p = parseToggle(text["/subagents".length .. $]);
            if (p.isErr) return rpcError(id, -32602, p.unwrapErr("isErr"));
            auto t = resultUnwrap(p, "isOk");
            JSONValue body_ = ["stopReason": "end_turn"];
            if (!t.show)
            {
                if (!agent.subagentsEnabled) return rpcError(id, -32602, "sub-agents are not available in this session");
                if (t.save && host.saveSubagents is null) return rpcError(id, -32602, "/subagents: --save is not available");
                agent.control.takeSubagentsRequest(); // a direct switch supersedes a queued one
                auto was = agent.subagentsOn;
                agent.subagentsOn = t.on;
                if (was != t.on)
                {
                    // A resume restores the session's sub-agents switch (#297).
                    SessionSettings ss;
                    ss.subagents = t.on ? 1 : 0;
                    agent.logSettings(ss);
                }
                if (t.save)
                {
                    auto saved = host.saveSubagents(t.on);
                    body_["saved"] = saved;
                    // A saved switch is the new default `session/new` resets
                    // to, as a fresh process would read it; a failed save is not.
                    if (!saved.startsWith("could not")) defaultSubagentsOn = t.on;
                }
            }
            auto model = agent.subagentModel.length ? agent.subagentModel
                : agent.client.providerName ~ "/" ~ agent.client.modelName;
            body_["subagents"] = agent.subagentsOffered;
            JSONValue[] models;
            foreach (c; agent.subagentCandidates) models ~= JSONValue(c.model);
            body_["models"] = models;
            body_["text"] = statusText(agent.subagentsOffered, agent.subagentCandidates, model, agent.subagentLimits);
            return rpcResult(id, body_);
        }
        if (text == "/thinking" || text.startsWith("/thinking "))
        {
            auto arg = text["/thinking".length .. $].strip;
            if (arg.length)
            {
                import nano.thinking : sessionSettingValue;
                auto setting = sessionSetting(arg);
                if (setting.isErr) return rpcError(id, -32602, setting.unwrapErr("isErr"));
                agent.sessionThinking = resultUnwrap(setting, "isOk");
                {
                    // A resume restores the session's thinking level (#297).
                    SessionSettings ss;
                    ss.thinking = sessionSettingValue(agent.sessionThinking);
                    agent.logSettings(ss);
                }
            }
            auto th = agent.thinking();
            JSONValue body_ = ["stopReason": "end_turn"];
            body_["thinking"] = wireValue(th);
            body_["thinking_source"] = label(th.source);
            body_["thinking_levels"] = JSONValue(th.levels);
            if (th.warning.length) body_["warning"] = th.warning;
            return rpcResult(id, body_);
        }
        return JSONValue.init;
    }

    /// Run `step`: null, or why it failed, for a request that reports it and
    /// leaves the server running.
    private static string failure(scope void delegate() @safe step)
    {
        try step();
        catch (Exception e) return e.msg.length ? e.msg : "unknown error";
        return null;
    }

    /// Why a request failed; false when it didn't.
    private static struct Refusal
    {
        int code;
        string why;
        bool opCast(T : bool)() const pure { return why !is null; }
    }

    /// The session's directory was gone when a request that failed had
    /// entered another one: the process is in the wrong place for its tools,
    /// so nothing runs there until a session is started or loaded.
    private bool workspaceLost;
    private enum workspaceLostWhy = "the session's working directory no longer exists: start or load a session with "
        ~ "params.cwd set to an existing directory";

    /// Enter `params.cwd` and run `start`, which starts or loads a session
    /// there. A failure before that session is adopted leaves the current one
    /// as it was, its directory and prompt (skills, instructions, output
    /// style) included; without that directory it takes no more turns
    /// (`workspaceLost`).
    private Refusal enterSession(JSONValue params, scope void delegate() @safe start)
    {
        import std.file : chdir, getcwd;
        string was; // null when the directory is gone: there is none to go back to
        failure({ was = getcwd(); });
        if (auto why = applyCwd(params)) return Refusal(-32602, why);
        auto log = agent.log;
        immutable session = sessionId;
        // Its system message stays too: only an adopted session replaces it.
        auto putBack = host.keepPromptState !is null ? host.keepPromptState() : null;
        auto why = failure(start);
        immutable kept = why !is null && sessionId == session
            && log.match!(l => agent.ownsLog(l), () => agent.log.isNone);
        if (!kept) workspaceLost = false; // the new session is in its own directory
        if (why is null) return Refusal.init;
        if (kept)
        {
            if (putBack !is null) putBack();
            if (auto e = was.length ? failure({ chdir(was); }) : "it no longer exists")
            {
                workspaceLost = true;
                stdErr.writeln("nano-coder: ACP: could not go back to the session's directory: ", e);
            }
        }
        return Refusal(-32603, why);
    }

    /// Check `params.cwd` and the output style there, then enter it; why not,
    /// with nothing changed, or null.
    private string applyCwd(JSONValue params)
    {
        // The current directory may be gone: the client can choose another.
        string why;
        if (auto e = failure({ why = enterCwd(params); })) return "cannot use the working directory: " ~ e;
        return why;
    }

    private string enterCwd(JSONValue params)
    {
        import std.file : exists, isDir, chdir;
        import std.path : isAbsolute;
        import std.file : getcwd;
        auto cwd = getStr(params, "cwd");
        if (cwd.length && (!cwd.isAbsolute || !cwd.exists || !cwd.isDir))
            return format("cwd %s must be an existing absolute directory", debugQuote(cwd));
        if (!cwd.length && workspaceLost) return workspaceLostWhy;
        if (host.checkOutputStyle !is null)
            if (auto e = host.checkOutputStyle(cwd.length ? cwd : getcwd())) return e;
        if (!cwd.length) return null;
        try chdir(cwd);
        catch (Exception e) return format("cannot enter cwd %s: %s", debugQuote(cwd), e.msg);
        return null;
    }

    /// (Re)start the registry listener for the current session id (issue
    /// #272): only with `session_messages` on and a session log (its id
    /// names the socket).
    private void startPeerListener()
    {
        stopPeerListener();
        // The links stay over a change of session, but not without messages.
        scope (exit) if (!peerListener.length) { links.close(); linked = false; }
        // Follow a log recovery to its new id (issue #338), as the CLI does.
        agent.log.ifSome((SessionLog l) { l.onIdChangeListener = &peerIdChanged; });
        if (!agent.messaging.messagesOn || host.sessionDir is null || agent.log.isNone) return;
        auto dir = peers.peersDir();
        string dirFailed;
        {
            import std.file : FileException;
            try { if (!peers.ensureDir(dir)) dirFailed = "could not create the peers directory " ~ dir; }
            catch (FileException e) dirFailed = "could not create the peers directory " ~ dir ~ ": " ~ e.msg;
        }
        if (dirFailed.length)
        {
            // As with a failed listen: messages off, the reason on stderr.
            agent.messaging.messagesOn = false;
            stdErr.writeln("nano-coder: ACP: messages are off: ", dirFailed);
            return;
        }
        try peerListener = [peers.PeerListener.listen(dir, agent.log.unwrap("checked isSome").id, peerRouter.requests, host.sessionDir)];
        catch (peers.ListenError e)
        {
            // A listener is best effort: the session runs without one, with
            // messages off (issue #336), and the reason goes to stderr.
            agent.messaging.messagesOn = false;
            stdErr.writeln("nano-coder: ACP: messages are off: could not listen for peer messages (", e.msg, ")");
            return;
        }
        if (!linked)
            foreach (s; agent.site)
            {
                links = imported!"nano.remotes".Remotes.start(s);
                linked = true;
            }
        auto halt = Shared!bool.make(false);
        peerPump = [PeerPump(halt, spawnDaemon(&pumpPeers, peerRouter, peerQueue, router, links.notices, halt))];
    }

    /// A recovery moved the log to `newId` (issue #338): move the socket
    /// with it, keeping the router and pump. Throws the reason on failure
    /// (the log reports what its hook throws).
    private void peerIdChanged(string oldId, string newId)
    {
        if (auto failed = peers.moveListener(peerListener, peers.peersDir(), oldId, newId, peerRouter.requests))
            throw new Exception("messages: " ~ failed);
    }

    private void stopPeerListener()
    {
        foreach (ref l; peerListener) l.close();
        peerListener = null;
        foreach (ref p; peerPump)
        {
            p.halt.update((ref bool b) { b = true; });
            p.thread.join();
        }
        peerPump = null;
    }

    /// Before the session identity changes: stop intake (listener and
    /// pump) and refuse what was addressed to the old session, so none of
    /// it runs in the new one. `startPeerListener` rebinds afterwards.
    private void leavePeerSession()
    {
        stopPeerListener();
        peerRouter.discardAll();
    }

    private static struct PeerPump
    {
        Shared!bool halt;
        JoinHandle thread;
    }
    /// Routes peer messages while the main loop waits on stdin or runs a
    /// turn (zero or one, alongside the listener).
    private PeerPump[] peerPump;

    /// Route peer requests every few ms (so mid-turn messages steer the
    /// running turn) and wake the main loop's `pop` when an idle delivery
    /// waits, so it doesn't sit until unrelated client traffic arrives.
    private static void pumpPeers(peers.PeerRouter peerRouter, MessageQueue queue, AcpRouter router,
        imported!"nano.safeio".Chan!string notices, Shared!bool halt)
    {
        import core.time : msecs;
        import nano.clock : sleepFor;
        while (!halt.get)
        {
            peerRouter.routePending(queue);
            if (peerRouter.hasWaiting) router.wake();
            string notice;
            if (notices && notices.tryTake(notice)) stdErr.writeln("nano-coder: ACP: messages: ", notice);
            sleepFor(20.msecs);
        }
    }

    /// The output style the session's log records last.
    private string lastLoggedStyle;

    /// Record the output style in use, so runs can be compared (issue #90).
    private void logStyleIfChanged()
    {
        if (host.outputStyle is null) return;
        auto style = host.outputStyle();
        if (style == lastLoggedStyle) return;
        SessionSettings s;
        s.outputStyle = style;
        agent.log.ifSome((SessionLog l) { l.settings(s); });
        lastLoggedStyle = style; // only after the write
    }

    private void newSession()
    {
        import std.file : getcwd;
        auto cwd = getcwd();
        auto sys = host.systemPrompt !is null ? host.systemPrompt(cwd) : null;
        leavePeerSession();
        // `restart` (not a bare messages/log swap) so every piece of
        // session-local state is reset: replay/clipping provenance
        // (`restoredLineFloor`, `clippedLines`) left from a `session/load`
        // would otherwise let a later compaction keep large tool outputs of
        // this new session in memory (issue #248).
        if (host.sessionDir !is null)
        {
            auto log = new SessionLog(host.sessionDir, agent.client.providerName ~ "/" ~ agent.client.modelName, cwd, null, "acp");
            // Close on failure only until the agent adopts the log: after
            // `restart` takes it (even if it throws later) it is the agent's
            // live writer, and a later failure must not close it — the same
            // guard `loadSession_` uses.
            scope (failure) if (!agent.ownsLog(log)) log.close();
            agent.restart(sys, some(log));
            sessionId = log.id;
        }
        else
        {
            import std.datetime.systime : Clock;
            agent.restart(sys, Option!SessionLog.init);
            sessionId = format("session-%x", stdTimeNow);
        }
        // A new session starts from the startup defaults, not the settings a
        // `session/load` restored (issue #297): its log has no record of
        // them, so a later load would not reproduce them.
        resetToStartupDefaults(true);
        // Record a startup `--plan` in the new log, as CLI startup does, so a
        // flag-free process loading it keeps plan mode's restrictions.
        if (host.plan)
        {
            SessionSettings s;
            import nano.mode : AgentMode, mname = name;
            s.mode = mname(AgentMode.plan);
            agent.log.ifSome((SessionLog l) { l.settings(s); });
        }
        // Recorded by the first turn's guarded setup (`runTurn`): a failed
        // write here would leave the adopted session half set up.
        lastLoggedStyle = null;
        if (host.loadHooks !is null) agent.useHooks(host.loadHooks(cwd), false);
        if (host.name.length)
        {
            if (auto why = renameSession(host.name)) throw new Exception("--name " ~ host.name ~ ": " ~ why);
        }
        else if (host.systemPrompt !is null) // drop the left session's handle from the prompt
            agent.installSystem(host.systemPrompt(cwd), agent.indexShown);
        startPeerListener();
    }

    private void loadSession_(string want)
    {
        if (host.sessionDir is null) throw new Exception("sessions are disabled (--no-session)");
        import std.file : getcwd;
        auto path = findSession(host.sessionDir, want);
        auto sys = host.systemPrompt !is null ? host.systemPrompt(getcwd()) : null;
        // Lock the log first, then read the state the lock covers: a writer
        // finishing a turn while the lock wait blocks would otherwise be
        // adopted from a pre-turn snapshot and the turn re-run. The live
        // conversation is kept until the lock and restore succeed.
        auto log = new SessionLog(path);
        // From here the identity may change: stop old-session intake (a
        // failed load restarts the listener on the kept session).
        leavePeerSession();
        scope (failure) if (!agent.ownsLog(log)) startPeerListener();
        // Close on failure only until the agent adopts the log: after
        // `loadRestored` takes it (even if it throws later) it is the agent's
        // live writer, and a hook or replay failure must not close it.
        scope (failure) if (!agent.ownsLog(log)) log.close();
        auto restored = restore(log.path);
        auto prior = agent.messages;
        scope (failure) if (!agent.ownsLog(log)) agent.messages = prior;
        agent.messages = sys.length ? [Message.system(sys)] : null;
        agent.loadRestored(restored, some(log)); // ACP has no channel for the dropped-state notes
        applyRestoredSettings(restored.settings, restored.model);
        // `sys` was rendered for the startup mode; re-render it for the
        // restored one so plan guidance matches plan-mode tool limits.
        agent.promptPlan = host.plan;
        if (host.modeSystemPrompt !is null)
        {
            auto dir = getcwd();
            agent.syncModePrompt((bool plan) => host.modeSystemPrompt(dir, plan));
        }
        sessionId = log.id;
        // The style comes from the flag or config here, never from the log; a
        // different one is recorded by the first turn, as in `newSession`.
        lastLoggedStyle = restored.settings.outputStyle;
        // The restored handle (issue #300), or `--name`'s, goes in the prompt.
        // Always re-render: the prompt was built before the load and may
        // still carry the previous session's handle.
        string refused;
        if (host.name.length) refused = renameSession(host.name);
        if (!host.name.length || refused !is null) reinstallPrompt();
        startPeerListener();
        if (host.loadHooks !is null) agent.useHooks(host.loadHooks(getcwd()), true);
        replayHistory();
        // As on the CLI resume: drop the full-log parse and the replaced
        // conversation, then hand the freed heap back to the OS so a
        // long-lived ACP worker does not keep the load's peak.
        restored = Restored.init;
        prior = null;
        releaseHeap();
        // The session is loaded, but the client asked for a handle it didn't
        // get: tell it rather than report success under another identity.
        if (refused !is null) throw new Exception("--name " ~ host.name ~ ": " ~ refused);
    }

    /// Reset the runtime settings a session can change (issue #297) to the
    /// server's startup defaults: sub-agents, compaction mode, auto-compaction,
    /// its threshold, the mode and the configured window. With
    /// `activeWindow`, the window is the active provider's (the model may
    /// have been switched), else the startup one.
    private void resetToStartupDefaults(bool activeWindow)
    {
        import nano.mode : AgentMode;
        agent.subagentsOn = defaultSubagentsOn;
        agent.messaging.messagesOn = host.sessionMessages;
        peerRouter.confirm(host.sessionMessagesConfirm);
        agent.compactionMode = defaultCompactionMode;
        agent.budget.autoCompact = defaultAutoCompact;
        agent.budget.autoCompactThreshold = defaultAutoCompactThreshold;
        agent.control.mode = host.plan ? AgentMode.plan : AgentMode.normal;
        if (host.sessionWindowReset !is null) host.sessionWindowReset();
        agent.budget.setConfiguredWindow(defaultConfiguredWindow);
        if (activeWindow && host.windowFor !is null)
        {
            // A provider since removed from config keeps the default.
            import std.exception : collectException;
            ConfiguredWindow w;
            if (collectException(w = host.windowFor(agent.client.providerName ~ "/" ~ agent.client.modelName)) is null)
                agent.budget.setConfiguredWindow(w);
        }
    }

    /// Apply the runtime settings a loaded session logged (issue #297): model,
    /// mode, thinking, sub-agents and context settings. A model that is no
    /// longer available keeps the current client rather than failing the load.
    private void applyRestoredSettings(const SessionSettings st, string headerModel)
    {
        import nano.context : parseCompactionMode;
        import nano.mode : parseMode;
        import nano.arith : toSize;
        import std.math : isNaN;

        // Reset settings an earlier session on this server may have changed so
        // they do not leak into a loaded session with no record for them.
        resetToStartupDefaults(false);

        auto wanted = st.model.length ? st.model : headerModel;
        auto current = agent.client.providerName ~ "/" ~ agent.client.modelName;
        // Only a canonical settings record is checked: a header spec is verbatim
        // and may be a bare model containing `/`.
        if (st.model.length && wanted != host.configModel && host.savedModelKnown !is null && !host.savedModelKnown(wanted))
        {
            stdErr.writeln("nano-coder: ACP session/load: the provider of ", wanted,
                " is not configured; using ", host.configModel);
            wanted = host.configModel;
        }
        bool tryModel(string spec)
        {
            import std.exception : collectException;
            auto e = collectException(() {
                auto c = host.makeClient(spec);
                // Through `useClient` so the previous client's learned
                // window and max output are reset and the new model probed.
                agent.useClient(c, host.windowFor !is null ? host.windowFor(spec) : defaultConfiguredWindow, false);
            }());
            if (e !is null)
                stdErr.writeln("nano-coder: ACP session/load: could not restore model ", spec, ": ", e.msg);
            return e is null;
        }
        bool switched;
        if (wanted.length && host.makeClient !is null && wanted != current)
        {
            // A failed restore falls back to the config model, not whatever
            // an earlier session on this server switched to.
            switched = tryModel(wanted);
            if (!switched && wanted != host.configModel && host.configModel.length
                && host.configModel != current)
                switched = tryModel(host.configModel);
        }
        if (!switched && host.windowFor !is null && current.length)
        {
            // No rebuild: the reset above installed the startup provider's
            // window; resolve the active provider's own. A provider since
            // removed from config keeps the default rather than failing the load.
            import std.exception : collectException;
            ConfiguredWindow w;
            if (collectException(w = host.windowFor(current)) is null)
                agent.budget.setConfiguredWindow(w);
        }
        if (st.mode.length)
        {
            import nano.result : match;
            parseMode(st.mode).match!((m) { agent.control.mode = m; }, (string) {});
        }
        if (st.thinking.length)
        {
            auto setting = sessionSetting(st.thinking);
            if (!setting.isErr) agent.sessionThinking = resultUnwrap(setting, "isOk");
            else stdErr.writeln("nano-coder: ACP session/load: the saved thinking level is invalid: ",
                setting.unwrapErr("isErr"));
        }
        // ACP has no notice channel: the warnings `/model` and `/thinking`
        // show for the restored values go to stderr, as the fallbacks do.
        foreach (w; agent.restoreWarnings(switched, st.thinking.length > 0))
            stdErr.writeln("nano-coder: ACP session/load: warning: ", w);
        if (st.subagents >= 0) agent.subagentsOn = st.subagents != 0;
        // Inter-session messages (issue #336): `loadSession_` starts the
        // listener for the loaded id afterwards when they are on.
        // Only with the ACP opt-in (issue #347): a session saved with
        // messages on (say, an interactive one) stays off here without it.
        if (st.messages >= 0) agent.messaging.messagesOn = host.sessionMessages && st.messages != 0;
        if (st.messagesConfirm >= 0) peerRouter.confirm(st.messagesConfirm != 0);
        if (st.compactionMode.length)
            parseCompactionMode(st.compactionMode).match!((m) { agent.compactionMode = m; }, () {});
        if (st.autoCompact >= 0) agent.budget.autoCompact = st.autoCompact != 0;
        if (!st.autoCompactThreshold.isNaN) agent.budget.autoCompactThreshold = st.autoCompactThreshold;
        // A window recorded with a model (a switch records the window it made
        // live) belongs to that model: it does not apply to a fallback.
        // One recorded without a model belongs to the header's model.
        const windowOwner = st.model.length ? st.model : headerModel;
        const liveModel = agent.client.providerName ~ "/" ~ agent.client.modelName;
        const windowApplies = !windowOwner.length || windowOwner == liveModel
            || (host.canonicalModel !is null && host.canonicalModel(windowOwner) == liveModel);
        if (windowApplies && st.contextWindow >= 0 && host.sessionWindowRestored !is null)
            host.sessionWindowRestored(st.contextWindow, st.contextWindowFromProvider);
        if (!windowApplies) {}
        else if (st.contextWindow > 0 && !st.contextWindowFromProvider)
            // Only a user override (marked, or a legacy record without a
            // model) is pinned; a provider-derived snapshot is re-read from
            // the live provider below, as interactive resume does (issue #315).
            agent.budget.setConfiguredWindow(ConfiguredWindow(toSize(st.contextWindow), "the session's settings"));
        else if (st.contextWindow >= 0)
        {
            // 0 is "from provider/model": the provider's own window. A
            // provider since removed from config keeps the current one.
            import std.exception : collectException;
            ConfiguredWindow w;
            auto spec = agent.client.providerName ~ "/" ~ agent.client.modelName;
            if (host.providerWindowFor is null) agent.restoreConfiguredWindow(defaultConfiguredWindow);
            else if (collectException(w = host.providerWindowFor(spec)) is null) agent.restoreConfiguredWindow(w);
        }
    }

    /// Replay the conversation as session/update notifications.
    private void replayHistory()
    {
        foreach (m; agent.replayMessages)
        {
            final switch (m.role)
            {
            case Role.system: break;
            // The persisted sender keeps peer provenance across session/load.
            case Role.user: update(userChunk(m.content, m.fromSession)); break;
            case Role.assistant:
                assistantMessage(m.content, null);
                foreach (c; m.toolCalls) toolStart(c);
                break;
            // As shown live: the model-facing text plus any image marker.
            case Role.tool: toolUpdate(m.toolCallId, toolResultDisplay(m.content, m.attachments), m.isError); break;
            }
        }
    }

    /// Run one prompt turn; the reader thread routes cancels and steers meanwhile.
    private void runTurn(JSONValue id, string text, string givenId = null, bool fromPeer = false,
        string peerSender = null, uint peerHop = 1, string peerThread = null)
    {
        string response;
        bool replayed;
        // Between-turn changes, for a peer's message too. A failure (a full
        // disk) fails this request before its input is recorded, not the server.
        // A completed input needs none of it: its recorded response is the answer.
        if (auto why = failure({
            replayed = agent.replayCompleted(givenId, response);
            if (replayed) return;
            if (workspaceLost) throw new Exception(workspaceLostWhy);
            if (host.beforePrompt !is null) sendNotice(host.beforePrompt());
            logStyleIfChanged();
        }))
        {
            agent.takenInput = null; // not the next input's: its file stays for a later start
            if (id.type != JSONType.null_) send(rpcError(id, -32603, why));
            else
            {
                stdErr.writeln("nano-coder: ACP: could not start the turn: ", why);
                sendNotice("The message was not answered: " ~ why);
            }
            return;
        }
        router.startTurn();
        peerRouter.midTurn(true);
        scope (exit) peerRouter.midTurn(false);
        immutable ulong[2] tokensBefore = [agent.meter.sessionInputTokens, agent.meter.sessionOutputTokens];
        immutable aicBefore = AicTotal(agent.meter.aicReports, agent.meter.sessionAic);
        try if (!replayed) response = agent.run(text, this, false, givenId, fromPeer, peerSender, peerHop, peerThread);
        catch (Exception e)
        {
            response = "Error: " ~ e.msg;
            agent.lastStop = StopReason.endTurn;
        }
        // Stop steering peers into this turn before endTurn collects the
        // leftover steers: a later peer message queues for the next turn.
        peerRouter.midTurn(false);
        router.endTurn((ref JSONValue[] items, const(size_t)[] marks, string session) {
            string stop = agent.lastStop;
            if (id.type != JSONType.null_)
            {
                auto reply = JSONValue(["stopReason": stop, "response": response]);
                // Extension: the model's explicit completed/blocked report.
                if (agent.hasOutcome && stop == "end_turn") reply["_meta"] = JSONValue(["outcome": agent.lastOutcome.toJSON]);
                auto usage = turnUsage(tokensBefore, [agent.meter.sessionInputTokens, agent.meter.sessionOutputTokens],
                    aicBefore, AicTotal(agent.meter.aicReports, agent.meter.sessionAic));
                if (usage.type != JSONType.null_) reply["usage"] = usage;
                send(rpcResult(id, reply));
            }
            // Steers folded into this turn are answered by it.
            foreach (s; agent.control.takeAbsorbed)
                if (s.tag.type != JSONType.null_)
                {
                    JSONValue meta = ["steered": JSONValue(true)];
                    meta["inputOf"] = id;
                    send(rpcResult(s.tag, JSONValue(["stopReason": JSONValue(stop), "_meta": meta])));
                }
            // Steers that arrived too late: dropped on cancel, else queued as
            // prompts at the position each one arrived.
            auto leftover = agent.control.takePending;
            // A peer's late steer runs later as a peer prompt (loop guard
            // kept), even on cancel: its sender was told it was queued.
            leftover = requeuePeerSteers(leftover, (Steer s) {
                string text = s.text;
                if (peerRouter.requeueLate(text, s.sender, s.hop, s.thread, s.taken)) return;
                stdErr.writeln(format("peer message from %s dropped: inbox full",
                    peers.PeerRouter.senderFromLabel(text)));
            });
            if (agent.lastStop == StopReason.cancelled)
            {
                foreach (s; leftover)
                    if (s.tag.type != JSONType.null_) send(rpcResult(s.tag, JSONValue(["stopReason": "cancelled"])));
                return false;
            }
            items = requeueSteers(items, leftover, marks, session);
            return true;
        });
    }
}

/// Hand every peer steer in `leftover` to `requeue` (its sender was told it
/// was queued, so it runs later even when the turn was cancelled) and
/// return the rest, which the caller answers or requeues as prompts.
Steer[] requeuePeerSteers(Steer[] leftover, scope void delegate(Steer s) @safe requeue)
{
    Steer[] rest;
    foreach (s; leftover)
        if (s.fromPeer) requeue(s);
        else rest ~= s;
    return rest;
}

unittest
{
    auto peer = Steer("[from session abcd1234] hi");
    peer.fromPeer = true;
    peer.sender = "abcd1234-full";
    auto plain = Steer("user steer");
    string[] got;
    auto rest = requeuePeerSteers([plain, peer], (Steer s) { got ~= s.sender ~ "|" ~ s.text; });
    assert(got == ["abcd1234-full|[from session abcd1234] hi"], got[0]);
    assert(rest.length == 1 && rest[0].text == "user steer" && !rest[0].fromPeer);
}

/// Insert steers that missed their turn into `deferred` as prompts, each at
/// the position `deferred` had when it arrived. `leftover` are the last
/// steers to arrive, so they match the tail of `marks`.
JSONValue[] requeueSteers(JSONValue[] deferred, Steer[] leftover, const(size_t)[] marks, string active) pure
{
    import std.algorithm : min;
    auto first = saturatingSub(marks.length, leftover.length);
    foreach_reverse (i, s; leftover)
    {
        auto mark = first + i < marks.length ? marks[first + i] : deferred.length;
        // A steer unescaped from `//…` is re-escaped so it is not read as a command.
        auto text = s.text.startsWith("/") ? "/" ~ s.text : s.text;
        JSONValue params = ["sessionId": active is null ? JSONValue(null) : JSONValue(active)];
        params["prompt"] = JSONValue([textBlock(text)]);
        JSONValue prompt = ["jsonrpc": JSONValue("2.0"), "method": JSONValue("session/prompt")];
        prompt["params"] = params;
        if (s.tag.type != JSONType.null_) prompt["id"] = s.tag;
        auto at = min(mark, deferred.length);
        deferred = deferred[0 .. at] ~ prompt ~ deferred[at .. $];
    }
    return deferred;
}

// rust: acp.rs::leftover_steers_keep_their_arrival_position
unittest
{
    // Leftover steers keep their arrival position among deferred messages.
    JSONValue p(string t)
    {
        return parseJSON(`{"method":"session/prompt","params":{"prompt":[{"type":"text","text":` ~ JSONValue(t).toString ~ `}]}}`);
    }
    auto deferred = [p("early"), p("/plan"), parseJSON(`{"method":"session/set_mode"}`)];
    auto out_ = requeueSteers(deferred, [Steer("a", JSONValue(1)), Steer("b", JSONValue(2))], [0, 2, 3], null);
    string[] order;
    foreach (m; out_) order ~= getStr(m, "method") == "session/prompt" ? promptText(get(m, "params")) : getStr(m, "method");
    assert(order == ["early", "/plan", "a", "session/set_mode", "b"], order.format!"%s");
}

unittest
{
    string t = "/exin";
    assert(enforceSlashInvariant(t) !is null);
    t = "//etc/hosts is odd";
    assert(enforceSlashInvariant(t) is null && t == "/etc/hosts is odd");
    t = "/model";
    assert(enforceSlashInvariant(t) == `Can't run "/model" over ACP`);
    t = "/usr/lib is big";
    assert(enforceSlashInvariant(t) is null && t == "/usr/lib is big");
    // An escaped prompt steers; a real command waits.
    string s;
    auto prompt = (string x) => parseJSON(`{"method":"session/prompt","params":{"prompt":[{"type":"text","text":` ~ JSONValue(x).toString ~ `}]}}`);
    assert(classifyDuringTurn(prompt("//x"), null, s) == DuringTurn.steer && s == "/x");
    assert(classifyDuringTurn(prompt("/plan"), null, s) == DuringTurn.defer);
    // `/subagents on|off` applies from the next request; --save waits.
    assert(classifyDuringTurn(prompt("/subagents off"), null, s) == DuringTurn.subagents && s == "off");
    assert(classifyDuringTurn(prompt("/subagents on"), null, s) == DuringTurn.subagents && s == "on");
    assert(classifyDuringTurn(prompt("/subagents off --save"), null, s) == DuringTurn.defer);
    assert(classifyDuringTurn(prompt("/subagents"), null, s) == DuringTurn.defer);
    assert(classifyDuringTurn(parseJSON(`{"method":"session/cancel","params":{"sessionId":"other"}}`), "me", s) == DuringTurn.defer);
    // Requeued escaped steers are re-escaped.
    auto q = requeueSteers(null, [Steer("/x")], [0], null);
    assert(promptText(get(q[0], "params")) == "//x");
    assert(isJsonRpcRequest(parseJSON(`{"jsonrpc":"2.0","method":"session/cancel"}`)));
    assert(!isJsonRpcRequest(parseJSON(`{}`)) && !isJsonRpcRequest(parseJSON(`null`)));
}

// rust: acp.rs::path_leading_prompts_reach_the_model_over_acp
unittest // a prompt starting with a path is a prompt, not a command (Rust #173)
{
    string t = "\n/workspace is the only path you share with the user.\n\nWrite a FEEL expression to /workspace/answer.feel";
    auto orig = t;
    assert(enforceSlashInvariant(t) is null && t == orig);
    t = "/tmp/foo is empty, why?";
    assert(enforceSlashInvariant(t) is null && t == "/tmp/foo is empty, why?");
    string s;
    auto prompt = parseJSON(`{"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/tmp/x is odd"}]}}`);
    assert(classifyDuringTurn(prompt, null, s) == DuringTurn.steer && s == "/tmp/x is odd");
}

// End to end: a prompt runs a tool, streams updates and returns its stop reason.
// rust: agent.rs::emits_acp_updates_for_messages_and_tools
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    auto reg = new ToolRegistry;
    reg.register(ToolDefinition("echo", "", parseJSON(`{"type":"object"}`)), (JSONValue a) => "pong");
    auto mock = new MockClient([LLMResponse("", "", [ToolCall.fromRaw("c1", "echo", `{}`)]), LLMResponse("done")]);
    auto agent = new Agent(mock, reg, Policy.init, null);
    string[] lines;
    auto srv = new AcpServer(agent, Host((string cwd) => "sys", null, null, "test"), (string l) { lines ~= l; });
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/new","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"hi"}]}}`);
    srv.receive(`{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/nope"}]}}`);
    srv.close();
    assert(srv.run());
    auto j = (size_t i) => parseJSON(lines[i]);
    assert(j(0)["result"]["protocolVersion"].integer == 1);
    auto sid = j(1)["result"]["sessionId"].str;
    string[] kinds;
    foreach (l; lines[2 .. $])
    {
        auto m = parseJSON(l);
        if ("method" in m) { assert(m["params"]["sessionId"].str == sid); kinds ~= m["params"]["update"]["sessionUpdate"].str; }
    }
    assert(kinds == ["tool_call", "tool_call_update", "agent_message_chunk"], kinds.format!"%s");
    auto r3 = parseJSON(lines[$ - 2]);
    assert(r3["id"].integer == 3 && r3["result"]["stopReason"].str == "end_turn" && r3["result"]["response"].str == "done");
    auto r4 = parseJSON(lines[$ - 1]);
    assert(r4["id"].integer == 4 && r4["result"]["response"].str.canFind("Unknown command /nope"));
    assert(agent.messages[0].content == "sys");

    import nano.tools.bash : execute;
    auto shell = ToolCall.fromRaw("shell", "bash", `{"command":"printf ok"}`);
    srv.toolStart(shell);
    srv.toolEnd(shell, execute(shell.arguments), false);
    auto terminal = parseJSON(lines[$ - 1])["params"]["update"];
    assert(terminal["rawOutput"].str == "ok");
    auto resources = terminal["_meta"]["resources"];
    assert(resources["version"].integer == 1 && resources["wallUs"].integer > 0);
    assert(resources["maxRssBytes"].integer > 0);
    // A fixture usage with a memory sample: the version 1 fields are kept
    // and memorySample sits beside them (issue #601).
    {
        import nano.memsample : MemorySample;
        import nano.tools.bash : BashUsage;
        import nano.option : some;
        BashUsage fx;
        fx.child.measured = true;
        fx.child.maxRssBytes = 4096;
        fx.wallUs = 1_500_000;
        fx.memory = some(MemorySample(2048, 1400, 4, 500, true));
        srv.toolUpdate("fixture", "ok", false, fx);
        auto res = parseJSON(lines[$ - 1])["params"]["update"]["_meta"]["resources"];
        assert(res["version"].integer == 1 && res["maxRssBytes"].integer == 4096 && res["wallUs"].integer == 1_500_000);
        auto ms = res["memorySample"];
        assert(ms["version"].integer == 1 && ms["rssMiBMs"].integer == 2048 && ms["coveredMs"].integer == 1400
            && ms["sampleCount"].integer == 4 && ms["intervalMs"].integer == 500
            && ms["scope"].str == "process-tree" && ms["partial"].boolean);
        assert(ms.objectNoRef.length == 7, "no samples, pids, paths or arguments");
        fx.memory = imported!"nano.option".none;
        srv.toolUpdate("fixture2", "ok", false, fx);
        assert("memorySample" !in parseJSON(lines[$ - 1])["params"]["update"]["_meta"]["resources"]);
    }
    srv.toolStart(shell);
    srv.toolEnd(shell, "denied", true);
    auto denied = parseJSON(lines[$ - 1])["params"]["update"];
    assert("_meta" !in denied);
}

// session/load replays a logged session as it was shown live: a failed tool
// is "failed", and a tool result keeps its image marker.
// rust: agent.rs::failed_tool_reports_failed_status_and_replay_covers_history
// rust: agent.rs::replay_shows_the_image_marker_on_persisted_tool_results
unittest
{
    import std.file : exists, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.attachment : Attachment;
    import nano.option : some;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.session : SessionLog;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-replay");
    if (exists(dir)) rmdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    JSONValue[] updates(string[] lines)
    {
        JSONValue[] u;
        foreach (l; lines)
        {
            auto m = parseJSON(l);
            if ("method" in m) u ~= m["params"]["update"];
        }
        return u;
    }
    static class Sink { string[] lines; }
    AcpServer server(LLMResponse[] script, Sink sink)
    {
        auto reg = new ToolRegistry;
        reg.register(ToolDefinition("broken", "fails", parseJSON(`{"type":"object"}`)), (JSONValue a) {
            throw new ToolError("boom");
            return "";
        });
        auto agent = new Agent(new MockClient(script), reg, Policy.init, null);
        return new AcpServer(agent, Host((string cwd) => "sys", null, dir, "test"), (string l) { sink.lines ~= l; });
    }

    auto live = new Sink;
    auto srv = server([LLMResponse("", "", [ToolCall.fromRaw("b1", "broken", `{}`)]), LLMResponse("sorry")], live);
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"try"}]}}`);
    srv.close();
    assert(srv.run());
    auto sid = parseJSON(live.lines[0])["result"]["sessionId"].str;
    auto u = updates(live.lines);
    assert(u[1]["status"].str == "failed", u[1].toString);

    auto replayed = new Sink;
    srv = server([], replayed);
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv.close();
    assert(srv.run());
    u = updates(replayed.lines);
    string[] kinds;
    foreach (x; u) kinds ~= x["sessionUpdate"].str;
    assert(kinds == ["user_message_chunk", "tool_call", "tool_call_update", "agent_message_chunk"], kinds.format!"%s");
    assert(u[0]["content"]["text"].str == "try");
    assert(u[2]["toolCallId"].str == "b1" && u[2]["status"].str == "failed", "replay matches the live status");

    // A persisted image result.
    auto log = new SessionLog(dir, "mock/m", "/w");
    auto sys = Message.system("sys");
    log.append(sys);
    auto call = Message.assistant("");
    call.toolCalls = [ToolCall.fromRaw("t1", "read_file", `{}`)];
    log.append(call);
    Attachment img;
    img.mediaType = "image/png";
    img.path = "x.png";
    img.width = 12;
    img.height = 34;
    img.extension = "png";
    auto res = Message.toolResult("t1", "read_file", "saw it");
    res.attachments = [img];
    log.append(res);
    auto shown = new Sink;
    srv = server([], shown);
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ log.id ~ `"}}`);
    srv.close();
    assert(srv.run());
    JSONValue upd;
    foreach (x; updates(shown.lines)) if (x["sessionUpdate"].str == "tool_call_update") upd = x;
    auto raw = upd["rawOutput"].str;
    assert(raw.canFind("[image: x.png, 12×34]") && raw.canFind("saw it"), raw);
}

// A failed `session/new` after `restart` adopted the log must not close the
// adopted writer: the failure cleanup guards on ownership, as `loadSession_`
// does, so a later prompt still logs (issue #248 review).
unittest
{
    import std.file : exists, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.session : SessionLog;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-newsession-fail");
    if (exists(dir)) rmdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto reg = new ToolRegistry;
    auto agent = new Agent(new MockClient([LLMResponse("ok")]), reg, Policy.init, null);
    string[] lines;
    auto srv = new AcpServer(agent, Host((string cwd) => "sys", null, dir, "test",
        // The hook load throws after `restart` adopted the new log: the
        // failure cleanup runs while the agent owns the writer.
        (string cwd) { if (false) return new HookManager(null, null); throw new Exception("hooks boom"); }),
        (string l) { lines ~= l; });
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv.close();
    assert(srv.run());
    // The request failed, but the adopted log is still the agent's live
    // writer: its records (the system prompt) are on disk, and a later
    // prompt appends to it rather than writing to a closed file.
    auto r1 = parseJSON(lines[0]);
    assert(r1["error"]["message"].str.canFind("hooks boom"), r1.toString);
    string path;
    agent.log.ifSome((SessionLog l) { path = l.path; });
    assert(path.length && exists(path));
    assert(readText(path).canFind(`"sys"`), "the adopted log kept its records");
    agent.log.ifSome((SessionLog l) { assert(l.isOpenForWrite, "the adopted log was not closed"); });
}

unittest // an unknown `--output-style` is refused before the workspace or session changes (issue #90)
{
    import std.algorithm : count;
    import std.file : exists, getcwd, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-style-check");
    if (exists(dir)) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = new Agent(new MockClient([LLMResponse("ok")]), new ToolRegistry, Policy.init, null);
    string[] lines, checked;
    auto host = Host(delegate string(string cwd) { assert(0, "no session is started"); }, null, dir, "test");
    host.checkOutputStyle = (string cwd) { checked ~= cwd; return "no output style named nope"; };
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    immutable was = getcwd();
    auto cwd = JSONValue(dir).toString;
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":` ~ cwd ~ `}}`);
    srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/load","params":{"sessionId":"x","cwd":` ~ cwd ~ `}}`);
    srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"hi"}]}}`);
    srv.close();
    assert(srv.run());
    assert(lines.length == 3 && lines.count!(l => parseJSON(l)["error"]["message"].str.canFind("nope")) == 3,
        format("%s", lines));
    assert(checked == [dir, dir, was] && getcwd() == was);
}

unittest // a session that can't be loaded or started leaves the current one's directory, prompt and style (issue #90)
{
    import std.file : exists, getcwd, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.safeio : realPath;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-load-fail");
    if (exists(dir)) rmdirRecurse(dir);
    immutable was = getcwd();
    scope (exit) { import std.file : chdir; chdir(was); rmdirRecurse(dir); }
    foreach (d; ["a", "b", "sessions"]) mkdirRecurse(buildPath(dir, d));
    dir = realPath(dir);
    immutable a = buildPath(dir, "a"), b = buildPath(dir, "b");
    auto agent = new Agent(new MockClient([LLMResponse("one"), LLMResponse("two")]), new ToolRegistry, Policy.init, null);
    string[] lines;
    string style; // the last directory whose prompt was built, as the app's state is
    string instructions = "first"; // read when a prompt is built, as AGENTS.md is
    bool broken;
    auto host = Host((string cwd) {
        style = cwd;
        if (broken && cwd == b) throw new Exception("no prompt");
        return instructions ~ " prompt of " ~ cwd;
    }, null, buildPath(dir, "sessions"), "test");
    host.modeSystemPrompt = (string cwd, bool plan) => instructions ~ " prompt of " ~ cwd;
    host.keepPromptState = () { auto s = style; return () { style = s; }; };
    host.outputStyle = () => style;
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    JSONValue request(string method, string[string] params)
    {
        srv.handle(JSONValue(["jsonrpc": JSONValue("2.0"), "id": JSONValue(1), "method": JSONValue(method),
            "params": JSONValue(params)]));
        return parseJSON(lines[$ - 1]);
    }
    auto live = request("session/new", ["cwd": a])["result"]["sessionId"].str;
    instructions = "edited"; // for sessions started from now on
    auto other = new SessionLog(host.sessionDir, "mock/m", b, null, "acp");
    immutable otherId = other.id, otherPath = other.path;
    other.close();
    void unchanged(JSONValue reply)
    {
        assert("error" in reply, reply.toString);
        assert(style == a && agent.messages[0].content == "first prompt of " ~ a, agent.messages[0].content);
        assert(srv.sessionId == live);
        assert(!exists(a) || getcwd() == a);
    }
    unchanged(request("session/load", ["sessionId": "missing", "cwd": b]));
    broken = true;
    unchanged(request("session/load", ["sessionId": otherId, "cwd": b]));
    unchanged(request("session/new", ["cwd": b]));
    broken = false;
    // Fails once B's prompt is built: the log can't be read back.
    { import std.file : write; write(otherPath, "not a session\n"); }
    unchanged(request("session/load", ["sessionId": otherId, "cwd": b]));

    // The session's directory is gone, so there is no going back to it: the
    // session answers what it already did and runs nothing in B.
    JSONValue prompt(string id)
    {
        srv.handle(parseJSON(format(`{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"messageId":"%s",`
            ~ `"prompt":[{"type":"text","text":"hi"}]}}`, id)));
        return parseJSON(lines[$ - 1]);
    }
    assert(prompt("m1")["result"]["response"].str == "one");
    rmdirRecurse(a);
    unchanged(request("session/load", ["sessionId": "missing", "cwd": b]));
    void refused(JSONValue reply)
    {
        unchanged(reply);
        assert(reply["error"]["message"].str.canFind("working directory no longer exists"), reply.toString);
    }
    refused(prompt("m2"));
    refused(request("session/set_name", ["name": "perf"]));
    refused(request("session/new", null)); // B was never its directory
    assert(srv.command("/compact", JSONValue(1))["error"]["message"].str.canFind("no longer exists"));
    assert(prompt("m1")["result"]["response"].str == "one");
    unchanged(request("session/load", ["sessionId": "missing", "cwd": b]));
    refused(prompt("m2"));
    assert("result" in request("session/new", ["cwd": b]));
    assert(getcwd() == b && agent.messages[0].content == "edited prompt of " ~ b);
    assert(prompt("m3")["result"]["response"].str == "two");
    agent.log.ifSome((SessionLog l) { l.close(); });
}

unittest // starting or loading a session writes no style record that could leave it half set up (issue #90)
{
    import std.algorithm : count;
    import std.file : exists, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-style-setup");
    if (exists(dir)) rmdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = new Agent(new MockClient([LLMResponse("one"), LLMResponse("two")]), new ToolRegistry, Policy.init, null);
    string[] lines;
    string style = "concise";
    bool fail = true;
    auto host = Host((string cwd) => "sys", null, dir, "test");
    host.outputStyle = () => style;
    // Called once the session's log is adopted: the disk is full from here.
    host.sessionWindowReset = () { if (fail) agent.log.ifSome((SessionLog l) { l.failNextWrite = true; }); };
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    void request(string method, string params)
    {
        srv.handle(parseJSON(format(`{"jsonrpc":"2.0","id":1,"method":"%s","params":%s}`, method, params)));
    }
    enum prompt = `{"prompt":[{"type":"text","text":"hi"}]}`;
    request("session/new", `{}`);
    assert("result" in parseJSON(lines[$ - 1]), lines[$ - 1]);
    // The first turn's record fails that request only; the next one writes it.
    request("session/prompt", prompt);
    assert("error" in parseJSON(lines[$ - 1]), lines[$ - 1]);
    request("session/prompt", prompt);
    assert(lines[$ - 1].canFind(`"response":"one"`), lines[$ - 1]);
    string path, id;
    agent.log.ifSome((SessionLog l) { path = l.path; id = l.id; });
    assert(readText(path).count(`"output_style":"concise"`) == 1);
    // Loaded under another style, after another session.
    fail = false;
    request("session/new", `{}`);
    fail = true;
    style = "explanatory";
    request("session/load", `{"sessionId":"` ~ id ~ `"}`);
    assert("result" in parseJSON(lines[$ - 1]), lines[$ - 1]);
    request("session/prompt", prompt);
    assert("error" in parseJSON(lines[$ - 1]), lines[$ - 1]);
    request("session/prompt", prompt);
    assert(lines[$ - 1].canFind(`"response":"two"`), lines[$ - 1]);
    assert(readText(path).count(`"output_style":"explanatory"`) == 1);
    agent.log.ifSome((SessionLog l) { l.close(); });
}

unittest // a failed style record fails its request before the input is logged, and the server goes on (issue #90)
{
    import std.algorithm : count;
    import std.file : exists, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-style-log");
    if (exists(dir)) rmdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = new Agent(new MockClient([LLMResponse("one"), LLMResponse("two")]), new ToolRegistry, Policy.init, null);
    string[] lines;
    string style = "default";
    size_t refreshed;
    auto host = Host((string cwd) => "sys", null, dir, "test");
    host.outputStyle = () => style;
    host.beforePrompt = () {
        // The first prompt picks up a changed style, whose record can't be written.
        if (++refreshed == 1)
        {
            style = "concise";
            agent.log.ifSome((SessionLog l) { l.failNextWrite = true; });
        }
        return string.init;
    };
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    string path;
    srv.newSession();
    agent.log.ifSome((SessionLog l) { path = l.path; });
    void prompt(int id, string text)
    {
        srv.handle(parseJSON(format(`{"jsonrpc":"2.0","id":%s,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"%s"}]}}`,
            id, text)));
    }
    prompt(1, "first");
    assert(parseJSON(lines[$ - 1])["id"].integer == 1 && "error" in parseJSON(lines[$ - 1]), lines[$ - 1]);
    assert(!readText(path).canFind(`"first"`));
    prompt(2, "second");
    assert(lines.canFind!(l => l.canFind(`"response":"one"`)), format("%s", lines));
    // A peer's message is refreshed too, and its failure has no request to fail.
    style = "explanatory";
    srv.runTurn(JSONValue.init, "from a peer", null, true, "peer");
    assert(refreshed == 3 && readText(path).count(`"output_style":"explanatory"`) == 1, readText(path));
    style = "default";
    agent.takenInput = "/nowhere/message";
    agent.log.ifSome((SessionLog l) { l.failNextWrite = true; });
    srv.runTurn(JSONValue.init, "lost", null, true, "peer");
    assert(agent.takenInput is null && lines[$ - 1].canFind("not answered"), lines[$ - 1]);
    agent.log.ifSome((SessionLog l) { l.close(); });
}

unittest // a completed input is answered from its record, though the style's can't be written (issue #90)
{
    import std.file : exists, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.permissions : Policy;
    import nano.providers.mock;
    import nano.tools;
    auto dir = buildPath(tempDir, "nano-acp-style-replay");
    if (exists(dir)) rmdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto agent = new Agent(new MockClient([LLMResponse("one"), LLMResponse("two")]), new ToolRegistry, Policy.init, null);
    string[] lines;
    string style = "concise";
    size_t refreshed;
    auto host = Host((string cwd) => "sys", null, dir, "test");
    host.outputStyle = () => style;
    host.beforePrompt = () { refreshed++; return string.init; };
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    srv.newSession();
    JSONValue prompt(string id)
    {
        srv.handle(parseJSON(format(`{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"messageId":"%s",`
            ~ `"prompt":[{"type":"text","text":"text of %s"}]}}`, id, id)));
        return parseJSON(lines[$ - 1]);
    }
    assert(prompt("m1")["result"]["response"].str == "one" && refreshed == 1);
    style = "explanatory";
    agent.log.ifSome((SessionLog l) { l.failNextWrite = true; });
    assert(prompt("m1")["result"]["response"].str == "one" && refreshed == 1);
    // A new input does need the record.
    assert("error" in prompt("m2") && refreshed == 2);
    agent.log.ifSome((SessionLog l) { assert(!readText(l.path).canFind("text of m2")); });
    assert(prompt("m2")["result"]["response"].str == "two");
    agent.log.ifSome((SessionLog l) { l.close(); });
}

// rust: acp.rs::escaped_prompts_steer_mid_turn_while_commands_defer
// rust: acp.rs::only_jsonrpc_requests_count_as_valid_acp
// rust: acp.rs::only_unabsorbed_steers_are_requeued
// rust: acp.rs::requeued_escaped_steers_are_re_escaped
// rust: acp.rs::slash_prompts_never_reach_the_model_over_acp
unittest
{
    JSONValue prompt(string t)
    {
        return parseJSON(`{"method":"session/prompt","params":{"prompt":[{"type":"text","text":` ~ JSONValue(t).toString ~ `}]}}`);
    }
    string s;
    assert(classifyDuringTurn(prompt("//usr/lib is big"), null, s) == DuringTurn.steer && s == "/usr/lib is big");
    assert(classifyDuringTurn(prompt("keep going"), null, s) == DuringTurn.steer && s == "keep going");
    assert(classifyDuringTurn(prompt("/plan"), null, s) == DuringTurn.defer);
    assert(classifyDuringTurn(prompt("   "), null, s) == DuringTurn.defer);

    assert(isJsonRpcRequest(parseJSON(`{"jsonrpc": "2.0", "method": "initialize", "id": 1}`)));
    assert(isJsonRpcRequest(parseJSON(`{"jsonrpc": "2.0", "method": "session/cancel"}`)));
    foreach (bad; [`{}`, `null`, `42`, `{"method": "initialize"}`, `{"jsonrpc": "2.0"}`, `{"jsonrpc": "2.0", "method": 1}`])
        assert(!isJsonRpcRequest(parseJSON(bad)), bad);

    string[] order(JSONValue[] xs)
    {
        string[] o;
        foreach (m; xs) o ~= getStr(m, "method") == "session/prompt" ? promptText(get(m, "params")) : getStr(m, "method");
        return o;
    }
    // Three steers arrived; the first was absorbed into the turn.
    auto q = requeueSteers([parseJSON(`{"method": "cmd"}`)], [Steer("b"), Steer("c")], [0, 0, 1], null);
    assert(order(q) == ["b", "cmd", "c"], order(q).format!"%s");
    q = requeueSteers(null, [Steer("/usr/lib is big")], [0], "s");
    assert(promptText(get(q[0], "params")) == "//usr/lib is big");
    q = requeueSteers(null, [Steer("keep going")], [0], "s");
    assert(promptText(get(q[0], "params")) == "keep going");

    string t = "/exin";
    assert(enforceSlashInvariant(t).startsWith("Unknown command /exin. Did you mean /exit?"), enforceSlashInvariant(t));
    foreach (h; ["/help", "/help me"])
    {
        t = h;
        assert(enforceSlashInvariant(t) == "Can't run /help: this command is not available over ACP", h);
    }
    foreach (cmd; ["/settings foo", "/plan foo", "/tools foo", "/providers foo", "/model"])
    {
        t = cmd;
        assert(enforceSlashInvariant(t) == format(`Can't run "%s" over ACP`, cmd), enforceSlashInvariant(t));
    }
    t = "  /exin";
    assert(enforceSlashInvariant(t) !is null);
    t = "//usr/lib is big";
    assert(enforceSlashInvariant(t) is null && t == "/usr/lib is big");
    t = "hello world\n";
    assert(enforceSlashInvariant(t) is null && t == "hello world\n");
}

// `/subagents off|on` over ACP switches the agent tool for the next request.
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import nano.subagent : ChildBudget, SubClientFactory;
    static final class NoClients : SubClientFactory
    {
        ChildBudget budget(string spec) const { return ChildBudget.init; }
        LLMClient make(string spec, out string keyName, out string key) const { assert(0, "no sub-agent runs here"); }
    }
    auto agent = new Agent(new MockClient([LLMResponse("ok")]), new ToolRegistry, Policy.init, null);
    agent.subagentClients = new immutable NoClients;
    string[] lines;
    auto srv = new AcpServer(agent, Host((string cwd) => "sys", null, null, "test"), (string l) { lines ~= l; });
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/subagents off"}]}}`);
    srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/tools"}]}}`);
    srv.receive(`{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/subagents on --save"}]}}`);
    srv.receive(`{"jsonrpc":"2.0","id":5,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/subagents on"}]}}`);
    srv.close();
    assert(srv.run());
    JSONValue[long] byId;
    foreach (l; lines)
    {
        auto m = parseJSON(l);
        if ("id" in m) byId[m["id"].integer] = m;
    }
    assert(!byId[2]["result"]["subagents"].boolean, lines.format!"%s");
    assert(!byId[3]["result"]["tools"].arrayNoRef.canFind!(t => t.str == "agent"));
    assert(byId[4]["error"]["message"].str.canFind("--save"), "no host save: refused");
    assert(byId[5]["result"]["subagents"].boolean && agent.offeredTools.canFind!(t => t.name == "agent"));
}

// issue #297: `/subagents off --save` makes off the default `session/new`
// resets to (as a fresh process would read it); a failed save does not.
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import nano.subagent : ChildBudget, SubClientFactory;
    static final class NoClients : SubClientFactory
    {
        ChildBudget budget(string spec) const { return ChildBudget.init; }
        LLMClient make(string spec, out string keyName, out string key) const { assert(0, "no sub-agent runs here"); }
    }
    foreach (fail; [false, true])
    {
        auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
        agent.subagentClients = new immutable NoClients;
        assert(agent.subagentsOn);
        auto host = Host((string cwd) => "sys", null, null, "test");
        host.saveSubagents = (bool on) => fail ? "could not save: disk full" : "saved to /cfg";
        auto srv = new AcpServer(agent, host, (string l) {});
        srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
        srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/subagents off --save"}]}}`);
        srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/new","params":{}}`);
        srv.close();
        assert(srv.run());
        assert(agent.subagentsOn == fail);
    }
}

// issue #297: ACP `/model`, `/subagents` and `/thinking` log `settings`
// records, and `session/load` restores them (without failing when a model is
// unavailable).
unittest
{
    import std.file : exists, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import nano.subagent : ChildBudget, SubClientFactory;
    import nano.thinking : Thinking;
    static final class NoClients : SubClientFactory
    {
        ChildBudget budget(string spec) const { return ChildBudget.init; }
        LLMClient make(string spec, out string keyName, out string key) const { assert(0, "no sub-agent runs here"); }
    }
    static final class NamedMock : MockClient
    {
        string prov, mod;
        this(string p, string m) pure { super([]); prov = p; mod = m; }
        override string providerName() const pure { return prov; }
        override string modelName() const pure { return mod; }
    }
    auto dir = buildPath(tempDir, "nano-acp-settings-restore");
    if (exists(dir)) rmdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);

    auto agent1 = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    agent1.subagentClients = new immutable NoClients;
    agent1.budget.setConfiguredWindow(ConfiguredWindow(7_777, "startup provider"));
    agent1.learnedWindow = 4_000;
    agent1.learnedMaxOutput = 512;
    string[] lines1;
    Host host1;
    host1.systemPrompt = (string cwd) => "sys";
    host1.makeClient = (string spec) => new NamedMock("alt", spec);
    host1.windowFor = (string spec) => ConfiguredWindow(5_555, "switched provider");
    host1.sessionDir = dir;
    host1.version_ = "test";
    auto srv1 = new AcpServer(agent1, host1, (string l) { lines1 ~= l; });
    srv1.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv1.receive(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/model other"}]}}`);
    srv1.receive(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/subagents off"}]}}`);
    srv1.receive(`{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/thinking high"}]}}`);
    srv1.close();
    assert(srv1.run());
    assert(agent1.configuredWindow == 5_555);
    assert(agent1.learnedWindow == 0 && agent1.learnedMaxOutput == 0);
    auto sid = parseJSON(lines1[0])["result"]["sessionId"].str;
    agent1.replaceLog(Option!SessionLog.init);

    auto agent2 = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    agent2.subagentClients = new immutable NoClients;
    string[] lines2;
    Host host2;
    host2.systemPrompt = (string cwd) => "sys";
    host2.makeClient = (string spec) {
        assert(spec == "alt/other", spec);
        return new NamedMock("alt", "other");
    };
    host2.sessionDir = dir;
    host2.version_ = "test";
    auto srv2 = new AcpServer(agent2, host2, (string l) { lines2 ~= l; });
    srv2.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv2.close();
    assert(srv2.run());
    assert(agent2.client.providerName == "alt" && agent2.client.modelName == "other");
    assert(!agent2.subagentsOn);
    assert(!agent2.sessionThinking.isNull && agent2.sessionThinking.get == Thinking.of("high"));
    agent2.replaceLog(Option!SessionLog.init);

    // session/load then session/new: the new session starts from the startup
    // defaults, not the loaded session's settings, so it behaves live as it
    // does when reloaded (issue #297).
    auto agentN = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    agentN.subagentClients = new immutable NoClients;
    agentN.budget.setConfiguredWindow(ConfiguredWindow(8_888, "startup provider"));
    const startSub = agentN.subagentsOn, startMode = agentN.compactionMode, startAuto = agentN.budget.autoCompact;
    Host hostN = host2;
    hostN.makeClient = (string spec) => new NamedMock("alt", "other");
    hostN.windowFor = (string spec) => ConfiguredWindow(6_666, "switched provider");
    string[] linesN;
    auto srvN = new AcpServer(agentN, hostN, (string l) { linesN ~= l; });
    srvN.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srvN.receive(`{"jsonrpc":"2.0","id":3,"method":"session/new","params":{}}`);
    srvN.close();
    assert(srvN.run());
    assert(agentN.subagentsOn == startSub && startSub, linesN.format!"%s");
    assert(agentN.compactionMode == startMode && agentN.budget.autoCompact == startAuto);
    assert(agentN.sessionThinking.isNull);
    assert(agentN.configuredWindow == 6_666, "the active provider's window, not the loaded one's");
    auto newSid = parseJSON(linesN[$ - 1])["result"]["sessionId"].str;
    assert(newSid != sid);
    agentN.replaceLog(Option!SessionLog.init);
    // Reloading the new session reproduces what it had live.
    auto agentR = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    agentR.subagentClients = new immutable NoClients;
    auto srvR = new AcpServer(agentR, hostN, (string l) {});
    srvR.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ newSid ~ `"}}`);
    srvR.close();
    assert(srvR.run());
    assert(agentR.subagentsOn == agentN.subagentsOn && agentR.compactionMode == agentN.compactionMode);
    assert(agentR.sessionThinking.isNull);
    agentR.replaceLog(Option!SessionLog.init);

    // An unavailable model during session/load falls back to the current client.
    auto agent3 = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    string[] lines3;
    Host host3;
    host3.systemPrompt = (string cwd) => "sys";
    host3.makeClient = (string spec) { throw new Exception("gone: " ~ spec); };
    host3.sessionDir = dir;
    host3.version_ = "test";
    auto srv3 = new AcpServer(agent3, host3, (string l) { lines3 ~= l; });
    srv3.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv3.close();
    assert(srv3.run());
    assert(agent3.client.providerName == "mock" && agent3.client.modelName == "mock");
    assert(!agent3.subagentsOn);
    assert(!agent3.sessionThinking.isNull && agent3.sessionThinking.get == Thinking.of("high"));
    agent3.replaceLog(Option!SessionLog.init);

    // A failed restore falls back to the config model, not the client an
    // earlier session switched to; a removed provider is not reparsed; the
    // restored window comes from the target provider, and the system prompt
    // follows the restored mode.
    auto agent4 = new Agent(new NamedMock("prev", "stale"), new ToolRegistry, Policy.init, null);
    string[] lines4, built4;
    Host host4;
    host4.systemPrompt = (string cwd) => "sys-normal";
    host4.modeSystemPrompt = (string cwd, bool plan) => plan ? "sys-plan" : "sys-normal";
    host4.configModel = "cfg/default";
    host4.savedModelKnown = (string spec) => !spec.startsWith("alt/");
    host4.windowFor = (string spec) => ConfiguredWindow(1234, "test window");
    host4.makeClient = (string spec) {
        built4 ~= spec;
        return new NamedMock("cfg", "default");
    };
    host4.sessionDir = dir;
    host4.version_ = "test";
    auto srv4 = new AcpServer(agent4, host4, (string l) { lines4 ~= l; });
    srv4.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv4.close();
    assert(srv4.run());
    assert(built4 == ["cfg/default"], built4[0]);
    assert(agent4.client.providerName == "cfg" && agent4.client.modelName == "default");
    assert(agent4.configuredWindow == 1234);
    assert(agent4.messages[0].content == "sys-normal");
    agent4.replaceLog(Option!SessionLog.init);

    // No rebuild (the fallback is already the active model): the window is
    // still resolved for the active provider, not left at the startup one.
    auto agent5 = new Agent(new NamedMock("cfg", "default"), new ToolRegistry, Policy.init, null);
    agent5.budget.setConfiguredWindow(ConfiguredWindow(99, "startup provider"));
    built4 = null;
    auto srv5 = new AcpServer(agent5, host4, (string l) {});
    srv5.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv5.close();
    assert(srv5.run());
    assert(built4.length == 0, built4[0]);
    assert(agent5.configuredWindow == 1234);
    agent5.replaceLog(Option!SessionLog.init);

    // A failed switch with the config model already active still resolves
    // the active provider's window; a windowFor that throws keeps the load.
    Host host6 = host4;
    host6.savedModelKnown = (string spec) => true;
    host6.makeClient = (string spec) { throw new Exception("no such model"); return new NamedMock("x", "y"); };
    auto agent6 = new Agent(new NamedMock("cfg", "default"), new ToolRegistry, Policy.init, null);
    agent6.budget.setConfiguredWindow(ConfiguredWindow(99, "startup provider"));
    auto srv6 = new AcpServer(agent6, host6, (string l) {});
    srv6.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv6.close();
    assert(srv6.run());
    assert(agent6.configuredWindow == 1234);
    agent6.replaceLog(Option!SessionLog.init);

    host6.windowFor = (string spec) { throw new Exception("provider removed"); return ConfiguredWindow.init; };
    auto agent7 = new Agent(new NamedMock("cfg", "default"), new ToolRegistry, Policy.init, null);
    auto srv7 = new AcpServer(agent7, host6, (string l) {});
    srv7.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid ~ `"}}`);
    srv7.close();
    assert(srv7.run());
    assert(agent7.messages.length > 0);
    agent7.replaceLog(Option!SessionLog.init);

    // A record of `context_window = 0` ("from provider/model": a switch with
    // no configured window) restores the provider's own window, not the
    // top-level one `windowFor` would resolve.
    Host host8 = host1;
    host8.windowFor = (string spec) => ConfiguredWindow.init;
    auto agent8 = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    string[] lines8;
    auto srv8 = new AcpServer(agent8, host8, (string l) { lines8 ~= l; });
    srv8.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv8.receive(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"/model other"}]}}`);
    srv8.close();
    assert(srv8.run());
    auto sid8 = parseJSON(lines8[0])["result"]["sessionId"].str;
    agent8.replaceLog(Option!SessionLog.init);
    Host host9 = host8;
    host9.makeClient = (string spec) => new NamedMock("alt", "other");
    host9.windowFor = (string spec) => ConfiguredWindow(64_000, "context_window in config");
    host9.providerWindowFor = (string spec) => ConfiguredWindow(3_333, "provider context_window");
    auto agent9 = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    auto srv9 = new AcpServer(agent9, host9, (string l) {});
    srv9.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sid8 ~ `"}}`);
    srv9.close();
    assert(srv9.run());
    assert(agent9.configuredWindow == 3_333);
    agent9.replaceLog(Option!SessionLog.init);

    // A window recorded without a model (a `/settings` edit) belongs to the
    // header's model: a load that falls back to another model drops it.
    {
        auto la = new SessionLog(dir, "hdr/one", "/");
        SessionSettings ws;
        ws.contextWindow = 4_242;
        la.settings(ws);
        auto sidA = la.id;
        la.close();
        Host hostW = host3; // makeClient throws: stays on mock/mock
        hostW.windowFor = (string spec) => ConfiguredWindow(777, "fallback provider");
        auto agentW = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
        auto srvW = new AcpServer(agentW, hostW, (string l) {});
        srvW.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sidA ~ `"}}`);
        srvW.close();
        assert(srvW.run());
        assert(agentW.configuredWindow != 4_242, "model hdr/one's window applied to mock/mock");
        agentW.replaceLog(Option!SessionLog.init);
    }

    // A header naming the live model by a bare name or alias still owns the
    // window: it is compared canonically, as the REPL does.
    {
        auto lb = new SessionLog(dir, "one", "/");
        SessionSettings ws;
        ws.contextWindow = 4_343;
        lb.settings(ws);
        auto sidB = lb.id;
        lb.close();
        Host hostB = host3;
        hostB.makeClient = (string spec) => new NamedMock("hdr", "one");
        hostB.canonicalModel = (string spec) => spec == "one" ? "hdr/one" : spec;
        auto agentB = new Agent(new NamedMock("hdr", "one"), new ToolRegistry, Policy.init, null);
        auto srvB = new AcpServer(agentB, hostB, (string l) {});
        srvB.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sidB ~ `"}}`);
        srvB.close();
        assert(srvB.run());
        assert(agentB.configuredWindow == 4_343, "a bare header model lost its window");
        agentB.replaceLog(Option!SessionLog.init);
    }

    // A provider-derived snapshot (128k) is not pinned: the load takes the
    // live provider's window (32k, lowered in config since); a user-marked
    // record of the same size is an override (issue #315).
    foreach (fromProvider; [true, false])
    {
        auto lp = new SessionLog(dir, "hdr/one", "/");
        SessionSettings ws;
        ws.model = "hdr/one";
        ws.contextWindow = 128_000;
        ws.contextWindowFromProvider = fromProvider;
        lp.settings(ws);
        auto sidP = lp.id;
        lp.close();
        Host hostP = host3;
        hostP.makeClient = (string spec) => new NamedMock("hdr", "one");
        hostP.providerWindowFor = (string spec) => ConfiguredWindow(32_000, "provider context_window");
        long told = -1;
        bool toldFromProvider;
        string[] order;
        hostP.sessionWindowReset = () { order ~= "reset"; };
        hostP.sessionWindowRestored = (long r, bool fp) { told = r; toldFromProvider = fp; order ~= "restored"; };
        auto agentP = new Agent(new NamedMock("hdr", "one"), new ToolRegistry, Policy.init, null);
        auto srvP = new AcpServer(agentP, hostP, (string l) {});
        srvP.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sidP ~ `"}}`);
        srvP.close();
        assert(srvP.run());
        if (fromProvider)
            assert(agentP.configuredWindow == 32_000 && agentP.budget.configuredWindowSource == "provider context_window",
                "a provider snapshot restores the live provider window");
        else
            assert(agentP.configuredWindow == 128_000 && agentP.budget.configuredWindowSource == "the session's settings",
                "a user-marked window restores as an override");
        assert(told == 128_000 && toldFromProvider == fromProvider, "the host (and sub-agent budgets) hear the restored window");
        assert(order == ["reset", "restored"], "the host drops a previous session's window before the load restores one");
        agentP.replaceLog(Option!SessionLog.init);
    }

    // A `session/new` under startup `--plan` records plan mode, so a
    // flag-free server loading it restores plan mode.
    {
        import nano.mode : AgentMode;
        Host hostP = host2;
        hostP.plan = true;
        auto agentP = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
        string[] linesP;
        auto srvP = new AcpServer(agentP, hostP, (string l) { linesP ~= l; });
        srvP.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
        srvP.close();
        assert(srvP.run());
        auto sidP = parseJSON(linesP[0])["result"]["sessionId"].str;
        agentP.replaceLog(Option!SessionLog.init);
        auto agentL = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
        auto srvL = new AcpServer(agentL, host3, (string l) {});
        srvL.receive(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"` ~ sidP ~ `"}}`);
        srvL.close();
        assert(srvL.run());
        assert(agentL.control.mode == AgentMode.plan);
        agentL.replaceLog(Option!SessionLog.init);
    }
}

// Issue #300: `session/set_name` sets, refuses and clears the handle; the
// session's `_meta` carries it, and `Host.name` names a new session.
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import std.process : environment;
    auto root = buildPath(tempDir, "nd-acp-name");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "sessions"));
    mkdirRecurse(buildPath(root, "peers"));
    environment["NANO_CODER_PEERS"] = buildPath(root, "peers");
    scope (exit) { environment.remove("NANO_CODER_PEERS"); rmdirRecurse(root); }
    auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    scope (exit) agent.releaseName();
    string[] lines;
    auto host = Host((string cwd) => "sys", null, buildPath(root, "sessions"), "test");
    host.name = "first";
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/set_name","params":{"name":"perf"}}`);
    srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/new","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/set_name","params":{"name":"perf"}}`);
    srv.receive(`{"jsonrpc":"2.0","id":4,"method":"session/set_name","params":{"name":"Not Valid"}}`);
    srv.receive(`{"jsonrpc":"2.0","id":5,"method":"session/set_name","params":{"name":"again"}}`);
    srv.receive(`{"jsonrpc":"2.0","id":6,"method":"session/set_name","params":{"name":null}}`);
    srv.receive(`{"jsonrpc":"2.0","id":7,"method":"session/set_name","params":{"handle":"x"}}`);
    srv.close();
    srv.run();
    JSONValue[long] byId;
    foreach (l; lines)
    {
        auto m = parseJSON(l);
        if (auto id = "id" in m) byId[id.integer] = m;
    }
    assert(byId[1]["error"]["message"].str.canFind("no active session"), byId[1].toString);
    assert(byId[2]["result"]["_meta"]["name"].str == "first", byId[2].toString);
    assert(byId[3]["result"]["name"].str == "perf", byId[3].toString);
    assert("error" in byId[4], byId[4].toString);
    assert(byId[5]["result"]["name"].str == "again", byId[5].toString);
    assert(byId[6]["result"]["name"].type == JSONType.null_, byId[6].toString);
    assert(byId[7]["error"]["message"].str.canFind("required"), byId[7].toString);
    assert(agent.name is null);
    agent.log.ifSome((SessionLog l) { l.close(); });
}

// Issue #300: a failed log write on `session/set_name` is an error reply;
// the server keeps serving and the handle is unchanged.
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import nano.session : SessionLog;
    import nano.option : ifSome;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import std.process : environment;
    auto root = buildPath(tempDir, "nd-acp-name-fail");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "sessions"));
    mkdirRecurse(buildPath(root, "peers"));
    environment["NANO_CODER_PEERS"] = buildPath(root, "peers");
    scope (exit) { environment.remove("NANO_CODER_PEERS"); rmdirRecurse(root); }
    auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    scope (exit) agent.releaseName();
    string[] lines;
    bool armed;
    // Right after the first rename succeeds, arm the next log write to fail.
    auto host = Host((string cwd) {
        if (agent.name == "perf" && !armed) { armed = true; agent.log.ifSome((SessionLog l) { l.failNextWrite = true; }); }
        return "sys";
    }, null, buildPath(root, "sessions"), "test");
    auto srv = new AcpServer(agent, host, (string l) { lines ~= l; });
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":2,"method":"session/set_name","params":{"name":"perf"}}`);
    srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/set_name","params":{"name":"other"}}`);
    srv.receive(`{"jsonrpc":"2.0","id":4,"method":"session/set_name","params":{"name":"other"}}`);
    srv.close();
    srv.run();
    JSONValue[long] byId;
    foreach (l; lines)
    {
        auto m = parseJSON(l);
        if (auto id = "id" in m) byId[id.integer] = m;
    }
    assert(byId[2]["result"]["name"].str == "perf", byId[2].toString);
    assert(byId[3]["error"]["message"].str.canFind("can't record the handle"), byId[3].toString);
    assert(byId[4]["result"]["name"].str == "other", byId[4].toString);
}

// Issue #300: a rename re-renders the system prompt for the session's
// current mode (plan), not the startup one.
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import nano.session : SessionLog;
    import nano.option : ifSome;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import std.process : environment;
    auto root = buildPath(tempDir, "nd-acp-name-plan");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "sessions"));
    mkdirRecurse(buildPath(root, "peers"));
    environment["NANO_CODER_PEERS"] = buildPath(root, "peers");
    scope (exit) { environment.remove("NANO_CODER_PEERS"); rmdirRecurse(root); }
    auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
    scope (exit) agent.releaseName();
    auto host = Host((string cwd) => "sys-normal", null, buildPath(root, "sessions"), "test");
    // The session enters plan mode once session/new has built its final
    // prompt (as a mode switch mid-session would), before the rename.
    import nano.mode : AgentMode;
    int built;
    host.systemPrompt = (string cwd) {
        scope (exit) if (++built == 2) agent.control.mode = AgentMode.plan;
        return "sys-normal";
    };
    host.modeSystemPrompt = (string cwd, bool plan) => plan ? "sys-plan" : "sys-normal";
    auto srv = new AcpServer(agent, host, (string l) {});
    srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
    srv.receive(`{"jsonrpc":"2.0","id":3,"method":"session/set_name","params":{"name":"perf"}}`);
    srv.close();
    srv.run();
    assert(agent.name == "perf");
    assert(agent.messages[0].content == "sys-plan", agent.messages[0].content);
    agent.log.ifSome((SessionLog l) { l.close(); });
}

/// The `user_message_chunk` update for input from another session (issue
/// #347): the labelled text plus `_meta.peer.fromSession`, the sender's id.
JSONValue peerUserChunk(string t, string senderId) pure
{
    auto u = JSONValue(["sessionUpdate": JSONValue("user_message_chunk"), "content": textBlock(t)]);
    u["_meta"] = JSONValue(["peer": JSONValue(["fromSession": senderId])]);
    return u;
}

/// The `user_message_chunk` update for user input: a peer chunk when
/// `senderId` names another session, else a plain one. Live echoes and
/// history replay share it so provenance looks the same both ways.
JSONValue userChunk(string t, string senderId) pure
{
    if (senderId.length) return peerUserChunk(t, senderId);
    return JSONValue(["sessionUpdate": JSONValue("user_message_chunk"), "content": textBlock(t)]);
}

/// Whether an ACP session takes inter-session messages (issue #347): only
/// when opted in for ACP with `--session-messages` or `acp_session_messages`.
/// The interactive `session_messages` doesn't apply: a worker runs
/// unattended, so any local session could otherwise steer it.
bool acpSessionMessages(bool flag, bool acpKey) pure nothrow @nogc
{
    return flag || acpKey;
}

unittest
{
    auto u = peerUserChunk("[from session s1] hi", "s1-full");
    assert(u["sessionUpdate"].str == "user_message_chunk");
    assert(u["_meta"]["peer"]["fromSession"].str == "s1-full");
    auto r = userChunk("[from session s1] hi", "s1-full");
    assert(r["_meta"]["peer"]["fromSession"].str == "s1-full", "a replayed peer input keeps its sender");
    auto o = userChunk("hi", null);
    assert(o["sessionUpdate"].str == "user_message_chunk" && o.toString().indexOf("_meta") < 0);
    assert(!acpSessionMessages(false, false));
    assert(acpSessionMessages(true, false) && acpSessionMessages(false, true));
}

// Issue #347: a config with `session_messages = true` doesn't make an ACP
// session reachable (no socket, no `session_send`); the ACP opt-in does.
unittest
{
    import nano.providers.mock;
    import nano.tools;
    import nano.permissions : Policy;
    import nano.config : Config;
    import nano.session : SessionLog;
    import nano.option : ifSome;
    import std.algorithm : any;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, dirEntries, SpanMode;
    import std.path : buildPath;
    import std.process : environment;
    auto root = buildPath(tempDir, "nd-acp-347");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "sessions"));
    // A short registry path: a socket path over ~104 bytes can't be bound,
    // and the macOS temp dir plus a generated session id exceeds it.
    import std.conv : to;
    import std.process : thisProcessID;
    auto peersDir = "/tmp/nd347-" ~ thisProcessID.to!string;
    if (peersDir.exists) rmdirRecurse(peersDir);
    mkdirRecurse(peersDir);
    environment["NANO_CODER_PEERS"] = peersDir;
    scope (exit) { environment.remove("NANO_CODER_PEERS"); rmdirRecurse(root); rmdirRecurse(peersDir); }
    Config cfg;
    cfg.sessionMessages = true;
    foreach (flag; [false, true])
    {
        auto agent = new Agent(new MockClient([]), new ToolRegistry, Policy.init, null);
        auto host = Host((string cwd) => "sys", null, buildPath(root, "sessions"), "test");
        host.sessionMessages = acpSessionMessages(flag, cfg.acpSessionMessages);
        bool listening, replied;
        auto srv = new AcpServer(agent, host, (string l) {
            // The reply to session/new: the listener (if any) is up now.
            if (!replied && l.canFind(`"id":1`))
            {
                replied = true;
                listening = dirEntries(peersDir, "*.sock", SpanMode.shallow).any!(e => true);
            }
        });
        // No ssh destination, so nothing is dialled.
        import nano.remotes : Site;
        agent.site = some(Site(peersDir, buildPath(root, "sessions"), "here", "test"));
        srv.receive(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`);
        srv.close();
        srv.run();
        assert(replied && agent.messaging.messagesOn == flag && listening == flag, format!"%s %s %s %s"(flag, replied, agent.messaging.messagesOn, listening));
        // A session without messages stops the links of the one before it.
        if (flag)
        {
            srv.startPeerListener();
            assert(srv.linked);
            agent.messaging.messagesOn = false;
            srv.startPeerListener();
            assert(!srv.linked && !srv.peerListener.length);
        }
        agent.log.ifSome((SessionLog l) { l.close(); });
    }
}
