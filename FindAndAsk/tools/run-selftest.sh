#!/bin/bash
#
#  run-selftest.sh
#  Skim - Find and Ask
#
#  Runs the in-app self-test (FindAndAsk/SKAskSelfTest.m) of a built Skim.app
#  against the local replay server (FindAndAsk/tools/sse_replay_server.py)
#  and prints everything worth reading to stdout, as plain text, in this
#  order: SUMMARY, FAIL lines, Auto Layout conflicts, the full SKASK-SELFTEST
#  log, the session's "SKAskSession:" lines, the replay server's log, the tail of the app's other stderr, crash
#  reports, snapshots (base64 between marker lines), and a final verdict line
#  "SKASK SELFTEST VERDICT: ...". Always exits 0 (the verdict line tells).
#
#  macOS only (bash 3.2 compatible). No Accessibility or Screen Recording
#  permission is needed; the optional screencapture attempt may fail.
#
#  Usage: run-selftest.sh path/to/Skim.app [output-dir]
#  Environment: SKASK_SELFTEST_TIMEOUT (seconds, default 840: the app's own
#  limit; the script kills the app 60 s later), SKASK_SELFTEST_ONLY
#  (comma-separated scenario name parts, e.g. "S03,S12").
#

set -u

APP=${1:?usage: $0 path/to/Skim.app [output-dir]}
OUT=${2:-$PWD/build/selftest}
APP_TIMEOUT=${SKASK_SELFTEST_TIMEOUT:-840}
SCRIPT_TIMEOUT=$((APP_TIMEOUT + 60))
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
SERVER="$HERE/sse_replay_server.py"
FIXTURE="$REPO/FindAndAsk/Tests/selftest/selftest.pdf"
BIN="$APP/Contents/MacOS/Skim"
INFO_PLIST="$APP/Contents/Info.plist"
PB=/usr/libexec/PlistBuddy
ATS_PATCHED=0

# run a command with a time limit (macOS has no timeout(1))
limit() { # seconds command...
    local secs=$1; shift
    perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "$secs" "$@"
}

section() {
    echo
    echo "======================================================================"
    echo "== $*"
    echo "======================================================================"
}

say() { echo "[selftest $(date +%H:%M:%S)] $*"; }

rm -rf "$OUT"
mkdir -p "$OUT/snapshots" "$OUT/capture-requests" "$OUT/screens"
APP_ERR="$OUT/app-stderr.log"
APP_OUT="$OUT/app-stdout.log"
REPLAY_LOG="$OUT/replay.log"
: > "$APP_ERR"; : > "$APP_OUT"; : > "$REPLAY_LOG"
VERDICT=""
SERVER_PID=""
APP_PID=""
WATCHDOG_FIRED=0
APP_STATUS="?"

[ -x "$BIN" ] || VERDICT="NO-APP ($BIN is missing)"
[ -f "$FIXTURE" ] || VERDICT="NO-FIXTURE ($FIXTURE is missing)"

# ---------------------------------------------------------------- replay server
if [ -z "$VERDICT" ]; then
    say "starting the replay server ($(python3 --version 2>&1))"
    python3 "$SERVER" --port 0 --port-file "$OUT/port" --log "$REPLAY_LOG" --save-images "$OUT/received" > "$OUT/replay-stdout.log" 2>&1 &
    SERVER_PID=$!
    PORT=""
    for _ in $(seq 1 30); do
        [ -s "$OUT/port" ] && PORT=$(cat "$OUT/port") && break
        kill -0 "$SERVER_PID" 2>/dev/null || break
        sleep 0.5
    done
    if [ -n "$PORT" ] && curl -fsS --max-time 5 "http://127.0.0.1:$PORT/health" > /dev/null; then
        say "replay server answers on port $PORT (pid $SERVER_PID)"
        curl -sS --max-time 5 -o /dev/null -w "[selftest] http://localhost:$PORT/health -> %{http_code} via %{remote_ip}\n" "http://localhost:$PORT/health" || true
    else
        VERDICT="SERVER-FAILED (no answer on port '${PORT}')"
        cat "$OUT/replay-stdout.log"
    fi
fi

