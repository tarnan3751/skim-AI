# Building Skim with Find and Ask

## On a Mac with Xcode

1. Open `Skim.xcodeproj`.
2. Pick the **Skim** scheme (target "Skim", the application) and "My Mac".
3. Product > Run (Cmd+R). This uses the Debug configuration; no Apple
   developer account is needed. The project sets no team or certificate. If
   Xcode reports a signing error for a target, set its Signing Certificate to
   "Sign to Run Locally" (Signing & Capabilities tab), or build from the
   command line as below.

From the command line, the same build that CI does:

```sh
xcodebuild -project Skim.xcodeproj -target Skim -configuration Release \
    SYMROOT="$PWD/build/ci" OBJROOT="$PWD/build/ci/obj" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    PROVISIONING_PROFILE_SPECIFIER= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ENABLE_USER_SCRIPT_SANDBOXING=NO build
sh FindAndAsk/tools/make-fork-build.sh build/ci/Release/Skim.app
```

The Release configuration runs `genstrings` and `ibtool` over the sources, which
rewrites `en.lproj/*.strings` in the working tree. Discard those changes
(`git checkout -- en.lproj`) unless you mean to keep them.

## Getting the app from GitHub Actions

Every push to `find-and-ask` runs `.github/workflows/find-and-ask.yml`.

1. Open the run under the repository's **Actions** tab and download the
   `Skim-FindAndAsk-<commit>.zip` artifact. (If the build failed, the compiler
   errors are printed at the end of the "Build Skim" step; the full log is the
   `xcodebuild-log-*` artifact.)
2. Double-click the zip. It contains `Skim (Find and Ask).app`.
3. The app is signed ad hoc, not by an identified developer, so Gatekeeper
   blocks it. Remove the quarantine attribute that the browser added:

   ```sh
   xattr -dr com.apple.quarantine "Skim (Find and Ask).app"
   ```

   or try to open it once, then click "Open Anyway" in System Settings >
   Privacy & Security.

This build is kept apart from official Skim:

- bundle identifier `net.sourceforge.skim-app.skim-findandask`, display name
  "Skim (Find and Ask)", bundle name `Skim (Find and Ask).app`, so it can sit
  next to an installed Skim;
- Sparkle's feed URL is removed and automatic checks are off, so it never
  updates itself to official Skim. "Check for Updates..." shows an error.
- Because the identifier differs, its preferences are separate from official
  Skim's (it starts with default settings). It still uses
  `~/Library/Application Support/Skim` (templates, scripts), and its Quick
  Look and Spotlight plug-ins duplicate official Skim's. Editors that talk to
  Skim by bundle identifier (SyncTeX `displayline`) will open official Skim.

These changes are made to the built copy only, by
`FindAndAsk/tools/make-fork-build.sh`; the project and `Info.plist` are
unchanged. Set `SKASK_BUNDLE_ID` / `SKASK_DISPLAY_NAME` to change them.

## Setting the API key

Find and Ask uses your own Anthropic API key (create one at
console.anthropic.com). Open a PDF, press **Cmd+Shift+F**, and either ask a
question (you are prompted for the key when none is stored) or choose
**Set API Key...** from the menu of the magnifying glass in the Ask field.
The key is stored in your login Keychain (item "Skim Find and Ask") and sent
only to api.anthropic.com. To remove it, delete that item in Keychain Access.

**Keychain prompts after updating:** ad-hoc signed builds get a new code
identity on every build, so after installing a newer build macOS asks again
whether Skim may use the "Skim Find and Ask" Keychain item. Click "Always
Allow" (you may need your login password). This is expected and does not
happen with a developer-signed build.

## Checking against the real API

CI calls the real API only when asked. With a repository secret named
`ANTHROPIC_API_KEY` (Settings, Secrets and variables, Actions), a push whose
head commit message contains `[livecheck]` runs
`FindAndAsk/tools/run-livecheck.sh` on the Mac runner: the six questions
below plus four that make Claude write pages with figures (F1 to F4), on
Opus, then a short pass on Sonnet. It prints `SKASK-LIVECHECK` lines, a
`FIGURE` line per figure, the source of any figure that fell back, token
usage per step, the typeset pages as snapshots, and `LIVECHECK VERDICT:`.
The key reaches that one step through the environment
(`-SKAskLiveCheckKeyFromEnvironment YES`), is held in memory only and is
never printed. It spends API usage on that key.

To check on your own Mac that the API accepts what the app sends, above all
the tool loop, run the built app from Terminal (it uses
the key stored in the Keychain and costs a few cents; macOS asks once
whether Skim may use the key):

