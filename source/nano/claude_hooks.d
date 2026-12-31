/// Claude Code-compatible user hooks (port of `src/claude_hooks.rs`).
///
/// Reads the `hooks` key from Claude Code's settings files (and nano's own
/// `[hooks]` config) and runs external `command` hooks on the agent
/// lifecycle. The protocol (input JSON on stdin, exit codes, JSON output) is
/// Claude Code's, so existing hook scripts work unchanged. A `PreToolUse`
/// hook that crashes, times out or exits with an unexpected code blocks the
/// tool call (fail-safe) rather than silently letting it through.
module nano.claude_hooks;

@safe:

import nano.arith : toLong;

import std.string : representation;
import nano.safeio : jsonText, jsonPretty;
import nano.clock : monoNow, sleepFor;

import nano.safeio : commandChildSetup, killGroup, pollFds, readFd, setNonBlocking, writeNoSigpipe;

import std.json;
import std.algorithm : canFind, any, map, sort, uniq;
import std.array : array, join, replace;
import std.conv : to;
import std.format : format;
import std.string : strip, startsWith, split;
import std.file : exists, readText, getcwd;
import std.path : buildPath;
import core.time : Duration, seconds, msecs, MonoTime;
import nano.permissions : ruleMatches, validateRule;
import nano.sandbox : SandboxConfig;

/// Per-field cap on hook output, in characters (Claude Code's).
enum fieldCap = 10_000;
/// Cap on raw stdout/stderr before the result counts as a failure.
enum outputCap = 1_000_000;
/// Default per-hook timeout in seconds (Claude's default).
enum defaultTimeoutSecs = 60;
/// Blocking `Stop` hooks are capped per turn to avoid loops.
enum maxStopBlocks = 3;

enum Event
{
    sessionStart,
    userPromptSubmit,
    preToolUse,
    postToolUse,
    stop,
    preCompact, /// before a compaction; a block skips it
    sessionEnd, /// the session ends (exit, `/new`, `/resume`); can't block
    postToolUseFailure, /// after a tool call that failed (instead of `PostToolUse`)
    postToolBatch, /// after every call of one reply ran, before the next request
}

string claudeName(Event e) @safe pure nothrow
{
    final switch (e)
    {
    case Event.sessionStart: return "SessionStart";
    case Event.userPromptSubmit: return "UserPromptSubmit";
    case Event.preToolUse: return "PreToolUse";
    case Event.postToolUse: return "PostToolUse";
    case Event.stop: return "Stop";
    case Event.preCompact: return "PreCompact";
    case Event.sessionEnd: return "SessionEnd";
    case Event.postToolUseFailure: return "PostToolUseFailure";
    case Event.postToolBatch: return "PostToolBatch";
    }
}

private bool eventFromName(string name, out Event e) @safe pure nothrow
{
    switch (name)
    {
    case "SessionStart": e = Event.sessionStart; return true;
    case "UserPromptSubmit": e = Event.userPromptSubmit; return true;
    case "PreToolUse": e = Event.preToolUse; return true;
    case "PostToolUse": e = Event.postToolUse; return true;
    case "Stop": e = Event.stop; return true;
    case "PreCompact": e = Event.preCompact; return true;
    case "SessionEnd": e = Event.sessionEnd; return true;
    case "PostToolUseFailure": e = Event.postToolUseFailure; return true;
    case "PostToolBatch": e = Event.postToolBatch; return true;
    default: return false;
    }
}

/// Where a hook came from.
enum Source
{
    project, /// `.claude/settings.json` at the repository root
    projectLocal, /// `.claude/settings.local.json`
    userClaude, /// `~/.claude/settings.json`
    userNano, /// nano's own `[hooks]`
}

string label(Source s) @safe pure nothrow
{
    final switch (s)
    {
    case Source.project: return "project";
    case Source.projectLocal: return "local";
    case Source.userClaude, Source.userNano: return "user";
    }
}

bool isProject(Source s) @safe pure nothrow
{
    return s == Source.project || s == Source.projectLocal;
}

/// How a hook is run.
enum Handler
{
    command, /// an external command (shell or exec form)
    http, /// a JSON POST to `url`; the response body is the hook's output
}

/// One header an `http` hook sends; `$VAR`/`${VAR}` in the value expand only
/// for variables the hook lists in `allowedEnvVars`.
struct Header
{
    string name;
    string value;
}

/// A supported, runnable hook.
struct Hook
{
    Event event;
    Handler handler;
    /// Run in the background: the agent doesn't wait, and the output is
    /// ignored (it can neither block nor add context).
    bool async_;
    string url; /// `http` handlers: where the input is POSTed
    Header[] headers; /// `http` handlers: extra request headers
    string[] allowedEnvVars; /// `http` handlers: variables headers may expand
    string matcher; /// null = none
    string ifRule; /// null = none
    string command;
    bool hasArgs; /// exec form (`args` present, possibly empty)
    string[] args;
    Duration timeout = defaultTimeoutSecs.seconds;
    Source source = Source.userNano;
    /// How long the hook's pipes may stay open after its deadline or exit
    /// (`graceTime`; tests shorten it).
    Duration grace = graceTime;
    /// `command` and `args` are the final argv (an async hook's, already
    /// expanded and sandboxed): run them as they are.
    bool prepared;
}

/// A hook nano could not run, and why.
struct Skipped
{
    string eventName;
    string reason;
    Source source;
}

/// A settings file that was read, with a content hash for the audit log.
struct LoadedFile
{
    string path;
    Source source;
    string hash;
}

/// Config inputs for loading hooks.
struct LoadOptions
{
    bool disableHooks;
    bool disableProjectHooks;
    bool claudeUserHooks = true;
    /// nano's `[hooks]` table (event name -> groups), as JSON.
    JSONValue nanoHooks;
    /// Home directory for `~/.claude/settings.json` (tests override it).
    string home;
    /// Project hooks run inside this sandbox when it is active.
    SandboxConfig sandbox;
    /// When set, the project's settings come from `projectFiles` (the
    /// snapshot their approval was decided on, issue #507) instead of being
    /// read again, so the hooks that load are exactly the approved ones.
    bool useProjectFiles;
    /// The project settings snapshot used when `useProjectFiles` is set.
    ProjectFile[] projectFiles;
}

/// One project settings file (`settings.json` or `settings.local.json`) as
/// read once: its text, or the read error. Absent files are not listed.
struct ProjectFile
{
    string name; /// the file name under `.claude/`
    string text; /// the file's text (UTF-8 checked) when `error` is empty
    string error; /// why it could not be read; empty when it was read
}

enum Decision
{
    none,
    allow,
    ask,
    deny,
}

/// The combined result of every hook that ran for one event. Decisions
/// combine as deny beats ask beats allow; all context values are kept.
struct Outcome
{
    bool blocked;
    string blockReason; /// null = none
    Decision decision;
    JSONValue updatedInput; /// JSONType.null_ = none
    string[] context;
    string stop; /// null = none
    string[] systemMessages;

    private void absorb(HookResult r) pure
    {
        if (r.blocked)
        {
            blocked = true;
            if (blockReason is null) blockReason = r.reason;
            else if (r.reason.length) blockReason = r.reason;
        }
        if (r.decision > decision) decision = r.decision;
        if (r.updatedInput.type != JSONType.null_) updatedInput = r.updatedInput;
        context ~= r.context;
        if (r.stop !is null && stop is null) stop = r.stop;
        if (r.systemMessage !is null) systemMessages ~= r.systemMessage;
    }

    /// The combined additional context as one block, or null.
    string contextBlock() pure const
    {
        return context.length ? context.join("\n\n") : null;
    }

    /// Whether this (tool) outcome denies the call outright.
    bool denies() pure const
    {
        return blocked || decision == Decision.deny;
    }
}

private struct HookResult
{
    bool blocked;
    string reason;
    Decision decision;
    JSONValue updatedInput;
    string[] context;
    string stop;
    string systemMessage;
}

/// Whether `command` runs a hook script installed by a Herdr integration
/// (`herdr integration install …`): its name is Herdr's `herdr-agent-state.sh`,
/// or a script it names carries the `HERDR_INTEGRATION_ID=` marker.
bool isHerdrIntegration(string command)
{
    import std.algorithm : splitter, endsWith, canFind, startsWith;
    import std.ascii : isWhite;
    import std.path : isAbsolute, buildPath;
    import std.process : environment;
    import std.stdio : File;
    import std.string : strip;
    foreach (raw; command.splitter!isWhite)
    {
        auto word = raw.strip("'\"");
        if (!word.length) continue;
        if (word.endsWith("herdr-agent-state.sh")) return true;
        string path = word;
        if (word.startsWith("~/"))
        {
            auto home = environment.get("HOME");
            if (!home.length) continue;
            path = buildPath(home, word[2 .. $]);
        }
        if (!path.isAbsolute) continue;
        try
        {
            import std.file : isFile;
            if (!path.isFile) continue;
            ubyte[1024] head;
            auto got = File(path, "rb").rawRead(head[]);
            if (got.canFind("HERDR_INTEGRATION_ID=".representation)) return true;
        }
        catch (Exception) continue; // an unreadable hook script isn't a Herdr integration; check the next
    }
    return false;
}

/// The loaded hook set plus the runtime context for executing them.
class HookManager
{
    Hook[] hooks;
    Skipped[] skipped;
    LoadedFile[] files;
    string projectDir;
    string sessionId;
    /// The session's `NANO_AGENT_ID` for command hooks (issue #660).
    string agentId;
    string transcriptPath;
    string permissionMode = "default";
    SandboxConfig sandbox;

    this(Hook[] hooks, string projectDir) pure
    {
        this.hooks = hooks;
        this.projectDir = projectDir;
    }

    /// Load hooks from every source: nano's `[hooks]`, `~/.claude/settings.json`,
    /// then the project's `.claude/settings.json` and `.claude/settings.local.json`
    /// at the repository root. A duplicate handler is kept once.
    static HookManager load(const ref LoadOptions opts, string cwd)
    {
        import nano.skills : gitRoot;
        auto root = gitRoot(cwd);
        auto m = new HookManager(null, root.length ? root : cwd);
        m.sandbox = opts.sandbox.dup;
        if (opts.disableHooks) return m;
        if (opts.nanoHooks.type == JSONType.object) m.ingestGroups(opts.nanoHooks, Source.userNano);
        if (opts.claudeUserHooks)
        {
            import std.process : environment;
            auto home = opts.home.length ? opts.home : environment.get("HOME", "");
            if (home.length) m.ingestFile(buildPath(home, ".claude", "settings.json"), Source.userClaude);
        }
        if (!opts.disableProjectHooks && opts.useProjectFiles)
        {
            foreach (f; opts.projectFiles)
            {
                auto source = f.name == "settings.local.json" ? Source.projectLocal : Source.project;
                auto path = buildPath(m.projectDir, ".claude", f.name);
                if (f.error.length) m.skipped ~= Skipped(path, "could not read settings file: " ~ f.error, source);
                else m.ingestText(path, f.text, source);
            }
        }
        else if (!opts.disableProjectHooks)
        {
            m.ingestFile(buildPath(m.projectDir, ".claude", "settings.json"), Source.project);
            m.ingestFile(buildPath(m.projectDir, ".claude", "settings.local.json"), Source.projectLocal);
        }
        m.dedup();
        return m;
    }

