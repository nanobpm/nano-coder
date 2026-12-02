---
title: "Decisions"
description: "Structured decisions from a model, for workflow gateways and scripts."
order: 16
section: "Using nano-coder"
---

# Decisions

`nano-coder --decide FILE` answers a set of decision questions about a situation and prints the
answers as JSON. There is no agent loop, no tools and no session log: one request (two at most),
then exit. It is meant for an orchestrator's decision step, such as a Nano Workforce worker in
front of a BPMN gateway, or a script that has to branch on a judgement call.

```sh
nano-coder --decide input.json --model github-copilot/microsoft-decision-1-1
echo '{"question": "Ship it?", "options": ["yes", "no"]}' | nano-coder --decide -
```

`-` reads the input from stdin. The model is `--model` or the config's `model`; `--config`
picks another config file. No other flag combines with `--decide`.

The questions follow the [Microsoft-Decision protocol](https://learn.microsoft.com/en-us/azure/foundry/foundry-models/how-to/use-foundry-models-microsoft-decision):

- a `choice` question picks exactly one of its options;
- a `noul` question is a yes/no question, answered with the probability that the answer is yes.
  Use one per option when zero, one or several options can apply.

## Models

- **Microsoft-Decision** (`github-copilot/microsoft-decision-1-1`): nano-coder calls Copilot's
  `/v1/systemone` endpoint directly. All questions go in one request; the answers carry calibrated
  probabilities for every option, but no rationale. Fast and cheap: a few input tokens per
  question and one or two output tokens. Other providers don't serve these models.
- **Any chat model** (for example `github-copilot/gpt-5.4-nano`): nano-coder asks for the answers
  as JSON and validates them. Each answer carries the model's own confidence (not calibrated) and
  a one-sentence rationale. A reply that doesn't validate is sent back once with what was wrong.

GitHub Copilot's other "decisions" model, `gpt-6-luna-decisions`, uses a request format nano-coder
doesn't speak; it fails with `model_not_supported`.

## Input

A JSON object, at most 1 MiB, with up to 32 questions:

```json
{
  "state": {"ticket": "I was charged twice, and the mobile app crashes when I open it."},
  "questions": {
    "team": {
      "type": "choice",
      "instructions": "Which team should handle the primary problem? Use other if none applies.",
      "criteria": {
        "billing": "Charges, invoices, refunds.",
        "technical": "Errors, crashes, outages.",
        "other": "None of the teams applies."
      }
    },
    "has_billing": {"type": "noul", "instructions": "Does the ticket contain a billing problem?"}
  }
}
```

| Field | Type | Meaning |
|---|---|---|
| `state` | string or any JSON | The facts every question is decided on (`context` is accepted too) |
| `questions` | object | Named questions; the names key the answers |
| `questions.*.type` | `"choice"` or `"noul"` | Pick one option, or the probability of yes |
| `questions.*.instructions` | string | What to decide |
| `questions.*.criteria` | object or array | `choice` only: the options, as option → description or a list of names (2 to 32, distinct ignoring case) |

For a single choice there is a shorthand, answered as the question `decision`:

```json
{
  "question": "Should this pull request be merged now?",
  "options": ["merge", "rework", "escalate"],
  "context": {"ci": "2 of 214 unit tests fail in auth module", "review": "approved"},
  "criteria": "Never merge with failing tests. Escalate only when a human judgement call is needed."
}
```

Here `options` takes the same forms as `criteria` above, and `criteria` is text added to the
question's instructions.

## Output

On success, one line of JSON on stdout and exit status 0:

```json
{"answers": {
   "team": {"type": "choice", "choice": "billing", "confidence": 0.80,
            "probabilities": {"billing": 0.80, "technical": 0.13, "other": 0.07}},
   "has_billing": {"type": "noul", "noul": 0.997}},
 "attempts": 1, "model": "github-copilot/microsoft-decision-1-1"}
```

- `choice` is always one of the question's options, spelled as in the input.
- `confidence` is the probability of `choice`; it is left out when a chat model gave none or an
  out-of-range one.
- `probabilities` (Microsoft-Decision only) has every option's probability.
- `noul` is the probability of yes. For several `noul` questions the values don't sum to one;
  don't combine them.
- `rationale` (chat models only) says why.
- `attempts` is 2 when a chat model's first reply was unusable and it was asked again.

Route on `choice`, and use `confidence` or `noul` with thresholds you have checked against
labelled cases: for example act automatically above 0.9 and ask a person below.

## Exit status

| Status | Meaning | stdout |
|---|---|---|
| 0 | Answered | the answers JSON |
| 1 | The input file can't be read, the request failed, or no valid answer came | `{"error": "..."}` |
| 2 | Bad arguments or input that doesn't validate (the message says which field) | nothing |

Every failure is also described on stderr.