```sh
"/Applications/Skim (Find and Ask).app/Contents/MacOS/Skim" -SKAskLiveCheck YES 2>&1 | grep SKASK-LIVECHECK
```

It builds a seven-page PDF in memory, asks six questions through
`SKAskSession` (plain, whole pages, a section, a drawing-only page, a
follow-up, Passages Only) and prints one `SKASK-LIVECHECK` line per step
and a `VERDICT` line. A warning means Claude did not do what the question
invited (for example it answered without fetching); a failure means the
API or the app rejected something, and the line carries the API's own
message and which request of the question it was. The key and the
document's text are never printed. `-SKAskLiveCheckPDF <path>` asks generic
questions about a file of yours instead; `-SKAskModel <id>` picks the
model; `-SKAskDebugLog YES` adds the session's log lines (drop the grep to
see them).

## Pure Foundation tests

The parts of Find and Ask that need only Foundation (chunking, BM25, SSE
parsing, request building, citation mapping, ...) have command-line tests.
Each manifest in `FindAndAsk/manifests/` tags these files `pure` and their
tests `test`.

```sh
make -C FindAndAsk/Tests test                          # all manifests
make -C FindAndAsk/Tests test AREAS="shared client"    # some manifests
make -C FindAndAsk/Tests test AREAS="shared client" FILTER=sse   # tests whose name contains "sse"
make -C FindAndAsk/Tests syntax                        # compile only (-fsyntax-only)
make -C FindAndAsk/Tests clean
```

