//
//  SKAskLiveCheck.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  A check of Find and Ask against the REAL Anthropic API with the key the
//  user stored in the Keychain, for the one thing CI cannot test: what the
//  live API accepts (the tool loop with thinking blocks above all). Nobody
//  on the team has a key; the user runs this from Terminal and pastes the
//  output back:
//
//    "/Applications/Skim (Find and Ask).app/Contents/MacOS/Skim" -SKAskLiveCheck YES 2>&1 | grep SKASK-LIVECHECK
//
//  Completely inert unless launched with `-SKAskLiveCheck YES` (launch
//  argument only; a stored default is ignored). Then, once the app has
//  finished launching, it builds a small test PDF in memory, asks a fixed
//  series of questions through SKAskSession's public API, prints one line
//  per step on stderr (every line starts with "SKASK-LIVECHECK"), a final
//  "SKASK-LIVECHECK VERDICT:" line, and quits with:
//    0 PASS, 1 PASS WITH WARNINGS, 2 FAIL, 3 NOT RUN (refused, or the key
//    was rejected), 4 ABORTED (the whole run overran its time limit).
//  No window is opened on purpose and none is needed. It never prints the
//  key or document text (answers: first 80 characters only) and writes no
//  files: the settings it changes for the run live only in the in-memory
//  launch-argument domain and are put back before it quits.
//
//  Other launch arguments:
//    -SKAskLiveCheckPDF <path>       ask about this PDF instead (generic
//                                    questions, no content checks)
//    -SKAskLiveCheckTimeout <secs>   limit per question (default 180)
//    -SKAskModel <model id>          (the app's own setting) try another model
//    -SKAskDebugLog YES              (the app's own setting) the session's
//                                    diagnostic log (requests, tool calls,
//                                    usage; never content or the key),
//                                    NSLog lines with "SKAskSession:"; keep
//                                    both with
//                                    2>&1 | grep -E 'SKASK-LIVECHECK|SKAskSession:'
//                                    A FAIL or WARN verdict gives that command.
//
//  Refuses to run together with -SKAskSelfTest or -SKAskTestEndpoint, or
//  without a stored key.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SKAskLiveCheck : NSObject
@end

NS_ASSUME_NONNULL_END
