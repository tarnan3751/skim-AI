//
//  SKAskBM25Index.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern const double SKAskBM25K1; // 1.2
extern const double SKAskBM25B;  // 0.75

/// Pure Foundation keyword index with Okapi BM25 scoring. Immutable once
/// built; queries are safe from any thread.
///
/// Tokens: Unicode letters, marks and digits; case and diacritics folded and
/// compatibility forms (ligatures, full-width forms) decomposed; words broken
/// across lines with a hyphen ("exam-\nple") joined; a small English stopword
/// list removed; a light English plural/final-e stemmer applied; Han, kana
/// runs (which have no spaces) indexed as character bigrams.
@interface SKAskBM25Index : NSObject

/// Returns nil only when `shouldCancel` returned YES. `progress` gets 0...1.
- (nullable instancetype)initWithDocuments:(NSArray<NSString *> *)documents
                                  progress:(nullable void (^)(double fraction))progress
                              shouldCancel:(nullable BOOL (^)(void))shouldCancel NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) NSUInteger documentCount;
@property (nonatomic, readonly) NSUInteger termCount;
@property (nonatomic, readonly) double averageDocumentLength;

/// Fills `scores` (documentCount doubles, overwritten) with BM25 scores and
/// returns the number of distinct usable query terms (after stopwords), found
/// in the index or not. 0 means the query has nothing to search for.
- (NSUInteger)getScores:(double *)scores forQuery:(NSString *)query;

/// Document indexes with a positive score, best first (ties in index order),
/// at most `limit` of them.
- (NSArray<NSNumber *> *)rankedDocumentsForQuery:(NSString *)query limit:(NSUInteger)limit;

/// Fraction of the distinct terms of document `a` that also occur in
/// document `b` (0 when `a` has no terms).
- (double)containmentOfDocument:(NSUInteger)a inDocument:(NSUInteger)b;
/// Number of distinct terms in a document.
- (NSUInteger)distinctTermCountOfDocument:(NSUInteger)document;

/// The analysed tokens of a string, in order, as indexed and queried.
+ (NSArray<NSString *> *)tokensForString:(NSString *)string;
/// Joins words hyphenated across a line break ("exam-\nple" -> "example")
/// when the continuation starts with a lowercase letter.
+ (NSString *)stringByJoiningHyphenatedLineBreaksInString:(NSString *)string;
+ (BOOL)isStopword:(NSString *)token;
+ (NSString *)stemForToken:(NSString *)token;

@end

NS_ASSUME_NONNULL_END
