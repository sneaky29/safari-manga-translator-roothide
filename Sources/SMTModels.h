#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SMTEngineMode) {
    SMTEngineModeHybridAI = 0,       // Apple Vision OCR + AI (Grok / Gemini / Custom) contextual comic translation
    SMTEngineModeFullAIVision = 1,   // Full Multimodal AI Vision 2D bbox + OCR + translation (Grok Vision / Gemini Vision)
    SMTEngineModeFreeGoogle = 2      // Apple Vision OCR + Google Translate (no API key needed)
};

@interface SMTTextBlock : NSObject
/// Union bounding box in pixel coordinates (top-left origin)
@property (nonatomic, assign) CGRect unionRect;
/// Individual tight line rects in pixel coordinates (top-left origin) for surgical inpainting
@property (nonatomic, strong) NSMutableArray<NSValue *> *lineRects;
/// Recognized source text lines joined
@property (nonatomic, copy) NSString *sourceText;
/// Translated Vietnamese text
@property (nonatomic, copy) NSString *translatedText;
@end

@interface SMTSettingsManager : NSObject
+ (instancetype)shared;
+ (instancetype)temporaryWithDictionary:(NSDictionary *)dict;

@property (nonatomic, assign) SMTEngineMode engineMode;
/// "grok", "gemini", or "custom"
@property (nonatomic, copy) NSString *aiProvider;
@property (nonatomic, copy) NSString *grokApiKey;
@property (nonatomic, copy) NSString *grokModel;
@property (nonatomic, copy) NSString *geminiApiKey;
@property (nonatomic, copy) NSString *geminiModel;
@property (nonatomic, copy) NSString *customApiBaseURL;
@property (nonatomic, copy) NSString *customApiKey;
@property (nonatomic, copy) NSString *customModel;
@property (nonatomic, copy) NSString *sourceLanguage;   // "auto", "ko", "ja", "zh", "en"
@property (nonatomic, assign) BOOL uppercaseComicText;
@property (nonatomic, assign) CGFloat fontScale;        // 0.8 - 1.35, default 1.0
@property (nonatomic, assign) BOOL autoTranslateOnScroll;
@property (nonatomic, assign) BOOL skipOutsideBubbleSFX;

- (BOOL)hasActiveAIApiKey;
- (NSString *)activeApiKey;
- (NSString *)activeModelName;
- (NSDictionary *)toDictionary;
- (void)updateFromDictionary:(NSDictionary *)dict;
@end

@interface SMTImageCache : NSObject
+ (instancetype)shared;

- (nullable NSString *)cachedDataURLForKey:(NSString *)cacheKey;
- (void)storeDataURL:(NSString *)dataURL forKey:(NSString *)cacheKey;
- (void)clearCache;
- (NSUInteger)diskCacheCount;
+ (NSString *)cacheKeyForImageID:(NSString *)imageID settings:(SMTSettingsManager *)settings;
@end

NS_ASSUME_NONNULL_END
