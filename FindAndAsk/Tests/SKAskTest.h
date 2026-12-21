//
//  SKAskTest.h
//  Skim - Find and Ask
//
//  A tiny self-registering test harness so the pure-Foundation parts of
//  Find and Ask can be tested from the command line without Xcode.
//
//      SKASK_TEST(chunker_keeps_page_ranges) {
//          SKAskAssertTrue(1 + 1 == 2);
//          SKAskAssertEqualObjects(@"a", @"a");
//      }
//

#import <Foundation/Foundation.h>

typedef void (*SKAskTestFunction)(void);

void SKAskRegisterTest(const char *name, const char *file, SKAskTestFunction function);
void SKAskTestFailure(const char *file, int line, NSString *message);

#define SKASK_TEST(name) \
    static void skask_test_##name(void); \
    __attribute__((constructor)) static void skask_register_##name(void) { \
        SKAskRegisterTest(#name, __FILE__, skask_test_##name); \
    } \
    static void skask_test_##name(void)

#define SKAskAssertTrue(condition) \
    do { if (!(condition)) SKAskTestFailure(__FILE__, __LINE__, @"expected true: " #condition); } while (0)

#define SKAskAssertFalse(condition) \
    do { if ((condition)) SKAskTestFailure(__FILE__, __LINE__, @"expected false: " #condition); } while (0)

#define SKAskAssertNotNil(object) \
    do { if ((object) == nil) SKAskTestFailure(__FILE__, __LINE__, @"expected non-nil: " #object); } while (0)

#define SKAskAssertNil(object) \
    do { if ((object) != nil) SKAskTestFailure(__FILE__, __LINE__, @"expected nil: " #object); } while (0)

#define SKAskAssertEqualObjects(a, b) \
    do { id skask_a = (a); id skask_b = (b); \
         if (!(skask_a == skask_b || [skask_a isEqual:skask_b])) \
             SKAskTestFailure(__FILE__, __LINE__, [NSString stringWithFormat:@"%s != %s  (%@ vs %@)", #a, #b, skask_a, skask_b]); } while (0)

#define SKAskAssertEqualInt(a, b) \
    do { long long skask_a = (long long)(a); long long skask_b = (long long)(b); \
         if (skask_a != skask_b) \
             SKAskTestFailure(__FILE__, __LINE__, [NSString stringWithFormat:@"%s != %s  (%lld vs %lld)", #a, #b, skask_a, skask_b]); } while (0)

#define SKAskAssertEqualDouble(a, b, accuracy) \
    do { double skask_a = (double)(a); double skask_b = (double)(b); double skask_d = skask_a - skask_b; \
         if (skask_d < 0) skask_d = -skask_d; \
         if (skask_d > (accuracy)) \
             SKAskTestFailure(__FILE__, __LINE__, [NSString stringWithFormat:@"%s != %s  (%g vs %g)", #a, #b, skask_a, skask_b]); } while (0)

#define SKAskFail(message) SKAskTestFailure(__FILE__, __LINE__, (message))