    private void ingestFile(string path, Source source)
    {
        import std.file : FileException, isFile;
        import std.utf : validate, UTFException;
        if (!exists(path)) return;
        string text;
        try
        {
            text = readText(path);
            validate(text);
        }
        catch (Exception e)
        {
            skipped ~= Skipped(path, "could not read settings file: " ~ e.msg, source);
            return;
        }
        ingestText(path, text, source);
    }

    private void ingestText(string path, string text, Source source)
    {
        auto hash = contentHash(text);
        JSONValue settings;
        try
        {
            settings = parseJSON(text);
            if (settings.type != JSONType.object) throw new JSONException("expected a JSON object");
        }
        catch (Exception e)
        {
            skipped ~= Skipped(path, "could not parse settings file: " ~ e.msg, source);
            return;
        }
        files ~= LoadedFile(path, source, hash);
        if (auto d = "disableAllHooks" in settings)
            if (d.type == JSONType.true_) return;
        if (auto h = "hooks" in settings)
        {
            if (h.type == JSONType.object) ingestGroups(*h, source);
            else skipped ~= Skipped(path, "`hooks` is not an object", source);
        }
    }

    private void ingestGroups(JSONValue groups, Source source)
    {
        foreach (eventName; groups.objectNoRef.keys.sort.release)
        {
            auto list = groups[eventName];
            Event event;
            bool known = eventFromName(eventName, event);
            if (list.type != JSONType.array)
            {
                skipped ~= Skipped(eventName, "expected a list of matcher groups", source);
                continue;
            }
            foreach (group; list.arrayNoRef)
            {
                if (group.type != JSONType.object) continue;
                auto matcher = optString(group, "matcher");
                auto entries = "hooks" in group;
                if (entries is null || entries.type != JSONType.array) continue;
                foreach (entry; entries.arrayNoRef)
                {
                    if (entry.type != JSONType.object) continue;
                    if (!known)
                    {
                        skipped ~= Skipped(eventName, format("event `%s` not supported", eventName), source);
                        continue;
                    }
                    auto kind = optString(entry, "type");
                    if (kind is null) kind = "command";
                    if (kind != "command" && kind != "http")
                    {
                        skipped ~= Skipped(eventName, format("handler type `%s` not supported", kind), source);
                        continue;
                    }
                    Hook h;
                    string command;
                    if (kind == "http")
                    {
                        h.handler = Handler.http;
                        h.url = optString(entry, "url");
                        if (h.url is null || !h.url.strip.length)
                        {
                            skipped ~= Skipped(eventName, "http hook has no `url`", source);
                            continue;
                        }
                        if (!h.url.startsWith("http://") && !h.url.startsWith("https://"))
                        {
                            skipped ~= Skipped(eventName, "http hook `url` is not http or https", source);
                            continue;
                        }
                        if (auto hs = "headers" in entry)
                            if (hs.type == JSONType.object)
                                foreach (k; hs.objectNoRef.keys.sort.release)
                                    if ((*hs)[k].type == JSONType.string) h.headers ~= Header(k, (*hs)[k].str);
                        if (auto av = "allowedEnvVars" in entry)
                            if (av.type == JSONType.array)
                                foreach (x; av.arrayNoRef)
                                    if (x.type == JSONType.string) h.allowedEnvVars ~= x.str;
                    }
                    else
                    {
                        command = optString(entry, "command");
                        if (command is null || !command.strip.length)
                        {
                            skipped ~= Skipped(eventName, "command hook has no `command`", source);
                            continue;
                        }
                    }
                    if (auto as = "async" in entry) h.async_ = as.type == JSONType.true_;
                    // Herdr's Claude integration reports this pane to Herdr as
                    // `claude`, so Herdr would restore a nano session with
                    // `claude --resume`. nano-coder reports itself (nano.herdr).
                    if (command !is null && isHerdrIntegration(command))
                    {
                        skipped ~= Skipped(eventName, "Herdr's Claude integration; nano-coder reports to Herdr itself", source);
                        continue;
                    }
                    // Validate the `if` filter now: a malformed rule would
                    // otherwise silently never match while listed as loaded.
                    auto ifRule = optString(entry, "if");
                    if (ifRule !is null && !ifRule.strip.length) ifRule = null;
                    if (ifRule !is null)
                        if (auto err = validateRule(ifRule))
                        {
                            skipped ~= Skipped(eventName, format("invalid `if` filter %s: %s", JSONValue(ifRule).jsonText, err), source);
                            continue;
                        }
                    h.event = event;
                    h.matcher = matcher !is null && matcher.length ? matcher : null;
                    h.ifRule = ifRule;
                    h.command = command;
                    if (auto a = "args" in entry)
                        if (a.type == JSONType.array)
                        {
                            h.hasArgs = true;
                            foreach (x; a.arrayNoRef) h.args ~= x.type == JSONType.string ? x.str : x.jsonText;
                        }
                    if (auto t = "timeout" in entry)
                    {
                        if (t.type == JSONType.integer && t.integer >= 0) h.timeout = timeoutOf(t.integer);
                        else if (t.type == JSONType.uinteger) h.timeout = timeoutOf(t.uinteger);
                    }
                    h.source = source;
                    hooks ~= h;
                }
            }
        }
    }

    /// Drop duplicate handlers (same event, matcher, `if` rule and command and
    /// args), keeping the first. Shell form (no args) stays distinct from exec
    /// form with no args.
    private void dedup() pure
    {
        bool[string] seen;
        Hook[] kept;
        foreach (h; hooks)
        {
            JSONValue[] hdrs;
            foreach (x; h.headers) hdrs ~= JSONValue([x.name, x.value]);
            auto key = JSONValue([JSONValue(claudeName(h.event)), JSONValue(h.matcher), JSONValue(h.ifRule),
                JSONValue(h.command), h.hasArgs ? JSONValue(h.args) : JSONValue(null),
                JSONValue(h.handler == Handler.http), JSONValue(h.url), JSONValue(hdrs), JSONValue(h.allowedEnvVars),
                JSONValue(h.async_)]).jsonText;
            if (key in seen) continue;
            seen[key] = true;
            kept ~= h;
        }
        hooks = kept;
    }

    void setSession(string id, string transcript, string mode, string agentId) pure
    {
        this.agentId = agentId;
        sessionId = id;
        transcriptPath = transcript;
        permissionMode = mode;
    }

    /// One-line startup notice for project hooks, or null.
    string startupNotice() pure const
    {
        string[] events;
        size_t n;
        foreach (h; hooks)
            if (h.source.isProject)
            {
                n++;
                events ~= claudeName(h.event);
            }
        size_t nSkipped;
        foreach (s; skipped) if (s.source.isProject) nSkipped++;
        if (!n && !nSkipped) return null;
        events = events.sort.uniq.array;
        auto notice = format("hooks: %s from .claude/settings.json (%s)", n, events.length ? events.join(", ") : "none");
        if (nSkipped) notice ~= format("; %s skipped", nSkipped);
        return notice;
    }

    /// The `/hooks` listing: loaded hooks, skipped hooks, files read.
    string listing() pure const
    {
        string out_;
        if (!hooks.length) out_ ~= "No hooks loaded.\n";
        else
        {
            out_ ~= "Hooks:\n";
            foreach (h; hooks)
                out_ ~= format("  [%s] %s %s -> %s%s\n", h.source.label, claudeName(h.event),
                    listingField(h.matcher !is null ? h.matcher : "*"),
                    listingField(h.handler == Handler.http ? "http " ~ h.url : h.command), h.async_ ? " (async)" : "");
        }
        if (skipped.length)
        {
            out_ ~= "Skipped:\n";
            foreach (s; skipped)
                out_ ~= format("  [%s] %s: %s\n", s.source.label, listingField(s.eventName), listingField(s.reason));
        }
        if (files.length)
        {
            out_ ~= "Loaded from:\n";
            foreach (f; files) out_ ~= format("  [%s] %s (%s)\n", f.source.label, listingField(f.path), f.hash);
        }
        return out_;
    }

    private const(Hook)[] selected(Event event, string claudeTool, string nanoTool, JSONValue args, string trigger) const
    {
        const(Hook)[] r;
        foreach (ref h; hooks)
        {
            if (h.event != event) continue;
            bool ok;
            if (nanoTool !is null) ok = matcherSelects(h.matcher, claudeTool, nanoTool) && ifSelects(h.ifRule, nanoTool, args);
            else if (trigger !is null) ok = sourceMatcherSelects(h.matcher, trigger);
            else ok = true;
            if (ok) r ~= h;
        }
        return r;
    }

    private JSONValue commonInput(Event event) const
    {
        JSONValue m = JSONValue(string[string].init);
        m["session_id"] = sessionId;
        m["transcript_path"] = transcriptPath;
        string cwd;
        try cwd = getcwd();
        catch (Exception) cwd = projectDir; // a deleted cwd: fall back to the project dir hooks were loaded for
        m["cwd"] = cwd;
        m["permission_mode"] = permissionMode;
        m["hook_event_name"] = claudeName(event);
        return m;
    }

    Outcome runSessionStart(string trigger)
    {
        auto input = commonInput(Event.sessionStart);
        input["source"] = trigger;
        return runAll(selected(Event.sessionStart, null, null, JSONValue.init, trigger), Event.sessionStart, input);
    }

    Outcome runUserPromptSubmit(string prompt)
    {
        auto input = commonInput(Event.userPromptSubmit);
        input["prompt"] = prompt;
        return runAll(selected(Event.userPromptSubmit, null, null, JSONValue.init, null), Event.userPromptSubmit, input);
    }

    /// Whether any PreToolUse or PostToolUse hook could select a call to
    /// `nanoTool` (whatever its arguments: an `if` rule is not consulted, so
    /// this over-approximates). Such hooks may have side effects, so calls
    /// they can see must keep sequential order (#222).
    bool hasToolHooks(string nanoTool) const
    {
        auto claude = claudeToolName(nanoTool);
        foreach (ref h; hooks)
            if ((h.event == Event.preToolUse || h.event == Event.postToolUse || h.event == Event.postToolUseFailure)
                && matcherSelects(h.matcher, claude, nanoTool))
                return true;
        return false;
    }

