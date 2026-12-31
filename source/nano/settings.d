/// `/settings` (settings.rs): what changed, the labels and choice lists the
/// dialog shows, and saving the changes into the config file with
/// format-preserving edits. The dialog itself is `nano.settings_dialog`.
module nano.settings;

@safe:

import std.format : format;
import std.math : isNaN;
import std.typecons : Nullable, Tuple, tuple;
import nano.config : Config, MaxTokensSetting, ProviderConfig, ProviderKind, ModelSettings, enabledProviderNames, isVisible, parseModelSpec;
import nano.qwen : QwenEndpoint;
import std.string : strip;
import nano.thinking : Thinking;
import nano.toml_edit;
import nano.result : Result, orThrow, toOption, unwrap, unwrapErr;

/// What a visit changed (each saved as its own key).
struct Changes
{
    bool model, temperature, thinking, maxTokens, maxIterations, systemPrompt, compaction, verbosity, outputStyle, subagents,
        sessionMessages, sessionMessagesConfirm, subagentModel, subagentLimits, subagentModels, webFetchPermission;
    bool[string] providerTemperatures, providerThinking, providers;
    /// "provider\0model" pairs.
    bool[string] modelTemperatures, modelThinking;

    bool any() pure const
    {
        return model || temperature || thinking || maxTokens || maxIterations || systemPrompt || compaction
            || verbosity || outputStyle || subagents || sessionMessages || sessionMessagesConfirm
            || subagentModel || subagentLimits || subagentModels || webFetchPermission
            || providerTemperatures.length || providerThinking.length || providers.length
            || modelTemperatures.length || modelThinking.length;
    }
}

string pairKey(string provider, string model) pure { return provider ~ "\0" ~ model; }

string turnCapLabel(long maxIterations) pure
{
    return maxIterations <= 0 ? "unbounded" : format("%s LLM calls per input (normal mode asks before stopping)", maxIterations);
}

/// The `/settings` "Max tokens" row: the global `max_tokens` (`0`: "auto")
/// and, when requests use a different value, that value and the real reason:
/// a model or provider `max_tokens` (`setting`), or a cap learned from a
/// provider error (`learnedCap`: that cap is binding). The dialog thus never
/// reports a limit requests don't use, nor blames the wrong key for it.
string maxTokensLabel(long global, MaxTokensSetting setting, long effective, bool learnedCap) pure
{
    import nano.config : MaxTokensSource;
    const head = global > 0 ? format("%s", global) : "auto";
    if (learnedCap) return format("%s (capped at %s after a provider error)", head, effective);
    string from;
    final switch (setting.source)
    {
        case MaxTokensSource.model: from = "the model max_tokens"; break;
        case MaxTokensSource.provider: from = "the provider max_tokens"; break;
        case MaxTokensSource.config, MaxTokensSource.unset: break;
    }
    if (from.length && effective != global) return format("%s (in use: %s, from %s)", head, effective, from);
    return global > 0 ? head : format("auto (%s)", effective);
}

enum size_t recentModelsShown = 4;

/// Recent specs whose provider still exists and is visible, newest first, at most four.
string[] recentModels(const string[] recents, const ProviderConfig[string] all) pure
{
    import std.string : indexOf;
    string[] out_;
    foreach (spec; recents)
    {
        auto slash = spec.indexOf('/');
        if (slash >= 0)
        {
            // A spec on a removed or hidden provider neither shows nor takes a slot.
            auto p = spec[0 .. slash] in all;
            if (p is null || !(*p).isVisible) continue;
        }
        out_ ~= spec;
        if (out_.length == recentModelsShown) break;
    }
    return out_;
}

/// A row of the first `/model` list: a recent model, a provider, or Cancel.
struct ProviderRow
{
    string label;
    enum Kind { model, provider, cancel }
    Kind kind;
    string value;
}

/// The recent models (current one marked), the providers with their key
/// status, then Cancel; and the row to preselect: the newest recent model
/// that isn't current (so Enter flips back), else the current provider.
ProviderRow[] providerRows(const string[] recent, string currentSpec, string currentProvider,
    const ProviderConfig[string] all, out size_t initial, string dataDir = null)
{
    import std.algorithm : sort, countUntil;
    import nano.ui : keyStatus;
    ProviderRow[] rows;
    foreach (spec; recent)
        rows ~= ProviderRow(format("↺ %s%s", spec, spec == currentSpec ? "  (current)" : ""), ProviderRow.Kind.model, spec);
    auto first = rows.length;
    auto names = enabledProviderNames(all);
    foreach (n; names) rows ~= ProviderRow(format("%-14s %s", n, keyStatus(all[n], dataDir)), ProviderRow.Kind.provider, n);
    rows ~= ProviderRow("Cancel", ProviderRow.Kind.cancel);
    auto prev = recent.countUntil!(s => s != currentSpec);
    if (prev >= 0) initial = prev;
    else
    {
        auto at = names.countUntil(currentProvider);
        initial = first + (at >= 0 ? at : 0);
    }
    return rows;
}

