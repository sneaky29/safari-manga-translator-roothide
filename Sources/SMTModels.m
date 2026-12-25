#import "SMTModels.h"
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>

@implementation SMTTextBlock

- (instancetype)init {
    self = [super init];
    if (self) {
        _lineRects = [NSMutableArray array];
        _sourceText = @"";
        _translatedText = @"";
    }
    return self;
}

@end

static NSString * const kSMTPrefsSuiteKey = @"com.sneaky29.safarimangatranslator.prefs";

@implementation SMTSettingsManager {
    NSUserDefaults *_defaults;
}

+ (instancetype)shared {
    static SMTSettingsManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTSettingsManager alloc] initWithStorage:YES];
    });
    return instance;
}

+ (instancetype)temporaryWithDictionary:(NSDictionary *)dict {
    SMTSettingsManager *tmp = [[SMTSettingsManager alloc] initWithStorage:NO];
    if ([dict isKindOfClass:[NSDictionary class]]) {
        [tmp applyDictionary:dict persist:NO];
    }
    return tmp;
}

- (instancetype)initWithStorage:(BOOL)useStorage {
    self = [super init];
    if (self) {
        _engineMode = SMTEngineModeFreeGoogle;
        _aiProvider = @"grok";
        _grokApiKey = @"";
        _grokModel = @"grok-4.20-non-reasoning";
        _geminiApiKey = @"";
        _geminiModel = @"gemini-2.5-flash";
        _customApiBaseURL = @"";
        _customApiKey = @"";
        _customModel = @"gpt-4o-mini";
        _sourceLanguage = @"auto";
        _uppercaseComicText = YES;
        _fontScale = 1.0;
        _autoTranslateOnScroll = NO;
        _skipOutsideBubbleSFX = NO;

        _defaults = useStorage ? [NSUserDefaults standardUserDefaults] : nil;
        NSDictionary *saved = _defaults ? [_defaults dictionaryForKey:kSMTPrefsSuiteKey] : nil;
        if (saved) {
            [self applyDictionary:saved persist:NO];
        }
    }
    return self;
}