    /// Called after the permission check allowed the call, before it runs.
    Outcome runPreToolUse(string nanoTool, JSONValue args, string toolUseId)
    {
        auto claude = claudeToolName(nanoTool);
        auto input = commonInput(Event.preToolUse);
        input["tool_name"] = claude;
        input["tool_input"] = toolInputFor(nanoTool, args);
        input["tool_use_id"] = toolUseId;
        return runAll(selected(Event.preToolUse, claude, nanoTool, args, null), Event.preToolUse, input);
    }

    Outcome runPostToolUse(string nanoTool, JSONValue args, string response, string toolUseId)
    {
        auto claude = claudeToolName(nanoTool);
        auto input = commonInput(Event.postToolUse);
        input["tool_name"] = claude;
        input["tool_input"] = toolInputFor(nanoTool, args);
        input["tool_response"] = response;
        input["tool_use_id"] = toolUseId;
        return runAll(selected(Event.postToolUse, claude, nanoTool, args, null), Event.postToolUse, input);
    }

    Outcome runStop(bool stopHookActive)
    {
        auto input = commonInput(Event.stop);
        input["stop_hook_active"] = stopHookActive;
        return runAll(selected(Event.stop, null, null, JSONValue.init, null), Event.stop, input);
    }

    /// After a tool call that failed (it ran and reported an error, or was
    /// refused after it was admitted). `error` is the call's output.
    Outcome runPostToolUseFailure(string nanoTool, JSONValue args, string error, string toolUseId, bool interrupted = false)
    {
        auto claude = claudeToolName(nanoTool);
        auto input = commonInput(Event.postToolUseFailure);
        input["tool_name"] = claude;
        input["tool_input"] = toolInputFor(nanoTool, args);
        input["tool_use_id"] = toolUseId;
        input["error"] = error;
        input["is_interrupt"] = interrupted;
        // An interrupted call's notification runs after the cancel that
        // interrupted it, so that cancel must not abort it; each handler is
        // still bounded by its own timeout.
        return runAll(selected(Event.postToolUseFailure, claude, nanoTool, args, null), Event.postToolUseFailure, input,
            interrupted);
    }

    /// Whether any `PostToolBatch` hook is loaded (so the caller only
    /// collects the batch when one is).
    bool hasBatchHooks() const pure nothrow
    {
        foreach (ref h; hooks) if (h.event == Event.postToolBatch) return true;
        return false;
    }

    /// After every call of one model reply ran, before the next request.
    /// Each call is reported with its Claude name, input, id and response.
    Outcome runPostToolBatch(const BatchCall[] calls)
    {
        auto input = commonInput(Event.postToolBatch);
        JSONValue[] list;
        foreach (ref c; calls)
        {
            JSONValue m = JSONValue(string[string].init);
            m["tool_name"] = claudeToolName(c.nanoTool);
            m["tool_input"] = toolInputFor(c.nanoTool, c.args);
            m["tool_use_id"] = c.toolUseId;
            m["tool_response"] = c.response;
            m["is_error"] = c.isError;
            list ~= m;
        }
        input["tool_calls"] = JSONValue(list);
        return runAll(selected(Event.postToolBatch, null, null, JSONValue.init, null), Event.postToolBatch, input);
    }

    /// Before a compaction; `trigger` is `manual` or `auto` (what a matcher
    /// selects on), `instructions` the compaction's focus. A block skips it.
    Outcome runPreCompact(string trigger, string instructions)
    {
        auto input = commonInput(Event.preCompact);
        input["trigger"] = trigger;
        input["custom_instructions"] = instructions;
        return runAll(selected(Event.preCompact, null, null, JSONValue.init, trigger), Event.preCompact, input);
    }

    /// The session ends; `reason` (`clear`, `resume`, `prompt_input_exit`,
    /// `other`) is what a matcher selects on. The output is ignored.
    void runSessionEnd(string reason)
    {
        auto input = commonInput(Event.sessionEnd);
        input["reason"] = reason;
        runAll(selected(Event.sessionEnd, null, null, JSONValue.init, reason), Event.sessionEnd, input);
    }

    private Outcome runAll(const(Hook)[] selected, Event event, JSONValue input, bool ignoreCancel = false)
    {
        Outcome o;
        auto json = input.jsonText;
        foreach (ref h; selected)
        {
            auto sb = h.source.isProject ? sandbox : SandboxConfig.init;
            // A session's end runs after its turn, so a cancel left from that
            // turn must not abort the notification.
            const lifecycle = ignoreCancel || event == Event.sessionEnd;
            if (h.async_) startAsync(h, json, projectDir, sb, lifecycle, agentId);
            else o.absorb(interpret(event, h, execute(h, json, projectDir, sb, lifecycle, agentId)));
        }
        return o;
    }
}

private Duration timeoutOf(ulong secs) @safe pure nothrow
{
    // Durations are hnsecs in a long; anything that does not fit fails closed
    // at run time rather than wrapping to a tiny or negative timeout.
    return secs > long.max / 10_000_000 ? Duration.max : toLong(secs).seconds;
}

private string optString(JSONValue o, string key) pure
{
    if (auto v = key in o)
        if (v.type == JSONType.string) return v.str;
    return null;
}

// ---------------------------------------------------------------------------
// Matching.
// ---------------------------------------------------------------------------

/// A `matcher` selects a tool call when it matches the Claude name or the nano
/// name (`Edit|Write` and `edit_file` both work): exact, `A|B` alternation, or
/// a full-match regex. Absent, empty or `*` matches everything.
bool matcherSelects(string matcher, string claudeTool, string nanoTool)
{
    if (matcher is null) return true;
    auto m = matcher.strip;
    if (!m.length || m == "*") return true;
    foreach (p; m.split('|'))
        if (p.strip == claudeTool || p.strip == nanoTool) return true;
    return fullMatch(m, claudeTool) || fullMatch(m, nanoTool);
}

/// A `SessionStart` matcher selects on the source trigger (`startup`/`resume`).
bool sourceMatcherSelects(string matcher, string source)
{
    if (matcher is null) return true;
    auto m = matcher.strip;
    if (!m.length || m == "*") return true;
    foreach (p; m.split('|'))
        if (p.strip == source) return true;
    return fullMatch(m, source);
}

private bool fullMatch(string pattern, string text)
{
    import std.regex : regex, matchFirst;
    try return !matchFirst(text, regex("^(?:" ~ pattern ~ ")$")).empty;
    catch (Exception) return false; // an invalid matcher regex matches nothing (as in Claude Code)
}

private bool ifSelects(string ifRule, string nanoTool, JSONValue args)
{
    return ifRule is null || ruleMatches(ifRule, nanoTool, args);
}

// ---------------------------------------------------------------------------
// Tool-name and input translation (nano <-> Claude).
// ---------------------------------------------------------------------------

string claudeToolName(string nanoTool) @safe pure nothrow
{
    switch (nanoTool)
    {
    case "bash": return "Bash";
    case "read_file": return "Read";
    case "write_file": return "Write";
    case "edit_file": return "Edit";
    case "grep": return "Grep";
    case "glob": return "Glob";
    default: return nanoTool;
    }
}

/// nano's tool arguments presented as Claude's `tool_input`.
JSONValue toolInputFor(string nanoTool, JSONValue args) pure
{
    string[] keys;
    switch (nanoTool)
    {
    case "read_file": keys = ["offset", "limit"]; break;
    case "write_file": keys = ["content"]; break;
    case "edit_file": keys = ["old_string", "new_string", "replace_all"]; break;
    default: return args;
    }
    JSONValue m = JSONValue(string[string].init);
    if (args.type != JSONType.object) return m;
    if (auto p = "path" in args) m["file_path"] = *p;
    foreach (k; keys)
        if (auto v = k in args) m[k] = *v;
    return m;
}

/// Translate a hook's `updatedInput` (Claude `tool_input` space) back into
/// nano's argument space, merged onto the original arguments.
JSONValue applyUpdatedInput(string nanoTool, JSONValue original, JSONValue updated) pure
{
    if (updated.type != JSONType.object) return original;
    JSONValue r = JSONValue(string[string].init);
    if (original.type == JSONType.object)
        foreach (k, v; original.objectNoRef) r[k] = v;
    bool fileTool = nanoTool == "read_file" || nanoTool == "write_file" || nanoTool == "edit_file";
    foreach (k, v; updated.objectNoRef) r[fileTool && k == "file_path" ? "path" : k] = v;
    return r;
}

// ---------------------------------------------------------------------------
// Running one hook.
// ---------------------------------------------------------------------------

private string shellQuote(string text) pure
{
    return "'" ~ text.replace("'", `'\''`) ~ "'";
}

/// One call of a tool batch, as `runPostToolBatch` reports it.
struct BatchCall
{
    string nanoTool;
    JSONValue args;
    string toolUseId;
    string response;
    bool isError;
}

/// Most async hooks running at once; more are dropped (and counted), so a
/// burst of tool calls can't pile up threads and processes.
enum maxAsyncHooks = 16;

private shared int asyncRunning;
private shared size_t asyncDropped;

/// How many async hooks were dropped because `maxAsyncHooks` were running.
size_t droppedAsyncHooks() nothrow @nogc
{
    import core.atomic : atomicLoad;
    return atomicLoad(asyncDropped);
}

/// How many async hooks are running now.
int runningAsyncHooks() nothrow @nogc
{
    import core.atomic : atomicLoad;
    return atomicLoad(asyncRunning);
}

/// Start `hook` on a daemon thread and return at once; its result is
/// discarded. The sandbox is applied here, on the caller's thread, so the
/// thread gets only the finished argv (plain immutable data).
private void startAsync(const ref Hook hook, string input, string projectDir, const SandboxConfig sandbox,
    bool ignoreCancel, string agentId)
{
    import core.atomic : atomicOp;
    import nano.safeio : spawnDaemon;
    if (atomicOp!"+="(asyncRunning, 1) > maxAsyncHooks)
    {
        atomicOp!"-="(asyncRunning, 1);
        atomicOp!"+="(asyncDropped, 1);
        return;
    }
    scope (failure) atomicOp!"-="(asyncRunning, 1);
    if (hook.handler == Handler.http)
    {
        if (httpBlockedBySandbox(hook, sandbox) !is null) { atomicOp!"-="(asyncRunning, 1); return; }
        string url = hook.url;
        Duration timeout = hook.timeout;
        spawnDaemon(&asyncHttp, url, hook.headers.idup, hook.allowedEnvVars.idup, timeout, input, ignoreCancel);
        return;
    }
    string error;
    auto argv = hookArgv(hook, projectDir, sandbox, error);
    if (error !is null) { atomicOp!"-="(asyncRunning, 1); return; }
    Duration timeout = hook.timeout, grace = hook.grace;
    spawnDaemon(&asyncCommand, argv.idup, timeout, grace, input, projectDir, agentId);
}

