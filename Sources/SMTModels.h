#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SMTEngineMode) {
    SMTEngineModeHybridAI = 0,       // Apple Vision OCR + AI (Local PC / TeamSocLo / OpenRouter / Gemini / xAI / Custom)
    SMTEngineModeFullAIVision = 1,   // Full Multimodal AI Vision 2D bbox + OCR + translation
    SMTEngineModeFreeGoogle = 2      // Apple Vision OCR + Batched Multi-Endpoint Google Translate (no key)
};

@interface SMTTextBlock : NSObject <NSCopying>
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
/// "sybil", "teamsoclo", "openrouter", "gemini", "grok", or "custom"
@property (nonatomic, copy) NSString *aiProvider;

/// Sybil Free Open-Weight API (https://api.hub.sybil.com/v1 — key: syb_..., model: mrfakename/DeepSeek-V4.1-Flash-1017-abliterated)
@property (nonatomic, copy) NSString *sybilApiKey;       // Supports single or multiple syb_... keys!
@property (nonatomic, copy) NSString *sybilModel;

/// TeamSocLo Grok API (https://gpt.teamsoclo.site/v1 — models: grok-4.7, grok-4.6, grok-4.5)
@property (nonatomic, copy) NSString *teamSocloBaseURL;
@property (nonatomic, copy) NSString *teamSocloApiKey;   // Supports single key or newline/comma-separated keys!
@property (nonatomic, copy) NSString *teamSocloModel;

/// OpenRouter API (https://openrouter.ai/api/v1 — Free & Uncensored 18+ models, key: sk-or-v1-...)
@property (nonatomic, copy) NSString *openRouterApiKey;  // Supports multiple sk-or-... keys for free quota rotation!
@property (nonatomic, copy) NSString *openRouterModel;

/// Official xAI Grok API (https://api.x.ai/v1 — key: xai-...)
@property (nonatomic, copy) NSString *grokApiKey;
@property (nonatomic, copy) NSString *grokModel;

/// Google Gemini API (key: AIza... — supports multiple keys separated by newline/comma!)
@property (nonatomic, copy) NSString *geminiApiKey;
@property (nonatomic, copy) NSString *geminiModel;

/// Custom OpenAI-Compatible API
@property (nonatomic, copy) NSString *customApiBaseURL;
@property (nonatomic, copy) NSString *customApiKey;
@property (nonatomic, copy) NSString *customModel;

/// Hybrid Option 3 + Option 2: Auto-prefer Local PC Wi-Fi (Ollama / LM Studio on RTX 3060 Ti) when awake,
/// seamlessly falling back to Cloud AI (Option 2) when PC is asleep/off!
@property (nonatomic, assign) BOOL preferLocalPC;
@property (nonatomic, copy) NSString *localPCBaseURL;    // e.g. http://192.168.1.100:11434/v1
@property (nonatomic, copy) NSString *localPCModel;      // e.g. "auto" or "gemma3:12b"
@property (nonatomic, copy) NSString *localPCMacAddress; // Optional MAC for 1-tap Wake-on-LAN from Safari

@property (nonatomic, copy) NSString *sourceLanguage;    // "auto", "ko", "ja", "zh", "en"
@property (nonatomic, assign) BOOL uppercaseComicText;
@property (nonatomic, assign) CGFloat fontScale;         // 0.8 - 1.35, default 1.0
@property (nonatomic, assign) BOOL autoTranslateOnScroll;
@property (nonatomic, assign) BOOL skipOutsideBubbleSFX;
@property (nonatomic, assign) BOOL autoLearnStoryContext;
@property (nonatomic, assign) BOOL autoTranslateTitles;
@property (nonatomic, assign) BOOL prefetchNextChapter;

- (BOOL)hasActiveAIApiKey;
- (NSString *)activeApiKey;
- (NSArray<NSString *> *)activeApiKeyPool;
- (NSArray<NSString *> *)apiKeyPoolForProvider:(NSString *)provider;
- (NSString *)nextRotatedApiKeyForProvider:(NSString *)provider;
- (void)advanceKeyRotationForProvider:(NSString *)provider;
- (NSString *)activeModelName;
- (NSString *)modelNameForProvider:(NSString *)provider;
- (NSString *)activeOpenAIBaseURL;
- (NSString *)openAIBaseURLForProvider:(NSString *)provider;
- (nullable NSString *)secondaryUncensoredFallbackProviderExcluding:(NSString *)primaryProvider;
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

typedef NS_ENUM(NSInteger, SMTOCRCacheHitType) {
    SMTOCRCacheHitTypeMiss = 0,
    SMTOCRCacheHitTypeNoText = 1,
    SMTOCRCacheHitTypeBlocks = 2
};

/// O(1) In-Memory + Persistent Disk Cache for Apple Vision OCR results & No-Text pure-art panels (independent of AI model!)
@interface SMTOCRCache : NSObject
+ (instancetype)shared;

+ (NSString *)ocrKeyForImageID:(NSString *)imageID effectiveLanguage:(nullable NSString *)langCode;
- (SMTOCRCacheHitType)lookupBlocksForKey:(NSString *)ocrKey
                               outBlocks:(NSArray<SMTTextBlock *> * _Nullable * _Nullable)outBlocks;
- (void)storeNoTextForKey:(NSString *)ocrKey;
- (void)storeBlocks:(NSArray<SMTTextBlock *> *)blocks forKey:(NSString *)ocrKey;
- (void)clearCache;
@end

/// Live OneDrive "Kho Từ Điển" (.txt) Glossary Manager — merges sorted .txt files (later files overwrite earlier keys)
/// and applies terms immediately after OCR / right before AI & Google translation engines without page reload!
@interface SMTOneDriveGlossary : NSObject
+ (instancetype)shared;

- (NSUInteger)entryCount;
- (NSUInteger)fileCount;
- (NSString *)glossaryFingerprint;
- (NSDictionary *)statusDictionary;

- (void)syncFromOneDriveServerWithSettings:(SMTSettingsManager *)settings
                                completion:(void (^)(NSDictionary *result))completion;

- (nullable NSString *)exactTranslationForBubbleText:(NSString *)rawSourceText;
- (NSString *)applyPreEngineReplacementsToSourceText:(NSString *)rawSourceText
                                         outExactHit:(BOOL * _Nullable)outExactHit;
- (NSString *)buildMatchedPromptRulesForTexts:(NSArray<NSString *> *)sourceTexts
                                     maxRules:(NSUInteger)maxRules;
@end

NS_ASSUME_NONNULL_END
