//
//  SKAskTestMain.m
//  Skim - Find and Ask
//
//  Runs every test registered with SKASK_TEST. Exit status 1 if any failed.
//  Usage: skask-tests [substring-of-test-name]
//

#import "SKAskTest.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SKASK_MAX_TESTS 2048

typedef struct {
    const char *name;
    const char *file;
    SKAskTestFunction function;
} SKAskTestEntry;

static SKAskTestEntry skaskTests[SKASK_MAX_TESTS];
static int skaskTestCount = 0;
static int skaskCurrentFailures = 0;

void SKAskRegisterTest(const char *name, const char *file, SKAskTestFunction function) {
    if (skaskTestCount < SKASK_MAX_TESTS) {
        skaskTests[skaskTestCount].name = name;
        skaskTests[skaskTestCount].file = file;
        skaskTests[skaskTestCount].function = function;
        skaskTestCount++;
    }
}

void SKAskTestFailure(const char *file, int line, NSString *message) {
    const char *base = strrchr(file, '/');
    skaskCurrentFailures++;
    fprintf(stderr, "    %s:%d: %s\n", base ? base + 1 : file, line, [message UTF8String]);
}

int main(int argc, const char *argv[]) {
    int failedTests = 0, runTests = 0, i;
    const char *filter = argc > 1 ? argv[1] : NULL;
    for (i = 0; i < skaskTestCount; i++) {
        if (filter && strstr(skaskTests[i].name, filter) == NULL)
            continue;
        skaskCurrentFailures = 0;
        runTests++;
        @autoreleasepool {
            @try {
                skaskTests[i].function();
            } @catch (id exception) {
                SKAskTestFailure(skaskTests[i].file, 0, [NSString stringWithFormat:@"uncaught exception: %@", exception]);
            }
        }
        if (skaskCurrentFailures > 0) {
            failedTests++;
            fprintf(stderr, "FAIL  %s\n", skaskTests[i].name);
        } else {
            printf("ok    %s\n", skaskTests[i].name);
        }
    }
    printf("\n%d tests, %d failed\n", runTests, failedTests);
    return failedTests == 0 ? 0 : 1;
}
