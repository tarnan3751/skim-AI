//
//  SKAskBM25Tests.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskTest.h"
#import "SKAskBM25Index.h"

#define SKAskTokens(string) [SKAskBM25Index tokensForString:(string)]
#define SKAskList(...) [NSArray arrayWithObjects:__VA_ARGS__, nil]

SKASK_TEST(bm25_tokens_fold_and_drop_stopwords) {
    SKAskAssertEqualObjects(SKAskTokens(@"What is the difference between a Mutex and a Semaphore?"), SKAskList(@"differenc", @"mutex", @"semaphor"));
    SKAskAssertEqualObjects(SKAskTokens(@"Café NAÏVE résumé"), SKAskList(@"cafe", @"naiv", @"resum"));
    // decomposed input folds the same way as precomposed
    SKAskAssertEqualObjects(SKAskTokens(@"Café"), SKAskList(@"cafe"));
    // ligatures and full-width forms from PDFs
    SKAskAssertEqualObjects(SKAskTokens(@"ﬁle eﬀect ＡＢＣ"), SKAskList(@"file", @"effect", @"abc"));
    SKAskAssertEqualObjects(SKAskTokens(@""), [NSArray array]);
    SKAskAssertEqualObjects(SKAskTokens(@"the of and, a: an!"), [NSArray array]);
    SKAskAssertEqualObjects(SKAskTokens(@"x86 C++ 3.14"), SKAskList(@"x86", @"c", @"3", @"14"));
    SKAskAssertEqualObjects(SKAskTokens(@"don't mutex's"), SKAskList(@"mutex"));
}

SKASK_TEST(bm25_light_stemmer) {
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"mutexes"], [SKAskBM25Index stemForToken:@"mutex"]);
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"semaphores"], [SKAskBM25Index stemForToken:@"semaphore"]);
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"policies"], [SKAskBM25Index stemForToken:@"policy"]);
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"classes"], @"class");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"branches"], @"branch");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"caches"], [SKAskBM25Index stemForToken:@"cache"]);
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"threads"], @"thread");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"process"], @"process");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"status"], @"status");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"analysis"], @"analysis");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"bus"], @"bus");
    SKAskAssertEqualObjects([SKAskBM25Index stemForToken:@"étés"], @"étés"); // non-ASCII untouched
}

SKASK_TEST(bm25_hyphenation_across_lines) {
    SKAskAssertEqualObjects([SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:@"an exam-\nple of syn-  \r\n  chronization"], @"an example of synchronization");
    // a real hyphen in running text, or before a capital, is kept
    SKAskAssertEqualObjects([SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:@"well-known and Smith-\nJones"], @"well-known and Smith-\nJones");
    SKAskAssertEqualObjects([SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:@"soft­\nhyphen"], @"softhyphen");
    SKAskAssertEqualObjects([SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:@"end-"], @"end-");
    SKAskAssertEqualObjects(SKAskTokens(@"Deadlock avoid-\nance"), SKAskList(@"deadlock", @"avoidanc"));
    SKAskAssertEqualObjects(SKAskTokens(@"well-known"), SKAskList(@"well", @"known"));
}

SKASK_TEST(bm25_cjk_bigrams) {
    SKAskAssertEqualObjects(SKAskTokens(@"互斥锁"), SKAskList(@"互斥", @"斥锁"));
    SKAskAssertEqualObjects(SKAskTokens(@"锁 mutex"), SKAskList(@"锁", @"mutex"));
    SKAskAssertEqualObjects(SKAskTokens(@"Блокировка"), SKAskList(@"блокировка"));
}

SKASK_TEST(bm25_best_chunk_ranks_first) {
    NSArray *documents = SKAskList(
        @"The scheduler picks the next thread to run from the ready queue.",
        @"A mutex provides mutual exclusion: only the thread that locked the mutex may unlock it. A semaphore is a counter; any thread may signal a semaphore. This is the key difference between them.",
        @"What is the meaning of this? It is what it is, and that is that, which is why it was what it was.",
        @"Semaphores were introduced by Dijkstra.",
        @"Page tables map virtual addresses to physical frames.");
    SKAskBM25Index *index = [[SKAskBM25Index alloc] initWithDocuments:documents progress:nil shouldCancel:nil];
    NSArray *ranked = [index rankedDocumentsForQuery:@"What is the difference between a mutex and a semaphore?" limit:10];
    SKAskAssertNotNil(index);
    SKAskAssertEqualInt([index documentCount], 5);
    SKAskAssertTrue([ranked count] >= 2);
    SKAskAssertEqualObjects([ranked firstObject], [NSNumber numberWithUnsignedInteger:1]);
    // the stopword-heavy document never matches
    SKAskAssertFalse([ranked containsObject:[NSNumber numberWithUnsignedInteger:2]]);
    SKAskAssertTrue([ranked containsObject:[NSNumber numberWithUnsignedInteger:3]]);
    ranked = [index rankedDocumentsForQuery:@"page tables" limit:10];
    SKAskAssertEqualObjects(ranked, SKAskList([NSNumber numberWithUnsignedInteger:4]));
    SKAskAssertEqualInt([[index rankedDocumentsForQuery:@"what is it?" limit:10] count], 0);
    SKAskAssertEqualInt([[index rankedDocumentsForQuery:@"zebra" limit:10] count], 0);
}