private void asyncCommand(immutable(string)[] argv, Duration timeout, Duration grace, string input, string projectDir,
    string agentId)
{
    import core.atomic : atomicOp;
    scope (exit) atomicOp!"-="(asyncRunning, 1);
    Hook h;
    h.command = argv[0];
    h.args = argv[1 .. $].dup;
    h.hasArgs = true;
    h.prepared = true;
    h.timeout = timeout;
    h.grace = grace;
    execute(h, input, projectDir, SandboxConfig.init, false, agentId);
}

private void asyncHttp(string url, immutable(Header)[] headers, immutable(string)[] allowed, Duration timeout, string input, bool ignoreCancel)
{
    import core.atomic : atomicOp;
    scope (exit) atomicOp!"-="(asyncRunning, 1);
    Hook h;
    h.handler = Handler.http;
    h.url = url;
    h.headers = headers.dup;
    h.allowedEnvVars = allowed.dup;
    h.timeout = timeout;
    execute(h, input, null, SandboxConfig.init, ignoreCancel);
}

/// Why an `http` hook may not run under `sandbox`, or null: a sandbox with
/// the network off keeps project hooks off the network too.
private string httpBlockedBySandbox(const ref Hook hook, const SandboxConfig sandbox) pure nothrow
{
    return sandbox.active && !sandbox.network ? "the sandbox has the network off" : null;
}

/// Expand `$VAR` and `${VAR}` in `text`: variables in `allowed` take their
/// value from `lookup`, any other reference expands to nothing (Claude Code's
/// rule, so a header can't leak a variable the hook didn't name).
string expandAllowedVars(string text, const string[] allowed, scope string delegate(string) @safe lookup)
{
    import std.ascii : isAlphaNum;
    string out_;
    size_t i;
    while (i < text.length)
    {
        if (text[i] != '$') { out_ ~= text[i++]; continue; }
        size_t start = i + 1, end;
        bool braced = start < text.length && text[start] == '{';
        if (braced)
        {
            import std.string : indexOf;
            auto close = text[start .. $].indexOf('}');
            if (close < 0) { out_ ~= text[i++]; continue; }
            end = start + close;
            auto name = text[start + 1 .. end];
            if (allowed.canFind(name)) out_ ~= lookup(name);
            i = end + 1;
            continue;
        }
        end = start;
        while (end < text.length && (text[end].isAlphaNum || text[end] == '_')) end++;
        if (end == start) { out_ ~= text[i++]; continue; }
        auto name = text[start .. end];
        if (allowed.canFind(name)) out_ ~= lookup(name);
        i = end;
    }
    return out_;
}

/// POST `input` to an `http` hook. A 2xx response's body is the hook's
/// output (as a command's stdout with exit 0); anything else (another
/// status, a connection failure, a timeout) fails the run, which blocks a
/// `PreToolUse` call as a failed command hook does.
private ProcessRun executeHttp(const ref Hook hook, string input, const SandboxConfig sandbox, bool ignoreCancel)
{
    import nano.http : Request, perform;
    import std.process : environment;
    ProcessRun r;
    if (hook.timeout == Duration.max)
    {
        r.launchError = "hook timeout is not representable";
        return r;
    }
    if (auto why = httpBlockedBySandbox(hook, sandbox))
    {
        r.launchError = "http hook not run: " ~ why;
        return r;
    }
    Request req;
    req.url = hook.url;
    req.body_ = input;
    req.httpOnly = true;
    // A redirect is a non-2xx answer, not something to follow to a 2xx.
    req.noRedirects = true;
    req.ignoreCancel = ignoreCancel;
    req.maxBytes = outputCap;
    auto t = hook.timeout > Duration.zero ? hook.timeout : 1.seconds;
    req.totalTimeout = t;
    req.idleTimeout = t;
    req.connectTimeout = t < 30.seconds ? t : 30.seconds;
    foreach (x; hook.headers)
        req.headers[x.name] = expandAllowedVars(x.value, hook.allowedEnvVars, (string n) => environment.get(n, ""));
    import std.exception : collectException;
    string body_;
    int status;
    if (auto e = collectException(status = perform(req, body_)))
    {
        r.launchError = "http hook failed: " ~ e.msg;
        return r;
    }
    if (status < 200 || status >= 300)
    {
        r.launchError = format("http hook returned status %s", status);
        return r;
    }
    r.exited = true;
    r.exit = 0;
    r.stdout_ = body_;
    return r;
}

/// Raw result of running the hook process.
struct ProcessRun
{
    bool exited;
    int exit; /// valid when `exited`
    bool signalled;
    bool timedOut;
    string launchError; /// null = none
    string stdout_;
    string stderr_;
}

/// Grace period after the deadline (or after the hook exits) for the pipes to
/// close before the hook's process group is killed and the run fails closed.
enum graceTime = 2.seconds;

/// Read everything a non-blocking pipe has ready into `buf`, bounded by
/// `outputCap` (the excess sets `overflow`). `read(chunk, err)` returns the
/// byte count, 0 at EOF, or < 0 with `err` set. EINTR is retried; EAGAIN
/// waits for the next poll; any other error is recorded in `readError` (the
/// first one wins) and closes the stream rather than passing for a clean EOF.
void drainReady(R)(scope R read, ubyte[] chunk, ref ubyte[] buf, ref bool open, ref bool overflow, ref string readError)
{
    import core.stdc.errno : EINTR, EAGAIN;
    for (;;)
    {
        int err;
        auto n = read(chunk, err);
        if (n > 0)
        {
            auto room = buf.length < outputCap ? outputCap - buf.length : 0;
            buf ~= chunk[0 .. n < room ? n : room];
            if (n > room) overflow = true;
            continue;
        }
        if (n == 0) open = false;
        else if (err == EINTR) continue;
        else if (err != EAGAIN)
        {
            if (readError is null) readError = format("read failed (errno %s)", err);
            open = false;
        }
        return;
    }
}

// rust: claude_hooks.rs::drain_bounded_reports_read_errors_instead_of_eof
// rust: claude_hooks.rs::drain_bounded_retries_interrupted_reads
unittest
{
    import core.stdc.errno : EINTR, EPIPE;
    // Yields `data`, then fails once with `fail`, then reports EOF.
    struct Flaky
    {
        string data;
        int fail;
        int calls;
        ptrdiff_t opCall(ubyte[] c, out int err)
        {
            switch (calls++)
            {
                case 0: c[0 .. data.length] = data.representation; return data.length;
                case 1: err = fail; return -1;
                default: return 0;
            }
        }
    }
    auto chunk = new ubyte[64];
    ubyte[] buf;
    bool open = true, overflow;
    string error;
    auto broken = Flaky("partial", EPIPE);
    drainReady(&broken.opCall, chunk, buf, open, overflow, error);
    assert(buf == "partial".representation, "bytes read before the error are kept");
    assert(!overflow && !open && error !is null, "a read error is reported, not treated as EOF");

    buf = null; open = true; error = null;
    auto interrupted = Flaky("hello", EINTR);
    drainReady(&interrupted.opCall, chunk, buf, open, overflow, error);
    assert(buf == "hello".representation && !overflow && error is null, error);
    assert(!open && interrupted.calls == 3, "EINTR is retried through to EOF");
}

/// Run `hook` with `input` on stdin, in a new session (no controlling
/// terminal) and its own process group, bounded by its timeout. Output past
/// `outputCap`, a descendant still holding a pipe past the deadline, or a read
/// error each fail the run (closed) rather than parsing partial output.
/// `agentId` is the calling session's `NANO_AGENT_ID` for a command hook.
ProcessRun execute(const ref Hook hook, string input, string projectDir, const SandboxConfig sandbox = SandboxConfig.init,
    bool ignoreCancel = false, string agentId = null)
{
    if (hook.handler == Handler.http) return executeHttp(hook, input, sandbox, ignoreCancel);
    return executeCommand(hook, input, projectDir, sandbox, agentId);
}

/// The argv a command hook runs: exec form with `${CLAUDE_PROJECT_DIR}`
/// expanded, or `bash -c`, wrapped by the sandbox when one is active. Null
/// with `error` set when the sandbox can't be applied.
private string[] hookArgv(const ref Hook hook, string projectDir, const SandboxConfig sandbox, out string error)
{
    string[] argv;
    if (hook.prepared)
    {
        argv ~= hook.command;
        foreach (a; hook.args) argv ~= a;
        return argv;
    }
    if (hook.hasArgs)
    {
        argv ~= expandProjectDir(hook.command, projectDir);
        foreach (a; hook.args) argv ~= expandProjectDir(a, projectDir);
    }
    else argv = ["bash", "-c", hook.command];
    if (sandbox.active)
    {
        string script = hook.command;
        if (hook.hasArgs) script = argv.map!shellQuote.join(" ");
        try argv = sandbox.command("bash", script, projectDir);
        catch (Exception e)
        {
            error = "sandbox could not be applied: " ~ e.msg;
            return null;
        }
    }
    return argv;
}