/// Thinking choices for a scope (0 model, 1 provider, 2 global): "unset"
/// for the narrower scopes, "default", the model's levels, and the existing
/// value if it isn't among them; plus the existing value's row.
Tuple!(Nullable!Thinking, string)[] thinkingChoices(size_t scope_, const string[] levels, Nullable!Thinking existing,
    out size_t initial) pure
{
    alias C = Tuple!(Nullable!Thinking, string);
    C[] choices;
    if (scope_ < 2) choices ~= C(Nullable!Thinking.init, "unset (use the broader setting)");
    choices ~= C(Nullable!Thinking(Thinking.parse("default").unwrap("a valid level")), "default (send no level; the model decides)");
    // Levels can come from the endpoint, so one that doesn't parse is skipped.
    foreach (l; levels) foreach (t; Thinking.parse(l).toOption) choices ~= C(Nullable!Thinking(t), l);
    bool has(Nullable!Thinking v)
    {
        foreach (c; choices) if (c[0] == v) return true;
        return false;
    }
    if (!existing.isNull && !has(existing)) choices ~= C(existing, existing.get.toString);
    initial = 0;
    foreach (i, c; choices) if (c[0] == existing) { initial = i; break; }
    return choices;
}

/// Is this the Qwen / Model Studio provider (by name or URL)?
bool isQwenProvider(string name, const ref ProviderConfig p) pure
{
    import nano.qwen : isModelStudioUrl;
    return name == "qwen" || (p.baseUrl.length && isModelStudioUrl(p.baseUrl));
}

/// What a row of the Qwen endpoint picker does.
enum QwenChoice { known, custom, keep }

/// One row of the Qwen / Model Studio endpoint picker.
struct QwenRow
{
    string label;
    QwenChoice choice;
    /// The endpoint, for `QwenChoice.known`.
    immutable(QwenEndpoint)* endpoint;
}

/// The endpoint picker for a provider now on `currentUrl`: the current
/// endpoint first (so Enter keeps it), every other endpoint once, then
/// Custom URL and Keep.
QwenRow[] qwenEndpointRows(string currentUrl) pure
{
    import nano.qwen : endpointForUrl, endpoints;
    auto match = endpointForUrl(currentUrl);
    QwenRow[] rows;
    if (match !is null) rows ~= QwenRow(match.label ~ "  (current)", QwenChoice.known, match);
    foreach (ref e; endpoints) if (&e !is match) rows ~= QwenRow(e.label, QwenChoice.known, &e);
    rows ~= QwenRow("Custom URL (e.g. your workspace domain, a proxy)", QwenChoice.custom);
    rows ~= QwenRow(match is null ? "Keep " ~ currentUrl : format("Keep current URL (%s)", currentUrl), QwenChoice.keep);
    return rows;
}

/// The row picked (`-1` for Esc); Esc or a stale index keeps the endpoint.
QwenRow qwenEndpointPick(ptrdiff_t pick, const QwenRow[] rows) pure
{
    if (pick < 0 || pick >= rows.length) return QwenRow(null, QwenChoice.keep);
    return QwenRow(rows[pick].label, rows[pick].choice, rows[pick].endpoint);
}

/// Point `p` at endpoint `e`. A plan variable (one of the known plan
/// `api_key_env` names) moves to `e`'s plan; a custom variable, a literal key
/// or a command stays, and no variable is introduced where there was none
/// (an unused env var would shadow a key command: env ranks above command).
void applyQwenEndpoint(ref ProviderConfig p, const ref QwenEndpoint e) pure
{
    import nano.qwen : endpoints;
    p.baseUrl = e.baseUrl;
    if (!p.apiKeyEnv.length) return;
    foreach (ref k; endpoints) if (k.apiKeyEnv == p.apiKeyEnv) { p.apiKeyEnv = e.apiKeyEnv; return; }
}

/// The env-var prompt's default: the provider's variable, else the chosen
/// endpoint's plan variable, else `<NAME>_API_KEY`.
string suggestedKeyEnv(const ref ProviderConfig p, scope const(QwenEndpoint)* chosen, string name) pure
{
    import std.string : toUpper, replace;
    if (p.apiKeyEnv.length) return p.apiKeyEnv;
    if (chosen !is null) return chosen.apiKeyEnv;
    return name.toUpper.replace("-", "_") ~ "_API_KEY";
}

/// A model-picker step: back to the providers, or a model ID ("" prompts for one).
struct ModelStep
{
    bool back;
    string model;
}

/// The model picker's row `pick` (`-1` for Esc) over `models`, followed by
/// "Other (type a model ID)" and "Back to providers".
ModelStep modelChoice(ptrdiff_t pick, const string[] models) pure
{
    if (pick < 0 || pick > models.length) return ModelStep(true);
    return ModelStep(false, pick == models.length ? "" : models[pick]);
}

/// `provider/model` for a typed ID; a blank ID goes back.
ModelStep modelSpec(string provider, string id) pure
{
    return id.strip.length ? ModelStep(false, provider ~ "/" ~ id.strip) : ModelStep(true);
}

/// Whether an edit to provider `name` must rebuild the running client: it
/// built the client, or the configured model now resolves to it (a
/// `work/foo` spec falls back to the default provider until `work` exists).
/// `c.providers` is the effective table (presets and legacy keys applied).
bool editRebuilds(const ref Config c, string name, string clientProvider) pure
{
    string provider, model;
    parseModelSpec(c.model, c.providers, c.defaultProvider, provider, model);
    return clientProvider == name || provider == name;
}