static NSString *smt_trim(id val) {
    if (![val isKindOfClass:[NSString class]]) return @"";
    return [(NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (void)applyDictionary:(NSDictionary *)dict persist:(BOOL)persist {
    if (dict[@"engineMode"] != nil) {
        NSInteger mode = [dict[@"engineMode"] integerValue];
        if (mode >= 0 && mode <= 2) _engineMode = (SMTEngineMode)mode;
    }
    if ([dict[@"aiProvider"] isKindOfClass:[NSString class]]) {
        NSString *p = smt_trim(dict[@"aiProvider"]).lowercaseString;
        if ([p isEqualToString:@"grok"] || [p isEqualToString:@"gemini"] || [p isEqualToString:@"custom"]) {
            _aiProvider = p;
        }
    }
    if (dict[@"grokApiKey"] != nil) {
        _grokApiKey = smt_trim(dict[@"grokApiKey"]);
    }
    if (dict[@"grokModel"] != nil) {
        NSString *m = smt_trim(dict[@"grokModel"]);
        _grokModel = m.length > 0 ? m : @"grok-4.20-non-reasoning";
    }
    if (dict[@"geminiApiKey"] != nil) {
        _geminiApiKey = smt_trim(dict[@"geminiApiKey"]);
        // Smart auto-route if user pasted an xai-... Grok key into Gemini field
        if ([_geminiApiKey hasPrefix:@"xai-"] && _grokApiKey.length == 0) {
            _grokApiKey = _geminiApiKey;
            _geminiApiKey = @"";
            _aiProvider = @"grok";
        }
    }
    if ([_grokApiKey hasPrefix:@"AIza"] && _geminiApiKey.length == 0) {
        _geminiApiKey = _grokApiKey;
        _grokApiKey = @"";
        _aiProvider = @"gemini";
    }
    if (dict[@"geminiModel"] != nil) {
        NSString *m = smt_trim(dict[@"geminiModel"]);
        _geminiModel = m.length > 0 ? m : @"gemini-2.5-flash";
    }
    if (dict[@"customApiBaseURL"] != nil) {
        _customApiBaseURL = smt_trim(dict[@"customApiBaseURL"]);
    }
    if (dict[@"customApiKey"] != nil) {
        _customApiKey = smt_trim(dict[@"customApiKey"]);
    }
    if (dict[@"customModel"] != nil) {
        NSString *m = smt_trim(dict[@"customModel"]);
        _customModel = m.length > 0 ? m : @"gpt-4o-mini";
    }
    if ([dict[@"sourceLanguage"] isKindOfClass:[NSString class]]) {
        _sourceLanguage = dict[@"sourceLanguage"];
    }
    if (dict[@"uppercaseComicText"] != nil) {
        _uppercaseComicText = [dict[@"uppercaseComicText"] boolValue];
    }
    if (dict[@"fontScale"] != nil) {
        CGFloat sc = (CGFloat)[dict[@"fontScale"] doubleValue];
        if (sc < 0.75) sc = 0.75;
        if (sc > 1.45) sc = 1.45;
        _fontScale = sc;
    }
    if (dict[@"autoTranslateOnScroll"] != nil) {
        _autoTranslateOnScroll = [dict[@"autoTranslateOnScroll"] boolValue];
    }
    if (dict[@"skipOutsideBubbleSFX"] != nil) {
        _skipOutsideBubbleSFX = [dict[@"skipOutsideBubbleSFX"] boolValue];
    }

    if (persist && _defaults) {
        [_defaults setObject:[self toDictionary] forKey:kSMTPrefsSuiteKey];
    }
}

- (BOOL)hasActiveAIApiKey {
    return [self activeApiKey].length > 0;
}

- (NSString *)activeApiKey {
    if ([_aiProvider isEqualToString:@"grok"]) return _grokApiKey ?: @"";
    if ([_aiProvider isEqualToString:@"custom"]) return _customApiKey.length > 0 ? _customApiKey : (_grokApiKey.length > 0 ? _grokApiKey : _geminiApiKey);
    return _geminiApiKey ?: @"";
}

- (NSString *)activeModelName {
    if ([_aiProvider isEqualToString:@"grok"]) return _grokModel.length > 0 ? _grokModel : @"grok-4.20-non-reasoning";
    if ([_aiProvider isEqualToString:@"custom"]) return _customModel.length > 0 ? _customModel : @"gpt-4o-mini";
    return _geminiModel.length > 0 ? _geminiModel : @"gemini-2.5-flash";
}

- (void)updateFromDictionary:(NSDictionary *)dict {
    @synchronized (self) {
        [self applyDictionary:dict persist:YES];
    }
}

- (NSDictionary *)toDictionary {
    @synchronized (self) {
        return @{
            @"engineMode": @(_engineMode),
            @"aiProvider": _aiProvider ?: @"grok",
            @"grokApiKey": _grokApiKey ?: @"",
            @"grokModel": _grokModel ?: @"grok-4.20-non-reasoning",
            @"geminiApiKey": _geminiApiKey ?: @"",
            @"geminiModel": _geminiModel ?: @"gemini-2.5-flash",
            @"customApiBaseURL": _customApiBaseURL ?: @"",
            @"customApiKey": _customApiKey ?: @"",
            @"customModel": _customModel ?: @"gpt-4o-mini",
            @"sourceLanguage": _sourceLanguage ?: @"auto",
            @"uppercaseComicText": @(_uppercaseComicText),
            @"fontScale": @(_fontScale),
            @"autoTranslateOnScroll": @(_autoTranslateOnScroll),
            @"skipOutsideBubbleSFX": @(_skipOutsideBubbleSFX)
        };
    }
}

@end

@implementation SMTImageCache {
    NSCache<NSString *, NSString *> *_memCache;
    NSString *_diskDir;
    dispatch_queue_t _ioQueue;
}

+ (instancetype)shared {
    static SMTImageCache *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTImageCache alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _memCache = [[NSCache alloc] init];
        _memCache.countLimit = 45;
        _ioQueue = dispatch_queue_create("com.sneaky29.smt.cache", DISPATCH_QUEUE_SERIAL);
        _diskDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SMTTranslatedPanelsV2"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_diskDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    return self;
}

+ (NSString *)sha256:(NSString *)input {
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [out appendFormat:@"%02x", digest[i]];
    }
    return out;
}

+ (NSString *)cacheKeyForImageID:(NSString *)imageID settings:(SMTSettingsManager *)settings {
    SMTEngineMode effectiveMode = settings.engineMode;
    if (![settings hasActiveAIApiKey]) {
        effectiveMode = SMTEngineModeFreeGoogle;
    }
    NSString *provider = (effectiveMode == SMTEngineModeFreeGoogle) ? @"free" : (settings.aiProvider ?: @"grok");
    NSString *model = (effectiveMode == SMTEngineModeFreeGoogle) ? @"gtx" : [settings activeModelName];
    NSString *raw = [NSString stringWithFormat:@"v2|%@|m=%ld|prov=%@|model=%@|lang=%@|uc=%d|fs=%.2f|sfx=%d",
                     imageID ?: @"",
                     (long)effectiveMode,
                     provider,
                     model,
                     settings.sourceLanguage ?: @"auto",
                     settings.uppercaseComicText ? 1 : 0,
                     settings.fontScale,
                     settings.skipOutsideBubbleSFX ? 1 : 0];
    return [self sha256:raw];
}

- (nullable NSString *)cachedDataURLForKey:(NSString *)cacheKey {
    if (cacheKey.length == 0) return nil;
    NSString *mem = [_memCache objectForKey:cacheKey];
    if (mem) return mem;

    __block NSString *diskStr = nil;
    dispatch_sync(_ioQueue, ^{
        NSString *path = [self->_diskDir stringByAppendingPathComponent:[cacheKey stringByAppendingString:@".txt"]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            diskStr = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        }
    });
    if (diskStr.length > 0) {
        [_memCache setObject:diskStr forKey:cacheKey];
    }
    return diskStr;
}

- (void)storeDataURL:(NSString *)dataURL forKey:(NSString *)cacheKey {
    if (cacheKey.length == 0 || dataURL.length == 0) return;
    [_memCache setObject:dataURL forKey:cacheKey];
    NSString *dir = _diskDir;
    dispatch_async(_ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:[cacheKey stringByAppendingString:@".txt"]];
        [dataURL writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];

        NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
                                    includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        if (files.count > 260) {
            NSArray<NSURL *> *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
                NSDate *da = nil, *db = nil;
                [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
                [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
                return [da ?: [NSDate distantPast] compare:db ?: [NSDate distantPast]];
            }];
            NSUInteger toDelete = sorted.count - 200;
            for (NSUInteger i = 0; i < toDelete; i++) {
                [fm removeItemAtURL:sorted[i] error:nil];
            }
        }
    });
}

- (void)clearCache {
    [_memCache removeAllObjects];
    NSString *dir = _diskDir;
    dispatch_async(_ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:dir error:nil];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    });
}

- (NSUInteger)diskCacheCount {
    __block NSUInteger count = 0;
    dispatch_sync(_ioQueue, ^{
        NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self->_diskDir error:nil];
        count = items.count;
    });
    return count;
}

@end