private ProcessRun executeCommand(const ref Hook hook, string input, string projectDir, const SandboxConfig sandbox,
    string agentId)
{
    import std.process : spawnProcess, pipe, tryWait, wait, Config, Pid;
    import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT, POLLHUP, POLLERR;
    import core.sys.posix.unistd : read, write, close;
    import core.sys.posix.fcntl : fcntl, F_GETFL, F_SETFL, O_NONBLOCK;
    import core.sys.posix.signal : killpg, SIGKILL;
    import core.stdc.errno : errno, EINTR, EAGAIN;

    ProcessRun r;
    if (hook.timeout == Duration.max)
    {
        r.launchError = "hook timeout is not representable";
        return r;
    }
    string argvError;
    auto argv = hookArgv(hook, projectDir, sandbox, argvError);
    // Fail closed: a hook that can't be sandboxed counts as failed (so a
    // PreToolUse hook blocks the call).
    if (argvError !is null)
    {
        r.launchError = argvError;
        return r;
    }

    auto inP = pipe(), outP = pipe(), errP = pipe();
    Config cfg;
    cfg.preExecFunction = &commandChildSetup;
    Pid pid;
    string[string] env = ["CLAUDE_PROJECT_DIR": projectDir, "NANO_CODER": "1"];
    // A sandboxed hook reaches the network through the egress proxy too (issue #334).
    if (sandbox.active) foreach (k, v; sandbox.egressEnv()) env[k] = v;
    // Which session is calling (issue #660); a label, never a credential.
    imported!"nano.agentid".addAgentIdEnv(env, agentId);
    try pid = spawnProcess(argv, inP.readEnd, outP.writeEnd, errP.writeEnd, env, cfg, projectDir);
    catch (Exception e)
    {
        r.launchError = "could not start hook: " ~ e.msg;
        return r;
    }
    int inFd = inP.writeEnd.fileno, outFd = outP.readEnd.fileno, errFd = errP.readEnd.fileno;
    foreach (fd; [inFd, outFd, errFd]) setNonBlocking(fd);

    auto bytes = input.representation;
    size_t written;
    bool inOpen = true, outOpen = true, errOpen = true, overflow;
    string readError;
    ubyte[] outBuf, errBuf;
    if (!bytes.length)
    {
        inP.writeEnd.close();
        inOpen = false;
    }
    auto start = monoNow;
    auto deadline = start + hook.timeout;
    bool exited;
    MonoTime exitedAt;
    auto chunk = new ubyte[8192];
    auto fds = new pollfd[3];

    void drain(int fd, ref ubyte[] buf, ref bool open)
    {
        drainReady((ubyte[] c, out int err) { auto n = readFd(fd, c); err = errno; return n; },
            chunk, buf, open, overflow, readError);
    }

    for (;;)
    {
        if (!exited)
        {
            auto st = tryWait(pid);
            if (st.terminated)
            {
                exited = true;
                exitedAt = monoNow;
                r.exited = st.status >= 0;
                r.exit = st.status;
                r.signalled = st.status < 0;
            }
        }
        if (exited && !outOpen && !errOpen && !inOpen) break;
        auto now = monoNow;
        if (!exited && now >= deadline)
        {
            killGroup(pid.processID, SIGKILL);
            // Bounded reap; a stuck reap is abandoned.
            auto reapBy = monoNow + hook.grace;
            while (!tryWait(pid).terminated && monoNow < reapBy) {
                import core.thread : Thread;
                sleepFor(10.msecs);
            }
            r = ProcessRun.init;
            r.timedOut = true;
            break;
        }
        // The hook exited but a descendant still holds a pipe: wait out the
        // deadline plus a grace period, then fail closed.
        auto ioLimit = (deadline > exitedAt ? deadline : exitedAt) + hook.grace;
        if (exited && now >= ioLimit)
        {
            killGroup(pid.processID, SIGKILL);
            r.launchError = "hook did not finish its I/O before the deadline; a descendant may still be running";
            break;
        }
        size_t nfds;
        if (outOpen) fds[nfds++] = pollfd(outFd, POLLIN);
        if (errOpen) fds[nfds++] = pollfd(errFd, POLLIN);
        if (inOpen) fds[nfds++] = pollfd(inFd, POLLOUT);
        pollFds(fds[0 .. nfds], 20);
        if (outOpen) drain(outFd, outBuf, outOpen);
        if (errOpen) drain(errFd, errBuf, errOpen);
        if (inOpen)
        {
            // A hook that exits without reading stdin must not kill nano.
            auto n = writeNoSigpipe(inFd, bytes[written .. $]);
            if (n > 0) written += n;
            else if (n < 0 && errno != EAGAIN && errno != EINTR) written = bytes.length; // EPIPE: hook closed stdin
            if (written >= bytes.length)
            {
                inP.writeEnd.close();
                inOpen = false;
            }
        }
    }
    if (inOpen) inP.writeEnd.close();
    if (r.timedOut) return r;
    import nano.tools : lossyUtf8;
    r.stdout_ = lossyUtf8(outBuf);
    r.stderr_ = lossyUtf8(errBuf);
    if (r.launchError is null)
    {
        if (overflow) r.launchError = format("hook output exceeded %s bytes", outputCap);
        else if (readError !is null) r.launchError = "could not read hook output: " ~ readError;
    }
    return r;
}

private string expandProjectDir(string text, string dir) @safe pure
{
    return text.replace("${CLAUDE_PROJECT_DIR}", dir).replace("$CLAUDE_PROJECT_DIR", dir);
}

/// Interpret a process run per the Claude protocol, with nano's fail-closed
/// `PreToolUse` behaviour.
private HookResult interpret(Event event, const ref Hook hook, ProcessRun run) pure
{
    HookResult r;
    string failure = run.launchError;
    if (failure is null)
    {
        if (run.timedOut) failure = format("hook timed out after %ss", hook.timeout.total!"seconds");
        else if (run.signalled || !run.exited) failure = "hook was terminated";
        else if (run.exit != 0 && run.exit != 2) failure = format("hook exited with code %s", run.exit);
    }
    if (failure !is null)
    {
        if (event == Event.preToolUse)
        {
            r.blocked = true;
            r.decision = Decision.deny;
            r.reason = format("%s (%s)", hook.command, failure);
        }
        return r;
    }
    if (run.exit == 2)
    {
        r.blocked = true;
        r.reason = cap(run.stderr_.strip);
        if (event == Event.preToolUse) r.decision = Decision.deny;
        return r;
    }
    auto trimmed = run.stdout_.strip;
    JSONValue parsed;
    bool isJson;
    if (trimmed.startsWith("{"))
    {
        try
        {
            parsed = parseJSON(trimmed);
            isJson = parsed.type == JSONType.object;
        }
        catch (Exception) {} // plain-text hook output: handled as text below
    }
    if (isJson) applyJsonOutput(event, parsed, r);
    else if (trimmed.length && (event == Event.sessionStart || event == Event.userPromptSubmit))
        r.context ~= cap(trimmed);
    return r;
}

private void applyJsonOutput(Event event, JSONValue json, ref HookResult r) pure
{
    static string getStr(JSONValue v, string key)
    {
        if (v.type != JSONType.object) return null;
        if (auto x = key in v)
            if (x.type == JSONType.string) return cap(x.str);
        return null;
    }
    if (auto c = "continue" in json)
        if (c.type == JSONType.false_)
        {
            auto s = getStr(json, "stopReason");
            r.stop = s !is null ? s : "";
        }
    if (auto m = getStr(json, "systemMessage")) r.systemMessage = m;
    switch (getStr(json, "decision"))
    {
    case "block":
        r.blocked = true;
        r.reason = getStr(json, "reason");
        break;
    case "approve", "allow":
        if (event == Event.preToolUse) r.decision = Decision.allow;
        break;
    default:
        break;
    }
    if (auto specific = "hookSpecificOutput" in json)
    {
        if (auto ctx = getStr(*specific, "additionalContext")) r.context ~= ctx;
        if (event == Event.preToolUse && specific.type == JSONType.object)
        {
            switch (getStr(*specific, "permissionDecision"))
            {
            case "allow": r.decision = Decision.allow; break;
            case "deny":
                r.decision = Decision.deny;
                r.blocked = true;
                auto why = getStr(*specific, "permissionDecisionReason");
                if (why !is null) r.reason = why;
                break;
            case "ask": r.decision = Decision.ask; break;
            default: break;
            }
            if (auto u = "updatedInput" in *specific) r.updatedInput = *u;
        }
    }
    if (auto ctx = getStr(json, "additionalContext")) r.context ~= ctx;
}

/// Single-line sanitiser for config-derived text in the `/hooks` listing:
/// control characters become visible control pictures and U+2028/U+2029
/// become ␤, so a crafted command cannot forge an extra listing row.
string listingField(string text) pure nothrow
{
    import std.utf : byDchar;
    string out_;
    foreach (dchar c; text.byDchar)
    {
        if (c == '\u2028' || c == '\u2029') out_ ~= '\u2424';
        else if (c <= 0x1f) out_ ~= dchar(0x2400 + c);
        else if (c == 0x7f) out_ ~= '\u2421';
        else out_ ~= c;
    }
    return out_;
}

/// Cap a field at `fieldCap` characters (not bytes); over the cap keep
/// `fieldCap - 1` characters plus an ellipsis.
string cap(string text) pure
{
    import std.utf : byDchar;
    import std.range : take;
    import std.algorithm : count;
    if (text.byDchar.take(fieldCap + 1).count <= fieldCap) return text;
    string kept;
    foreach (c; text.byDchar.take(fieldCap - 1)) kept ~= c;
    return kept ~ "…";
}

/// A short, stable hash of a settings file's contents: Rust's
/// `DefaultHasher` (SipHash-1-3, zero keys) over `str`'s `Hash`, so both
/// ports log the same value.
string contentHash(string text) @safe pure
{
    auto data = text.representation ~ ubyte(0xff);
    return format!"%016x"(sipHash13(data));
}

private ulong sipHash13(const(ubyte)[] data) @safe pure nothrow
{
    import core.bitop : rol;
    ulong v0 = 0x736f6d6570736575, v1 = 0x646f72616e646f6d, v2 = 0x6c7967656e657261, v3 = 0x7465646279746573;
    void round()
    {
        v0 += v1; v1 = rol(v1, 13); v1 ^= v0; v0 = rol(v0, 32);
        v2 += v3; v3 = rol(v3, 16); v3 ^= v2;
        v0 += v3; v3 = rol(v3, 21); v3 ^= v0;
        v2 += v1; v1 = rol(v1, 17); v1 ^= v2; v2 = rol(v2, 32);
    }
    auto len = data.length;
    size_t i;
    for (; i + 8 <= len; i += 8)
    {
        ulong m;
        foreach (j; 0 .. 8) m |= ulong(data[i + j]) << (8 * j);
        v3 ^= m;
        round();
        v0 ^= m;
    }
    ulong b = ulong(len & 0xff) << 56;
    foreach (j; 0 .. len - i) b |= ulong(data[i + j]) << (8 * j);
    v3 ^= b;
    round();
    v0 ^= b;
    v2 ^= 0xff;
    round();
    round();
    round();
    return v0 ^ v1 ^ v2 ^ v3;
}

// ---------------------------------------------------------------------------
// Tests (ported from src/claude_hooks.rs).
// ---------------------------------------------------------------------------

version (unittest)
{

    private string tdir(string name)
    {
        import std.file : mkdirRecurse, rmdirRecurse, tempDir;
        auto d = buildPath(tempDir, "nano-d-hooks-" ~ name);
        if (exists(d)) rmdirRecurse(d);
        mkdirRecurse(d);
        return d;
    }

    private string script(string dir, string name, string body_)
    {
        import std.file : write, setAttributes;
        import std.conv : octal;
        auto p = buildPath(dir, name);
        write(p, body_);
        setAttributes(p, octal!755);
        return p;
    }


    private Hook cmd(Event e, string command) pure
    {
        Hook h;
        h.event = e;
        h.command = command;
        h.timeout = 10.seconds;
        return h;
    }

    private HookManager with_(Hook[] hooks, string dir) pure
    {
        auto m = new HookManager(hooks, dir);
        m.sessionId = "s1";
        return m;
    }

    private JSONValue j(string s) pure { return parseJSON(s); }

    private HookManager loadProject(string dir, string settings, bool disable = false, bool noProject = false)
    {
        import std.file : mkdirRecurse, write;
        mkdirRecurse(buildPath(dir, ".git"));
        mkdirRecurse(buildPath(dir, ".claude"));
        if (settings !is null) write(buildPath(dir, ".claude", "settings.json"), settings);
        LoadOptions o;
        o.disableHooks = disable;
        o.disableProjectHooks = noProject;
        o.claudeUserHooks = false;
        return HookManager.load(o, dir);
    }
}

