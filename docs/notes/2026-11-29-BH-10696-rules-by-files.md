# BH-10696 (BH-10667.2): build rules by planned files

Doc: PROMPTS, OPERATING

## What changed

- `prompts/build-discipline.md` and `prompts/plan-contract.md` are committed renders of
  `prompts/build-discipline.d/` (104 fragments, one per `## ` heading block or `- **D<n>` rule) and
  `prompts/plan-contract.d/` (21 fragments, one per `## ` section). The registry row is
  `catalog/splits.d/bh-10696-prompts.tsv`. The renders are byte-identical to the files before the
  split, so every reader of them (the rules pack, `rule-class`, `context-signature`, the suites
  that name the file) is unchanged. Rule numbers D1 to D70 are unchanged.
- `bin/render-split.sh` accepts the fragment extension `md`. Line 1 of an `md` fragment is a
  header the render drops: `applies: always` or `applies: <glob> <glob> ...` (one space between
  globs, `always` never beside a glob). A bad header, or a header with no text after it, refuses
  the set (rc 3). `--cut` refuses an `md` row (rc 2): write the headers by hand.
- `bin/lib/rules-by-files.sh` (`rbf_apply`) gives EXECUTE, the EXECUTE resume and REVIEW only the
  `always` sections plus the sections whose globs match the stage's files. EXECUTE and the resume
  read `$BUILD/planned-files.txt`; REVIEW reads `git diff --name-only $BASE...HEAD`
  (`$BUILD/rules-review-files.txt`). PLAN and `bin/review-rescue.sh` keep the full file.
- The selected sections go to `$BUILD/rules/build-discipline.<stage>.md`. Its line 1 names the
  full file, so a reviewer can still read and cite any rule. The stage prompt then names that
  file in place of `/root/harness/prompts/build-discipline.md`.
- Fail-safe: no list file, a blank list, a selector error, a selection without every `always`
  section, a write failure, a prompt that names no rules file, or a selection of every section
  leaves the prompt untouched (all sections).
- The writers keep the render and the fragments together: `bin/rule-miner.sh` writes a new
  `applies: always` fragment and re-renders; `bin/lesson-propose.sh` and `bin/lesson-measure.sh`
  PUT the fragment and then the render on the PR branch (`bin/lib/split-pair.sh`);
  `bin/rule-adopt.sh` allows an added `prompts/build-discipline.d/NNNN-<slug>.md`.

## The knob

`RULES_BY_FILES` (settings row `lib.rules-by-files.rules_by_files`, `catalog/lanes.d/
_lib.rules-by-files.json`, default 1, code fallback 1). Set it to 0 and every stage prompt is
byte-identical to the one before this change, with no log line.

## The log line

One line per selection in `$BUILD/pipeline.log`:

```
RULES_BY_FILES stage=<s> doc=build-discipline sections=<n>/<m> bytes=<inc>/<full> files=<k> mode=<selected|all:<why>> left-out=<slug,...>
```

`<why>` is `no-files`, `no-fragments`, `selector-rc<rc>`, `selector-bad-path`, `missing-always`,
`all-match`, `not-named` or `write-failed`. For an EXECUTE stage that plans 2 shell files under
`bin/` the selection is 21,443 of 38,693 bytes (55%).

## How to add or narrow a rule

- A new rule is a new fragment after the last one (step 10) with `applies: always`, then
  `bin/render-split.sh --write prompts/build-discipline.md`. Commit both.
- To narrow a rule, change its header in its own PR. Narrow only a rule that is about those files
  alone. A heading fragment carries the union of its rules' globs, or `always`.
