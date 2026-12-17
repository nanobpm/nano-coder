/// The `session_settings` tool (issue #293): the agent reads its own
/// session's effective settings and adjusts a short allowlist of them for
/// this session only. Phase 1: compaction (`compaction_mode`, `compact_now`).
/// Phase 2 (issue #361): `auto_compact_threshold` (within bounds),
/// `verbosity`, `thinking` (raising it needs the user's confirmation) and
/// `model` (configured models only; a costlier one needs confirmation, and
/// headless runs refuse it unless the config allows it).
///
/// Guardrails: security settings (permissions, sandbox, hooks, providers,
/// keys) are never agent-writable, whatever the request says; nothing is
/// written to config.toml; every change is logged and shown; a setting the
/// agent changed can't be changed again for a few turns.
module nano.session_settings;

@safe:
pure:

import std.algorithm : canFind;
import std.format : format;
import std.json;
import std.string : strip, toLower;
import nano.context : CompactionMode, parseCompactionMode;
import nano.llm : ToolDefinition;
import nano.result : Result;
import nano.safeio : jsonText;

alias Parsed = Result!(Request, string);

enum string toolName = "session_settings";

/// Keys the agent may `set`.
immutable string[] writableKeys = ["compaction_mode", "auto_compact_threshold", "verbosity", "thinking", "model"];

/// Bounds on an agent-set `auto_compact_threshold`: lower compacts nearly
/// every turn, higher risks overflowing the window before compaction runs.
enum double minThreshold = 0.5, maxThreshold = 0.95;

/// The verbosity names `set verbosity` accepts.
immutable string[] verbosityNames = ["quiet", "normal", "verbose", "debug"];

/// Keys that are refused outright, with a reason: widening any of them would
/// let a prompt injection loosen the user's safety settings or spend money.
immutable string[] protectedKeys = ["permissions", "permission_mode", "mode", "allow", "deny", "ask", "sandbox",
    "yolo", "hooks", "providers", "provider", "api_key", "api_key_command", "base_url",
    "max_tokens", "persist_sessions", "cross_session_history", "web"];

/// Turns after an agent change before the same setting may change again.
enum settingCooldownTurns = 3;

enum Action { get, set, compactNow }

struct Request
{
    Action action;
    string key;
    CompactionMode mode;
    bool hasMode;
    string focus;
    string reason;
    /// For `set`: the validated value (lowercased except for `model`).
    string value;
    /// For `set auto_compact_threshold`.
    double threshold = double.nan;
}

/// The rank of a thinking level, for "is this lower?": off is 0, the usual
/// levels count up, and an unknown level (or the model default) is -1, which
/// never counts as lower.
int thinkingRank(string level)
{
    switch (level.toLower)
    {
        case "off", "none", "disabled": return 0;
        case "minimal": return 1;
        case "low": return 2;
        case "medium": return 3;
        case "high": return 4;
        case "xhigh": return 5;
        case "max": return 6;
        default: return -1;
    }
}

/// Whether going from thinking level `current` to `next` is a lowering (free,
/// no confirmation): `next` is off, or both are known and `next` ranks lower
/// or equal. Anything uncertain counts as raising and is confirmed.
bool thinkingLowers(string current, string next)
{
    auto n = thinkingRank(next), c = thinkingRank(current);
    if (n == 0) return true;
    return n > 0 && c >= 0 && n <= c;
}

/// Whether switching from a model of relative `cost` `current` to one of
/// `next` needs the user's confirmation: unless both costs are configured
/// (`providers.<p>.models.<m>.cost`) and `next` is no dearer, it does.
bool modelNeedsConfirmation(double current, double next) nothrow @nogc
{
    import std.math : isNaN;
    if (current.isNaN || next.isNaN) return true;
    return next > current;
}