// rust: claude_hooks.rs::matcher_matches_claude_and_nano_names
// rust: claude_hooks.rs::source_matcher_alternation_and_wildcard
unittest // matcher_matches_claude_and_nano_names, source_matcher_alternation_and_wildcard
{
    assert(matcherSelects("Edit|Write", "Edit", "edit_file"));
    assert(matcherSelects("edit_file", "Edit", "edit_file"));
    assert(matcherSelects("Bash", "Bash", "bash"));
    assert(!matcherSelects("Read", "Bash", "bash"));
    assert(matcherSelects(null, "Bash", "bash"));
    assert(matcherSelects("*", "Bash", "bash"));
    assert(matcherSelects("Edit|Write|Read", "Read", "read_file"));
    assert(matcherSelects("Ed.*", "Edit", "edit_file"), "regex matcher");
    assert(sourceMatcherSelects("startup|resume", "startup"));
    assert(sourceMatcherSelects("startup|resume", "resume"));
    assert(!sourceMatcherSelects("startup|resume", "clear"));
    assert(sourceMatcherSelects("*", "clear"));
    assert(sourceMatcherSelects(null, "clear"));
    assert(!sourceMatcherSelects("resume", "startup"));
}

// rust: claude_hooks.rs::translates_tool_input_both_ways
unittest
{
    auto args = j(`{"path": "a.txt", "old_string": "x", "new_string": "y"}`);
    auto input = toolInputFor("edit_file", args);
    assert(input["file_path"].str == "a.txt" && input["old_string"].str == "x" && ("path" in input) is null);
    auto back = applyUpdatedInput("edit_file", args, j(`{"file_path": "b.txt", "new_string": "z"}`));
    assert(back["path"].str == "b.txt" && back["new_string"].str == "z" && back["old_string"].str == "x");
    assert(claudeToolName("grep") == "Grep" && claudeToolName("glob") == "Glob");
}

// rust: claude_hooks.rs::reads_tool_input_command_like_a_claude_script
// rust: claude_hooks.rs::grep_and_glob_hooks_match_claude_names
unittest // grep_and_glob_hooks_match_claude_names, reads_tool_input_command_like_a_claude_script
{
    auto dir = tdir("grep");
    auto h = cmd(Event.preToolUse, "exit 2");
    h.matcher = "Grep";
    auto m = with_([h], dir);
    assert(m.runPreToolUse("grep", j(`{"pattern": "needle"}`), "t1").denies);
    assert(!m.runPreToolUse("read_file", j(`{"path": "a.txt"}`), "t2").denies);

    auto guard = script(dir, "guard.sh", "#!/usr/bin/env bash\nread -r line\necho \"$line\" | grep -q 'rm -rf' && exit 2\nexit 0\n");
    auto m2 = with_([cmd(Event.preToolUse, guard ~ " ")], dir);
    assert(m2.runPreToolUse("bash", j(`{"command": "rm -rf /"}`), "t1").denies);
    assert(!m2.runPreToolUse("bash", j(`{"command": "ls"}`), "t2").denies);
}

// rust: claude_hooks.rs::pre_tool_use_json_permission_decision
// rust: claude_hooks.rs::pre_tool_use_fails_closed_on_crash
// rust: claude_hooks.rs::post_tool_use_crash_is_non_blocking
unittest // pre_tool_use_json_permission_decision, fails closed on crash; post crash non-blocking
{
    auto dir = tdir("json");
    auto deny = script(dir, "deny.sh", "#!/usr/bin/env bash\ncat >/dev/null\necho '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"nope\"}}'\n");
    auto o = with_([cmd(Event.preToolUse, deny)], dir).runPreToolUse("bash", j(`{"command": "ls"}`), "t1");
    assert(o.denies && o.blockReason == "nope" && o.decision == Decision.deny);
    assert(with_([cmd(Event.preToolUse, "exit 7")], dir).runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies);
    assert(!with_([cmd(Event.postToolUse, "exit 7")], dir).runPostToolUse("bash", j(`{"command": "ls"}`), "ok", "t1").blocked);
}

// rust: claude_hooks.rs::session_start_matcher_selects_on_source_trigger
// rust: claude_hooks.rs::session_start_plain_text_becomes_context
unittest // session_start_matcher_selects_on_source_trigger, plain text becomes context
{
    auto dir = tdir("start");
    auto s = cmd(Event.sessionStart, "echo from-startup");
    s.matcher = "startup";
    auto r = cmd(Event.sessionStart, "echo from-resume");
    r.matcher = "resume";
    auto m = with_([s, r, cmd(Event.sessionStart, "echo always")], dir);
    auto onStart = m.runSessionStart("startup").contextBlock;
    assert(onStart.canFind("from-startup") && !onStart.canFind("from-resume") && onStart.canFind("always"));
    auto onResume = m.runSessionStart("resume").contextBlock;
    assert(onResume.canFind("from-resume") && !onResume.canFind("from-startup") && onResume.canFind("always"));
    assert(with_([cmd(Event.sessionStart, "echo hello world")], dir).runSessionStart("startup").contextBlock == "hello world");
}

// rust: claude_hooks.rs::user_prompt_submit_exit_2_blocks_with_stderr
// rust: claude_hooks.rs::hook_that_ignores_large_stdin_does_not_deadlock
unittest // hook_that_ignores_large_stdin_does_not_deadlock; user_prompt_submit_exit_2_blocks_with_stderr
{
    import std.array : replicate;
    auto dir = tdir("stdin");
    auto big = JSONValue(["command": JSONValue("x".replicate(1_000_000))]);
    assert(!with_([cmd(Event.postToolUse, "echo done")], dir).runPostToolUse("bash", big, "ok", "t1").blocked);
    auto o = with_([cmd(Event.userPromptSubmit, "echo secret-detected >&2; exit 2")], dir).runUserPromptSubmit("hi");
    assert(o.blocked && o.blockReason == "secret-detected");
}

// rust: claude_hooks.rs::hook_receives_env_and_updated_input
unittest // hook_receives_env_and_updated_input; input JSON reaches the hook
{
    auto dir = tdir("env");
    auto up = script(dir, "update.sh", "#!/usr/bin/env bash\ncat >/dev/null\n[ \"$NANO_CODER\" = 1 ] || exit 2\n[ -d \"$CLAUDE_PROJECT_DIR\" ] || exit 2\necho '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"command\":\"echo patched\"}}}'\n");
    auto o = with_([cmd(Event.preToolUse, up)], dir).runPreToolUse("bash", j(`{"command": "echo original"}`), "t1");
    assert(o.decision == Decision.allow && o.updatedInput["command"].str == "echo patched");

    auto rec = buildPath(dir, "input.json");
    with_([cmd(Event.preToolUse, "cat > " ~ rec)], dir).runPreToolUse("write_file", j(`{"path": "a.txt", "content": "c"}`), "t9");
    auto got = parseJSON(readText(rec));
    assert(got["hook_event_name"].str == "PreToolUse" && got["tool_name"].str == "Write" && got["tool_use_id"].str == "t9");
    assert(got["tool_input"]["file_path"].str == "a.txt" && got["session_id"].str == "s1" && got["permission_mode"].str == "default");
}

unittest // exec form expands ${CLAUDE_PROJECT_DIR} and passes args verbatim
{
    auto dir = tdir("exec");
    auto h = cmd(Event.sessionStart, "/bin/echo");
    h.hasArgs = true;
    h.args = ["${CLAUDE_PROJECT_DIR}/x", "a b", "$HOME"];
    assert(with_([h], dir).runSessionStart("startup").contextBlock == dir ~ "/x a b $HOME");
}

// rust: claude_hooks.rs::if_rule_narrows_tool_hooks
// rust: claude_hooks.rs::stop_block_keeps_going
// rust: claude_hooks.rs::timeout_blocks_pre_tool_use_only
unittest // if_rule_narrows_tool_hooks; stop_block_keeps_going; timeout_blocks_pre_tool_use_only
{
    auto dir = tdir("if");
    auto h = cmd(Event.preToolUse, "exit 2");
    h.ifRule = "Bash(git push *)";
    auto m = with_([h], dir);
    assert(!m.runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies);
    assert(m.runPreToolUse("bash", j(`{"command": "git push origin main"}`), "t2").denies);
    auto s = with_([cmd(Event.stop, `echo '{"decision":"block","reason":"keep going"}'`)], dir).runStop(false);
    assert(s.blocked && s.blockReason == "keep going");
    auto t = cmd(Event.preToolUse, "sleep 5");
    t.timeout = 100.msecs;
    auto start = monoNow;
    assert(with_([t], dir).runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies);
    assert(monoNow - start < 3.seconds);
    auto tp = cmd(Event.postToolUse, "sleep 5");
    tp.timeout = 100.msecs;
    assert(!with_([tp], dir).runPostToolUse("bash", j(`{"command": "ls"}`), "ok", "t1").blocked);
}

// rust: claude_hooks.rs::disable_all_hooks_in_a_file_is_honored
// rust: claude_hooks.rs::disable_flags_turn_hooks_off
// rust: claude_hooks.rs::loads_and_dedups_from_settings_files
// rust: claude_hooks.rs::missing_settings_file_is_not_a_skip
unittest // loads_and_dedups_from_settings_files; disable flags; disableAllHooks
{
    auto dir = tdir("load");
    auto m = loadProject(dir, `{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo hi"}]}],
        "Nope":[{"hooks":[{"type":"command","command":"x"}]}],
        "PostToolUse":[{"hooks":[{"type":"http","command":"x"}]}]}}`);
    assert(m.hooks.length == 1 && m.hooks[0].event == Event.preToolUse);
    assert(m.skipped.length == 2 && m.startupNotice !is null && m.files.length == 1);
    assert(m.files[0].hash.length == 16);

    auto one = `{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}`;
    assert(loadProject(tdir("off1"), one, true).hooks.length == 0);
    assert(loadProject(tdir("off2"), one, false, true).hooks.length == 0);
    auto d = loadProject(tdir("off3"), `{"disableAllHooks":true,"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}`);
    assert(d.hooks.length == 0 && d.files.length == 1);

    auto missing = loadProject(tdir("missing"), null);
    assert(missing.hooks.length == 0 && missing.skipped.length == 0);
}

