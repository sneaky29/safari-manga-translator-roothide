#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "SMTModels.h"

NS_ASSUME_NONNULL_BEGIN

@interface SMTImageProcessor : NSObject

+ (instancetype)shared;

/// Runs iOS 16 Apple Vision OCR (with automatic tall-strip tiling & speech-bubble line clustering)
- (NSArray<SMTTextBlock *> *)detectTextBlocksInImage:(UIImage *)image
                                            settings:(SMTSettingsManager *)settings;

- (NSArray<SMTTextBlock *> *)detectTextBlocksInImage:(UIImage *)image
                                            settings:(SMTSettingsManager *)settings
                                        pageLangHint:(nullable NSString *)pageLangHint;

/// Cleans original text via morphological harmonic inpainting and typesets Vietnamese comic text
- (nullable NSString *)renderTranslatedBlocks:(NSArray<SMTTextBlock *> *)blocks
                                    ontoImage:(UIImage *)image
                                     settings:(SMTSettingsManager *)settings;

/// Full end-to-end pipeline for a single image
- (void)processMangaImageWithParams:(NSDictionary *)params
                            cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                         completion:(void (^)(NSDictionary *result))completion;

/// Turbo Multi-Page Batch Pipeline: parallel download & A12Z Vision OCR -> 1 unified AI batch request -> parallel C inpaint & typeset!
- (void)processMangaImageBatchWithParams:(NSDictionary *)params
                                 cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                              completion:(void (^)(NSDictionary *result))completion;

/// HyperTurbo Whole-Chapter Streaming Pipeline:
/// - 0ms O(1) ImageCache + No-Text/OCR Cache sweep
/// - 24-conn HTTP/2 parallel download -> non-blocking 6-core Priority Neural Engine OCR pool
/// - Instant Express Viewport dispatch + 6-way parallel Dense Mega-Batches (11 text pages / ~35 raw slices per LLM call)
/// - Streams each finished page back to Safari DOM via `onItemReady` the exact millisecond it renders!
- (void)processChapterHyperStreamWithParams:(NSDictionary *)params
                                    cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                                onItemReady:(void (^)(NSDictionary *itemResult))onItemReady
                                 completion:(void (^)(NSDictionary *summary))completion;

- (void)cancelStreamWithId:(nullable NSString *)streamId;
- (void)cancelAllStreams;

@end

NS_ASSUME_NONNULL_END