ToolDefinition definition()
{
    return ToolDefinition(toolName,
        "Read or adjust this session's harness settings. action \"get\" shows the effective settings (nano-coder "
        ~ "version, model, compaction mode and threshold, context use). action \"set\" changes one setting for this session only "
        ~ "(never the user's config); allowed keys: " ~ format("%-(%s, %)", writableKeys) ~ ". action "
        ~ "\"compact_now\" compacts the context before your next request (optional mode and focus), e.g. before "
        ~ "reading something large or when old tool output is no longer needed. compaction_mode: standard (model "
        ~ "summary), smart (model summary citing #N, history tools) or extract (summary built in code, no model "
        ~ "call; you recover details with history_read). Give a reason: the user sees every change. Security and "
        ~ "cost settings (permissions, sandbox, hooks, providers, keys) cannot be changed. auto_compact_threshold: "
        ~ format("%s to %s", minThreshold, maxThreshold) ~ ". verbosity: quiet, normal, verbose or debug. thinking: "
        ~ "off, a level (minimal, low, medium, high, ...), default or reset; raising it asks the user. model: "
        ~ "provider/model of a configured model; a costlier one asks the user.",
        parseJSON(`{"type":"object","properties":{`
            ~ `"action":{"type":"string","enum":["get","set","compact_now"]},`
            ~ `"key":{"type":"string","description":"For set: the setting, e.g. compaction_mode"},`
            ~ `"value":{"type":"string","description":"For set: the new value"},`
            ~ `"mode":{"type":"string","enum":["standard","smart","extract"],"description":"For compact_now: this compaction's mode (default: the session's)"},`
            ~ `"focus":{"type":"string","description":"For compact_now: what the summary should keep"},`
            ~ `"reason":{"type":"string","description":"Why, shown to the user and logged"}},`
            ~ `"required":["action"]}`));
}

private string str(JSONValue args, string key)
{
    if (args.type != JSONType.object) return null;
    auto v = key in args;
    return v !is null && v.type == JSONType.string ? v.str.strip : null;
}

/// Set `r.mode` from `s`, or the error for the model.
private string modeInto(string s, ref Request r)
{
    import nano.option : unwrap;
    auto m = parseCompactionMode(s.toLower);
    if (m.isNone) return format("unknown compaction mode %s (standard, smart or extract)", JSONValue(s).jsonText);
    r.mode = m.unwrap("checked");
    r.hasMode = true;
    return null;
}

/// Parse and police a call; the error is a message for the model.
Parsed parse(JSONValue args)
{
    Request r;
    r.reason = str(args, "reason");
    switch (str(args, "action"))
    {
        case "get":
            r.action = Action.get;
            return Parsed.ok(r);
        case "compact_now":
            r.action = Action.compactNow;
            if (auto m = str(args, "mode"))
                if (auto e = modeInto(m, r)) return Parsed.err(e);
            r.focus = str(args, "focus");
            return Parsed.ok(r);
        case "set":
            r.action = Action.set;
            r.key = str(args, "key").toLower;
            if (protectedKeys.canFind(r.key))
                return Parsed.err(format("%s can't be changed by the agent: security and cost settings stay "
                    ~ "with the user (ask them to use /settings)", r.key));
            if (!writableKeys.canFind(r.key))
                return Parsed.err(format("unknown setting %s; settable: %-(%s, %)", JSONValue(r.key).jsonText, writableKeys));
            auto value = str(args, "value");
            if (!value.length) return Parsed.err("set needs a value");
            r.value = r.key == "model" ? value : value.toLower;
            switch (r.key)
            {
                case "compaction_mode":
                    if (auto e = modeInto(value, r)) return Parsed.err(e);
                    return Parsed.ok(r);
                case "auto_compact_threshold":
                    import std.conv : to, ConvException;
                    double t;
                    try t = value.to!double;
                    catch (ConvException) // reported to the model below
                        t = double.nan;
                    if (!(t >= minThreshold && t <= maxThreshold))
                        return Parsed.err(format("auto_compact_threshold must be a number from %s to %s; got %s",
                            minThreshold, maxThreshold, JSONValue(value).jsonText));
                    r.threshold = t;
                    return Parsed.ok(r);
                case "verbosity":
                    if (!verbosityNames.canFind(r.value))
                        return Parsed.err(format("unknown verbosity %s (%-(%s, %))", JSONValue(value).jsonText,
                            verbosityNames));
                    return Parsed.ok(r);
                case "thinking":
                    import nano.thinking : sessionSetting;
                    import nano.result : match;
                    auto e = sessionSetting(r.value).match!((_) => string.init, (string m) => m);
                    if (e.length) return Parsed.err(e);
                    return Parsed.ok(r);
                default: // model
                    if (value.canFind!(c => c == ' ' || c == '\t' || c == '\n'))
                        return Parsed.err(format("model must be provider/model; got %s", JSONValue(value).jsonText));
                    return Parsed.ok(r);
            }
        default:
            return Parsed.err("action must be get, set or compact_now");
    }
}