/// Notices after a successful save: an earlier save failure is resolved.
string[] clearSaveFailures(string[] notices) pure
{
    import std.algorithm : filter, startsWith;
    import std.array : array;
    return notices.filter!(n => !n.startsWith("Could not save")).array;
}

/// The user's entry after an edit: only fields that differ from the preset,
/// with key sources replaced and an emptied preset `api_key_env` kept as "".
ProviderConfig diffFrom(const ref ProviderConfig preset, const ref ProviderConfig existing, const ref ProviderConfig updated) pure
{
    import nano.safeio : deepCopy;
    ProviderConfig e = deepCopy(existing);
    e.hasKind = updated.hasKind && !(preset.hasKind && preset.kind == updated.kind);
    e.kind = updated.kind;
    e.baseUrl = updated.baseUrl == preset.baseUrl ? null : updated.baseUrl;
    // An explicitly chosen default is kept even when it equals the preset's:
    // `default_model` in the file is what lets session_settings switch to it.
    const keepModel = updated.defaultModelSet && updated.defaultModel.length > 0;
    e.defaultModel = !keepModel && updated.defaultModel == preset.defaultModel ? null : updated.defaultModel;
    e.defaultModelSet = e.defaultModel.length > 0;
    e.apiKey = updated.apiKey;
    e.apiKeyCommand = updated.apiKeyCommand;
    e.apiKeyEnv = updated.apiKeyEnv == preset.apiKeyEnv ? null : updated.apiKeyEnv;
    e.apiKeyEnvSet = e.apiKeyEnv.length > 0;
    if (preset.apiKeyEnv.length && !updated.apiKeyEnv.length) { e.apiKeyEnv = ""; e.apiKeyEnvSet = true; }
    return e;
}

unittest
{
    ProviderConfig preset, existing, updated;
    preset.defaultModel = "gpt-4.1";
    updated.defaultModel = "gpt-4.1";
    assert(diffFrom(preset, existing, updated).defaultModel is null);
    updated.defaultModelSet = true;
    const e = diffFrom(preset, existing, updated);
    assert(e.defaultModel == "gpt-4.1" && e.defaultModelSet);
}

string kindName(ProviderKind k) pure
{
    final switch (k)
    {
        case ProviderKind.openai: return "openai";
        case ProviderKind.anthropic: return "anthropic";
        case ProviderKind.githubCopilot: return "github-copilot";
        case ProviderKind.mock: return "mock";
    }
}

private string temperatureLiteral(double t) pure { return isNaN(t) ? tomlString("default") : tomlFloat(t); }

private string thinkingLiteral(const Nullable!Thinking t) pure
{
    return t.isNull ? null : tomlString(t.get.toString);
}

