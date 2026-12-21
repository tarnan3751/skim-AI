//
//  SKAskCitationMapper.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskChunk, SKAskCitation;

/// Maps a citation returned by the Messages API back to the page text.
/// Pure Foundation.
///
/// Each retrieved chunk is sent as its own plain-text document (see
/// SKAskRequestBuilder), so the API's `document_index` is the index into the
/// array of chunks that were sent. Inside the chunk, the cited passage is
/// located by searching for `cited_text` rather than by trusting
/// `start_char_index`/`end_char_index`, whose unit (UTF-16 code units or
/// Unicode scalars) the docs do not specify; the start index is used only to
/// choose between several identical occurrences.
@interface SKAskCitationMapper : NSObject

/// The range of `citedText` inside `chunkText`, in UTF-16 units:
///  1. exact (literal) match;
///  2. match ignoring Unicode canonical-equivalence differences;
///  3. match of the text with leading/trailing whitespace trimmed;
///  4. match ignoring all whitespace, soft hyphens and zero-width characters
///     (the range then runs from the first to the last matched character).
/// When the text occurs more than once, the occurrence nearest to
/// `locationHint` wins (pass NSNotFound for no hint).
/// Returns {NSNotFound, 0} when the text cannot be located or is empty.
/// A found range always lies inside `chunkText`.
+ (NSRange)rangeOfCitedText:(NSString *)citedText inText:(NSString *)chunkText locationHint:(NSUInteger)locationHint;

/// Builds the SKAskCitation for one API citation object (a dictionary as
/// decoded from JSON, e.g. {"type":"char_location","cited_text":...,
/// "document_index":0,"start_char_index":..,"end_char_index":..}).
/// `documentChunks[i]` is the chunk sent as document i. Returns nil when
/// the citation does not refer to one of those documents. When the cited
/// text cannot be located, the citation covers the whole chunk. The page
/// range never leaves the chunk.
+ (nullable SKAskCitation *)citationForAPICitation:(NSDictionary *)citation
                                    documentChunks:(NSArray<SKAskChunk *> *)documentChunks
                                       answerRange:(NSRange)answerRange;

/// The same, also for `search_result_location` citations of text a tool
/// returned: `searchResultSources[i]` holds the passages of search_result i
/// of the request (one SKAskChunk per text block of its content, text exactly
/// the block's, pageRange locating it), or NSNull for a result that must not
/// be cited (the note). The cited blocks [start_block_index,
/// end_block_index) give the page range directly; blocks on different
/// pages cite the first block's page. Other citation types go to the method
/// above.
+ (nullable SKAskCitation *)citationForAPICitation:(NSDictionary *)citation
                                    documentChunks:(NSArray<SKAskChunk *> *)documentChunks
                               searchResultSources:(nullable NSArray *)searchResultSources
                                       answerRange:(NSRange)answerRange;

@end

NS_ASSUME_NONNULL_END
