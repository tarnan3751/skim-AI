#!/bin/bash
#
#  run-livecheck.sh
#  Skim - Find and Ask
#
#  Runs the live check (FindAndAsk/SKAskLiveCheck.m) of a built Skim.app
#  against the REAL Anthropic API, unattended, with the key from the
#  environment, and prints what is worth reading: the SKASK-LIVECHECK lines
#  of each pass, the API usage per step and in all, the pages Claude made as
#  images (base64 between "-----BEGIN SKASK SNAPSHOT <name>-----" and
#  "-----END SKASK SNAPSHOT-----"), and a final line
#  "LIVECHECK VERDICT: ...". Always exits 0: the verdict line tells.
#
#  Usage: run-livecheck.sh path/to/Skim.app output-dir
#  Environment:
#    ANTHROPIC_API_KEY             the key (never printed, never written:
#                                  the app reads it from its environment)
#    SKASK_LIVECHECK_MODEL         the full pass (default claude-opus-5-5)
#    SKASK_LIVECHECK_SECOND_MODEL  a short second pass (plain, read-pages,
#                                  F1) on this model; empty or unset: none
#    SKASK_LIVECHECK_STEPS         only these steps in the full pass, in this
#                                  order ("F4,F1"); then the second pass runs
#                                  only if SKASK_LIVECHECK_SECOND_STEPS is set
#                                  too (its steps). Unset or empty: all steps.
#  Step names (the app checks them; an unknown one gives a NOT RUN verdict
#  that names it): plain, read-pages, read-section, view-page, follow-up,
#  passages-only, F1, F2, F3, F4, F5 (the 7-page document), long-section,
#  long-section-loose, long-search, long-compare (a 40-page document),
#  page-grow, page-notebook (several turns in one conversation; GROW lines),
#  pages-only (three turns in Pages Only mode; GROW and PAGESONLY lines).
#  Per step it also prints the session's own TOOLS lines (passages
#  retrieved, every tool call with its arguments in short, each round).
#
#  Limits: the full pass 11 minutes, the short pass 4 (steps that would start
#  too late are skipped by the app; the app is killed 40 s after its limit);
#  150 s per answer, 90 s per page.
#
#  Care: no `set -x`, nothing echoes the environment or the key, and the app's
#  output goes through a filter that replaces the key's literal value (and
#  anything shaped like an Anthropic key) before it reaches a file or stdout.
#  macOS only (bash 3.2 compatible).
#

set -u

APP=${1:?usage: $0 path/to/Skim.app output-dir}
OUT=${2:?usage: $0 path/to/Skim.app output-dir}
MODEL=${SKASK_LIVECHECK_MODEL:-claude-opus-5-5}
SECOND_MODEL=${SKASK_LIVECHECK_SECOND_MODEL:-}
STEPS=$(printf '%s' "${SKASK_LIVECHECK_STEPS:-}" | tr -d ' ')
SECOND_STEPS=$(printf '%s' "${SKASK_LIVECHECK_SECOND_STEPS:-}" | tr -d ' ')
BIN="$APP/Contents/MacOS/Skim"

# step lists: names, letters, digits and hyphens, separated by commas
for LIST_VALUE in "$STEPS" "$SECOND_STEPS"; do
    if [ -n "$LIST_VALUE" ] && ! printf '%s' "$LIST_VALUE" | grep -Eq '^[A-Za-z0-9-]+(,[A-Za-z0-9-]+)*$'; then
        echo "LIVECHECK: the step list '$LIST_VALUE' is not a comma list of step names; nothing was run"
        echo "LIVECHECK VERDICT: NOT RUN (bad step list '$LIST_VALUE'; names: plain, read-pages, read-section, view-page, follow-up, passages-only, F1, F2, F3, F4, F5, long-section, long-section-loose, long-search, long-compare, page-grow, page-notebook, pages-only)"
        exit 0
    fi
done
if [ -n "$STEPS" ] && [ -z "$SECOND_STEPS" ]; then
    SECOND_MODEL=""   # a chosen-steps re-check skips the second pass unless it names its own steps
fi
[ -n "$SECOND_STEPS" ] || SECOND_STEPS="plain,read-pages,F1"