/// The config text with `changes` applied (settings.rs `save`, minus the
/// write). `user` holds each changed provider's own entry.
string applyChanges(string doc, const ref Config c, const ref Changes ch, const ProviderConfig[string] user) pure
{
    import std.string : indexOf;
    import nano.ui : vname = name;
    import nano.result : orThrow;
    // The edge for toml_edit: a key a line edit can't follow fails the save.
    string tomlSet(string doc, const string[] path, string key, string value)
    {
        return nano.toml_edit.tomlSet(doc, path, key, value).orThrow!(e => new Exception(e));
    }
    if (ch.model) doc = tomlSet(doc, [], "model", tomlString(c.model));
    if (ch.temperature) doc = tomlSet(doc, [], "temperature", temperatureLiteral(c.temperature));
    foreach (name; ch.providerTemperatures.byKey)
    {
        auto p = name in c.providers;
        doc = tomlSet(doc, ["providers", name], "temperature",
            p is null || p.temperature.isNull ? null : temperatureLiteral(p.temperature.get));
    }
    foreach (pair; ch.modelTemperatures.byKey)
    {
        auto z = pair.indexOf('\0');
        string name = pair[0 .. z], model = pair[z + 1 .. $];
        const(ModelSettings)* m;
        if (auto p = name in c.providers) m = model in p.models;
        doc = tomlSet(doc, ["providers", name, "models", model], "temperature",
            m is null || m.temperature.isNull ? null : temperatureLiteral(m.temperature.get));
    }
    if (ch.thinking) doc = tomlSet(doc, [], "thinking", tomlString(c.thinking.toString));
    foreach (name; ch.providerThinking.byKey)
    {
        auto p = name in c.providers;
        doc = tomlSet(doc, ["providers", name], "thinking", p is null ? null : thinkingLiteral(p.thinking));
    }
    foreach (pair; ch.modelThinking.byKey)
    {
        auto z = pair.indexOf('\0');
        string name = pair[0 .. z], model = pair[z + 1 .. $];
        const(ModelSettings)* m;
        if (auto p = name in c.providers) m = model in p.models;
        doc = tomlSet(doc, ["providers", name, "models", model], "thinking", m is null ? null : thinkingLiteral(m.thinking));
    }
    if (ch.maxTokens) doc = tomlSet(doc, [], "max_tokens", format("%s", c.maxTokens));
    if (ch.maxIterations) doc = tomlSet(doc, [], "max_iterations", format("%s", c.maxIterations));
    if (ch.systemPrompt) doc = tomlSet(doc, [], "system_prompt", tomlString(c.systemPrompt));
    if (ch.verbosity) doc = tomlSet(doc, [], "verbosity", tomlString(c.verbosity.vname));
    if (ch.outputStyle) doc = tomlSet(doc, [], "output_style", tomlString(c.outputStyle));
    if (ch.subagents) doc = tomlSet(doc, [], "subagents", c.subagents ? "true" : "false");
    if (ch.subagentModel) doc = tomlSet(doc, [], "subagent_model", c.subagentModel.length ? tomlString(c.subagentModel) : null);
    if (ch.subagentLimits)
    {
        doc = tomlSet(doc, [], "subagent_max_concurrency", format("%s", c.subagentMaxConcurrency));
        doc = tomlSet(doc, [], "subagent_timeout_secs", format("%s", c.subagentTimeoutSecs));
        doc = tomlSet(doc, [], "subagent_max_turns", format("%s", c.subagentMaxTurns));
        doc = tomlSet(doc, [], "subagent_max_tokens", format("%s", c.subagentMaxTokens));
    }
    if (ch.subagentModels)
    {
        // replaceSubagentModels drops root keys itself; a tomlSet first
        // would choke on a dotted root definition before it ran.
        doc = replaceSubagentModels(doc, c.subagentModels);
    }
    if (ch.sessionMessages) doc = tomlSet(doc, [], "session_messages", c.sessionMessages ? "true" : "false");
    if (ch.sessionMessagesConfirm)
        doc = tomlSet(doc, [], "session_messages_confirm", c.sessionMessagesConfirm ? "true" : "false");
    if (ch.webFetchPermission)
    {
        import std.conv : to;
        // The enum's member names are the config values.
        doc = tomlSet(doc, ["web"], "fetch_permission", tomlString(c.web.fetchPermission.to!string));
    }
    // The retired `renderer` key (Rust #133) is dropped on any save.
    doc = tomlSet(doc, [], "renderer", null);
    if (ch.compaction)
    {
        doc = tomlSet(doc, [], "auto_compact", c.autoCompact ? "true" : "false");
        doc = tomlSet(doc, [], "auto_compact_threshold", tomlFloat(c.autoCompactThreshold));
        doc = tomlSet(doc, [], "compaction_mode", tomlString(c.compactionMode));
        doc = tomlSet(doc, [], "context_window", c.contextWindow > 0 ? format("%s", c.contextWindow) : null);
    }
    foreach (name; ch.providers.byKey)
    {
        auto p = name in user;
        if (p is null) continue;
        string s(string v) { return v.length ? tomlString(v) : null; }
        auto path = ["providers", name];
        doc = tomlSet(doc, path, "kind", p.hasKind ? tomlString(kindName(p.kind)) : null);
        doc = tomlSet(doc, path, "base_url", s(p.baseUrl));
        doc = tomlSet(doc, path, "default_model", s(p.defaultModel));
        doc = tomlSet(doc, path, "api_key", s(p.apiKey));
        doc = tomlSet(doc, path, "api_key_command", s(p.apiKeyCommand));
        doc = tomlSet(doc, path, "api_key_env", p.apiKeyEnvSet ? tomlString(p.apiKeyEnv) : null);
        if (doc.indexOf("[providers." ~ tomlKey(name) ~ "]") < 0 && doc.indexOf("[providers." ~ tomlString(name) ~ "]") < 0)
            doc ~= "\n[providers." ~ tomlKey(name) ~ "]\n"; // an entry with nothing but defaults still marks it as the user's
    }
    return doc;
}

/// `doc` with every `[[subagent_models]]` table replaced by `models`,
/// appended at the end. Child tables (`[subagent_models.x]`,
/// `[[subagent_models.y]]`) and root keys defining `subagent_models` go
/// too, so the result never defines it twice. Other keys, tables and
/// comments stay; comment and blank lines just before the table that
/// follows a removed one belong to that table and are kept.
string replaceSubagentModels(string doc, const imported!"nano.config".SubagentModel[] models) pure
{
    import std.algorithm : startsWith;
    import std.array : join;
    import std.string : splitLines, stripLeft, strip;
    import nano.toml_edit : arrayHeaderPath, headerPath, lineFirstKey, statementEnd, statementRows;
    auto lines = doc.splitLines;
    // Only statement rows can be headers: a `[x]` line inside a multi-line
    // string or array is part of a value.
    auto stmt = statementRows(lines);
    bool isHeader(size_t i) { return stmt[i] && lines[i].stripLeft.startsWith("["); }
    bool isOurs(size_t i)
    {
        if (!isHeader(i)) return false;
        auto p = arrayHeaderPath(lines[i]);
        if (p is null) p = headerPath(lines[i]);
        return p.length && p[0] == "subagent_models";
    }
    string[] kept;
    bool atRoot = true;
    for (size_t i = 0; i < lines.length;)
    {
        if (atRoot && stmt[i] && !isHeader(i) && lineFirstKey(lines[i]) == "subagent_models")
        {
            i = statementEnd(lines, i) + 1;
            continue;
        }
        if (!isOurs(i))
        {
            if (isHeader(i)) atRoot = false;
            kept ~= lines[i++];
            continue;
        }
        atRoot = false;
        auto end = i + 1;
        while (end < lines.length && (!isHeader(end) || isOurs(end))) end++;
        auto keepFrom = end;
        if (end < lines.length)
            while (keepFrom > i + 1 && stmt[keepFrom - 1]
                && (!lines[keepFrom - 1].strip.length || lines[keepFrom - 1].stripLeft.startsWith("#")))
                keepFrom--;
        kept ~= lines[keepFrom .. end];
        i = end;
    }
    while (kept.length && !kept[$ - 1].strip.length) kept = kept[0 .. $ - 1];
    foreach (ref m; models)
    {
        kept ~= ["", "[[subagent_models]]", "model = " ~ tomlString(m.model)];
        if (m.use.length) kept ~= "use = " ~ tomlString(m.use);
        if (m.timeoutSecs > 0) kept ~= format("timeout_secs = %s", m.timeoutSecs);
        if (m.maxTurns > 0) kept ~= format("max_turns = %s", m.maxTurns);
        if (m.maxTokens > 0) kept ~= format("max_tokens = %s", m.maxTokens);
    }
    return kept.length ? kept.join("\n") ~ "\n" : "";
}

