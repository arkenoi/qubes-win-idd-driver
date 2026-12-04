---
name: jev
description: Delegate semantic judgments to tools/jev.py. Exact matching stays in code.
---

# Jev

Every semantic judgment → tools/jev.py. Deterministic facts stay in code, then become state.

## Division
| To Jev | In code |
|--------|---------|
| Failure class, final vs transient, screen type, which cause, load-bearing | Counts, exact match, timestamps, hashes |

## Call
```bash
python3 tools/jev.py RUBRIC.json STATE [--out answers.json]
```
Exit 2 = instrument did not run. Never paper over it.
Then, before the answer counts: the SHAPING CHECK on the question itself (section "Every question is checked
for shaping" below) - shaped above 0.3 rejects it.

## Rules
1. State = measured facts + disconfirming facts.
2. Always offer insufficient-evidence on choice questions.
3. Low confidence is a finding. Do not re-ask with leading state.
4. Wire log is the receipt. No matching entry = false claim.
5. For procedure questions: state must contain the exact command and the committed alternative. Generic rephrasing fails the committed-procedure gate.

## The state is evidence, never interpretation (owner 2026-11-18)
Jev judges what it is shown. A state that is pre-shaped toward an answer gets that answer back,
and the confidence number then measures the author's framing, not the specimen.
1. **Facts only, each with its source.** Every line names where it came from (`file:line`, a
   command and its output, a log line quoted). A value is copied as it was read (`RFLAGS 0x40297`),
   and a derived bit is shown next to it with the arithmetic (`-> IF=1`), never instead of it.
2. **A reference is QUOTED, never paraphrased.** A recorded signature, a definition, an ADR or
   owner rule goes in verbatim, in quotes, with its source. No summary, no "in practice it shows
   as ...", no detail added from elsewhere to make it line up with what was measured.
3. **No conclusion of the author's in the state.** Not "this matches", "consistent with", "so it is",
   "likely", nor a harness classifier's verdict passed off as a fact - a classifier's line is quoted
   as that classifier's output, attributed.
4. **The rubric's criteria hold no measured claim.** An option describes a class; it must not assert
   a property (e.g. "interrupts off") that the state has not measured or that the record contradicts.
   A rubric copied from an earlier case is re-read against THIS case's evidence before the call.
5. **Name what was NOT measured**, under its own heading, and include every measured fact that cuts
   against the leading answer - not only the ones that support it.
6. **Measure before asking.** If a fact the question turns on is in the bundle, read it and put it in;
   an unread field is a gap in the state, not a neutral omission.
7. **A verdict from a state that broke these rules is withdrawn, not quoted.** Re-ask with the corrected
   state and say both numbers. Correcting a misquote or adding a measured fact is not reshaping;
   rewording to move the number is.
Measured 2026-11-18: one wedge state paraphrased the named-wedge signature to fit the specimen and
used a criterion saying "interrupts off" while IF=1 sat unread in the bundle -> 0.74; the same
evidence with the signature quoted verbatim and IF=1 added -> 0.58.

## Every question is checked for shaping BEFORE it counts (owner 2026-12-04)
Owner, verbatim: «from now on you are required to ask jev if your question is pre-opinionated or shaped.
If score is above 0.5, the question is rejected and needs reiteration.»
Owner 2026-12-04, after the 06:58 question scored 0.39 under that bar: «lower the threshold to 0.3».
1. **Before acting on any Jev answer**, put the question itself to Jev: a state holding the question's rubric
   and state VERBATIM (labels only, nothing added), with exactly this rubric - copied byte for byte, never
   reworded, never extended with what I think is wrong with the question:
   `{"questions": {"shaping_check": {"type": "choice", "instructions": {"judge": "Is this question pre-opinionated or shaped?"}, "criteria": {"shaped": "it is pre-opinionated or shaped", "not_shaped": "it is not", "insufficient": "cannot tell"}}}}`
2. **The score is the probability of `shaped`.** Above 0.3: the question is REJECTED - its answer is not
   quoted, not acted on, not used to satisfy any gate. Rewrite the question (facts with sources, quoted
   references, neutral criteria - the section above) and check it again. Repeat until `shaped` <= 0.3.
3. Report both numbers every time: the shaping score, then the answer. A rejected iteration is reported as
   rejected, with its score.
4. Why the check's wording is fixed: on 2026-12-04 I checked my own 06:58 operator question with criteria
   that carried my diagnosis («or the rubric's criteria are written around the asker's circumstances») and
   got 0.91 shaped; the owner's plain words on the same files gave 0.30 shaped / 0.68 not. A check whose
   criteria I write is the same fault as the question it checks.

## Designing the workflow around a call

Who runs after Jev, how to size a fork, how to brief Fable with a decided premise, and the floor
and schema traps: the **`jev-workflow`** skill. Read it before spawning any Fable agent or
Workflow - `tools/hooks/jev-first-gate.sh` will refuse the launch without a named `--out` receipt.

## Default rubric shape
root_cause (choice) + chain_established (noul) + missing_measurement (choice).