if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
    echo "LIVECHECK: no ANTHROPIC_API_KEY in the environment; skipped"
    exit 0
fi

mkdir -p "$OUT"
if [ ! -x "$BIN" ]; then
    echo "LIVECHECK: no executable at $BIN; skipped"
    echo "LIVECHECK VERDICT: NOT RUN (no app)"
    exit 0
fi

# Replaces the key's literal value and anything shaped like an Anthropic key
# with [key]; the key is read from this process's environment, never from
# its command line.
scrub() {
    python3 -u -c '
import os, re, sys
key = (os.environ.get("ANTHROPIC_API_KEY") or "").strip()
shape = re.compile(r"sk-ant-[A-Za-z0-9_-]+")
for raw in sys.stdin.buffer:
    line = raw.decode("utf-8", "replace")
    if len(key) >= 8:
        line = line.replace(key, "[key]")
    line = shape.sub("[key]", line)
    sys.stdout.write(line)
    sys.stdout.flush()
'
}

# One pass: run-pass <name> <model> <run limit s> <steps or "">
# Writes $OUT/<name>.log (scrubbed) and $OUT/<name>-images/, sets PASS_STATUS.
run_pass() {
    local name=$1 model=$2 limit=$3 steps=$4
    local images="$OUT/$name-images"
    local log="$OUT/$name.log"
    mkdir -p "$images"
    local -a extra=()
    if [ -n "$steps" ]; then
        extra=(-SKAskLiveCheckSteps "$steps")
    fi
    echo "LIVECHECK: $name pass on $model (limit ${limit}s${steps:+, steps $steps})"
    # perl's alarm survives exec: the app is killed 40 s after its own limit
    perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!\n"' $((limit + 40)) \
        "$BIN" \
        -SKAskLiveCheck YES \
        -SKAskLiveCheckKeyFromEnvironment YES \
        -SKAskModel "$model" \
        -SKAskDebugLog YES \
        -SKAskLiveCheckTimeout 150 \
        -SKAskLiveCheckRunLimit "$limit" \
        -SKAskLiveCheckOutput "$images" \
        ${extra[@]+"${extra[@]}"} \
        -SUEnableAutomaticChecks NO -SUHasLaunchedBefore YES -SUAutomaticallyUpdate NO -SUSendProfileInfo NO \
        -SKLastVersionLaunched 99999 -SKReopenLastOpenFiles 0 \
        -ApplePersistenceIgnoreState YES -NSQuitAlwaysKeepsWindows NO \
        -AppleLanguages '(en)' \
        < /dev/null 2>&1 | scrub > "$log"
    PASS_STATUS=${PIPESTATUS[0]}
    if [ "$PASS_STATUS" -eq 142 ]; then
        echo "LIVECHECK: $name pass killed after $((limit + 40))s (the app did not end itself)" | tee -a "$log"
    fi
}

# The usage the session logged ("SKAskSession: response ... usage input A,
# output B, cache read C, cache creation D"), per step (the step line comes
# after its responses) and in all.
usage_report() {
    python3 - "$1" "$2" <<'PY'
import re, sys
path, name = sys.argv[1], sys.argv[2]
keys = ("input", "output", "cache read", "cache creation")
pending = [0, 0, 0, 0]
requests = 0
total = [0, 0, 0, 0]
total_requests = 0
usage = re.compile(r"usage input (\S+), output (\S+), cache read (\S+), cache creation (\S+)")
# the session's own record of each tool call and of the passages sent
tool = re.compile(r"SKAskSession: (tool round \d+: .*|retrieved \d+ passages.*|round \d+ done: .*|pages named in the question: .*)$")
calls = []
step = re.compile(r"SKASK-LIVECHECK (STEP \d+/\d+ \S+)")
def num(s):
    return int(s) if s.isdigit() else 0
lines = []
with open(path, encoding="utf-8", errors="replace") as f:
    for line in f:
        m = tool.search(line.rstrip())
        if m:
            calls.append(m.group(1)[:220])
            continue
        m = usage.search(line)
        if m and "SKAskSession:" in line:
            values = [num(m.group(i)) for i in range(1, 5)]
            pending = [a + b for a, b in zip(pending, values)]
            requests += 1
            continue
        m = step.search(line)
        if m:
            for call in calls:
                lines.append("SKASK-LIVECHECK TOOLS %s %s: %s" % (name, m.group(1), call))
            calls = []
            lines.append("SKASK-LIVECHECK USAGE %s %s: requests=%d input=%d output=%d cache-read=%d cache-creation=%d" % ((name, m.group(1), requests) + tuple(pending)))
            total = [a + b for a, b in zip(total, pending)]
            total_requests += requests
            pending = [0, 0, 0, 0]
            requests = 0
if requests:
    lines.append("SKASK-LIVECHECK USAGE %s (after the last step line): requests=%d input=%d output=%d cache-read=%d cache-creation=%d" % ((name, requests) + tuple(pending)))
    total = [a + b for a, b in zip(total, pending)]
    total_requests += requests
lines.append("SKASK-LIVECHECK USAGE %s TOTAL: requests=%d input=%d output=%d cache-read=%d cache-creation=%d" % ((name, total_requests) + tuple(total)))
print("\n".join(lines))
PY
}

