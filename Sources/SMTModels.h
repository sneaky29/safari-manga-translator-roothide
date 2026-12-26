#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SMTEngineMode) {
    SMTEngineModeHybridAI = 0,       // Apple Vision OCR + AI (TeamSocLo Grok / xAI Grok / Gemini / Custom)
    SMTEngineModeFullAIVision = 1,   // Full Multimodal AI Vision 2D bbox + OCR + translation
    SMTEngineModeFreeGoogle = 2      // Apple Vision OCR + Batched Multi-Endpoint Google Translate (no key)
};

@interface SMTTextBlock : NSObject
@property (nonatomic, copy) NSString *bubbleId;
@property (nonatomic, assign) CGRect unionRect;
@property (nonatomic, strong) NSMutableArray<NSValue *> *lineRects;
@property (nonatomic, copy) NSString *sourceText;
@property (nonatomic, copy) NSString *translatedText;
@end

@interface SMTSettingsManager : NSObject
+ (instancetype)shared;
+ (instancetype)temporaryWithDictionary:(NSDictionary *)dict;

@property (nonatomic, assign) SMTEngineMode engineMode;
/// "teamsoclo", "grok", "gemini", or "custom"
@property (nonatomic, copy) NSString *aiProvider;

/// TeamSocLo Grok API (https://gpt.teamsoclo.site/v1 — models: grok-4.7, grok-4.6, grok-4.5)
@property (nonatomic, copy) NSString *teamSocloBaseURL;
@property (nonatomic, copy) NSString *teamSocloApiKey;
@property (nonatomic, copy) NSString *teamSocloModel;

/// Official xAI Grok API (https://api.x.ai/v1 — key: xai-...)
@property (nonatomic, copy) NSString *grokApiKey;
@property (nonatomic, copy) NSString *grokModel;

/// Google Gemini API (key: AIza...)
@property (nonatomic, copy) NSString *geminiApiKey;
@property (nonatomic, copy) NSString *geminiModel;

/// Custom OpenAI-Compatible API
@property (nonatomic, copy) NSString *customApiBaseURL;
@property (nonatomic, copy) NSString *customApiKey;
@property (nonatomic, copy) NSString *customModel;

@property (nonatomic, copy) NSString *sourceLanguage;   // "auto", "ko", "ja", "zh", "en"
@property (nonatomic, assign) BOOL uppercaseComicText;
@property (nonatomic, assign) CGFloat fontScale;        // 0.8 - 1.35, default 1.0
@property (nonatomic, assign) BOOL autoTranslateOnScroll;
@property (nonatomic, assign) BOOL skipOutsideBubbleSFX;
@property (nonatomic, assign) BOOL autoLearnStoryContext;

- (BOOL)hasActiveAIApiKey;
- (NSString *)activeApiKey;
- (NSString *)activeModelName;
- (NSString *)activeOpenAIBaseURL;
- (SMTSettingsManager *)snapshotCopy;
- (void)updateActiveModelThreadSafe:(NSString *)fallbackModel forProvider:(NSString *)provider;
- (NSDictionary *)toDictionary;
- (void)updateFromDictionary:(NSDictionary *)dict;
@end

@interface SMTImageCache : NSObject
+ (instancetype)shared;

+ (NSString *)sha256:(NSString *)input;
- (nullable NSString *)cachedDataURLForKey:(NSString *)cacheKey;
- (void)storeDataURL:(NSString *)dataURL forKey:(NSString *)cacheKey;
- (void)clearCache;
- (NSUInteger)diskCacheCount;
+ (NSString *)cacheKeyForImageID:(NSString *)imageID
                         comicId:(nullable NSString *)comicId
                       chapterId:(nullable NSString *)chapterId
              contextFingerprint:(nullable NSString *)contextFingerprint
                        settings:(SMTSettingsManager *)settings;
@end

NS_ASSUME_NONNULL_END