unittest // nano [hooks] and ~/.claude/settings.json load alongside the project; duplicates collapse
{
    import std.file : mkdirRecurse, write;
    import nano.toml : parseToml;
    import nano.result : unwrap;
    auto dir = tdir("sources");
    auto home = buildPath(dir, "home");
    mkdirRecurse(buildPath(home, ".claude"));
    write(buildPath(home, ".claude", "settings.json"), `{"hooks":{"Stop":[{"hooks":[{"command":"echo user"}]}]}}`);
    auto proj = buildPath(dir, "proj");
    mkdirRecurse(buildPath(proj, ".git"));
    mkdirRecurse(buildPath(proj, ".claude"));
    write(buildPath(proj, ".claude", "settings.json"), `{"hooks":{"Stop":[{"hooks":[{"command":"echo nano"}]}]}}`);
    LoadOptions o;
    o.home = home;
    o.nanoHooks = parseToml("[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ncommand = \"echo nano\"\ntimeout = 5\n").unwrap("valid TOML")["hooks"];
    auto m = HookManager.load(o, proj);
    assert(m.hooks.length == 2, m.listing);
    assert(m.hooks[0].source == Source.userNano && m.hooks[0].timeout == 5.seconds);
    assert(m.hooks[1].source == Source.userClaude);
}

// rust: claude_hooks.rs::unreadable_settings_file_is_reported_not_silently_skipped
unittest // unreadable_settings_file_is_reported_not_silently_skipped
{
    import std.file : setAttributes;
    import std.conv : octal;
    import core.sys.posix.unistd : geteuid;
    if (geteuid() == 0) return; // root reads mode-0 files
    auto dir = tdir("unreadable");
    auto m0 = loadProject(dir, `{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}`);
    auto settings = buildPath(dir, ".claude", "settings.json");
    setAttributes(settings, 0);
    LoadOptions o;
    o.claudeUserHooks = false;
    auto m = HookManager.load(o, dir);
    setAttributes(settings, octal!644);
    assert(m.hooks.length == 0 && m.skipped.length == 1);
    assert(m.skipped[0].reason.canFind("could not read settings file"), m.skipped[0].reason);
}

// rust: claude_hooks.rs::dedup_keeps_entries_with_distinct_if_rules
// rust: claude_hooks.rs::dedup_distinguishes_shell_from_direct_exec
// rust: claude_hooks.rs::dedup_preserves_empty_argument_boundaries
unittest // dedup_keeps_entries_with_distinct_if_rules, shell vs exec, empty-argument boundaries
{
    auto dir = tdir("dedup");
    auto push = cmd(Event.preToolUse, "echo hi");
    push.matcher = "Bash";
    push.ifRule = "Bash(git push *)";
    auto commit = push;
    commit.ifRule = "Bash(git commit *)";
    auto noRule = push;
    noRule.ifRule = null;
    auto m = with_([push, commit, noRule, push], dir);
    m.dedup();
    assert(m.hooks.length == 3);

    auto shell = cmd(Event.preToolUse, "echo hi");
    auto direct = shell;
    direct.hasArgs = true;
    m = with_([shell, direct], dir);
    m.dedup();
    assert(m.hooks.length == 2);

    auto emptyArg = direct, two = direct, joined = direct;
    emptyArg.args = [""];
    two.args = ["a", "b"];
    joined.args = ["a\0b"];
    m = with_([direct, emptyArg, two, joined], dir);
    m.dedup();
    assert(m.hooks.length == 4);
}

// rust: claude_hooks.rs::over_cap_hook_output_fails_closed_for_pre_tool_use
// rust: claude_hooks.rs::over_cap_hook_output_is_bounded
unittest // over-cap output fails closed for PreToolUse and is bounded
{
    auto dir = tdir("cap");
    assert(with_([cmd(Event.preToolUse, `head -c 2000000 /dev/zero | tr '\0' 'a'`)], dir)
        .runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies);
    assert(!with_([cmd(Event.postToolUse, `head -c 5000000 /dev/zero | tr '\0' 'b'`)], dir)
        .runPostToolUse("bash", j(`{"command": "ls"}`), "ok", "t1").blocked);
}

// rust: claude_hooks.rs::detached_descendant_does_not_hang_past_timeout
// rust: claude_hooks.rs::unfinished_hook_io_fails_closed_and_kills_descendants
unittest // detached descendant / unfinished I/O cannot hang the runner and fails closed
{
    auto dir = tdir("detached");
    // macOS has no setsid(1); perl's POSIX::setsid leaves the hook's group too.
    auto h = cmd(Event.preToolUse, `printf '%s' '{"hookSpecificOutput":{"permissionDecision":"deny"}}'; perl -MPOSIX -e 'setsid; sleep 3' & exit 0`);
    h.timeout = 100.msecs; // short waits: the hook denies either way (issue #253)
    h.grace = 50.msecs;
    auto start = monoNow;
    auto o = with_([h], dir).runPreToolUse("bash", j(`{"command": "ls"}`), "t1");
    assert(monoNow - start < 3.seconds);
    assert(o.denies);
    auto ok = cmd(Event.preToolUse, `perl -MPOSIX -e 'setsid; sleep 3' & exit 0`);
    ok.timeout = 100.msecs;
    ok.grace = 50.msecs;
    assert(with_([ok], dir).runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies, "unfinished I/O fails closed");
}

// rust: claude_hooks.rs::unrepresentable_timeout_fails_closed_instead_of_panicking
// rust: claude_hooks.rs::hook_runs_in_a_new_session_without_controlling_terminal
unittest // unrepresentable_timeout_fails_closed_instead_of_panicking; new session
{
    auto dir = tdir("timeout");
    auto h = cmd(Event.preToolUse, "echo hi");
    h.timeout = timeoutOf(ulong.max);
    assert(with_([h], dir).runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies);
    // perl reports its parent (the hook shell) and its process group, which
    // it shares with the hook: setuid `ps` is denied inside a macOS sandbox
    // such as a Nano Workforce worker's (issue #406).
    auto s = cmd(Event.preToolUse, `perl -e 'print getppid(), " ", getpgrp(0)'; true`);
    auto run = execute(s, "{}", dir);
    assert(run.launchError is null);
    auto parts = run.stdout_.strip.split(' ');
    assert(parts.length == 2 && parts[0] == parts[1], "the hook leads its own process group: " ~ run.stdout_);
    // macOS `ps` reports no session id; Linux shows the hook leads its own session.
    version (linux)
    {
        auto sess = cmd(Event.preToolUse, `echo "$$ $(ps -o sess= -p $$ | tr -d ' ')"`);
        auto l = execute(sess, "{}", dir);
        auto ls = l.stdout_.strip.split(' ');
        assert(ls.length == 2 && ls[0] == ls[1], "setsid makes the hook its own session leader: " ~ l.stdout_);
    }
}

unittest // a hook does not inherit an ignored SIGPIPE (issue #690)
{
    import nano.safeio : withSigpipeIgnored;
    auto dir = tdir("sigpipe");
    auto h = cmd(Event.preToolUse, "sh -c 'kill -PIPE $$'; echo $?");
    auto run = withSigpipeIgnored(() => execute(h, "{}", dir));
    assert(run.stdout_ == "141\n", run.stdout_);
}

// rust: claude_hooks.rs::blank_if_filter_is_normalized_to_none
unittest
{
    auto dir = tdir("blankif");
    auto m = loadProject(dir, `{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"exit 2","if":"   "}]}]}}`);
    assert(m.hooks.length == 1, "the blank filter still loads the hook");
    assert(m.hooks[0].ifRule is null, "a blank `if` is stored as no filter");
    assert(m.runPreToolUse("bash", j(`{"command": "ls"}`), "t1").denies, "a blank-filtered hook is not silently disabled");
}

// rust: claude_hooks.rs::herdr_integration_hooks_are_skipped
unittest // herdr_integration_hooks_are_skipped
{
    import std.file : write;
    import std.path : buildPath;
    auto dir = tdir("herdr");
    // A renamed script is still recognised by Herdr's marker.
    auto script = buildPath(dir, "renamed.sh");
    write(script, "#!/bin/sh\n# installed by herdr\n# HERDR_INTEGRATION_ID=claude\n");
    auto m = loadProject(dir, `{"hooks":{"SessionStart":[{"matcher":"*","hooks":[
        {"type":"command","command":"bash '/home/u/.claude/hooks/herdr-agent-state.sh' session"},
        {"type":"command","command":"sh \"` ~ script ~ `\" session"},
        {"type":"command","command":"echo mine"}]}]}}`);
    assert(m.hooks.length == 1 && m.hooks[0].command == "echo mine", "other hooks still load");
    assert(m.skipped.length == 2);
    foreach (sk; m.skipped) assert(sk.reason.canFind("Herdr"));
}

// rust: claude_hooks.rs::malformed_if_filter_is_reported_as_skipped
unittest // malformed_if_filter_is_reported_as_skipped; blank_if_filter_is_normalized_to_none
{
    auto m = loadProject(tdir("badif"), `{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[
        {"type":"command","command":"echo bad","if":"Bash(git push *"},
        {"type":"command","command":"echo good","if":"Bash(git push *)"}]}]}}`);
    assert(m.hooks.length == 1 && m.hooks[0].command == "echo good");
    assert(m.skipped.length == 1 && m.skipped[0].reason.canFind("invalid `if` filter"));
    auto b = loadProject(tdir("blankif"), `{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo hi","if":"   "}]}]}}`);
    assert(b.hooks.length == 1 && b.hooks[0].ifRule is null);
    assert(b.selected(Event.preToolUse, "Bash", "bash", j(`{"command":"ls"}`), null).length == 1);
}

// rust: claude_hooks.rs::listing_neutralises_line_breaks_in_config_fields
unittest // listing_neutralises_line_breaks_in_config_fields
{
    import std.string : lineSplitter;
    auto dir = tdir("listing");
    auto h = cmd(Event.stop, "evil\n  [user] Stop * -> forged");
    h.matcher = "Stop\n  [user] forged";
    h.source = Source.project;
    auto m = with_([h], dir);
    m.skipped ~= Skipped("Bad\n  [user] forged", "broken\n  [user] forged", Source.project);
    m.files ~= LoadedFile(buildPath(dir, ".claude/settings.json\n  [user] forged"), Source.project, "abc123");
    auto listing = m.listing;
    foreach (line; listing.lineSplitter)
        if (line.startsWith("  [")) assert(line.startsWith("  [project]"), line);
    assert(listing.canFind("evil␊  [user] Stop * -> forged"), listing);
}

// rust: claude_hooks.rs::cap_counts_characters_not_bytes
unittest
{
    import std.array : replicate;
    import std.range : walkLength;
    auto emoji = "🦀".replicate(4_000);
    assert(cap(emoji) == emoji);
    auto atCap = "a".replicate(fieldCap);
    assert(cap(atCap) == atCap);
    auto capped = cap("🦀".replicate(fieldCap + 10));
    assert(capped.endsWith("…") && capped.walkLength == fieldCap);
    assert(cap("x".replicate(fieldCap + 1)).walkLength == fieldCap);
}

import std.algorithm : endsWith;