SKASK_TEST(bm25_rare_terms_outweigh_common_ones) {
    NSMutableArray *documents = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 50; i++)
        [documents addObject:[NSString stringWithFormat:@"Memory is managed by the kernel. Section %lu covers memory.", (unsigned long)i]];
    [documents addObject:@"Thrashing happens when the kernel spends its time paging."];
    SKAskBM25Index *index = [[SKAskBM25Index alloc] initWithDocuments:documents progress:nil shouldCancel:nil];
    NSArray *ranked = [index rankedDocumentsForQuery:@"memory thrashing" limit:5];
    SKAskAssertEqualObjects([ranked firstObject], [NSNumber numberWithUnsignedInteger:50]);
    double scores[51];
    SKAskAssertEqualInt([index getScores:scores forQuery:@"how does memory thrashing work?"], 3);
    SKAskAssertTrue(scores[50] > scores[0]);
}

SKASK_TEST(bm25_finds_hyphenated_words) {
    NSArray *documents = SKAskList(@"Deadlock avoid-\nance requires knowing future requests.", @"Deadlock detection runs periodically.");
    SKAskBM25Index *index = [[SKAskBM25Index alloc] initWithDocuments:documents progress:nil shouldCancel:nil];
    SKAskAssertEqualObjects([index rankedDocumentsForQuery:@"avoidance" limit:5], SKAskList([NSNumber numberWithUnsignedInteger:0]));
}

SKASK_TEST(bm25_containment) {
    NSArray *documents = SKAskList(@"alpha beta gamma delta", @"alpha beta gamma delta epsilon zeta", @"omega", @"");
    SKAskBM25Index *index = [[SKAskBM25Index alloc] initWithDocuments:documents progress:nil shouldCancel:nil];
    SKAskAssertEqualDouble([index containmentOfDocument:0 inDocument:1], 1.0, 1e-9);
    SKAskAssertEqualDouble([index containmentOfDocument:1 inDocument:0], 4.0 / 6.0, 1e-9);
    SKAskAssertEqualDouble([index containmentOfDocument:2 inDocument:0], 0.0, 1e-9);
    SKAskAssertEqualDouble([index containmentOfDocument:3 inDocument:0], 0.0, 1e-9);
    SKAskAssertEqualInt([index distinctTermCountOfDocument:1], 6);
    SKAskAssertEqualInt([index distinctTermCountOfDocument:3], 0);
}

SKASK_TEST(bm25_cancellation_and_progress) {
    NSMutableArray *documents = [NSMutableArray array];
    NSUInteger i;
    __block double last = -1.0;
    __block BOOL monotonic = YES;
    for (i = 0; i < 500; i++)
        [documents addObject:@"some words here"];
    SKAskBM25Index *index = [[SKAskBM25Index alloc] initWithDocuments:documents progress:^(double fraction){
        if (fraction < last)
            monotonic = NO;
        last = fraction;
    } shouldCancel:nil];
    SKAskAssertNotNil(index);
    SKAskAssertTrue(monotonic);
    SKAskAssertEqualDouble(last, 1.0, 1e-9);
    index = [[SKAskBM25Index alloc] initWithDocuments:documents progress:nil shouldCancel:^BOOL{ return YES; }];
    SKAskAssertNil(index);
}

SKASK_TEST(bm25_empty_index) {
    SKAskBM25Index *index = [[SKAskBM25Index alloc] initWithDocuments:[NSArray array] progress:nil shouldCancel:nil];
    SKAskAssertNotNil(index);
    SKAskAssertEqualInt([[index rankedDocumentsForQuery:@"anything" limit:5] count], 0);
}