- **macOS:** needs only Xcode or the Command Line Tools.
- **Linux:** needs clang with libobjc2 and gnustep-base built for it (the
  distribution's GNUstep packages use the GCC runtime, which has no ARC).
  `FindAndAsk/tools/build-linux-toolchain.sh` builds it into
  `/opt/skask-gnustep` (about 5 minutes); pass `GNUSTEP_PREFIX=...` to make
  if you installed it elsewhere. GNUstep differs from Apple Foundation in
  details such as `-description` output and JSON key order and escaping, so
  tests should compare parsed objects, not printed text.

## Adding new source files

Don't add Find and Ask files to the project by hand. List them in a manifest
(`FindAndAsk/manifests/<area>.txt`, format in `DESIGN.md`) and run:

```sh
python3 FindAndAsk/tools/add_to_xcodeproj.py --check   # show what would change
python3 FindAndAsk/tools/add_to_xcodeproj.py           # apply
```

It adds headers and sources to the "Find and Ask" group, compiles `source`
files in the Skim app target only, links any `framework` lines, and leaves
`test` files out. Running it again changes nothing. Use
`--project path/to/project.pbxproj` to try it on a copy. CI fails at the
"Check that every manifest file is in the Xcode project" step if you forgot
to run it.

## Self-test (the bar at runtime)

CI runs an in-app self-test of the Find and Ask bar after building
(step "Self-test" in the workflow). It drives the real bar of the built app
through about 58 scenarios (short and long answers, the height cap and its
drag handle, follow-ups, Esc, Done, swapping with the find bar, window
resizing, citations, API errors and retries, key events and menu commands,
page images, the side pane following the bar, Claude's pages in the tab and
in the overlay) against a local replay of the
Messages API, and prints to the job log what the bar did. The step never
fails the job; its last line is `SKASK SELFTEST VERDICT: ...` (it starts
with `ALL SCENARIOS PASSED` when every scenario passed).

A page Claude makes is hostile until proven otherwise, so one scenario
typesets a page that tries to reach the replay server's `/beacon` path in
two dozen ways; a single request there puts `BEACON LEAK` at the front of
the verdict line. Markers in a question tell the server what to expect of
the request: `SKEXPECT-PAGEPROMPT` / `SKEXPECT-NOPAGEPROMPT` (page
instructions in the system prompt) and `SKEXPECT-HISTORYPAGE` /
`SKEXPECT-NOHISTORYPAGE` (an earlier page still in the history), next to
the older `SKEXPECT-BRIEF`/`DEEP` and `SKEXPECT-PIX…` ones.

The page typesetter's web side has its own test, which needs only Chrome
and Python Playwright: `python3 FindAndAsk/Tests/pagekit/run_pagekit_tests.py`
(figures, the policy, hostile input, sample pages rendered to
`Tests/pagekit/out/`) and `python3 FindAndAsk/Tests/pagekit/tikz/run_tikz_tests.py`
(TikZ; `--quick` skips the four 15-second budget tests). The vendored
libraries are rebuilt from pinned npm versions by
`Tests/pagekit/update_vendor.sh` and `Tests/pagekit/tikz/update_tikzjax.sh`.

The self-test adds about 6 minutes to a run, so it runs only when asked:
put `[selftest]` anywhere in the message of the commit you push (the head
commit of the push), or start the workflow by hand (Actions, "Find and Ask
build", Run workflow) with the `selftest` box checked. Other pushes only
build and package the app. To run only some scenarios, which takes about a
minute instead of six, write `[selftest:name,name]` (for example
`[selftest:twin-bars,resize-small-while-streaming]`): each name is matched
as a substring of the scenario names the log prints (`Snn-name`), and the
setup, open and close scenarios always run. A scenario that needs a page
Claude made needs `page-one` in the list as well. Its output (app stderr, replay log, snapshots)
is also in the `xcodebuild-log-*` artifact, under `selftest/`.

Run it on a Mac (no API key, no Accessibility or Screen Recording
permission needed; a Skim window appears for about six minutes):

```sh
bash FindAndAsk/tools/run-selftest.sh build/ci/Release/Skim.app build/selftest
SKASK_SELFTEST_ONLY=long-answer,resize bash FindAndAsk/tools/run-selftest.sh build/ci/Release/Skim.app
```

Run it on the plain `Skim.app` that Xcode built, not on the renamed fork
build. The pieces:

- `FindAndAsk/tools/sse_replay_server.py`: answers `POST /v1/messages`
  with paced, canned streams in the documented event format, citing real
  sentences of the passages the app sent. The question picks the scenario
  (`SKTEST-LONG`, `SKTEST-E529`, ...; `--list` shows them all). It also
  checks each request against the documented format (`REQ-CHECK` lines).
- `FindAndAsk/SKAskSelfTest.m`: compiled into the app but inert unless
  the app is launched with `-SKAskSelfTest YES`. It uses only the bar's
  public contract (`showFindAskBar`, view identifiers, `remove:`,
  `cancelOperation:`).
- `FindAndAsk/Tests/selftest/selftest.pdf`: six text pages, one topic per
  page, a seventh page that is a bar chart drawn with PDF path operators
  (only a caption and axis labels as text), and an eighth page with
  `/Rotate 90` and a crop box away from the origin (a one-line ferry notice,
  "TOP" at the displayed top edge, an arrow to the displayed top left
  corner, red bars outside the crop box that must never show), made
  deterministically by `make_selftest_pdf.py`.

Page images: the replay server logs, for every request,
`IMAGES #n images=N [page=<label> bytes=<b> px=<w>x<h> long=<px> jpeg=ok|BAD] ...`
(it decodes the base64, checks the JPEG magic bytes and reads the size from
the SOF marker), and checks markers in the question: `SKEXPECT-PIX` (at
least one image, at most 6, each a valid JPEG with a long edge of
1300-1500 px, pages in order, none twice), `SKEXPECT-NOPIX` (none),
`SKEXPECT-PIXPAGE-<label>` (that page among them) and
`SKEXPECT-ONLYPIXPAGE-<label>` (exactly that page) and
`SKEXPECT-LANDSCAPE-<label>` (that page's image is wider than high), as
`REQ-EXPECT PASS|FAIL` lines. It saves every page image it receives as
`received/<request>-page-<label>.jpg`; the script prints three of them
(the figure page 7, the rotated page 8 and one text page), downscaled to
600 px, as snapshots named `sent-<request>-page-<label>.jpg`, so a blank,
mirrored, rotated or cropped rendering is visible in the log. The markers avoid the word "image" because the app treats it as a
visual question. The self-test asks the server what it saw (`PIX` lines)
and checks the footer "Pages shown to Claude" under the answer. Modes
Always and Never are set by changing the `-SKAskPageImagesMode` launch
argument in memory (the script starts the app with `-SKAskPageImagesMode 0`),
so the self-test never stores a mode in the preferences, also when run on
your own Mac (`MODE` lines).

What it prints, in order: the summary table, every `FAIL` line, Auto Layout
"Unable to simultaneously satisfy constraints" blocks, the full
`SKASK-SELFTEST` log (geometry every 100 ms, in window coordinates with the
origin at the window's top-left corner), the app's `SKAskSession:` lines,
the replay server's log, the rest of the app's stderr, any crash report,
and snapshots of the window as base64 JPEG between
`-----BEGIN SKASK SNAPSHOT name-----` and `-----END SKASK SNAPSHOT-----`
(decode with `base64 -D`).
