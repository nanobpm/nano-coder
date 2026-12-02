/// `nano-coder --decide`: structured decisions from a model, with no agent
/// loop. An orchestrator (a Nano Workforce decision step, a BPMN gateway)
/// hands over a state and named questions as JSON and gets back one answer
/// per question, as JSON it can route on.
///
/// The questions follow the Microsoft-Decision protocol
/// (https://learn.microsoft.com/en-us/azure/foundry/foundry-models/how-to/use-foundry-models-microsoft-decision):
/// a `choice` question picks one of its options, a `noul` question gives the
/// probability that the answer is yes. Microsoft-Decision models answer them
/// natively (`systemoneBody`/`parseSystemone`); any chat model answers them
/// through a JSON prompt (`systemPrompt`/`userPrompt`/`parseReply`).
///
/// This module is the pure core: it validates input, builds requests and
/// validates replies. The caller makes the requests.
module nano.decide;

@safe:
pure:

import std.json;
import std.string : strip, toLower;
import std.format : format;
import std.algorithm : canFind, map, sort;
import std.array : array, join;
import std.math : isNaN;
import nano.safeio : jsonText, jsonPretty;
import nano.memory : tryParseJson;
import nano.result : Result, unwrap, unwrapErr;

/// Largest accepted input document, in bytes: a decision carries a summary
/// of the situation, not whole files.
enum size_t maxInputBytes = 1 << 20;
/// Most questions in one request, and most options in one question.
enum size_t maxQuestions = 32, maxOptions = 32;
/// Chat-model requests made before giving up: the first, plus one retry that
/// tells the model what was wrong with its reply.
enum size_t maxAttempts = 2;
/// The question name the single-question shorthand gets.
enum shorthandName = "decision";

/// A question's kind, named as in the Microsoft-Decision protocol.
enum QuestionType
{
    /// Pick exactly one option.
    choice,
    /// Yes or no: answered with the probability of yes.
    noul,
}

/// One named question.
struct Question
{
    string name;
    QuestionType type;
    /// What to decide.
    string instructions;
    /// `choice` only: the options, in the caller's spelling.
    string[] options;
    /// `choice` only: each option's description (empty when none was given).
    string[] descriptions;
}

/// What the caller asks.
struct DecisionInput
{
    /// The shared facts every question is decided on (JSON null when none).
    JSONValue state;
    Question[] questions;
}

/// One validated answer.
struct Answer
{
    string name;
    QuestionType type;
    /// `choice`: one of the question's options, as the caller spelled it.
    string choice;
    /// `choice`: the probability of `choice`; NaN when unknown.
    double confidence = double.nan;
    /// `choice`: the probability of every option (native models only), else JSON null.
    JSONValue probabilities;
    /// `noul`: the probability of yes.
    double yes = double.nan;
    /// Why (chat models only).
    string rationale;
}

private string text(const JSONValue v)
{
    return v.type == JSONType.string ? v.str.strip : jsonPretty(v);
}

/// `j[key]` when `j` is an object holding a non-null `key`, else null.
private const(JSONValue)* field(const JSONValue j, string key)
{
    if (j.type != JSONType.object) return null;
    auto v = key in j.objectNoRef;
    return v is null || v.type == JSONType.null_ ? null : v;
}

/// The options of a `choice` question: an array of names, or an object of
/// name → description.
private Result!(Question, string) withOptions(Question q, const JSONValue v)
{
    alias R = Result!(Question, string);
    auto where = format("question %s: ", JSONValue(q.name).jsonText);
    void add(string name, string desc)
    {
        q.options ~= name;
        q.descriptions ~= desc;
    }
    if (v.type == JSONType.array)
    {
        foreach (o; v.arrayNoRef)
        {
            if (o.type != JSONType.string || !o.str.strip.length) return R.err(where ~ "every option must be a non-empty string");
            if (q.options.map!toLower.canFind(o.str.strip.toLower)) return R.err(where ~ "duplicate option " ~ o.jsonText);
            add(o.str.strip, null);
        }
    }
    else if (v.type == JSONType.object)
    {
        auto keys = v.objectNoRef.keys.dup;
        keys.sort();
        foreach (k; keys)
        {
            if (!k.strip.length) return R.err(where ~ "an option name is empty");
            if (q.options.map!toLower.canFind(k.strip.toLower)) return R.err(where ~ "duplicate option " ~ JSONValue(k).jsonText);
            add(k.strip, text(v.objectNoRef[k]));
        }
    }
    else return R.err(where ~ "options must be an array of names or an object of name → description");
    if (q.options.length < 2) return R.err(where ~ "a choice needs at least two options");
    if (q.options.length > maxOptions) return R.err(format("%sit has %s options; the limit is %s", where, q.options.length, maxOptions));
    return R.ok(q);
}