verdict_of() {
    local line
    line=$(grep -a 'SKASK-LIVECHECK VERDICT:' "$1" | tail -1 | sed -e 's/^.*SKASK-LIVECHECK VERDICT: *//')
    [ -n "$line" ] || line="(no verdict line: see $(basename "$1"))"
    echo "$line"
}

run_pass full "$MODEL" 660 "$STEPS"
FULL_STATUS=$PASS_STATUS
SECOND_STATUS=""
if [ -n "$SECOND_MODEL" ]; then
    run_pass second "$SECOND_MODEL" 240 "$SECOND_STEPS"
    SECOND_STATUS=$PASS_STATUS
fi

echo
echo "===== full pass ($MODEL): the live check's lines ====="
grep -a 'SKASK-LIVECHECK' "$OUT/full.log" || echo "(no SKASK-LIVECHECK lines)"
usage_report "$OUT/full.log" full
if [ -n "$SECOND_MODEL" ]; then
    echo
    echo "===== second pass ($SECOND_MODEL): the live check's lines ====="
    grep -a 'SKASK-LIVECHECK' "$OUT/second.log" || echo "(no SKASK-LIVECHECK lines)"
    usage_report "$OUT/second.log" second
fi

echo
echo "===== pages Claude made (newest steps first) ====="
BUDGET=1500000
LIST="$OUT/images-to-print.txt"
: > "$LIST"
for pass in full second; do
    [ -d "$OUT/$pass-images" ] || continue
    # NN-<step>-p<page>-partNN.jpg: steps from the last, bands in order
    ls "$OUT/$pass-images" 2>/dev/null | grep '\.jpg$' | sort -t- -k1,1nr -k2 | while read -r f; do
        echo "$OUT/$pass-images/$f" >> "$LIST"
    done
done
PRINTED=0
while read -r F; do
    [ -f "$F" ] || continue
    SIZE=$(wc -c < "$F" | tr -d ' ')
    if [ "$SIZE" -gt "$BUDGET" ]; then
        echo "(skipping $(basename "$(dirname "$F")")/$(basename "$F"): $SIZE bytes, $BUDGET bytes of the budget left; the file is in the artifact)"
        continue
    fi
    BUDGET=$((BUDGET - SIZE))
    PRINTED=$((PRINTED + 1))
    echo "-----BEGIN SKASK SNAPSHOT $(basename "$(dirname "$F")")-$(basename "$F")-----"
    python3 -c 'import base64, sys, textwrap; print("\n".join(textwrap.wrap(base64.b64encode(open(sys.argv[1], "rb").read()).decode("ascii"), 76)))' "$F"
    echo "-----END SKASK SNAPSHOT-----"
done < "$LIST"
echo "($PRINTED image(s) printed)"

FULL_VERDICT=$(verdict_of "$OUT/full.log")
LINE="LIVECHECK VERDICT: full ($MODEL) exit=$FULL_STATUS: $FULL_VERDICT"
if [ -n "$SECOND_MODEL" ]; then
    SECOND_VERDICT=$(verdict_of "$OUT/second.log")
    LINE="$LINE | second ($SECOND_MODEL) exit=$SECOND_STATUS: $SECOND_VERDICT"
fi
echo
echo "$LINE"
exit 0
