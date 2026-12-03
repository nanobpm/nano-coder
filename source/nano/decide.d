/// `nano-coder --decide`: structured decisions from a model, with no agent
/// loop. An orchestrator (a Nano Workforce decision step, a BPMN gateway)
/// hands over a state and named questions as JSON and gets back one answer
/// per question, as JSON it can route on.
///
/// The questions follow the Microsoft-Decision protocol
/// (https://learn.microsoft.com/en-us/azure/foundry/foundry-models/how-to/use-foundry-models-microsoft-decision):
/// a `choice` question picks one of its options, a `noul` question gives the
/// probability that the answer is yes. Microsoft-Decision models answer them
/// natively (`systemoneBody`/`parseSystemone`). OpenAI's decision models
/// (`gpt-6-luna-decisions`) answer them natively too, through the Decisions
/// API (https://developers.openai.com/api/docs/guides/decisions,
/// `decisionsBody`/`parseDecisions`), where `noul` is called `predicate` and
/// a third type, `score`, rates the state against ordered levels. Any chat
/// model answers all three through a JSON prompt
/// (`systemPrompt`/`userPrompt`/`parseReply`).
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
import std.conv : to;
import nano.safeio : jsonText, jsonPretty;
import nano.memory : tryParseJson;
import nano.result : Result, unwrap, unwrapErr;

/// Largest accepted input document, in bytes: a decision carries a summary
/// of the situation, not whole files.
enum size_t maxInputBytes = 1 << 20;
/// Most questions in one request, and most options in one question.
enum size_t maxQuestions = 32, maxOptions = 32;
/// The number of levels a `score` question may have (the Decisions API's range).
enum size_t minLevels = 2, maxLevels = 10;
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
    /// Yes or no: answered with the probability of yes (`predicate` in the Decisions API).
    noul,
    /// Rate against ordered levels: answered with the probability-weighted level index.
    score,
}

/// One named question.
struct Question
{
    string name;
    QuestionType type;
    /// What to decide.
    string instructions;
    /// `choice`: the options, in the caller's spelling; `score`: the levels, lowest first.
    string[] options;
    /// Each option's or level's description (empty when none was given).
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
    /// `choice`: one of the question's options, as the caller spelled it;
    /// `score`: the label of the level nearest the score.
    string choice;
    /// `choice`: the probability of `choice`; `score`: the model's confidence; NaN when unknown.
    double confidence = double.nan;
    /// `choice`/`score`: the probability of every option or level (native models only), else JSON null.
    JSONValue probabilities;
    /// `noul`: the probability of yes.
    double yes = double.nan;
    /// `score`: the level index from 0 (lowest), possibly between levels.
    double score = double.nan;
    /// The model declined to answer this question (Decisions API only).
    bool refused;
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
    if (t is null || t.type != JSONType.string || !["choice", "noul", "predicate", "score"].canFind(t.str))
        return R.err(where ~ "`type` must be \"choice\", \"noul\" (or \"predicate\") or \"score\"");
    q.type = t.str == "choice" ? QuestionType.choice : t.str == "score" ? QuestionType.score : QuestionType.noul;
    auto ins = field(v, "instructions");
    if (ins is null || ins.type != JSONType.string || !ins.str.strip.length)
        return R.err(where ~ "`instructions` must be a non-empty string");
    q.instructions = ins.str.strip;
    if (q.type == QuestionType.noul)
    {
        if (field(v, "criteria") !is null) return R.err(where ~ "a noul question takes no `criteria`");
        return R.ok(q);
    }
    if (q.type == QuestionType.score)
    {
        if (field(v, "criteria") !is null) return R.err(where ~ "a score question takes `levels`, not `criteria`");
        auto lv = field(v, "levels");
        if (lv is null) return R.err(where ~ "a score question needs `levels`, lowest first");
        return withLevels(q, *lv);
    }
    if (field(v, "levels") !is null) return R.err(where ~ "only a score question takes `levels`");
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
/// The levels of a `score` question, lowest first: an array of labels or of
/// `{"label", "description"}` objects (an object of label → description
/// would lose the order).
private Result!(Question, string) withLevels(Question q, const JSONValue v)
{
    alias R = Result!(Question, string);
    auto where = format("question %s: ", JSONValue(q.name).jsonText);
    if (v.type != JSONType.array) return R.err(where ~ "`levels` must be an array, lowest first");
    foreach (l; v.arrayNoRef)
    {
        string label, desc;
        if (l.type == JSONType.string) label = l.str.strip;
        else if (auto lb = field(l, "label"))
        {
            if (lb.type == JSONType.string) label = lb.str.strip;
            if (auto ds = field(l, "description")) desc = text(*ds);
        }
        if (!label.length) return R.err(where ~ "every level must be a non-empty label or {\"label\", \"description\"}");
        if (q.options.map!toLower.canFind(label.toLower)) return R.err(where ~ "duplicate level " ~ JSONValue(label).jsonText);
        q.options ~= label;
        q.descriptions ~= desc;
    }
    if (q.options.length < minLevels || q.options.length > maxLevels)
        return R.err(format("%sa score needs %s to %s levels; it has %s", where, minLevels, maxLevels, q.options.length));
    return R.ok(q);
}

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

/// A JSON number as a double; NaN for anything else.
private double number(const JSONValue v)
{
    return v.type == JSONType.float_ ? v.floating
        : v.type == JSONType.integer ? v.integer
        : v.type == JSONType.uinteger ? v.uinteger : double.nan;
}

/// A probability from a JSON number in [0, 1]; NaN otherwise.
private double probability(const JSONValue v)
{
    auto p = number(v);
    return p >= 0 && p <= 1 ? p : double.nan;
}

// ---- Microsoft-Decision models (native) ----

/// Why Microsoft-Decision models can't answer `d`, or null when they can:
/// they have no `score` questions.
string systemoneUnsupported(const DecisionInput d)
{
    foreach (q; d.questions)
        if (q.type == QuestionType.score)
            return format("question %s is a score question, which Microsoft-Decision models don't answer; "
                ~ "use gpt-6-luna-decisions or a chat model", JSONValue(q.name).jsonText);
    return null;
}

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
            case QuestionType.score: assert(0, "systemoneUnsupported rejects score questions");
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
            case QuestionType.score: return R.err("question " ~ name ~ ": score questions are not supported");
        }
        out_ ~= r;
    }
    return R.ok(out_);
}

