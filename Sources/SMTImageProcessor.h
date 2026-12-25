#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "SMTModels.h"

NS_ASSUME_NONNULL_BEGIN

@interface SMTImageProcessor : NSObject

+ (instancetype)shared;

/// Runs iOS 16 Apple Vision OCR (with automatic tall-strip tiling & speech-bubble line clustering)
- (NSArray<SMTTextBlock *> *)detectTextBlocksInImage:(UIImage *)image
                                            settings:(SMTSettingsManager *)settings;

/// Cleans original text via morphological harmonic inpainting and typesets Vietnamese comic text
- (nullable NSString *)renderTranslatedBlocks:(NSArray<SMTTextBlock *> *)blocks
                                    ontoImage:(UIImage *)image
                                     settings:(SMTSettingsManager *)settings;

/// Full end-to-end pipeline for a single image (checks cache -> download -> OCR/Vision -> translate -> inpaint & typeset -> cache)
- (void)processMangaImageWithParams:(NSDictionary *)params
                            cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                         completion:(void (^)(NSDictionary *result))completion;

@end

NS_ASSUME_NONNULL_END