private Result!(Question, string) parseQuestion(string name, const JSONValue v)
{
    alias R = Result!(Question, string);
    auto where = format("question %s: ", JSONValue(name).jsonText);
    if (v.type != JSONType.object) return R.err(where ~ "must be an object");
    Question q;
    q.name = name;
    auto t = field(v, "type");
    if (t is null || t.type != JSONType.string || !["choice", "noul"].canFind(t.str))
        return R.err(where ~ "`type` must be \"choice\" or \"noul\"");
    q.type = t.str == "choice" ? QuestionType.choice : QuestionType.noul;
    auto ins = field(v, "instructions");
    if (ins is null || ins.type != JSONType.string || !ins.str.strip.length)
        return R.err(where ~ "`instructions` must be a non-empty string");
    q.instructions = ins.str.strip;
    if (q.type == QuestionType.noul)
    {
        if (field(v, "criteria") !is null) return R.err(where ~ "a noul question takes no `criteria`");
        return R.ok(q);
    }
    auto c = field(v, "criteria");
    if (c is null) return R.err(where ~ "a choice question needs `criteria` (its options)");
    return withOptions(q, *c);
}

/// Validate the caller's JSON document; the error says what to fix.
///
/// Full form: `{"state": …, "questions": {name: {"type": "choice",
/// "instructions": …, "criteria": [options] or {option: description}} or
/// {"type": "noul", "instructions": …}}}`. Shorthand for one choice:
/// `{"question": …, "options": …, "context": …, "criteria": …}`, answered as
/// the question `decision`. `context` is accepted for `state` in both forms.
Result!(DecisionInput, string) parseInput(string input)
{
    alias R = Result!(DecisionInput, string);
    if (input.length > maxInputBytes)
        return R.err(format("input is %s bytes; the limit is %s", input.length, maxInputBytes));
    JSONValue j;
    if (!tryParseJson(input, j) || j.type != JSONType.object) return R.err("input must be a JSON object");
    DecisionInput d;
    auto st = field(j, "state"), ctx = field(j, "context");
    if (st !is null && ctx !is null) return R.err("give `state` or `context`, not both");
    d.state = st !is null ? *st : ctx !is null ? *ctx : JSONValue(null);
    auto qs = field(j, "questions"), q1 = field(j, "question");
    if ((qs is null) == (q1 is null)) return R.err("give `questions` (an object of named questions) or a single `question`");
    if (q1 !is null)
    {
        if (q1.type != JSONType.string || !q1.str.strip.length) return R.err("`question` must be a non-empty string");
        Question q;
        q.name = shorthandName;
        q.instructions = q1.str.strip;
        if (auto cr = field(j, "criteria")) q.instructions ~= "\n\nCriteria:\n" ~ text(*cr);
        auto opts = field(j, "options");
        if (opts is null) return R.err("`options` must be an array of names or an object of name → description");
        auto withOpts = withOptions(q, *opts);
        if (withOpts.isErr) return R.err(withOpts.unwrapErr("isErr"));
        d.questions = [withOpts.unwrap("checked")];
        return R.ok(d);
    }
    if (field(j, "options") !is null || field(j, "criteria") !is null)
        return R.err("`options` and `criteria` belong inside each question when `questions` is given");
    if (qs.type != JSONType.object || !qs.objectNoRef.length) return R.err("`questions` must be a non-empty object of named questions");
    if (qs.objectNoRef.length > maxQuestions)
        return R.err(format("%s questions; the limit is %s", qs.objectNoRef.length, maxQuestions));
    auto names = qs.objectNoRef.keys.dup;
    names.sort();
    foreach (name; names)
    {
        if (!name.strip.length) return R.err("a question name is empty");
        auto q = parseQuestion(name, qs.objectNoRef[name]);
        if (q.isErr) return R.err(q.unwrapErr("isErr"));
        d.questions ~= q.unwrap("checked");
    }
    return R.ok(d);
}

/// A probability from a JSON number in [0, 1]; NaN otherwise.
private double probability(const JSONValue v)
{
    double p = v.type == JSONType.float_ ? v.floating
        : v.type == JSONType.integer ? v.integer
        : v.type == JSONType.uinteger ? v.uinteger : double.nan;
    return p >= 0 && p <= 1 ? p : double.nan;
}