// ---- OpenAI decision models (native, the Decisions API) ----

/// The `/v1/decisions` request for `d`. A string state is the `input` text;
/// any other JSON state goes in an `input_json` part so the model sees it as
/// data.
JSONValue decisionsBody(const DecisionInput d, string model)
{
    JSONValue[] questions;
    foreach (q; d.questions)
    {
        JSONValue jq = ["name": q.name, "instructions": q.instructions];
        JSONValue[] opts;
        foreach (i, o; q.options)
        {
            JSONValue jo = [q.type == QuestionType.score ? "label" : "value": o];
            if (q.descriptions[i].length) jo["description"] = q.descriptions[i];
            opts ~= jo;
        }
        final switch (q.type)
        {
            case QuestionType.noul: jq["type"] = "predicate"; break;
            case QuestionType.choice: jq["type"] = "choice"; jq["choices"] = opts; break;
            case QuestionType.score: jq["type"] = "score"; jq["levels"] = opts; break;
        }
        questions ~= jq;
    }
    JSONValue j = ["model": model];
    final switch (d.state.type)
    {
        case JSONType.null_: j["input"] = "(no state given)"; break;
        case JSONType.string: j["input"] = d.state.str.length ? d.state.str : "(no state given)"; break;
        case JSONType.object, JSONType.array, JSONType.integer, JSONType.uinteger, JSONType.float_,
            JSONType.true_, JSONType.false_:
            JSONValue intro = ["type": "input_text", "text": "The state to decide on:"];
            JSONValue data = ["type": "input_json"];
            data["data"] = d.state;
            JSONValue msg = ["role": "user"];
            msg["content"] = [intro, data];
            j["input"] = [msg];
            break;
    }
    j["questions"] = questions;
    return j;
}

/// `[{"value"|"label": v, "probability": p}, …]` as `{v: p}`, keeping only
/// entries naming one of `options`; JSON null when none do.
private JSONValue probabilityMap(const JSONValue arr, string key, const string[] options)
{
    if (arr.type != JSONType.array) return JSONValue(null);
    JSONValue m = JSONValue(string[string].init);
    foreach (e; arr.arrayNoRef)
    {
        auto k = field(e, key), p = field(e, "probability");
        if (k is null || p is null || k.type != JSONType.string || !options.canFind(k.str)) continue;
        auto pr = probability(*p);
        if (!pr.isNaN) m[k.str] = pr;
    }
    return m.objectNoRef.length ? m : JSONValue(null);
}