/// Ok when `doc` parses as TOML, so `save` never
/// writes a config the next start can't read; the error says why.
Result!(bool, string) checkLoadable(string doc) pure
{
    import nano.toml : parseToml;
    alias R = Result!(bool, string);
    auto parsed = parseToml(doc);
    if (parsed.isErr) return R.err("the edited config would not parse; not saved: " ~ parsed.unwrapErr("checked isErr"));
    return R.ok(true);
}

/// Writes the changes into `path` atomically (0600 when a key is stored).
void save(const ref Config c, const ref Changes ch, const ProviderConfig[string] user, string path)
{
    import std.file : exists, readText, mkdirRecurse, rename, write;
    import std.path : dirName;
    import std.conv : octal;
    auto doc = path.exists ? readText(path) : "";
    doc = applyChanges(doc, c, ch, user);
    checkLoadable(doc).orThrow!(e => new Exception(e));
    bool secret;
    foreach (ref p; user) if (p.apiKey.length) secret = true;
    // The file may already hold inline keys of providers this save leaves
    // alone; keep it private so a rewrite never widens their permissions.
    foreach (ref p; c.providers) if (p.apiKey.length) secret = true;
    if (c.web.apiKey.length) secret = true; // an inline [web] api_key (Brave)
    if (path.dirName.length) mkdirRecurse(path.dirName);
    auto tmp = path ~ ".tmp";
    write(tmp, doc);
    version (Posix)
    {
        import nano.safeio : chmodPath;
        if (secret) chmodPath(tmp, octal!600);
    }
    rename(tmp, path);
}

