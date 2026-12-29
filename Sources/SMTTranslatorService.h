#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import "SMTModels.h"
#import "SMTContextStore.h"

NS_ASSUME_NONNULL_BEGIN

@interface SMTBatchPageUnit : NSObject
@property (nonatomic, strong) SMTPageTranslationContext *pageContext;
@property (nonatomic, strong) NSArray<SMTTextBlock *> *blocks;
@end

@interface SMTTranslatorService : NSObject

+ (instancetype)shared;

/// Downloads image bytes using Safari's active cookies & Referer (bypasses CORS/Cloudflare/Hotlink)
- (void)fetchImageWithURL:(nullable NSString *)urlString
               base64Data:(nullable NSString *)base64Data
                  pageURL:(nullable NSString *)pageURL
                userAgent:(nullable NSString *)userAgent
                  cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
               completion:(void (^)(UIImage * _Nullable image, NSString * _Nullable error))completion;

/// Translates a single page's pre-OCR'd text blocks
- (void)translateBlocks:(NSArray<SMTTextBlock *> *)blocks
            pageContext:(SMTPageTranslationContext *)pageCtx
               settings:(SMTSettingsManager *)settings
             completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Turbo Multi-Page Batch: translates 1..6 consecutive pages in ONE single AI request (5x-6x faster & saves ~75% API quota!)
/// Automatically routes to Local PC RTX 3060 Ti (Option 3) if awake on Wi-Fi, seamlessly falling back to Cloud AI (Option 2) with Multi-Key rotation & 18+ censorship failover.
- (void)translateBatchPageUnits:(NSArray<SMTBatchPageUnit *> *)units
                       settings:(SMTSettingsManager *)settings
                     completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Full Multimodal AI Vision: sequential top-to-bottom tile translation with pinned Story Context & strict page_id verification
- (void)detectAndTranslateImageWithAIVision:(UIImage *)image
                                pageContext:(SMTPageTranslationContext *)pageCtx
                                   settings:(SMTSettingsManager *)settings
                                 completion:(void (^)(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable error))completion;

/// Validates active Cloud AI API key(s) from Settings UI
- (void)verifyApiKeyWithSettings:(SMTSettingsManager *)settings
                      completion:(void (^)(BOOL valid, NSString *message))completion;

/// Tests Local PC Wi-Fi server (Ollama / LM Studio) connectivity & loaded model in ~1s
- (void)verifyLocalPCWithSettings:(SMTSettingsManager *)settings
                       completion:(void (^)(BOOL online, NSString *message, NSString * _Nullable detectedModel))completion;

/// Sends UDP Wake-on-LAN Magic Packet across Wi-Fi/LAN to wake sleeping Windows PC
- (BOOL)sendWakeOnLANWithMacAddress:(NSString *)macAddress
                            baseURL:(nullable NSString *)baseURL
                       outErrorText:(NSString * _Nullable * _Nullable)outErrorText;

/// Lists live available models from active provider or Local PC
- (void)fetchAvailableModelsWithSettings:(SMTSettingsManager *)settings
                              completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion;

/// Translates an array of plain UI strings (comic titles, series names, synopses, chapter labels) without polluting Story Context
- (void)translatePlainTexts:(NSArray<NSString *> *)texts
                   settings:(SMTSettingsManager *)settings
                 completion:(void (^)(NSArray<NSString *> * _Nullable translations, NSString * _Nullable error))completion;

/// Clears in-memory decoded UIImage cache, HTTP URLCache, and per-comic short SFX phrase cache
- (void)clearMemoryCaches;

@end

NS_ASSUME_NONNULL_END