// ---- Microsoft-Decision models (native) ----

/// The `/v1/systemone` request for `d`.
JSONValue systemoneBody(const DecisionInput d, string model)
{
    JSONValue questions = JSONValue(string[string].init);
    foreach (q; d.questions)
    {
        JSONValue jq = ["instructions": q.instructions];
        final switch (q.type)
        {
            case QuestionType.noul: jq["type"] = "noul"; break;
            case QuestionType.choice:
                jq["type"] = "choice";
                JSONValue crit = JSONValue(string[string].init);
                // The protocol wants a description per option; the name stands in.
                foreach (i, o; q.options) crit[o] = q.descriptions[i].length ? q.descriptions[i] : o;
                jq["criteria"] = crit;
                break;
        }
        questions[q.name] = jq;
    }
    JSONValue j = ["model": model];
    j["state"] = d.state.type == JSONType.null_ ? JSONValue("") : d.state;
    j["questions"] = questions;
    return j;
}

/// Validate a `/v1/systemone` response against `d`.
Result!(Answer[], string) parseSystemone(string response, const DecisionInput d)
{
    alias R = Result!(Answer[], string);
    JSONValue j;
    if (!tryParseJson(response, j) || j.type != JSONType.object) return R.err("the response is not a JSON object");
    auto answers = field(j, "answers");
    if (answers is null || answers.type != JSONType.object) return R.err("the response has no `answers` object");
    Answer[] out_;
    foreach (q; d.questions)
    {
        auto name = JSONValue(q.name).jsonText;
        auto a = field(*answers, q.name);
        if (a is null || a.type != JSONType.object) return R.err("no answer for question " ~ name);
        Answer r;
        r.name = q.name;
        r.type = q.type;
        final switch (q.type)
        {
            case QuestionType.noul:
                auto y = field(*a, "noul");
                r.yes = y is null ? double.nan : probability(*y);
                if (r.yes.isNaN) return R.err("question " ~ name ~ ": no probability in the answer");
                break;
            case QuestionType.choice:
                auto c = field(*a, "choice");
                if (c is null || c.type != JSONType.string || !q.options.canFind(c.str))
                    return R.err("question " ~ name ~ ": the answer is not one of its options");
                r.choice = c.str;
                if (auto p = field(*a, "probabilities"))
                    if (p.type == JSONType.object)
                    {
                        r.probabilities = *p;
                        if (auto own = field(*p, c.str)) r.confidence = probability(*own);
                    }
                if (r.confidence.isNaN)
                    if (auto cf = field(*a, "confidence")) r.confidence = probability(*cf);
                break;
        }
        out_ ~= r;
    }
    return R.ok(out_);
}

// ---- Chat models (through a JSON prompt) ----

/// The system prompt for chat models: answer with one JSON object.
enum systemPrompt = "You answer decision questions for an automated workflow. Weigh the state and each "
    ~ "question's instructions. Reply with a single JSON object and nothing else, with one entry per question "
    ~ `under "answers": for a "choice" question {"choice": "<one option, spelled exactly as given>", `
    ~ `"confidence": <probability from 0 to 1>, "rationale": "<one sentence>"}; for a "noul" (yes/no) question `
    ~ `{"yes": <probability from 0 to 1 that the answer is yes>, "rationale": "<one sentence>"}.`;

/// The user message for `d`.
string userPrompt(const DecisionInput d)
{
    string s;
    if (d.state.type != JSONType.null_) s ~= "State:\n" ~ text(d.state) ~ "\n\n";
    s ~= "Questions:";
    foreach (q; d.questions)
    {
        s ~= format("\n\n%s (%s): %s", JSONValue(q.name).jsonText, q.type == QuestionType.choice ? "choice" : "noul",
            q.instructions);
        foreach (i, o; q.options)
            s ~= "\n- " ~ JSONValue(o).jsonText ~ (q.descriptions[i].length ? ": " ~ q.descriptions[i] : "");
    }
    return s;
}

/// The follow-up sent when a reply didn't validate.
string retryPrompt(string problem)
{
    return "Your reply was not usable: " ~ problem ~ ". Reply again with only the JSON object, "
        ~ "answering every question.";
}