unittest
{
    import nano.result : unwrap;
    import nano.result : match;
    string collectExceptionMsg(Parsed p) { return p.match!((Request _) => string.init, (string e) => e); }
    auto r = parse(parseJSON(`{"action":"set","key":"Compaction_Mode","value":"Extract","reason":"big logs"}`)).unwrap("ok");
    assert(r.action == Action.set && r.key == "compaction_mode" && r.mode == CompactionMode.extract && r.reason == "big logs");
    r = parse(parseJSON(`{"action":"compact_now","mode":"smart","focus":"the failing test"}`)).unwrap("ok");
    assert(r.action == Action.compactNow && r.hasMode && r.mode == CompactionMode.smart && r.focus == "the failing test");
    assert(!parse(parseJSON(`{"action":"compact_now"}`)).unwrap("ok").hasMode);
    assert(parse(parseJSON(`{"action":"get"}`)).unwrap("ok").action == Action.get);
    foreach (k; ["permissions", "sandbox", "yolo", "hooks", "providers", "api_key_command", "max_tokens"])
        assert(collectExceptionMsg(parse(parseJSON(format(`{"action":"set","key":"%s","value":"x"}`, k))))
            .canFind("can't be changed by the agent"), k);
    assert(collectExceptionMsg(parse(parseJSON(`{"action":"set","key":"colour","value":"x"}`))).canFind("unknown setting"));
    assert(collectExceptionMsg(parse(parseJSON(`{"action":"set","key":"compaction_mode","value":"magic"}`)))
        .canFind("unknown compaction mode"));
    assert(collectExceptionMsg(parse(parseJSON(`{"action":"set","key":"compaction_mode"}`))).canFind("needs a value"));
    assert(collectExceptionMsg(parse(parseJSON(`{"action":"delete"}`))).canFind("action must be"));
}

unittest // phase 2 keys (issue #361)
{
    import nano.result : unwrap, match;
    string err(string json) { return parse(parseJSON(json)).match!((Request _) => string.init, (string e) => e); }
    auto r = parse(parseJSON(`{"action":"set","key":"auto_compact_threshold","value":"0.7"}`)).unwrap("ok");
    import std.math : isClose;
    assert(r.threshold.isClose(0.7));
    assert(err(`{"action":"set","key":"auto_compact_threshold","value":"0.2"}`).canFind("from 0.5 to 0.95"));
    assert(err(`{"action":"set","key":"auto_compact_threshold","value":"0.99"}`).canFind("from 0.5 to 0.95"));
    assert(err(`{"action":"set","key":"auto_compact_threshold","value":"lots"}`).canFind("must be a number"));
    assert(parse(parseJSON(`{"action":"set","key":"verbosity","value":"Quiet"}`)).unwrap("ok").value == "quiet");
    assert(err(`{"action":"set","key":"verbosity","value":"loud"}`).canFind("unknown verbosity"));
    assert(parse(parseJSON(`{"action":"set","key":"thinking","value":"HIGH"}`)).unwrap("ok").value == "high");
    assert(err(`{"action":"set","key":"thinking","value":"a b"}`).length);
    assert(parse(parseJSON(`{"action":"set","key":"model","value":"openai/GPT-5"}`)).unwrap("ok").value == "openai/GPT-5");
    assert(err(`{"action":"set","key":"model","value":"a b"}`).canFind("provider/model"));

    assert(thinkingLowers("high", "low") && thinkingLowers("high", "off") && thinkingLowers("model default", "off"));
    assert(thinkingLowers("high", "high"));
    assert(!thinkingLowers("low", "high") && !thinkingLowers("model default", "low") && !thinkingLowers("high", "turbo"));
    assert(!thinkingLowers("off", "default"));
    assert(!modelNeedsConfirmation(2, 1) && !modelNeedsConfirmation(1, 1));
    assert(modelNeedsConfirmation(1, 2) && modelNeedsConfirmation(double.nan, 1) && modelNeedsConfirmation(1, double.nan));
}
