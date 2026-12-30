#import <Foundation/Foundation.h>
#import "SMTModels.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * Immutable snapshot of a comic's pinned Story Context ("Hồ sơ bộ truyện").
 * Always anchored at the very top of System Prompt so genre, tone, glossary, and pronouns never drift.
 */
@interface SMTStoryContext : NSObject <NSCopying>

@property (nonatomic, copy) NSString *comicId;
@property (nonatomic, copy) NSString *comicTitle;

/// Genre preset key ("auto", "action_system", "murim_cultivation", "school_slice",
/// "romance_drama", "fantasy_isekai", "thriller_noir", "mature_18") or custom string
@property (nonatomic, copy) NSString *genre;
/// Auto-detected genre locked on the first dialogue page when genre == "auto" (first-write-wins)
@property (nonatomic, copy) NSString *lockedDetectedGenre;

/// Tone preset key ("auto", "natural_comic", "casual_street", "archaic_wuxia",
/// "polite_emotional", "bold_intimate") or custom string
@property (nonatomic, copy) NSString *tone;
/// Auto-detected tone locked on the first dialogue page when tone == "auto" (first-write-wins)
@property (nonatomic, copy) NSString *lockedDetectedTone;

/// User-locked glossary ("원문 = Tên/Thuật ngữ Tiếng Việt", newline-separated)
@property (nonatomic, copy) NSString *userGlossary;
/// User-locked character pronoun table ("Nhân vật A -> Nhân vật B: Xưng - Hô", newline-separated)
@property (nonatomic, copy) NSString *userPronouns;

/// Append-only (first-write-wins) auto-extracted glossary & pronouns for this comic_id
@property (nonatomic, copy) NSArray<NSString *> *learnedGlossary;
@property (nonatomic, copy) NSArray<NSString *> *learnedPronouns;
/// Latest 1-2 sentence scene & speaker relationship summary carried across chapters of this comic_id
@property (nonatomic, copy) NSString *latestSceneSummary;

- (NSString *)resolvedGenreDescription;
- (NSString *)resolvedToneDescription;
- (NSString *)pinnedSystemPromptBlock;
- (NSString *)contextFingerprint;
- (NSDictionary *)toDictionary;

@end

/**
 * Immutable per-page request context bound strictly to (comic_id, chapter_id, page_index).
 * Guarantees zero shared mutable history across parallel/async translation requests.
 */
@interface SMTPageTranslationContext : NSObject

@property (nonatomic, copy) NSString *comicId;
@property (nonatomic, copy) NSString *comicTitle;
@property (nonatomic, copy) NSString *chapterId;
@property (nonatomic, assign) NSInteger pageIndex;
@property (nonatomic, copy) NSString *pageId;

/// Immutable snapshot of the comic's Story Context taken before request execution
@property (nonatomic, strong) SMTStoryContext *storyContext;

/// Read-only sliding window text covering ONLY 1-2 preceding pages of the exact same (comic_id, chapter_id)
@property (nonatomic, copy) NSString *slidingWindowReference;

/// Whether AI should emit optional context_notes to lock initial genre/tone or append newly seen proper nouns/pronouns
@property (nonatomic, assign) BOOL wantsContextNotes;

@end

/**
 * Thread-safe manager isolating Story Context by `comic_id` and Sliding Window by `(comic_id, chapter_id)` + `page_index`.
 */
@interface SMTContextStore : NSObject

+ (instancetype)shared;

+ (NSString *)normalizeComicId:(nullable NSString *)rawComicId fallbackPageURL:(nullable NSString *)pageURL;
+ (NSString *)normalizeChapterId:(nullable NSString *)rawChapterId fallbackPageURL:(nullable NSString *)pageURL;
+ (NSString *)canonicalPageIdForChapterId:(NSString *)chapterId
                                pageIndex:(NSInteger)pageIndex
                           explicitPageId:(nullable NSString *)explicitPageId;

/// Atomically snapshots Story Context + preceding dialogue sliding window (bridging from prevChapterId when starting/prefetching a new chapter)
- (SMTPageTranslationContext *)preparePageContextForComicId:(nullable NSString *)rawComicId
                                                 comicTitle:(nullable NSString *)comicTitle
                                                  chapterId:(nullable NSString *)rawChapterId
                                                  pageIndex:(NSInteger)pageIndex
                                             explicitPageId:(nullable NSString *)explicitPageId
                                                    pageURL:(nullable NSString *)pageURL
                                                   settings:(SMTSettingsManager *)settings;

- (SMTPageTranslationContext *)preparePageContextForComicId:(nullable NSString *)rawComicId
                                                 comicTitle:(nullable NSString *)comicTitle
                                                  chapterId:(nullable NSString *)rawChapterId
                                              prevChapterId:(nullable NSString *)rawPrevChapterId
                                                  pageIndex:(NSInteger)pageIndex
                                             explicitPageId:(nullable NSString *)explicitPageId
                                                    pageURL:(nullable NSString *)pageURL
                                                   settings:(SMTSettingsManager *)settings;

/// Returns YES if this comic/chapter already has locked pronouns or preceding translated dialogue lines to anchor parallel waves
- (BOOL)hasEstablishedContextForComicId:(nullable NSString *)rawComicId
                              chapterId:(nullable NSString *)rawChapterId
                          prevChapterId:(nullable NSString *)rawPrevChapterId
                                pageURL:(nullable NSString *)pageURL;

/// Atomically records a completed page into the isolated (comicId, chapterId) sliding window at `pageIndex`
/// and applies first-write-wins Story Context locking if `contextNotes` is provided.
- (void)recordCompletedPage:(SMTPageTranslationContext *)pageCtx
                     blocks:(NSArray<SMTTextBlock *> *)blocks
               contextNotes:(nullable NSDictionary *)contextNotes
          allowAutoLearning:(BOOL)allowAutoLearning;

/// Reads current Story Context snapshot for UI display
- (SMTStoryContext *)storyContextForComicId:(nullable NSString *)rawComicId
                                 comicTitle:(nullable NSString *)comicTitle
                                    pageURL:(nullable NSString *)pageURL;

/// Number of completed pages currently held in the isolated (comicId, chapterId) sliding window
- (NSUInteger)windowPageCountForComicId:(nullable NSString *)rawComicId
                              chapterId:(nullable NSString *)rawChapterId
                                pageURL:(nullable NSString *)pageURL;

/// Saves user-edited Story Context for `comicId` and clears active chapter window so re-translation starts clean
- (SMTStoryContext *)updateUserStoryContext:(NSDictionary *)dict
                                 forComicId:(nullable NSString *)rawComicId
                                  chapterId:(nullable NSString *)rawChapterId
                                    pageURL:(nullable NSString *)pageURL;

/// Resets Story Context for `comicId` (either learned-only or full profile) and clears chapter sliding window
- (SMTStoryContext *)resetStoryContextForComicId:(nullable NSString *)rawComicId
                                       chapterId:(nullable NSString *)rawChapterId
                                         pageURL:(nullable NSString *)pageURL
                                clearLearnedOnly:(BOOL)clearLearnedOnly;

/// Clears ONLY the sliding window of a specific (comicId, chapterId) (e.g., on manual page re-translate)
- (void)clearChapterWindowForComicId:(nullable NSString *)rawComicId
                           chapterId:(nullable NSString *)rawChapterId
                             pageURL:(nullable NSString *)pageURL;

@end

NS_ASSUME_NONNULL_END
