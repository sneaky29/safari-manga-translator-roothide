#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import "SMTModels.h"
#import "SMTContextStore.h"

NS_ASSUME_NONNULL_BEGIN

@interface SMTTranslatorService : NSObject

+ (instancetype)shared;

/// Downloads image bytes using Safari's active cookies & Referer (bypasses CORS/Cloudflare/Hotlink)
- (void)fetchImageWithURL:(nullable NSString *)urlString
               base64Data:(nullable NSString *)base64Data
                  pageURL:(nullable NSString *)pageURL
                userAgent:(nullable NSString *)userAgent
                  cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
               completion:(void (^)(UIImage * _Nullable image, NSString * _Nullable error))completion;

/// Translates pre-OCR'd text blocks using pinned Story Context, 1-2 page Sliding Window, and strict (page_id, bubble_id) JSON validation
- (void)translateBlocks:(NSArray<SMTTextBlock *> *)blocks
            pageContext:(SMTPageTranslationContext *)pageCtx
               settings:(SMTSettingsManager *)settings
             completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Full Multimodal AI Vision: sequential top-to-bottom tile translation with pinned Story Context & strict page_id verification
- (void)detectAndTranslateImageWithAIVision:(UIImage *)image
                                pageContext:(SMTPageTranslationContext *)pageCtx
                                   settings:(SMTSettingsManager *)settings
                                 completion:(void (^)(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable error))completion;

/// Validates Grok / Gemini / Custom API key from Settings UI
- (void)verifyApiKeyWithSettings:(SMTSettingsManager *)settings
                      completion:(void (^)(BOOL valid, NSString *message))completion;

/// Lists live available models from Grok / Gemini / Custom API key
- (void)fetchAvailableModelsWithSettings:(SMTSettingsManager *)settings
                              completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