// rust: settings.rs::editing_a_preset_stores_only_the_overrides
// rust: settings.rs::switching_a_preset_to_a_key_command_overrides_its_env_var
// rust: settings.rs::save_updates_only_changed_keys_and_keeps_comments
// rust: settings.rs::thinking_choices_offer_the_models_levels_for_every_scope
// rust: settings.rs::thinking_choices_default_lands_on_the_existing_level
// rust: settings.rs::provider_rows_list_recents_first_and_highlight_the_previous_model
// rust: settings.rs::recent_models_keep_four_with_a_configured_provider
// rust: settings.rs::turn_cap_label_marks_zero_as_unbounded
// rust: settings.rs::recent_models_skip_hidden_providers_without_consuming_slots
unittest
{
    import std.algorithm : canFind;
    import nano.config : MaxTokensSource;
    alias S = MaxTokensSetting;
    assert(turnCapLabel(0) == "unbounded" && maxTokensLabel(0, S(), 32_000, false) == "auto (32000)");
    // config: the global value is in use
    assert(maxTokensLabel(4000, S(4000, MaxTokensSource.config), 4000, false) == "4000");
    // model / provider overrides name their key
    assert(maxTokensLabel(4000, S(20_000, MaxTokensSource.model), 20_000, false)
        == "4000 (in use: 20000, from the model max_tokens)");
    assert(maxTokensLabel(4000, S(8000, MaxTokensSource.provider), 8000, false)
        == "4000 (in use: 8000, from the provider max_tokens)");
    assert(maxTokensLabel(0, S(8000, MaxTokensSource.provider), 8000, false)
        == "auto (in use: 8000, from the provider max_tokens)");
    // learned cap only, with a global value: not blamed on a model/provider key
    assert(maxTokensLabel(4000, S(4000, MaxTokensSource.config), 2000, true)
        == "4000 (capped at 2000 after a provider error)");
    // learned cap below a model override
    assert(maxTokensLabel(4000, S(20_000, MaxTokensSource.model), 3000, true)
        == "4000 (capped at 3000 after a provider error)");
    assert(maxTokensLabel(0, S(), 2000, true) == "auto (capped at 2000 after a provider error)");
    ProviderConfig a, b;
    ProviderConfig[string] all = ["a": a, "b": b];
    assert(recentModels(["a/x", "gone/y", "b/z", "a/1", "a/2", "a/3"], all) == ["a/x", "b/z", "a/1", "a/2"]);
    ProviderConfig work;
    work.hidden = true;
    ProviderConfig[string] withHidden = ["a": a, "b": b, "work": work];
    assert(recentModels(["work/llama3", "a/claude", "bare-model", "b/gpt-5", "b/o3"], withHidden)
        == ["a/claude", "bare-model", "b/gpt-5", "b/o3"]);
    size_t initial;
    auto rows = providerRows(["a/x", "b/z"], "a/x", "b", all, initial, "/nonexistent");
    assert(rows[0].label == "↺ a/x  (current)" && initial == 1);
    assert(rows[$ - 1].kind == ProviderRow.Kind.cancel && rows.length == 5);
    rows = providerRows([], "a/x", "b", all, initial, "/nonexistent");
    assert(initial == 1 && rows[1].value == "b");

    // A disabled provider is not offered; the preselection counts shown rows.
    // rust: settings.rs::provider_rows_skip_disabled_providers_and_configured_models_show_names
    ProviderConfig off;
    off.disabled = true;
    ProviderConfig[string] some = ["a": a, "b": b, "off": off];
    rows = providerRows([], "b/x", "b", some, initial, "/nonexistent");
    assert(rows.length == 3 && rows[1].value == "b" && initial == 1);
    {
        import nano.ui : providersListing;
        auto listing = providersListing(some, "a", "/nonexistent");
        assert(listing.canFind("\n  b ") && !listing.canFind("off"), listing);
    }
    {
        import nano.settings_dialog : modelLabel;
        assert(modelLabel("amazon/nova-lite-v1", "Nova Lite 1.0") == "Nova Lite 1.0  (amazon/nova-lite-v1)");
        assert(modelLabel("m", " ") == "m");
        assert(!modelLabel("m", "A\x1b[2Jb").canFind('\x1b'), "escape dropped");
    }

    auto ch = thinkingChoices(1, ["low", "high"], Nullable!Thinking(Thinking.parse("medium").unwrap("a valid level")), initial);
    assert(ch.length == 5 && ch[0][1].canFind("unset") && ch[4][1] == "medium" && initial == 4);
    ch = thinkingChoices(2, ["low"], Nullable!Thinking.init, initial);
    assert(ch.length == 2 && initial == 0);
    // A level the endpoint reports but that doesn't parse is left out.
    ch = thinkingChoices(2, ["low", "very high"], typeof(ch[0][0]).init, initial);
    assert(ch.length == 2 && !ch.canFind!(c => c[1] == "very high"));

    Config c;
    c.model = "x/y";
    c.temperature = double.nan;
    c.maxTokens = 2048;
    Changes changes;
    changes.model = changes.temperature = changes.maxTokens = true;
    ProviderConfig w;
    w.hasKind = true;
    w.kind = ProviderKind.openai;
    w.baseUrl = "http://h/v1";
    w.apiKeyEnv = "W_KEY";
    w.apiKeyEnvSet = true;
    changes.providers["work"] = true;
    auto doc = applyChanges("# mine\nmodel = \"a/b\"\n", c, changes, ["work": w]);
    assert(doc == "# mine\nmodel = \"x/y\"\ntemperature = \"default\"\nmax_tokens = 2048\n\n[providers.work]\n"
        ~ "kind = \"openai\"\nbase_url = \"http://h/v1\"\napi_key_env = \"W_KEY\"\n", doc);
    assert(changes.any && !Changes.init.any);
    // Saving drops the retired `renderer` key.
    Changes none_;
    assert(applyChanges("renderer = \"legacy\"\nmodel = \"a/b\"\n", c, none_, null) == "model = \"a/b\"\n");

    ProviderConfig preset;
    preset.hasKind = true;
    preset.kind = ProviderKind.openai;
    preset.apiKeyEnv = "P_KEY";
    ProviderConfig upd = preset;
    upd.apiKeyEnv = null;
    upd.apiKeyCommand = "pass x";
    ProviderConfig none;
    auto d = diffFrom(preset, none, upd);
    assert(!d.hasKind && d.apiKeyEnv == "" && d.apiKeyEnvSet && d.apiKeyCommand == "pass x");
}