/// Validate a chat model's reply against `d`. Tolerates prose or a code
/// fence around the object and any letter case in an option; the error is
/// for the retry.
Result!(Answer[], string) parseReply(string reply, const DecisionInput d)
{
    import std.string : indexOf, lastIndexOf;
    alias R = Result!(Answer[], string);
    auto a = reply.indexOf('{'), b = reply.lastIndexOf('}');
    JSONValue j;
    if (a < 0 || b <= a || !tryParseJson(reply[a .. b + 1], j) || j.type != JSONType.object)
        return R.err("it did not contain a JSON object");
    auto answers = field(j, "answers");
    if (answers is null || answers.type != JSONType.object) return R.err("it has no `answers` object");
    Answer[] out_;
    foreach (q; d.questions)
    {
        auto name = JSONValue(q.name).jsonText;
        auto v = field(*answers, q.name);
        if (v is null || v.type != JSONType.object) return R.err("question " ~ name ~ " has no answer object");
        Answer r;
        r.name = q.name;
        r.type = q.type;
        if (auto rv = field(*v, "rationale"))
            if (rv.type == JSONType.string) r.rationale = rv.str.strip;
        final switch (q.type)
        {
            case QuestionType.noul:
                auto y = field(*v, "yes");
                r.yes = y is null ? double.nan : probability(*y);
                if (r.yes.isNaN) return R.err("question " ~ name ~ " needs `yes`, a probability from 0 to 1");
                break;
            case QuestionType.choice:
                auto c = field(*v, "choice");
                if (c is null || c.type != JSONType.string) return R.err("question " ~ name ~ " needs `choice`");
                foreach (o; q.options)
                    if (o.toLower == c.str.strip.toLower) r.choice = o;
                if (!r.choice.length)
                    return R.err(format("question %s: %s is not one of %s", name, c.jsonText,
                        JSONValue(q.options.map!(o => JSONValue(o)).array).jsonText));
                if (auto cf = field(*v, "confidence")) r.confidence = probability(*cf);
                break;
        }
        out_ ~= r;
    }
    return R.ok(out_);
}

/// The document printed on success: `{"model", "attempts", "answers": {name:
/// {"type": "choice", "choice", "confidence"?, "probabilities"?, "rationale"?}
/// or {"type": "noul", "noul", "rationale"?}}}`.
JSONValue resultJson(const Answer[] answers, string model, size_t attempts)
{
    JSONValue all = JSONValue(string[string].init);
    foreach (a; answers)
    {
        JSONValue j;
        final switch (a.type)
        {
            case QuestionType.choice:
                j = ["type": "choice", "choice": a.choice];
                if (!a.confidence.isNaN) j["confidence"] = a.confidence;
                if (a.probabilities.type == JSONType.object) j["probabilities"] = a.probabilities;
                break;
            case QuestionType.noul:
                j = ["type": "noul"];
                j["noul"] = a.yes;
                break;
        }
        if (a.rationale.length) j["rationale"] = a.rationale;
        all[a.name] = j;
    }
    JSONValue r = ["model": model];
    long n = attempts; // a JSON integer, not uinteger: readers expect a plain number
    r["attempts"] = n;
    r["answers"] = all;
    return r;
}

unittest
{
    import nano.result : match;
    // Shorthand: one choice named `decision`, `context` as the state, criteria folded in.
    auto d = parseInput(`{"question": " Merge? ", "options": ["merge", "rework"], "context": {"tests": "failing"},
        "criteria": "Never merge with failing tests."}`).unwrap("valid input");
    assert(d.questions.length == 1 && d.questions[0].name == "decision" && d.questions[0].options == ["merge", "rework"]);
    assert(d.questions[0].instructions.canFind("Never merge"), d.questions[0].instructions);
    assert(d.state["tests"].str == "failing");
    auto p = userPrompt(d);
    assert(p.canFind("State:") && p.canFind(`- "merge"`) && p.canFind(`"decision" (choice)`), p);

    // Full form: named choice (options with descriptions) and noul questions.
    auto f = parseInput(`{"state": "charged twice", "questions": {
        "team": {"type": "choice", "instructions": "Which team?", "criteria": {"billing": "Charges", "account": "Sign-in"}},
        "urgent": {"type": "noul", "instructions": "Is it urgent?"}}}`).unwrap("valid input");
    assert(f.questions.length == 2 && f.questions[0].name == "team" && f.questions[1].type == QuestionType.noul);
    assert(f.questions[0].options == ["account", "billing"] && f.questions[0].descriptions == ["Sign-in", "Charges"]);
    auto body_ = systemoneBody(f, "microsoft-decision-1-1");
    assert(body_["questions"]["team"]["criteria"]["billing"].str == "Charges");
    assert(body_["questions"]["urgent"]["type"].str == "noul" && !("criteria" in body_["questions"]["urgent"]));
    assert(body_["state"].str == "charged twice");
    // An option without a description is described by its name.
    assert(systemoneBody(d, "m")["questions"]["decision"]["criteria"]["merge"].str == "merge");

    string err(string s) { return parseInput(s).match!(v => "", e => e); }
    assert(err(`[]`) == "input must be a JSON object");
    assert(err(`{"options": ["a", "b"]}`).canFind("questions"));
    assert(err(`{"question": "q", "options": ["a"]}`).canFind("at least two"));
    assert(err(`{"question": "q", "options": ["a", "A"]}`).canFind("duplicate"));
    assert(err(`{"question": "q", "options": "a"}`).canFind("array of names"));
    assert(err(`{"question": "q", "questions": {}}`).canFind("or a single"));
    assert(err(`{"state": 1, "context": 2, "question": "q", "options": ["a", "b"]}`).canFind("not both"));
    assert(err(`{"questions": {"x": {"type": "maybe", "instructions": "i"}}}`).canFind("`type`"));
    assert(err(`{"questions": {"x": {"type": "noul", "instructions": "i", "criteria": ["a", "b"]}}}`).canFind("no `criteria`"));
    assert(err(`{"questions": {"x": {"type": "choice", "instructions": "i"}}}`).canFind("needs `criteria`"));
    assert(err(`{"questions": {"x": {"type": "choice"}}}`).canFind("instructions"));
    assert(err(`{"questions": {}}`).canFind("non-empty"));
}