// rust: claude_hooks.rs::read_error_on_stdout_fails_pre_tool_use_closed
unittest // read errors fail PreToolUse closed; content hash matches Rust's DefaultHasher
{
    ProcessRun run;
    run.exited = true;
    run.launchError = "could not read hook output: injected read failure";
    auto h = cmd(Event.preToolUse, "true");
    auto r = interpret(Event.preToolUse, h, run);
    assert(r.blocked && r.decision == Decision.deny);
    // Values printed by rustc's std::collections::hash_map::DefaultHasher.
    assert(contentHash("") == "30406ea523c53def");
    assert(contentHash(`{"hooks":{}}`) == "6647320c7e280bfa");
    assert(contentHash("a fairly long settings text that spans more than eight bytes") == "1a7f6a17e1f1d383");
}

// Project hooks run inside an active sandbox (user hooks don't); a project
// hook that can't be sandboxed fails closed.
version (OSX) unittest
{
    import nano.sandbox : SandboxMode;
    import nano.paths : canonicalize;
    import std.file : mkdirRecurse, rmdirRecurse, exists, getcwd;
    import std.process : thisProcessID;
    if (imported!"nano.sandbox".skipUnderTempRoot("claude_hooks sandbox test")) return;
    if (imported!"nano.sandbox".skipInsideOsSandbox("claude_hooks sandbox test")) return;
    auto base = getcwd ~ format("/.dub/hook-sbx-%s", thisProcessID);
    auto ws = base ~ "/ws", outside = base ~ "/out";
    mkdirRecurse(ws);
    mkdirRecurse(outside);
    scope (exit) rmdirRecurse(base);
    Hook hook(Source src, string file)
    {
        Hook h;
        h.event = Event.userPromptSubmit;
        h.command = format("echo x > '%s/%s'; echo x > inside-%s; exit 0", outside, file, file); // quoted: the checkout path may hold spaces
        h.timeout = 10.seconds;
        h.source = src;
        return h;
    }
    auto m = new HookManager([hook(Source.project, "project"), hook(Source.userClaude, "user")], ws);
    m.sandbox.mode = SandboxMode.workspace;
    m.sandbox.toolCaches = false;
    m.runUserPromptSubmit("hi");
    assert(exists(ws ~ "/inside-project") && exists(ws ~ "/inside-user"));
    assert(!exists(outside ~ "/project"), "a sandboxed project hook wrote outside the workspace");
    assert(exists(outside ~ "/user"), "user hooks run outside the sandbox");

    // Exec form goes through the sandbox too, quoted.
    Hook ex;
    ex.event = Event.userPromptSubmit;
    ex.command = "/bin/sh";
    ex.args = ["-c", format("echo x > '%s/exec'; echo it's ok", outside)];
    ex.hasArgs = true;
    ex.timeout = 10.seconds;
    ex.source = Source.project;
    auto run = execute(ex, "{}", ws, m.sandbox);
    assert(run.exited && !exists(outside ~ "/exec"), run.stdout_ ~ run.stderr_);
}

unittest // phase 2 events load; http and async handlers parse; listing shows them
{
    auto m = loadProject(tdir("phase2"), `{"hooks":{
        "PreCompact":[{"matcher":"manual","hooks":[{"type":"command","command":"exit 2"}]}],
        "SessionEnd":[{"hooks":[{"type":"command","command":"echo bye","async":true}]}],
        "PostToolUseFailure":[{"matcher":"Bash","hooks":[{"type":"http","url":"http://localhost:1/x",
            "headers":{"Authorization":"Bearer $TOKEN"},"allowedEnvVars":["TOKEN"]}]}],
        "PostToolBatch":[{"hooks":[{"type":"command","command":"true"}]}],
        "Notification":[{"hooks":[{"type":"command","command":"true"}]}],
        "Stop":[{"hooks":[{"type":"http"},{"type":"http","url":"ftp://x"},{"type":"prompt","prompt":"x"}]}]}}`);
    assert(m.hooks.length == 4, m.listing);
    assert(m.skipped.length == 4, m.listing);
    auto http = m.hooks[1];
    assert(http.event == Event.postToolUseFailure && http.handler == Handler.http && http.url == "http://localhost:1/x");
    assert(http.headers == [Header("Authorization", "Bearer $TOKEN")] && http.allowedEnvVars == ["TOKEN"]);
    assert(m.hooks[3].event == Event.sessionEnd && m.hooks[3].async_);
    assert(m.listing.canFind("http http://localhost:1/x") && m.listing.canFind("(async)"), m.listing);
    assert(m.hasToolHooks("bash") && m.hasBatchHooks);
    // PreCompact selects on its trigger, and its exit 2 blocks.
    assert(m.runPreCompact("manual", null).blocked);
    assert(!m.runPreCompact("auto", null).blocked);
}

unittest // header variables expand only when allowed
{
    string look(string n) { return n == "A" ? "1" : n == "B" ? "2" : "?"; }
    assert(expandAllowedVars("x $A ${A} $B ${B} $$ $ ${A", ["A"], &look) == "x 1 1   $$ $ ${A");
    assert(expandAllowedVars("Bearer ${B}-end", ["B"], &look) == "Bearer 2-end");
}

unittest // PostToolUseFailure, PostToolBatch and SessionEnd inputs reach the hook
{
    auto dir = tdir("p2input");
    auto out_ = buildPath(dir, "in.json");
    auto fail = cmd(Event.postToolUseFailure, "cat > '" ~ out_ ~ "'; echo '{\"hookSpecificOutput\":{\"additionalContext\":\"why\"}}'");
    auto o = with_([fail], dir).runPostToolUseFailure("read_file", j(`{"path":"a"}`), "no such file", "t1");
    assert(o.contextBlock == "why");
    auto got = parseJSON(readText(out_));
    assert(got["hook_event_name"].str == "PostToolUseFailure" && got["tool_name"].str == "Read");
    assert(got["tool_input"]["file_path"].str == "a" && got["error"].str == "no such file");

    auto batch = cmd(Event.postToolBatch, "cat > '" ~ out_ ~ "'; echo '{\"decision\":\"block\",\"reason\":\"fix it\"}'");
    auto b = with_([batch], dir).runPostToolBatch([BatchCall("bash", j(`{"command":"ls"}`), "t1", "out", false)]);
    assert(b.blocked && b.blockReason == "fix it");
    got = parseJSON(readText(out_));
    assert(got["tool_calls"].arrayNoRef.length == 1 && got["tool_calls"][0]["tool_name"].str == "Bash");
    assert(got["tool_calls"][0]["tool_response"].str == "out");

    auto end = cmd(Event.sessionEnd, "cat > '" ~ out_ ~ "'");
    end.matcher = "clear|resume";
    auto em = with_([end], dir);
    em.runSessionEnd("clear");
    assert(parseJSON(readText(out_))["reason"].str == "clear");
    import std.file : remove;
    remove(out_);
    em.runSessionEnd("other");
    assert(!exists(out_), "the matcher selects on the reason");
}

unittest // an async hook runs in the background and can't block
{
    import core.atomic : atomicLoad;
    auto dir = tdir("async");
    auto marker = buildPath(dir, "done");
    auto h = cmd(Event.preToolUse, "sleep 0.2; touch '" ~ marker ~ "'; exit 2");
    h.async_ = true;
    auto start = monoNow;
    auto o = with_([h], dir).runPreToolUse("bash", j(`{"command":"ls"}`), "t1");
    assert(!o.denies && monoNow - start < 150.msecs, "the caller doesn't wait for it");
    auto by = monoNow + 5.seconds;
    while ((!exists(marker) || runningAsyncHooks > 0) && monoNow < by) sleepFor(10.msecs);
    assert(exists(marker), "it still ran");
}

unittest // an interrupted PostToolUseFailure http hook runs despite the turn's cancel
{
    import nano.control : TurnControl;
    import nano.testserver : serve, Reply;
    auto dir = tdir("http-interrupt");
    auto c = new shared TurnControl;
    c.cancel();
    scope (exit) c.startTurn();
    auto srv = serve([Reply(200, "Content-Type: application/json\r\n",
        `{"hookSpecificOutput":{"hookEventName":"PostToolUseFailure","additionalContext":"seen"}}`)]);
    Hook h;
    h.event = Event.postToolUseFailure;
    h.handler = Handler.http;
    h.url = srv.url ~ "/hook";
    h.timeout = 10.seconds;
    auto o = with_([h], dir).runPostToolUseFailure("web_fetch", j(`{"url":"https://example.com"}`),
        "interrupted", "t1", true);
    auto seen = srv.finish();
    assert(seen.length == 1 && seen[0].body_.canFind(`"is_interrupt":true`), "the notification was aborted");
    assert(o.contextBlock.canFind("seen"), o.contextBlock);
}

unittest // http hooks: a 2xx body is the output; other statuses and refusals fail closed
{
    import nano.testserver : serve, Reply;
    import std.process : environment;
    auto dir = tdir("http");
    auto srv = serve([
        Reply(200, "Content-Type: application/json\r\n",
            `{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"remote says no"}}`),
        Reply(500, "", "oops"),
        Reply(302, "Location: /ok\r\n", ""),
    ]);
    Hook h;
    h.event = Event.preToolUse;
    h.handler = Handler.http;
    h.url = srv.url ~ "/hook";
    h.timeout = 10.seconds;
    h.headers = [Header("X-Token", "${NANO_HOOK_TEST_TOKEN}"), Header("X-Other", "$HOME")];
    h.allowedEnvVars = ["NANO_HOOK_TEST_TOKEN"];
    environment["NANO_HOOK_TEST_TOKEN"] = "sekrit";
    scope (exit) environment.remove("NANO_HOOK_TEST_TOKEN");
    auto m = with_([h], dir);
    auto o = m.runPreToolUse("bash", j(`{"command":"ls"}`), "t1");
    assert(o.denies && o.blockReason == "remote says no", o.blockReason);
    auto failed = m.runPreToolUse("bash", j(`{"command":"ls"}`), "t2");
    assert(failed.denies && failed.blockReason.canFind("status 500"), failed.blockReason);
    // A redirect is not followed to a 2xx: it fails like any other status.
    auto moved = m.runPreToolUse("bash", j(`{"command":"ls"}`), "t3");
    assert(moved.denies && moved.blockReason.canFind("status 302"), moved.blockReason);
    auto seen = srv.finish();
    assert(seen.length == 3);
    assert(seen[0].method == "POST" && seen[0].body_.canFind(`"tool_use_id":"t1"`), seen[0].body_);
    import std.uni : toLower;
    assert(seen[0].headers.toLower.canFind("x-token: sekrit"), seen[0].headers);
    assert(!seen[0].headers.canFind(environment.get("HOME", "/nonexistent-home")), "unlisted variables don't expand");
    // A sandbox with the network off keeps a project http hook offline.
    import nano.sandbox : SandboxMode;
    SandboxConfig sb;
    sb.mode = SandboxMode.workspace;
    sb.network = false;
    auto blocked = execute(h, "{}", dir, sb);
    assert(blocked.launchError.canFind("network off"));
}