// rust: settings.rs::save_writes_thinking_levels_in_place
// rust: settings.rs::save_keeps_temperature_comments_when_the_provider_is_also_edited
unittest
{
    import std.math : isNaN;
    import nano.thinking : Thinking;
    auto doc = "temperature = 0.2 # global tune\n\n[providers.groq] # fast\nmax_retries = 2\n"
        ~ "temperature = 0.1 # tuned for this provider\nthinking = \"high\" # tuned\n\n"
        ~ "[providers.kimi]\nmodels = { k3 = { temperature = 0.7, thinking = \"low\" } }\n";
    Config c;
    c.temperature = double.nan;
    ProviderConfig groq, kimi;
    groq.temperature = 0.4;
    groq.thinking = Thinking.off;
    kimi.models["k3"] = ModelSettings.init;
    c.providers = ["groq": groq, "kimi": kimi];
    c.providers["anthropic"] = ProviderConfig.init;
    c.providers["anthropic"].models["claude"] = ModelSettings.init;
    c.providers["anthropic"].models["claude"].temperature = 0.3;
    c.providers["anthropic"].models["claude"].thinking = Thinking.parse("xhigh").unwrap("a valid level");
    Changes ch;
    ch.temperature = true;
    ch.providerTemperatures["groq"] = true;
    ch.providerThinking["groq"] = true;
    ch.modelTemperatures[pairKey("anthropic", "claude")] = true;
    ch.modelThinking[pairKey("anthropic", "claude")] = true;
    auto out_ = applyChanges(doc, c, ch, null);
    import std.algorithm : canFind;
    assert(out_.canFind("temperature = \"default\" # global tune\n"), out_);
    assert(out_.canFind("[providers.groq] # fast\nmax_retries = 2\ntemperature = 0.4 # tuned for this provider\nthinking = \"off\" # tuned\n"), out_);
    // Not changed, so the inline table is left as written.
    assert(out_.canFind("models = { k3 = { temperature = 0.7, thinking = \"low\" } }"), out_);
    assert(out_.canFind("temperature = 0.3") && out_.canFind("thinking = \"xhigh\""), out_);
}

// rust: settings.rs::save_writes_provider_and_model_temperatures_in_place
unittest
{
    import std.algorithm : canFind;
    import std.math : isNaN;
    import nano.toml : parseToml;
    import nano.result : unwrap;
    auto doc = "temperature = 0.2 # global tune\n\n[providers.groq] # fast\nmax_retries = 2\n"
        ~ "temperature = 0.1 # tuned for this provider\n\n[providers.kimi]\nmodels = { \"k3\" = { temperature = 0.5 } }\n";
    Config c;
    c.temperature = double.nan;
    ProviderConfig groq, kimi;
    groq.temperature = 0.4;
    kimi.models["k3"] = ModelSettings.init; // temperature unset
    c.providers = ["groq": groq, "kimi": kimi];
    c.providers["anthropic"] = ProviderConfig.init;
    c.providers["anthropic"].models["claude"] = ModelSettings.init;
    c.providers["anthropic"].models["claude"].temperature = 0.3;
    Changes ch;
    ch.temperature = true;
    ch.providerTemperatures["groq"] = true;
    ch.modelTemperatures[pairKey("anthropic", "claude")] = true;
    ch.modelTemperatures[pairKey("kimi", "k3")] = true;
    auto text = applyChanges(doc, c, ch, null);
    assert(text.canFind("temperature = \"default\" # global tune"), text);
    assert(text.canFind("[providers.groq] # fast\nmax_retries = 2\ntemperature = 0.4 # tuned for this provider"), text);
    assert(text.canFind("[providers.anthropic.models.claude]\ntemperature = 0.3"), text);
    assert(!text.canFind("[providers]\n") && !text.canFind("[providers.anthropic]\n"), text);
    assert(!text.canFind("0.5"), "unsetting inside an inline table removes the key: " ~ text);
    parseToml(text).unwrap("valid TOML"); // still valid TOML
}

// rust: settings.rs::save_creates_a_missing_file
unittest
{
    import std.file : tempDir, rmdirRecurse, readText, exists;
    import std.path : buildPath;
    auto dir = buildPath(tempDir, "nano-settings-save-test");
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    auto path = buildPath(dir, "nested/config.toml");
    Config c;
    c.model = "ollama/qwen3";
    Changes ch;
    ch.model = true;
    save(c, ch, null, path);
    assert(readText(path) == "model = \"ollama/qwen3\"\n");
}

unittest
{
    // A save that touches no provider still keeps a file holding inline
    // keys private (e.g. `/subagents off --save`).
    import std.file : tempDir, remove, exists, getAttributes;
    import std.path : buildPath;
    import std.conv : octal;
    auto path = buildPath(tempDir, "nano-settings-secret-test.toml");
    scope (exit) if (path.exists) remove(path);
    Config c;
    ProviderConfig p;
    p.apiKey = "k";
    c.providers["box"] = p;
    c.subagents = false;
    Changes ch;
    ch.subagents = true;
    save(c, ch, null, path);
    version (Posix) assert((getAttributes(path) & octal!7777) == octal!600);
}

unittest
{
    // [[subagent_models]] rewrite: spaced headers, a following table keeps its
    // comment, an empty list removes every table, and the result parses back.
    import std.algorithm : canFind;
    import nano.config : SubagentModel;
    import nano.toml : parseToml;
    enum doc = "model = \"m\"\n\n[[subagent_models]]\nmodel = \"a/x\"\n\n[[ subagent_models ]]\nmodel = \"b/y\"\n\n"
        ~ "# the providers\n[providers.p]\nkind = \"mock\"\n";
    auto out1 = replaceSubagentModels(doc, [SubagentModel("c/z", "big", 0, 7, 0)]);
    assert(!out1.canFind("a/x") && !out1.canFind("b/y"), out1);
    assert(out1.canFind("# the providers\n[providers.p]") && out1.canFind("model = \"m\""), out1);
    assert(out1.canFind("[[subagent_models]]\nmodel = \"c/z\"\nuse = \"big\"\nmax_turns = 7\n"), out1);
    auto parsed = parseToml(out1).unwrap("valid TOML");
    string[] w;
    auto ms = imported!"nano.config".parseSubagentModels(parsed["subagent_models"], w);
    assert(ms == [SubagentModel("c/z", "big", 0, 7, 0)] && !w.length);
    auto out2 = replaceSubagentModels(doc, null);
    assert(!out2.canFind("subagent_models") && out2.canFind("# the providers"), out2);
}

