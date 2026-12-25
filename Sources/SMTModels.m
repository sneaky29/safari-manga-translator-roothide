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
        _defaults = useStorage ? [NSUserDefaults standardUserDefaults] : nil;
        NSDictionary *saved = _defaults ? [_defaults dictionaryForKey:kSMTPrefsSuiteKey] : nil;
        if (saved) {
            [self applyDictionary:saved persist:NO];
        } else {
            _engineMode = SMTEngineModeFreeGoogle;
            _geminiApiKey = @"";
            _geminiModel = @"gemini-2.5-flash";
            _customApiBaseURL = @"";
            _sourceLanguage = @"auto";
            _uppercaseComicText = YES;
            _fontScale = 1.0;
            _autoTranslateOnScroll = NO;
        }
    }
    return self;
}

- (void)applyDictionary:(NSDictionary *)dict persist:(BOOL)persist {
    if (dict[@"engineMode"] != nil) {
        NSInteger mode = [dict[@"engineMode"] integerValue];
        if (mode >= 0 && mode <= 2) _engineMode = (SMTEngineMode)mode;
    }
    if ([dict[@"geminiApiKey"] isKindOfClass:[NSString class]]) {
        _geminiApiKey = [(NSString *)dict[@"geminiApiKey"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if ([dict[@"geminiModel"] isKindOfClass:[NSString class]]) {
        NSString *m = [(NSString *)dict[@"geminiModel"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        _geminiModel = m.length > 0 ? m : @"gemini-2.5-flash";
    }
    if ([dict[@"customApiBaseURL"] isKindOfClass:[NSString class]]) {
        _customApiBaseURL = [(NSString *)dict[@"customApiBaseURL"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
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

    // Auto-fallback to Free mode if user picked Gemini without key, or auto-upgrade if key just added
    if (persist) {
        [_defaults setObject:[self toDictionary] forKey:kSMTPrefsSuiteKey];
    }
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
            @"geminiApiKey": _geminiApiKey ?: @"",
            @"geminiModel": _geminiModel ?: @"gemini-2.5-flash",
            @"customApiBaseURL": _customApiBaseURL ?: @"",
            @"sourceLanguage": _sourceLanguage ?: @"auto",
            @"uppercaseComicText": @(_uppercaseComicText),
            @"fontScale": @(_fontScale),
            @"autoTranslateOnScroll": @(_autoTranslateOnScroll)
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
        _memCache.countLimit = 45; // Keep ~45 recent panels in RAM
        _ioQueue = dispatch_queue_create("com.sneaky29.smt.cache", DISPATCH_QUEUE_SERIAL);
        _diskDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SMTTranslatedPanels"];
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
    if ((effectiveMode == SMTEngineModeHybridGemini || effectiveMode == SMTEngineModeFullGeminiVision) &&
        settings.geminiApiKey.length == 0) {
        effectiveMode = SMTEngineModeFreeGoogle;
    }
    NSString *raw = [NSString stringWithFormat:@"v1|%@|m=%ld|model=%@|lang=%@|uc=%d|fs=%.2f",
                     imageID ?: @"",
                     (long)effectiveMode,
                     settings.geminiModel ?: @"",
                     settings.sourceLanguage ?: @"auto",
                     settings.uppercaseComicText ? 1 : 0,
                     settings.fontScale];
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

        // Cap disk cache at ~250 panels so Safari temp storage stays tidy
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