/// Validate a `/v1/decisions` response against `d`. Answers are matched by
/// name; a `refusal` answer is kept as refused rather than failing the
/// whole decision.
Result!(Answer[], string) parseDecisions(string response, const DecisionInput d)
{
    alias R = Result!(Answer[], string);
    JSONValue j;
    if (!tryParseJson(response, j) || j.type != JSONType.object) return R.err("the response is not a JSON object");
    auto answers = field(j, "answers");
    if (answers is null || answers.type != JSONType.array) return R.err("the response has no `answers` array");
    Answer[] out_;
    foreach (q; d.questions)
    {
        auto name = JSONValue(q.name).jsonText;
        const(JSONValue)* a;
        foreach (ref e; answers.arrayNoRef)
            if (auto n = field(e, "name"))
                if (n.type == JSONType.string && n.str == q.name) a = &e;
        if (a is null) return R.err("no answer for question " ~ name);
        Answer r;
        r.name = q.name;
        r.type = q.type;
        auto t = field(*a, "type");
        if (t !is null && t.type == JSONType.string && t.str == "refusal")
        {
            r.refused = true;
            out_ ~= r;
            continue;
        }
        if (auto cf = field(*a, "confidence")) r.confidence = probability(*cf);
        final switch (q.type)
        {
            case QuestionType.noul:
                auto y = field(*a, "probability");
                r.yes = y is null ? double.nan : probability(*y);
                if (r.yes.isNaN) return R.err("question " ~ name ~ ": no probability in the answer");
                break;
            case QuestionType.choice:
                auto c = field(*a, "choice");
                if (c is null || c.type != JSONType.string || !q.options.canFind(c.str))
                    return R.err("question " ~ name ~ ": the answer is not one of its options");
                r.choice = c.str;
                if (auto p = field(*a, "probabilities")) r.probabilities = probabilityMap(*p, "value", q.options);
                break;
            case QuestionType.score:
                auto s = field(*a, "score");
                r.score = s is null ? double.nan : number(*s);
                if (r.score.isNaN || r.score < 0 || r.score > q.options.length - 1)
                    return R.err(format("question %s: the score is not between 0 and %s", name, q.options.length - 1));
                foreach (i, o; q.options)
                    if (!r.choice.length && r.score < i + 0.5) r.choice = o;
                if (auto p = field(*a, "probabilities")) r.probabilities = probabilityMap(*p, "label", q.options);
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
    ~ `{"yes": <probability from 0 to 1 that the answer is yes>, "rationale": "<one sentence>"}; for a "score" `
    ~ `question {"level": "<one level, spelled exactly as given>", "confidence": <probability from 0 to 1>, `
    ~ `"rationale": "<one sentence>"}.`;

/// The user message for `d`.
string userPrompt(const DecisionInput d)
{
    string s;
    if (d.state.type != JSONType.null_) s ~= "State:\n" ~ text(d.state) ~ "\n\n";
    s ~= "Questions:";
    foreach (q; d.questions)
    {
        s ~= format("\n\n%s (%s): %s", JSONValue(q.name).jsonText, q.type, q.instructions);
        if (q.type == QuestionType.score) s ~= "\nLevels, lowest first:";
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
            case QuestionType.score:
                auto l = field(*v, "level");
                if (l is null || l.type != JSONType.string) return R.err("question " ~ name ~ " needs `level`");
                foreach (i, o; q.options)
                    if (o.toLower == l.str.strip.toLower)
                    {
                        r.score = i;
                        r.choice = o;
                    }
                if (r.score.isNaN)
                    return R.err(format("question %s: %s is not one of %s", name, l.jsonText,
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
/// or {"type": "noul", "noul", "rationale"?} or {"type": "score", "score",
/// "level", "confidence"?, "probabilities"?, "rationale"?} or {"type": …,
/// "refused": true}}}`. `level` is the label nearest the score.
JSONValue resultJson(const Answer[] answers, string model, size_t attempts)
{
    JSONValue all = JSONValue(string[string].init);
    foreach (a; answers)
    {
        JSONValue j;
        if (a.refused)
        {
            j = ["type": a.type.to!string];
            j["refused"] = true;
            all[a.name] = j;
            continue;
        }
        final switch (a.type)
        {
            case QuestionType.score:
                j = ["type": "score"];
                j["score"] = a.score;
                j["level"] = a.choice;
                if (!a.confidence.isNaN) j["confidence"] = a.confidence;
                if (a.probabilities.type == JSONType.object) j["probabilities"] = a.probabilities;
                break;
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

unittest
{
    import nano.result : match;
    // Score levels keep their order; `predicate` is accepted for `noul`.
    auto d = parseInput(`{"state": {"ticket": "charged twice"}, "questions": {
        "team": {"type": "choice", "instructions": "Team?", "criteria": {"billing": "Charges", "tech": ""}},
        "sev": {"type": "score", "instructions": "How severe?", "levels": ["low", {"label": "high", "description": "Blocked"}]},
        "dup": {"type": "predicate", "instructions": "Duplicate charge?"}}}`).unwrap("valid");
    assert(d.questions.map!(q => q.name).array == ["dup", "sev", "team"]);
    assert(d.questions[0].type == QuestionType.noul && d.questions[1].options == ["low", "high"]);
    assert(d.questions[1].descriptions == ["", "Blocked"]);
    assert(systemoneUnsupported(d).canFind(`"sev" is a score question`));
    assert(systemoneUnsupported(parseInput(`{"question": "q", "options": ["a", "b"]}`).unwrap("valid")) is null);
    assert(userPrompt(d).canFind(`"sev" (score): How severe?` ~ "\nLevels, lowest first:\n- \"low\""), userPrompt(d));

    // The Decisions API body: an array of questions, JSON state as an input_json part.
    auto b = decisionsBody(d, "gpt-6-luna-decisions");
    assert(b["questions"][0]["type"].str == "predicate" && b["questions"][0]["name"].str == "dup");
    assert(b["questions"][1]["levels"][1]["label"].str == "high" && b["questions"][1]["levels"][1]["description"].str == "Blocked");
    assert(!("description" in b["questions"][1]["levels"][0]));
    assert(b["questions"][2]["choices"][0]["value"].str == "billing");
    assert(b["input"][0]["content"][1]["data"]["ticket"].str == "charged twice");
    assert(decisionsBody(parseInput(`{"state": "s", "question": "q", "options": ["a", "b"]}`).unwrap("valid"), "m")["input"].str == "s");

    string err(string s) { return parseInput(s).match!(v => "", e => e); }
    assert(err(`{"questions": {"x": {"type": "score", "instructions": "i"}}}`).canFind("needs `levels`"));
    assert(err(`{"questions": {"x": {"type": "score", "instructions": "i", "levels": {"a": "b"}}}}`).canFind("must be an array"));
    assert(err(`{"questions": {"x": {"type": "score", "instructions": "i", "levels": ["a"]}}}`).canFind("2 to 10 levels"));
    assert(err(`{"questions": {"x": {"type": "score", "instructions": "i", "levels": ["a", "A"]}}}`).canFind("duplicate level"));
    assert(err(`{"questions": {"x": {"type": "choice", "instructions": "i", "criteria": ["a", "b"], "levels": ["a", "b"]}}}`)
        .canFind("only a score"));

    import std.math : isClose;
    // A Decisions API response, answers matched by name, with a refusal.
    auto r = parseDecisions(`{"model": "gpt-6-luna", "answers": [
        {"type": "score", "name": "sev", "score": 0.6, "confidence": 0.3,
         "probabilities": [{"value": 0, "label": "low", "probability": 0.4}, {"value": 1, "label": "high", "probability": 0.6}]},
        {"type": "choice", "name": "team", "choice": "billing", "confidence": 0.8,
         "probabilities": [{"value": "billing", "probability": 0.9}, {"value": "tech", "probability": 0.1}]},
        {"type": "refusal", "name": "dup"}]}`, d).unwrap("valid response");
    assert(r[0].refused && isClose(r[1].score, 0.6) && r[1].choice == "high" && r[2].choice == "billing" && isClose(r[2].confidence, 0.8));
    auto j = resultJson(r, "p/m", 1)["answers"];
    assert(j["dup"]["refused"].boolean && j["dup"]["type"].str == "noul");
    assert(j["sev"]["level"].str == "high" && isClose(j["sev"]["probabilities"]["low"].floating, 0.4));
    assert(isClose(j["team"]["probabilities"]["tech"].floating, 0.1));
    string derr(string s) { return parseDecisions(s, d).match!(v => "", e => e); }
    assert(derr(`{"answers": {}}`).canFind("no `answers` array"));
    assert(derr(`{"answers": [{"name": "dup", "type": "predicate", "probability": 0.5}]}`).canFind(`no answer for question "sev"`));
    assert(derr(`{"answers": [{"name": "dup", "type": "predicate", "probability": 0.5},
        {"name": "sev", "type": "score", "score": 3}, {"name": "team", "type": "choice", "choice": "billing"}]}`)
        .canFind("not between 0 and 1"));
    auto y = parseDecisions(`{"answers": [{"name": "dup", "type": "predicate", "probability": 0.25},
        {"name": "sev", "type": "score", "score": 0.4}, {"name": "team", "type": "choice", "choice": "tech"}]}`, d).unwrap("ok");
    assert(isClose(y[0].yes, 0.25) && y[1].choice == "low");

    // A chat reply to a score question names a level.
    auto c = parseReply(`{"answers": {"dup": {"yes": 1}, "sev": {"level": "HIGH", "confidence": 0.7}, "team": {"choice": "tech"}}}`, d)
        .unwrap("valid reply");
    assert(c[1].score == 1 && c[1].choice == "high" && isClose(c[1].confidence, 0.7));
    assert(parseReply(`{"answers": {"dup": {"yes": 1}, "sev": {"level": "mid"}, "team": {"choice": "tech"}}}`, d)
        .match!(v => "", e => e).canFind(`"mid" is not one of`));
}