unittest
{
    // applyChanges: a cleared subagent_model is removed; limits are written.
    import std.algorithm : canFind;
    Config c;
    c.subagentMaxConcurrency = 2;
    Changes ch;
    ch.subagentModel = ch.subagentLimits = true;
    auto out_ = applyChanges("subagent_model = \"a/x\"\n", c, ch, null);
    assert(!out_.canFind("subagent_model =") && out_.canFind("subagent_max_concurrency = 2"), out_);
    c.subagentModel = "b/y";
    assert(applyChanges("", c, ch, null).canFind(`subagent_model = "b/y"`));
}

// Saving candidate edits keeps a multi-line prompt's key-looking text, and a
// commented multi-line array doesn't hide the candidate tables after it.
unittest
{
    import std.algorithm : canFind, count;
    import nano.config : SubagentModel;
    auto doc = "system_prompt = \"\"\"\nsubagent_models = [{ model = \"x\" }]\n\"\"\"\n"
        ~ "files = [ # [\n  \"a\",\n]\n\n[[subagent_models]]\nmodel = \"old\"\n";
    Config c;
    c.subagentModels = [SubagentModel("new/m", "", 0, 0, 0)];
    Changes ch;
    ch.subagentModels = true;
    auto text = applyChanges(doc, c, ch, null);
    assert(text.canFind("\"\"\"\nsubagent_models = [{ model = \"x\" }]\n\"\"\""), text);
    assert(!text.canFind("\"old\""), text);
    assert(text.count("[[subagent_models]]") == 1, text);
}

unittest
{
    // Child tables of [[subagent_models]] and root dotted keys are removed
    // with it, so the rewrite never defines `subagent_models` twice.
    import std.algorithm : canFind;
    import nano.config : SubagentModel, parseSubagentModels;
    import nano.toml : parseToml;
    enum withLimits = "# top\nmodel = \"m\"\n\n[[subagent_models]]\nmodel = \"a/x\"\n[subagent_models.limits]\nn = 1\n\n"
        ~ "# the providers\n[providers.p]\nkind = \"mock\"\n";
    enum withExtra = "model = \"m\"\n[[subagent_models]]\nmodel = \"a/x\"\n[[subagent_models.extra]]\nk = 1\n"
        ~ "[[subagent_models]]\nmodel = \"b/y\"\n[other]\nz = 2\n";
    enum dotted = "subagent_models.x = \"\"\"\n[fake]\n\"\"\"\nmodel = \"m\"\n[other]\nz = 2\n";
    foreach (doc; [withLimits, withExtra, dotted])
    {
        foreach (models; [[SubagentModel("c/z", "big", 0, 7, 0)], cast(SubagentModel[]) null])
        {
            auto out_ = replaceSubagentModels(doc, models);
            assert(checkLoadable(out_).isOk, out_);
            auto parsed = parseToml(out_).unwrap("checked");
            assert(!out_.canFind("a/x") && !out_.canFind("limits") && !out_.canFind("extra")
                && !out_.canFind("[fake]"), out_);
            assert(out_.canFind("model = \"m\""), out_);
            if (doc != dotted) assert(out_.canFind("[providers.p]") || out_.canFind("[other]\nz = 2"), out_);
            if (doc == withLimits) assert(out_.canFind("# top") && out_.canFind("# the providers\n[providers.p]"), out_);
            string[] w;
            auto v = "subagent_models" in parsed;
            if (models.length)
            {
                auto got = parseSubagentModels(*v, w);
                assert(got.length == 1 && got[0].model == "c/z" && !w.length, out_);
            }
            else assert(v is null, out_);
        }
    }
}

unittest
{
    // applyChanges (not just the helper) rewrites a root dotted definition.
    import nano.config : SubagentModel;
    Config c;
    c.subagentModels = [SubagentModel("c/z", "", 0, 0, 0)];
    Changes ch;
    ch.subagentModels = true;
    ProviderConfig[string] user;
    auto out_ = applyChanges("subagent_models.x = 1\nmodel = \"m\"\n", c, ch, user);
    assert(checkLoadable(out_).isOk, out_);
    import std.algorithm : canFind;
    assert(!out_.canFind("subagent_models.x") && out_.canFind("c/z"), out_);
}

unittest
{
    // save refuses to write a document that would not load.
    import std.file : tempDir, remove, exists, write, readText;
    import std.path : buildPath;
    assert(checkLoadable("a = \n").isErr);
    auto path = buildPath(tempDir, "nano-settings-unloadable-test.toml");
    scope (exit) if (path.exists) remove(path);
    enum bad = "model = \"m\"\n[x]\nk = 1\n[x]\nk = 2\n";
    write(path, bad);
    Config c;
    Changes ch;
    ch.subagents = true;
    import std.exception : assertThrown;
    assertThrown(save(c, ch, null, path));
    assert(readText(path) == bad && !exists(path ~ ".tmp"));
}