# ---------------------------------------------------------------- the app
if [ -z "$VERDICT" ]; then
    cp "$FIXTURE" "$OUT/selftest.pdf"
    touch "$OUT/start.marker"
    START_TS=$(date '+%Y-%m-%d %H:%M:%S')
    say "launching $BIN"
    ONLY_ARGS=()
    [ -n "${SKASK_SELFTEST_ONLY:-}" ] && ONLY_ARGS=(-SKAskSelfTestOnly "$SKASK_SELFTEST_ONLY")
    # App Transport Security: the replay server speaks plain http on this
    # machine. Apple's notes disagree across macOS versions about whether an
    # IP address or "localhost" needs an exception, so for the duration of
    # the test the built app's Info.plist gets NSAllowsLocalNetworking, which
    # covers both. It is removed again below, so the app that is packaged
    # afterwards does not carry it. (Editing Info.plist breaks the bundle's
    # signature seal; that does not stop a binary launched directly, and the
    # packaging step re-signs everything.) The self-test probes both hosts.
    ATS_PATCHED=0
    if [ -x "$PB" ] && ! "$PB" -c "Print :NSAppTransportSecurity" "$INFO_PLIST" > /dev/null 2>&1; then
        if "$PB" -c "Add :NSAppTransportSecurity dict" "$INFO_PLIST" > /dev/null 2>&1 \
           && "$PB" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$INFO_PLIST" > /dev/null 2>&1; then
            ATS_PATCHED=1
            say "added NSAllowsLocalNetworking to the test app's Info.plist for this run"
        else
            say "could not add NSAllowsLocalNetworking to $INFO_PLIST (continuing)"
        fi
    fi
    # OS_ACTIVITY_DT_MODE makes os_log messages (AppKit's Auto Layout
    # warnings among them) also go to stderr, as under Xcode.
    # The -SU* keys keep Sparkle quiet, -SKLastVersionLaunched skips the
    # release notes window, the persistence keys skip window restoration.
    # -SKAskPageImagesMode 0 runs with page images in Automatic whatever is
    # stored; scenarios that need Always or Never change this launch argument
    # in memory, so the self-test never writes the mode to the preferences.
    # -SKAskWorkPagesMode 0 and -SKAskReadingMode 0 (More When Needed: the
    # map and the tools) do the same for Claude's pages and for reading.
    OS_ACTIVITY_DT_MODE=YES "$BIN" "$OUT/selftest.pdf" \
        -SKAskSelfTest YES \
        -SKAskTestEndpoint "http://127.0.0.1:$PORT/v1/messages" \
        -SKAskSelfTestOutput "$OUT/snapshots" \
        -SKAskSelfTestPDF "$OUT/selftest.pdf" \
        -SKAskSelfTestTimeout "$APP_TIMEOUT" \
        -SKAskPageImagesMode 0 \
        -SKAskWorkPagesMode 0 \
        -SKAskReadingMode 0 \
        ${ONLY_ARGS[@]+"${ONLY_ARGS[@]}"} \
        -SUEnableAutomaticChecks NO -SUHasLaunchedBefore YES -SUAutomaticallyUpdate NO -SUSendProfileInfo NO \
        -SKLastVersionLaunched 99999 -SKReopenLastOpenFiles 0 \
        -ApplePersistenceIgnoreState YES -NSQuitAlwaysKeepsWindows NO \
        -AppleLanguages '(en)' \
        > "$APP_OUT" 2> "$APP_ERR" &
    APP_PID=$!
    say "app pid $APP_PID"

    # Real screen captures for the self-test: the app may not record the
    # screen itself, so it writes capture-requests/<name>.req ("x y w h" of
    # its window, points from the top left of the main display) and waits
    # for <name>.done. A capture that fails is a note, never a failure.
    take_capture_requests() {
        local R NAME RX RY RW RH STATUS
        for R in "$OUT"/capture-requests/*.req; do
            [ -f "$R" ] || continue
            NAME=$(basename "$R" .req)
            read RX RY RW RH < "$R"
            if limit 15 screencapture -x -t jpg -R"$RX,$RY,$RW,$RH" "$OUT/screens/$NAME.jpg" >> "$OUT/screencapture.log" 2>&1 \
               && [ -s "$OUT/screens/$NAME.jpg" ]; then
                STATUS="captured $(wc -c < "$OUT/screens/$NAME.jpg" | tr -d ' ') bytes"
            else
                STATUS="screencapture failed (see screencapture.log)"
            fi
            rm -f "$R"
            echo "$STATUS" > "$OUT/capture-requests/$NAME.done"
            say "screen capture $NAME: $STATUS"
        done
    }
    STARTED=$(date +%s)
    LAST_REPORT=0
    SCREEN_TRIED=0
    while kill -0 "$APP_PID" 2>/dev/null; do
        NOW=$(date +%s)
        ELAPSED=$((NOW - STARTED))
        if grep -aqE '^SKASK-SELFTEST-(FINISHED|ABORTED)' "$APP_ERR" 2>/dev/null; then
            say "the self-test reports it has finished; waiting for the app to quit"
            for _ in $(seq 1 15); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 1; done
            break
        fi
        if [ $ELAPSED -ge $SCRIPT_TIMEOUT ]; then
            WATCHDOG_FIRED=1
            say "WATCHDOG: the app is still running after ${ELAPSED}s; sampling and killing it"
            limit 40 sudo -n sample "$APP_PID" 3 -file "$OUT/hang-sample.txt" > /dev/null 2>&1 || say "sample failed"
            break
        fi
        if [ $SCREEN_TRIED -eq 0 ] && [ $ELAPSED -ge 45 ]; then
            SCREEN_TRIED=1
            ( limit 20 screencapture -x -t jpg "$OUT/screen-full.jpg" > "$OUT/screencapture.log" 2>&1 \
              && limit 20 sips -Z 720 -s format jpeg -s formatOptions 40 "$OUT/screen-full.jpg" --out "$OUT/snapshots/99-screencapture.jpg" >> "$OUT/screencapture.log" 2>&1 ) &
        fi
        if [ $((NOW - LAST_REPORT)) -ge 20 ]; then
            LAST_REPORT=$NOW
            LINES=$(grep -c '^SKASK-SELFTEST' "$APP_ERR" 2>/dev/null || true)
            LASTBEGIN=$(grep -E '^SKASK-SELFTEST t=[0-9.]+ BEGIN ' "$APP_ERR" 2>/dev/null | tail -1 | sed 's/^SKASK-SELFTEST //')
            say "t=${ELAPSED}s selftest lines=${LINES} last: ${LASTBEGIN:-(no scenario started yet)}"
            ps -o pid=,stat=,etime=,rss= -p "$APP_PID" 2>/dev/null | sed 's/^/[selftest]   ps: /' || true
        fi
        take_capture_requests
        sleep 0.5
    done
    if kill -0 "$APP_PID" 2>/dev/null; then
        kill -TERM "$APP_PID" 2>/dev/null
        sleep 3
        kill -KILL "$APP_PID" 2>/dev/null
        say "app killed"
    fi
    wait "$APP_PID" 2>/dev/null
    APP_STATUS=$?
    say "app exit status $APP_STATUS (128+N = killed by signal N)"
fi

if [ -n "$SERVER_PID" ]; then
    kill -TERM "$SERVER_PID" 2>/dev/null
    sleep 1
    kill -KILL "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
fi

# Auto Layout messages from the unified log, in case they did not reach stderr
if [ -n "${START_TS:-}" ]; then
    limit 90 log show --style compact --info --debug --start "$START_TS" \
        --predicate 'process == "Skim" AND (eventMessage CONTAINS[c] "satisfy constraints" OR eventMessage CONTAINS[c] "ambiguous" OR eventMessage CONTAINS "LAYOUT_CONSTRAINTS")' \
        > "$OUT/oslog-layout.txt" 2>&1 || true
fi

# the app that gets packaged must not keep the test-only ATS exception
if [ "$ATS_PATCHED" = "1" ]; then
    if "$PB" -c "Delete :NSAppTransportSecurity" "$INFO_PLIST" > /dev/null 2>&1; then
        say "removed NSAllowsLocalNetworking from the app's Info.plist again"
    else
        say "WARNING: could not remove NSAppTransportSecurity from $INFO_PLIST"
    fi
fi

# ---------------------------------------------------------------- report
SELFTEST_LINES="$OUT/selftest-lines.log"
grep -a '^SKASK-SELFTEST' "$APP_ERR" > "$SELFTEST_LINES" 2>/dev/null || true

section "SUMMARY"
if grep -aq 'SUMMARY-BEGIN' "$SELFTEST_LINES"; then
    sed -n '/SUMMARY-BEGIN/,/SUMMARY-END/p' "$SELFTEST_LINES" | sed 's/^SKASK-SELFTEST t=[0-9.]* //'
else
    echo "(no SUMMARY: the self-test did not finish)"
fi
grep -aE '^SKASK-SELFTEST-(FINISHED|ABORTED)' "$SELFTEST_LINES" || true

section "FAIL lines (self-test checks, request checks, ATS)"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ FAIL ' "$SELFTEST_LINES" || echo "(no FAIL lines from the self-test)"
grep -aE 'REQ-(CHECK|EXPECT) FAIL' "$REPLAY_LOG" || echo "(no request-format or effort/max_tokens problems found by the replay server)"
grep -aE ' probe ' "$SELFTEST_LINES" || true

section "Page images (what the replay server received, and the self-test's checks)"
grep -aE ' IMAGES #| REQ-EXPECT (PASS|FAIL) #[0-9]+ page images' "$REPLAY_LOG" || echo "(no IMAGES lines)"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (PIX|MODE) ' "$SELFTEST_LINES" || echo "(no PIX/MODE lines)"

section "Tool rounds (round 6: what the replay server validated, and the self-test's checks)"
grep -aE ' TOOL-CALLS #| TOOL-ANSWER #' "$REPLAY_LOG" || echo "(no tool rounds were scripted)"
grep -aE ' TOOLS #[0-9]+ round=[1-9]' "$REPLAY_LOG" | head -60 || true
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (TOOLS|STATUS|READ|NOTE) ' "$SELFTEST_LINES" || echo "(no tool lines from the self-test)"

section "Figures on Claude's pages (round 8: what rendered in WKWebView)"
grep -aE ' FIGURES-SENT #' "$REPLAY_LOG" || echo "(no figures page was sent)"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (FIGURE |WARN [^ ]+ FIGURE-NOTE )' "$SELFTEST_LINES" || echo "(no FIGURE lines from the self-test)"

section "Round 10: the bars' icons and placeholders, the list's cap, the look"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (ICON|CAP|LOOK|ROW|SELECT|SCROLL|PINNED|THUMB) ' "$SELFTEST_LINES" || echo "(no round-10 lines from the self-test)"

section "Round 11: Pages Only's quiet bar, a question replacing a running one, a list in use"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (REPLACE|MIDWAY|USED|THUMB|STATUS) ' "$SELFTEST_LINES" | grep -aE 'pages-only|pages-used' || echo "(no lines)"

section "Round 11: Claude's pages after the last page"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (AFTER|KEY|MENU) ' "$SELFTEST_LINES" | grep -a 'pages-after' || echo "(no pages-after lines from the self-test)"

section "Pages Only (round 9: the mode's prompt, the panel, the status label, replacement, references)"
grep -aE ' REQ-(EXPECT|INFO) [A-Z]* ?#[0-9]+ .*(Pages Only|page reference)' "$REPLAY_LOG" || echo "(no Pages Only lines from the replay server)"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (PAGESONLY|STATUS [^ ]+ [a-z-]+:|MENU [^ ]+ (Pages Only|chose Pages Only))' "$SELFTEST_LINES" || echo "(no Pages Only lines from the self-test)"

section "Claude's pages (replay server and self-test)"
grep -aE ' PAGES #| PAGES-SENT #| BEACON | REQ-EXPECT (PASS|FAIL) #[0-9]+ (page instructions|an earlier)' "$REPLAY_LOG" || echo "(no page lines from the replay server)"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (PAGES|WORKPAGE|OVERLAY|PANE|HEIGHT|FRACTION|PAINT|SCREEN|TWIN|BARS|TAB|MENU) ' "$SELFTEST_LINES" || echo "(no page lines from the self-test)"

section "Ambiguous layout (before/after a forced layout pass; Find baselines)"
grep -aE '^SKASK-SELFTEST t=[0-9.]+ (AMBIG |INFO [^ ]+ (transient: layout was dirty|ambiguous layout same as Find))' "$SELFTEST_LINES" | head -250 || true
grep -aqE '^SKASK-SELFTEST t=[0-9.]+ (AMBIG |INFO [^ ]+ (transient|ambiguous layout same))' "$SELFTEST_LINES" || echo "(no ambiguous layout seen)"

section "Auto Layout conflicts"
CONFLICTS=$(grep -ac 'Unable to simultaneously satisfy constraints' "$APP_ERR" 2>/dev/null || true)
CONFLICTS=${CONFLICTS:-0}
OSLOG_CONFLICTS=$(grep -ac 'satisfy constraints' "$OUT/oslog-layout.txt" 2>/dev/null || true)
OSLOG_CONFLICTS=${OSLOG_CONFLICTS:-0}
echo "conflict blocks in stderr: $CONFLICTS; matching unified-log entries: $OSLOG_CONFLICTS"
awk '
    /Unable to simultaneously satisfy constraints/ { inblock = 1; n = 0; blocks++; print "----- conflict " blocks " -----" }
    inblock { print; n++ }
    inblock && (/LAYOUT_CONSTRAINTS_NOT_SATISFIABLE/ || /visualizeConstraints/ || n >= 80) { inblock = 0; print "" }
' "$APP_ERR"
OTHER_LAYOUT=$(grep -aiE 'ambiguous|\[Layout\]|NSLayoutConstraint' "$APP_ERR" | grep -avc '^SKASK-SELFTEST' || true)
echo "other stderr lines mentioning layout/constraints/ambiguity: ${OTHER_LAYOUT:-0}"
grep -aiE 'ambiguous|\[Layout\]' "$APP_ERR" | grep -av '^SKASK-SELFTEST' | grep -av 'satisfy constraints' | head -40 || true
if [ "$OSLOG_CONFLICTS" != "0" ] && [ "$CONFLICTS" = "0" ]; then
    echo "----- unified log (stderr had none) -----"
    head -400 "$OUT/oslog-layout.txt"
fi

section "Full SKASK-SELFTEST log ($(wc -l < "$SELFTEST_LINES" | tr -d ' ') lines)"
cat "$SELFTEST_LINES"

section "SKAskSession lines (the session's own test-mode log)"
grep -a 'SKAskSession:' "$APP_ERR" || echo "(no SKAskSession: lines)"

section "Replay server log"
cat "$REPLAY_LOG"

section "Last 100 lines of the app's stderr other than SKASK-SELFTEST lines, and its stdout"
grep -av '^SKASK-SELFTEST' "$APP_ERR" | tail -100
echo "----- stdout (last 30 lines) -----"
tail -30 "$APP_OUT"

section "Crash reports and hang sample"
FOUND_CRASH=0
if [ -f "$OUT/start.marker" ]; then
    for DIR in "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports; do
        [ -d "$DIR" ] || continue
        while IFS= read -r F; do
            FOUND_CRASH=1
            echo "----- $F -----"
            head -250 "$F"
        done < <(find "$DIR" -type f -newer "$OUT/start.marker" -name '*Skim*' 2>/dev/null)
    done
fi
[ $FOUND_CRASH -eq 0 ] && echo "(no crash report for Skim since the launch)"
if [ -s "$OUT/hang-sample.txt" ]; then
    echo "----- sample of the hung app -----"
    head -400 "$OUT/hang-sample.txt"
fi
[ -s "$OUT/screencapture.log" ] && { echo "----- screencapture -----"; cat "$OUT/screencapture.log"; }

section "Snapshots (base64)"
# Page images as Claude received them (saved by the replay server as
# received/<request>-page-<label>.jpg): the figure page 7, the rotated page 8
# and one ordinary text page, downscaled to about 600 px, printed as
# sent-<request>-page-<label>.jpg. A blank, mirrored, upside-down, wrongly
# rotated or cropped rendering shows at a glance.
mkdir -p "$OUT/sent"
pick_received() { # pattern
    ls "$OUT"/received/$1 2>/dev/null | head -1
}
for SRC in "$(pick_received '*-page-7.jpg')" "$(pick_received '*-page-8.jpg')" \
           "$(ls "$OUT"/received/*-page-[1-6].jpg 2>/dev/null | head -1)"; do
    [ -n "$SRC" ] && [ -f "$SRC" ] || continue
    DST="$OUT/sent/sent-$(basename "$SRC")"
    if command -v sips > /dev/null 2>&1; then
        limit 20 sips -Z 600 -s format jpeg -s formatOptions 35 "$SRC" --out "$DST" > /dev/null 2>&1 || rm -f "$DST"
    elif [ "$(wc -c < "$SRC" | tr -d ' ')" -le 60000 ]; then
        cp "$SRC" "$DST"
    fi
    [ -f "$DST" ] || echo "(could not downscale $(basename "$SRC"))"
done
[ -n "$(ls "$OUT"/received/*.jpg 2>/dev/null | head -1)" ] || echo "(the replay server received no page images)"

# the real captures of the window, downscaled to 800 px (printed first)
mkdir -p "$OUT/screens-small"
for SRC in "$OUT"/screens/*.jpg; do
    [ -f "$SRC" ] || continue
    DST="$OUT/screens-small/$(basename "$SRC")"
    case "$SRC" in
        # captures of a region (the list, a bar's left end) are printed as taken
        *-screen-region-*) cp "$SRC" "$DST"; continue ;;
    esac
    if command -v sips > /dev/null 2>&1; then
        limit 20 sips -Z 800 -s format jpeg -s formatOptions 40 "$SRC" --out "$DST" > /dev/null 2>&1 || rm -f "$DST"
    elif [ "$(wc -c < "$SRC" | tr -d ' ')" -le 90000 ]; then
        cp "$SRC" "$DST"
    fi
    [ -f "$DST" ] || echo "(could not downscale $(basename "$SRC"))"
done

# at most about 500 KB of images in all (about 680 KB of base64): the real
# window captures, the typeset page, the whole-screen capture, the page
# images sent to Claude, then the in-app snapshots (which cannot show PDF
# content or the side pane) as long as there is room
# bytes of image files printed (as base64, about 4/3 as many characters);
# raised from 500,000 in round 8 for the figures page printed whole
BUDGET=${SKASK_PRINT_BUDGET:-1000000}
PRINTED=" "
# the newest features' images first (round 10's look: icons, the bars' left ends, a page open in light and dark, the list, the one-page document; then Pages Only, the figures page, the drag range, many pages, tools)
for F in "$OUT"/screens-small/*-screen-region-pages-used-*.jpg "$OUT"/screens-small/*-screen-region-pages-after-list-end-*.jpg "$OUT"/screens-small/*-screen-pages-after-page-open.jpg "$OUT"/snapshots/*-icon-sheet-*.png "$OUT"/screens-small/*-screen-region-*-left-end*.jpg "$OUT"/snapshots/*-icon-*-left-end-2x.png \
         "$OUT"/screens-small/*-screen-look-page-open-*.jpg "$OUT"/screens-small/*-screen-region-look-list-*.jpg "$OUT"/snapshots/*-look-list-2x-*.png "$OUT"/screens-small/*-screen-region-rows-two-claude-*.jpg "$OUT"/screens-small/*-screen-region-pages-tab-after-switch-revealed-*.jpg "$OUT"/screens-small/*-screen-region-rows-after-return-*.jpg "$OUT"/screens-small/*-screen-region-combined-tab-return-*.jpg "$OUT"/screens-small/*-screen-region-pages-only-two-rows.jpg \
         "$OUT"/screens-small/*-screen-one-page-document-cap.jpg "$OUT"/screens-small/*-screen-region-one-page-list.jpg \
         "$OUT"/snapshots/*-pages-only-references-typeset*.jpg "$OUT"/screens-small/*-screen-pages-only-*.jpg "$OUT"/snapshots/*-work-page-figures-*.jpg "$OUT"/screens-small/*-screen-pages-figures-*.jpg "$OUT"/screens-small/*-screen-answer-height-*.jpg "$OUT"/screens-small/*-screen-pages-many-*.jpg "$OUT"/screens-small/*-screen-tool-*.jpg "$OUT"/screens-small/*.jpg "$OUT"/snapshots/*-work-page-*.jpg "$OUT"/snapshots/99-*.jpg \
         "$OUT"/sent/*.jpg "$OUT"/snapshots/[0-9]*.jpg "$OUT"/snapshots/*.png; do
    [ -f "$F" ] || continue
    # the first globs repeat files of the later ones: print each once
    case "$PRINTED" in *" $F "*) continue ;; esac
    PRINTED="$PRINTED$F "
    SIZE=$(wc -c < "$F" | tr -d ' ')
    if [ "$SIZE" -gt "$BUDGET" ]; then
        echo "(skipping $(basename "$F"): $SIZE bytes, $BUDGET bytes of the budget left; the file is in the build-log artifact)"
        continue
    fi
    BUDGET=$((BUDGET - SIZE))
    echo "-----BEGIN SKASK SNAPSHOT $(basename "$F")-----"
    python3 -c 'import base64, sys, textwrap; print("\n".join(textwrap.wrap(base64.b64encode(open(sys.argv[1], "rb").read()).decode("ascii"), 76)))' "$F"
    echo "-----END SKASK SNAPSHOT-----"
done

# ---------------------------------------------------------------- verdict
if [ -z "$VERDICT" ]; then
    FINISHED=$(grep -a '^SKASK-SELFTEST-FINISHED' "$SELFTEST_LINES" | tail -1)
    ABORTED=$(grep -a '^SKASK-SELFTEST-ABORTED' "$SELFTEST_LINES" | tail -1)
    if [ -n "$FINISHED" ] && echo "$FINISHED" | grep -q 'verdict=PASS'; then
        VERDICT="ALL SCENARIOS PASSED (${FINISHED#SKASK-SELFTEST-FINISHED })"
    elif [ -n "$FINISHED" ]; then
        VERDICT="FINISHED WITH FAILURES (${FINISHED#SKASK-SELFTEST-FINISHED })"
    elif [ -n "$ABORTED" ]; then
        VERDICT="ABORTED ${ABORTED#SKASK-SELFTEST-ABORTED }"
    elif [ $WATCHDOG_FIRED -eq 1 ]; then
        VERDICT="HUNG (killed by the script after ${SCRIPT_TIMEOUT}s)"
    elif ! grep -aq 'BEGIN S00' "$SELFTEST_LINES"; then
        VERDICT="NO-SELFTEST-OUTPUT (app exit $APP_STATUS; SKAskSelfTest.m not compiled in, not activated, or the app died at launch)"
    else
        VERDICT="CRASHED (app exit $APP_STATUS before the self-test finished)"
    fi
fi
FAILS=$(grep -acE '^SKASK-SELFTEST t=[0-9.]+ FAIL ' "$SELFTEST_LINES" 2>/dev/null || true)
REQFAILS=$(grep -acE 'REQ-(CHECK|EXPECT) FAIL' "$REPLAY_LOG" 2>/dev/null || true)
REQUESTS=$(grep -ac ' REQUEST #' "$REPLAY_LOG" 2>/dev/null || true)
BEACONS=$(grep -ac ' BEACON ' "$REPLAY_LOG" 2>/dev/null || true)
echo
# a work page that reached the network is the one failure that must not be missed
if [ "${BEACONS:-0}" != "0" ]; then
    VERDICT="BEACON LEAK: ${BEACONS} request(s) for /beacon reached the replay server; $VERDICT"
fi
echo "SKASK SELFTEST VERDICT: $VERDICT; FAIL lines=${FAILS:-0}; autolayout conflicts=$CONFLICTS (unified log $OSLOG_CONFLICTS); requests=${REQUESTS:-0} request-format problems=${REQFAILS:-0}; beacons=${BEACONS:-0}; app exit=$APP_STATUS"
exit 0
