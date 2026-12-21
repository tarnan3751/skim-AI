//
//  SKAskSelfTest.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  An in-process self-test of the Find and Ask bar, for CI. Completely inert
//  unless the app is launched with the argument `-SKAskSelfTest YES` (launch
//  argument only; a stored default is ignored). Then, once the app has
//  finished launching, it drives the real bar of the first document window
//  through a scripted list of scenarios, against the local replay server
//  given with `-SKAskTestEndpoint`, logs geometry and invariant checks to
//  stderr (lines starting with "SKASK-SELFTEST"), writes a few snapshots and
//  quits. See BUILDING.md, "Self-test".
//
//  Other launch arguments:
//    -SKAskSelfTestOutput <dir>     where snapshots go (default: $TMPDIR/skask-selftest)
//    -SKAskSelfTestPDF <path>       PDF to open if no document window appears
//    -SKAskSelfTestTimeout <secs>   overall limit (default 540)
//    -SKAskSelfTestOnly <a,b,...>   run only scenarios whose name contains one of these
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SKAskSelfTest : NSObject
@end

NS_ASSUME_NONNULL_END