unittest
{
    import nano.result : match;
    auto d = parseInput(`{"questions": {"act": {"type": "choice", "instructions": "i", "criteria": ["Merge", "Rework"]},
        "pass": {"type": "noul", "instructions": "Tests pass?"}}}`).unwrap("valid");

    // Chat reply: prose and a code fence around it, option case ignored.
    auto r = parseReply("Sure:\n```json\n{\"answers\": {\"act\": {\"choice\": \"rework\", \"confidence\": 0.9, "
        ~ "\"rationale\": \"tests fail\"}, \"pass\": {\"yes\": 0, \"rationale\": \"2 fail\"}}}\n```", d).unwrap("valid reply");
    assert(r[0].choice == "Rework" && r[0].confidence == 0.9 && r[0].rationale == "tests fail" && r[1].yes == 0);
    auto j = resultJson(r, "p/m", 1);
    assert(j["answers"]["act"]["choice"].str == "Rework" && j["answers"]["pass"]["noul"].floating == 0);
    assert(j["attempts"].integer == 1 && !("probabilities" in j["answers"]["act"]));

    string err(string s) { return parseReply(s, d).match!(v => "", e => e); }
    assert(err("I think merge") == "it did not contain a JSON object");
    assert(err(`{"answers": {"act": {"choice": "ship"}, "pass": {"yes": 1}}}`).canFind("is not one of"));
    assert(err(`{"answers": {"act": {"choice": "Merge"}}}`).canFind(`"pass" has no answer`));
    assert(err(`{"answers": {"act": {"choice": "Merge"}, "pass": {"yes": 7}}}`).canFind("probability"));
    // An out-of-range confidence is dropped, not an error.
    auto noConf = parseReply(`{"answers": {"act": {"choice": "Merge", "confidence": 3}, "pass": {"yes": 1}}}`, d).unwrap("ok");
    assert(!("confidence" in resultJson(noConf, "p/m", 2)["answers"]["act"]));

    // Native response: confidence is the chosen option's probability.
    auto n = parseSystemone(`{"model": "microsoft-decision-1.1", "answers": {
        "act": {"type": "choice", "choice": "Rework", "confidence": 0.99, "probabilities": {"Merge": 0.01, "Rework": 0.98}},
        "pass": {"type": "noul", "noul": 0.0005}}}`, d).unwrap("valid response");
    assert(n[0].choice == "Rework" && n[0].confidence == 0.98 && n[1].yes == 0.0005);
    assert(resultJson(n, "p/m", 1)["answers"]["act"]["probabilities"]["Merge"].floating == 0.01);
    string nerr(string s) { return parseSystemone(s, d).match!(v => "", e => e); }
    assert(nerr(`{"answers": {"act": {"choice": "rework"}, "pass": {"noul": 1}}}`).canFind("not one of its options"));
    assert(nerr(`{"answers": {"act": {"choice": "Rework"}}}`).canFind(`no answer for question "pass"`));
    assert(nerr(`{"error": "x"}`).canFind("no `answers`"));
}
