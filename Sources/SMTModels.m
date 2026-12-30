#import "SMTModels.h"
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>

static NSString * const kSMTDefaultSybilBase      = @"https://api.hub.sybil.com/v1";
static NSString * const kSMTDefaultTeamSocloBase  = @"https://gpt.teamsoclo.site/v1";
static NSString * const kSMTDefaultOpenRouterBase = @"https://openrouter.ai/api/v1";
static NSString * const kSMTDefaultXAIBase        = @"https://api.x.ai/v1";
static NSString * const kSMTDefaultLocalPCBase    = @"http://192.168.101.5:11434/v1";

@implementation SMTTextBlock

- (instancetype)init {
    self = [super init];
    if (self) {
        _bubbleId = @"";
        _lineRects = [NSMutableArray array];
        _sourceText = @"";
        _translatedText = @"";
    }
    return self;
}

- (id)copyWithZone:(nullable NSZone *)zone {
    SMTTextBlock *c = [[SMTTextBlock allocWithZone:zone] init];
    c.bubbleId = self.bubbleId ?: @"";
    c.unionRect = self.unionRect;
    c.lineRects = self.lineRects ? [self.lineRects mutableCopy] : [NSMutableArray array];
    c.sourceText = self.sourceText ?: @"";
    c.translatedText = self.translatedText ?: @"";
    return c;
}

@end

static NSString * const kSMTPrefsSuiteKey = @"com.sneaky29.safarimangatranslator.prefs";

@interface SMTSettingsManager ()
- (NSString *)activeApiKeyUnlocked;
- (NSDictionary *)toDictionaryUnlocked;
@end

@implementation SMTSettingsManager {
    NSUserDefaults *_defaults;
    NSMutableDictionary<NSString *, NSNumber *> *_rotationCursorByProvider;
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
        _rotationCursorByProvider = [NSMutableDictionary dictionary];
        _engineMode = SMTEngineModeFreeGoogle;
        _aiProvider = @"sybil";
        _sybilApiKey = @"";
        _sybilModel = @"mrfakename/DeepSeek-V4.1-Flash-1017-abliterated";
        _teamSocloBaseURL = kSMTDefaultTeamSocloBase;
        _teamSocloApiKey = @"";
        _teamSocloModel = @"grok-4.7";
        _openRouterApiKey = @"";
        _openRouterModel = @"deepseek/deepseek-chat-v3-0324:free";
        _grokApiKey = @"";
        _grokModel = @"grok-4.20-non-reasoning";
        _geminiApiKey = @"";
        _geminiModel = @"gemini-2.5-flash";
        _customApiBaseURL = @"";
        _customApiKey = @"";
        _customModel = @"gpt-4o-mini";

        _preferLocalPC = NO;
        _localPCBaseURL = kSMTDefaultLocalPCBase;
        _localPCModel = @"auto";
        _localPCMacAddress = @"";

        _sourceLanguage = @"auto";
        _uppercaseComicText = YES;
        _fontScale = 1.0;
        _autoTranslateOnScroll = NO;
        _skipOutsideBubbleSFX = NO;
        _autoLearnStoryContext = YES;
        _autoTranslateTitles = YES;
        _prefetchNextChapter = YES;

        _defaults = useStorage ? [NSUserDefaults standardUserDefaults] : nil;
        NSDictionary *saved = _defaults ? [_defaults dictionaryForKey:kSMTPrefsSuiteKey] : nil;
        if (saved) {
            [self applyDictionary:saved persist:NO];
        }
    }
    return self;
}

static NSString *smt_trim_str(id val) {
    if (![val isKindOfClass:[NSString class]]) return @"";
    return [(NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *smt_clean_single_key(NSString *rawToken) {
    NSString *s = [rawToken stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) return @"";
    NSArray<NSString *> *invis = @[@"\u200B", @"\u200C", @"\u200D", @"\uFEFF", @"\"", @"'"];
    for (NSString *ch in invis) {
        s = [s stringByReplacingOccurrencesOfString:ch withString:@""];
    }
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([[s lowercaseString] hasPrefix:@"bearer "]) {
        s = [[s substringFromIndex:7] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return s;
}

/* Supports multi-key lists (separated by newline, comma, or semicolon) while cleaning each individual key */
static NSArray<NSString *> *smt_parse_key_pool(id val) {
    NSString *raw = smt_trim_str(val);
    if (raw.length == 0) return @[];
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"\r\n,; "];
    // Note: strip "Bearer " first so space inside "Bearer sk-..." doesn't split "Bearer" as a token
    NSRegularExpression *bearerRe = [NSRegularExpression regularExpressionWithPattern:@"(?i)\\bbearer\\s+"
                                                                              options:0
                                                                                error:nil];
    if (bearerRe) {
        raw = [bearerRe stringByReplacingMatchesInString:raw options:0 range:NSMakeRange(0, raw.length) withTemplate:@""];
    }
    NSArray<NSString *> *parts = [raw componentsSeparatedByCharactersInSet:seps];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *part in parts) {
        NSString *cleaned = smt_clean_single_key(part);
        if (cleaned.length >= 6 && ![out containsObject:cleaned]) {
            [out addObject:cleaned];
        }
    }
    return out;
}

static NSString *smt_normalize_multi_key_string(id val) {
    NSArray<NSString *> *pool = smt_parse_key_pool(val);
    return [pool componentsJoinedByString:@"\n"];
}

- (void)applyDictionary:(NSDictionary *)dict persist:(BOOL)persist {
    if (dict[@"engineMode"] != nil) {
        NSInteger mode = [dict[@"engineMode"] integerValue];
        if (mode >= 0 && mode <= 2) _engineMode = (SMTEngineMode)mode;
    }
    if ([dict[@"aiProvider"] isKindOfClass:[NSString class]]) {
        NSString *p = smt_trim_str(dict[@"aiProvider"]).lowercaseString;
        if ([p isEqualToString:@"sybil"] || [p isEqualToString:@"teamsoclo"] ||
            [p isEqualToString:@"openrouter"] || [p isEqualToString:@"grok"] ||
            [p isEqualToString:@"gemini"] || [p isEqualToString:@"custom"]) {
            _aiProvider = p;
        }
    }
    if (dict[@"sybilApiKey"] != nil) {
        _sybilApiKey = smt_normalize_multi_key_string(dict[@"sybilApiKey"]);
    }
    if (dict[@"sybilModel"] != nil) {
        NSString *m = smt_trim_str(dict[@"sybilModel"]);
        _sybilModel = m.length > 0 ? m : @"mrfakename/DeepSeek-V4.1-Flash-1017-abliterated";
    }
    if (dict[@"teamSocloBaseURL"] != nil) {
        NSString *b = smt_trim_str(dict[@"teamSocloBaseURL"]);
        _teamSocloBaseURL = b.length > 0 ? b : kSMTDefaultTeamSocloBase;
    }
    if (dict[@"teamSocloApiKey"] != nil) {
        _teamSocloApiKey = smt_normalize_multi_key_string(dict[@"teamSocloApiKey"]);
    }
    if (dict[@"teamSocloModel"] != nil) {
        NSString *m = smt_trim_str(dict[@"teamSocloModel"]);
        _teamSocloModel = m.length > 0 ? m : @"grok-4.7";
    }
    if (dict[@"openRouterApiKey"] != nil) {
        _openRouterApiKey = smt_normalize_multi_key_string(dict[@"openRouterApiKey"]);
    }
    if (dict[@"openRouterModel"] != nil) {
        NSString *m = smt_trim_str(dict[@"openRouterModel"]);
        _openRouterModel = m.length > 0 ? m : @"deepseek/deepseek-chat-v3-0324:free";
    }
    if (dict[@"grokApiKey"] != nil) {
        _grokApiKey = smt_normalize_multi_key_string(dict[@"grokApiKey"]);
    }
    if (dict[@"grokModel"] != nil) {
        NSString *m = smt_trim_str(dict[@"grokModel"]);
        _grokModel = m.length > 0 ? m : @"grok-4.20-non-reasoning";
    }
    if (dict[@"geminiApiKey"] != nil) {
        _geminiApiKey = smt_normalize_multi_key_string(dict[@"geminiApiKey"]);
    }
    if (dict[@"geminiModel"] != nil) {
        NSString *m = smt_trim_str(dict[@"geminiModel"]);
        _geminiModel = m.length > 0 ? m : @"gemini-2.5-flash";
    }
    if (dict[@"customApiBaseURL"] != nil) {
        _customApiBaseURL = smt_trim_str(dict[@"customApiBaseURL"]);
    }
    if (dict[@"customApiKey"] != nil) {
        _customApiKey = smt_normalize_multi_key_string(dict[@"customApiKey"]);
    }
    if (dict[@"customModel"] != nil) {
        NSString *m = smt_trim_str(dict[@"customModel"]);
        _customModel = m.length > 0 ? m : @"gpt-4o-mini";
    }

    if (dict[@"preferLocalPC"] != nil) {
        _preferLocalPC = [dict[@"preferLocalPC"] boolValue];
    }
    if (dict[@"localPCBaseURL"] != nil) {
        NSString *lb = smt_trim_str(dict[@"localPCBaseURL"]);
        _localPCBaseURL = lb.length > 0 ? lb : kSMTDefaultLocalPCBase;
    }
    if (dict[@"localPCModel"] != nil) {
        NSString *lm = smt_trim_str(dict[@"localPCModel"]);
        _localPCModel = lm.length > 0 ? lm : @"auto";
    }
    if (dict[@"localPCMacAddress"] != nil) {
        _localPCMacAddress = smt_trim_str(dict[@"localPCMacAddress"]);
    }

    // Smart auto-routing by key prefix (hub_ / syb_ -> Sybil, sk-or- -> OpenRouter, sk- -> TeamSocLo, xai- -> xAI, AIza -> Gemini)
    if (([_teamSocloApiKey hasPrefix:@"syb_"] || [_teamSocloApiKey hasPrefix:@"hub_"]) && _sybilApiKey.length == 0) {
        _sybilApiKey = _teamSocloApiKey;
        _teamSocloApiKey = @"";
        _aiProvider = @"sybil";
    }
    if (([_openRouterApiKey hasPrefix:@"syb_"] || [_openRouterApiKey hasPrefix:@"hub_"]) && _sybilApiKey.length == 0) {
        _sybilApiKey = _openRouterApiKey;
        _openRouterApiKey = @"";
        _aiProvider = @"sybil";
    }
    if (([_geminiApiKey hasPrefix:@"syb_"] || [_geminiApiKey hasPrefix:@"hub_"]) && _sybilApiKey.length == 0) {
        _sybilApiKey = _geminiApiKey;
        _geminiApiKey = @"";
        _aiProvider = @"sybil";
    }
    if (([_grokApiKey hasPrefix:@"syb_"] || [_grokApiKey hasPrefix:@"hub_"]) && _sybilApiKey.length == 0) {
        _sybilApiKey = _grokApiKey;
        _grokApiKey = @"";
        _aiProvider = @"sybil";
    }
    if ([_sybilApiKey hasPrefix:@"sk-or-"] && _openRouterApiKey.length == 0) {
        _openRouterApiKey = _sybilApiKey;
        _sybilApiKey = @"";
        if ([_aiProvider isEqualToString:@"sybil"]) _aiProvider = @"openrouter";
    }
    if ([_sybilApiKey hasPrefix:@"AIza"] && _geminiApiKey.length == 0) {
        _geminiApiKey = _sybilApiKey;
        _sybilApiKey = @"";
        if ([_aiProvider isEqualToString:@"sybil"]) _aiProvider = @"gemini";
    }
    if ([_teamSocloApiKey hasPrefix:@"sk-or-"] && _openRouterApiKey.length == 0) {
        _openRouterApiKey = _teamSocloApiKey;
        _teamSocloApiKey = @"";
        if ([_aiProvider isEqualToString:@"teamsoclo"]) _aiProvider = @"openrouter";
    }
    if ([_grokApiKey hasPrefix:@"sk-or-"] && _openRouterApiKey.length == 0) {
        _openRouterApiKey = _grokApiKey;
        _grokApiKey = @"";
        if ([_aiProvider isEqualToString:@"grok"]) _aiProvider = @"openrouter";
    }
    if ([_geminiApiKey hasPrefix:@"sk-or-"] && _openRouterApiKey.length == 0) {
        _openRouterApiKey = _geminiApiKey;
        _geminiApiKey = @"";
        if ([_aiProvider isEqualToString:@"gemini"]) _aiProvider = @"openrouter";
    }
    if ([_grokApiKey hasPrefix:@"sk-"] && ![_grokApiKey hasPrefix:@"sk-or-"]) {
        if (_teamSocloApiKey.length == 0) _teamSocloApiKey = _grokApiKey;
        _grokApiKey = @"";
        if ([_aiProvider isEqualToString:@"grok"]) _aiProvider = @"teamsoclo";
    }
    if ([_geminiApiKey hasPrefix:@"sk-"] && ![_geminiApiKey hasPrefix:@"sk-or-"]) {
        if (_teamSocloApiKey.length == 0) _teamSocloApiKey = _geminiApiKey;
        _geminiApiKey = @"";
        if ([_aiProvider isEqualToString:@"gemini"]) _aiProvider = @"teamsoclo";
    }
    if ([_teamSocloApiKey hasPrefix:@"xai-"] && _grokApiKey.length == 0) {
        _grokApiKey = _teamSocloApiKey;
        _teamSocloApiKey = @"";
        _aiProvider = @"grok";
    }
    if ([_geminiApiKey hasPrefix:@"xai-"] && _grokApiKey.length == 0) {
        _grokApiKey = _geminiApiKey;
        _geminiApiKey = @"";
        _aiProvider = @"grok";
    }
    if ([_teamSocloApiKey hasPrefix:@"AIza"] && _geminiApiKey.length == 0) {
        _geminiApiKey = _teamSocloApiKey;
        _teamSocloApiKey = @"";
        _aiProvider = @"gemini";
    }
    if ([_grokApiKey hasPrefix:@"AIza"] && _geminiApiKey.length == 0) {
        _geminiApiKey = _grokApiKey;
        _grokApiKey = @"";
        _aiProvider = @"gemini";
    }
    if ([_teamSocloModel containsString:@"4.20"] || [_teamSocloModel isEqualToString:@"latest"]) {
        _teamSocloModel = @"grok-4.7";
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
    if (dict[@"autoLearnStoryContext"] != nil) {
        _autoLearnStoryContext = [dict[@"autoLearnStoryContext"] boolValue];
    }
    if (dict[@"autoTranslateTitles"] != nil) {
        _autoTranslateTitles = [dict[@"autoTranslateTitles"] boolValue];
    }
    if (dict[@"prefetchNextChapter"] != nil) {
        _prefetchNextChapter = [dict[@"prefetchNextChapter"] boolValue];
    }

    if (persist && _defaults) {
        [_defaults setObject:[self toDictionaryUnlocked] forKey:kSMTPrefsSuiteKey];
    }
}

- (NSArray<NSString *> *)apiKeyPoolUnlockedForProvider:(NSString *)prov {
    if ([prov isEqualToString:@"sybil"]) return smt_parse_key_pool(_sybilApiKey);
    if ([prov isEqualToString:@"teamsoclo"]) return smt_parse_key_pool(_teamSocloApiKey);
    if ([prov isEqualToString:@"openrouter"]) return smt_parse_key_pool(_openRouterApiKey);
    if ([prov isEqualToString:@"grok"]) return smt_parse_key_pool(_grokApiKey);
    if ([prov isEqualToString:@"gemini"]) return smt_parse_key_pool(_geminiApiKey);
    if ([prov isEqualToString:@"custom"]) {
        NSArray *c = smt_parse_key_pool(_customApiKey);
        if (c.count > 0) return c;
        // Local servers like Ollama/LM Studio inside Custom mode don't even require a real key, use placeholder if base URL is local
        if (_customApiBaseURL.length > 0 &&
            ([_customApiBaseURL containsString:@"192.168."] ||
             [_customApiBaseURL containsString:@"10."] ||
             [_customApiBaseURL containsString:@"172."] ||
             [_customApiBaseURL containsString:@"localhost"] ||
             [_customApiBaseURL containsString:@"127.0.0.1"] ||
             [_customApiBaseURL containsString:@".local"])) {
            return @[@"local-no-key"];
        }
        return @[];
    }
    return @[];
}

- (BOOL)hasActiveAIApiKey {
    @synchronized (self) {
        if (_preferLocalPC && _localPCBaseURL.length > 0) return YES;
        return [self apiKeyPoolUnlockedForProvider:(_aiProvider ?: @"teamsoclo")].count > 0;
    }
}

- (NSString *)activeApiKeyUnlocked {
    NSArray<NSString *> *pool = [self apiKeyPoolUnlockedForProvider:(_aiProvider ?: @"teamsoclo")];
    if (pool.count == 0) return @"";
    NSUInteger idx = [_rotationCursorByProvider[_aiProvider ?: @"teamsoclo"] unsignedIntegerValue] % pool.count;
    return pool[idx];
}

- (NSString *)activeApiKey {
    @synchronized (self) {
        return [[self activeApiKeyUnlocked] copy];
    }
}

- (NSArray<NSString *> *)activeApiKeyPool {
    @synchronized (self) {
        return [[self apiKeyPoolUnlockedForProvider:(_aiProvider ?: @"teamsoclo")] copy];
    }
}

- (NSArray<NSString *> *)apiKeyPoolForProvider:(NSString *)provider {
    @synchronized (self) {
        return [[self apiKeyPoolUnlockedForProvider:(provider ?: @"teamsoclo")] copy];
    }
}

- (NSString *)nextRotatedApiKeyForProvider:(NSString *)provider {
    NSString *p = provider ?: @"teamsoclo";
    @synchronized (self) {
        NSArray<NSString *> *pool = [self apiKeyPoolUnlockedForProvider:p];
        if (pool.count == 0) return @"";
        NSUInteger idx = [_rotationCursorByProvider[p] unsignedIntegerValue] % pool.count;
        return [pool[idx] copy];
    }
}

- (void)advanceKeyRotationForProvider:(NSString *)provider {
    NSString *p = provider ?: @"teamsoclo";
    @synchronized (self) {
        NSUInteger cur = [_rotationCursorByProvider[p] unsignedIntegerValue];
        _rotationCursorByProvider[p] = @(cur + 1);
    }
    if (self != [SMTSettingsManager shared]) {
        [[SMTSettingsManager shared] advanceKeyRotationForProvider:p];
    }
}

- (NSString *)modelNameForProvider:(NSString *)provider {
    @synchronized (self) {
        NSString *p = provider ?: _aiProvider ?: @"sybil";
        if ([p isEqualToString:@"sybil"]) return [(_sybilModel.length > 0 ? _sybilModel : @"mrfakename/DeepSeek-V4.1-Flash-1017-abliterated") copy];
        if ([p isEqualToString:@"teamsoclo"]) return [(_teamSocloModel.length > 0 ? _teamSocloModel : @"grok-4.7") copy];
        if ([p isEqualToString:@"openrouter"]) return [(_openRouterModel.length > 0 ? _openRouterModel : @"deepseek/deepseek-chat-v3-0324:free") copy];
        if ([p isEqualToString:@"grok"]) return [(_grokModel.length > 0 ? _grokModel : @"grok-4.20-non-reasoning") copy];
        if ([p isEqualToString:@"custom"]) return [(_customModel.length > 0 ? _customModel : @"grok-4.7") copy];
        return [(_geminiModel.length > 0 ? _geminiModel : @"gemini-2.5-flash") copy];
    }
}

- (NSString *)activeModelName {
    return [self modelNameForProvider:_aiProvider];
}

- (NSString *)openAIBaseURLForProvider:(NSString *)provider {
    @synchronized (self) {
        NSString *p = provider ?: _aiProvider ?: @"sybil";
        if ([p isEqualToString:@"sybil"]) {
            return kSMTDefaultSybilBase;
        }
        if ([p isEqualToString:@"teamsoclo"]) {
            return [(_teamSocloBaseURL.length > 0 ? _teamSocloBaseURL : kSMTDefaultTeamSocloBase) copy];
        }
        if ([p isEqualToString:@"openrouter"]) {
            return kSMTDefaultOpenRouterBase;
        }
        if ([p isEqualToString:@"grok"]) {
            return kSMTDefaultXAIBase;
        }
        if ([p isEqualToString:@"custom"]) {
            return [(_customApiBaseURL.length > 0 ? _customApiBaseURL : kSMTDefaultTeamSocloBase) copy];
        }
        return @"";
    }
}

- (NSString *)activeOpenAIBaseURL {
    return [self openAIBaseURLForProvider:_aiProvider];
}

- (nullable NSString *)secondaryUncensoredFallbackProviderExcluding:(NSString *)primaryProvider {
    @synchronized (self) {
        NSArray<NSString *> *candidates = @[@"sybil", @"openrouter", @"teamsoclo", @"grok", @"custom"];
        for (NSString *cand in candidates) {
            if ([cand isEqualToString:primaryProvider]) continue;
            if ([self apiKeyPoolUnlockedForProvider:cand].count > 0) {
                return cand;
            }
        }
        return nil;
    }
}

- (SMTSettingsManager *)snapshotCopy {
    NSDictionary *snapDict = [self toDictionary];
    SMTSettingsManager *copy = [SMTSettingsManager temporaryWithDictionary:snapDict];
    @synchronized (self) {
        for (NSString *k in _rotationCursorByProvider) {
            copy->_rotationCursorByProvider[k] = _rotationCursorByProvider[k];
        }
    }
    return copy;
}

- (void)updateActiveModelThreadSafe:(NSString *)fallbackModel forProvider:(NSString *)provider {
    if (fallbackModel.length == 0) return;
    @synchronized (self) {
        if ([provider isEqualToString:@"sybil"]) _sybilModel = [fallbackModel copy];
        else if ([provider isEqualToString:@"teamsoclo"]) _teamSocloModel = [fallbackModel copy];
        else if ([provider isEqualToString:@"openrouter"]) _openRouterModel = [fallbackModel copy];
        else if ([provider isEqualToString:@"grok"]) _grokModel = [fallbackModel copy];
        else if ([provider isEqualToString:@"custom"]) _customModel = [fallbackModel copy];
        if (_defaults) {
            [_defaults setObject:[self toDictionaryUnlocked] forKey:kSMTPrefsSuiteKey];
        }
    }
}

- (void)updateFromDictionary:(NSDictionary *)dict {
    @synchronized (self) {
        [self applyDictionary:dict persist:YES];
    }
}

- (NSDictionary *)toDictionaryUnlocked {
    return @{
        @"engineMode": @(_engineMode),
        @"aiProvider": _aiProvider ?: @"sybil",
        @"sybilApiKey": _sybilApiKey ?: @"",
        @"sybilModel": _sybilModel ?: @"mrfakename/DeepSeek-V4.1-Flash-1017-abliterated",
        @"teamSocloBaseURL": _teamSocloBaseURL ?: kSMTDefaultTeamSocloBase,
        @"teamSocloApiKey": _teamSocloApiKey ?: @"",
        @"teamSocloModel": _teamSocloModel ?: @"grok-4.7",
        @"openRouterApiKey": _openRouterApiKey ?: @"",
        @"openRouterModel": _openRouterModel ?: @"deepseek/deepseek-chat-v3-0324:free",
        @"grokApiKey": _grokApiKey ?: @"",
        @"grokModel": _grokModel ?: @"grok-4.20-non-reasoning",
        @"geminiApiKey": _geminiApiKey ?: @"",
        @"geminiModel": _geminiModel ?: @"gemini-2.5-flash",
        @"customApiBaseURL": _customApiBaseURL ?: @"",
        @"customApiKey": _customApiKey ?: @"",
        @"customModel": _customModel ?: @"gpt-4o-mini",
        @"preferLocalPC": @(_preferLocalPC),
        @"localPCBaseURL": _localPCBaseURL ?: kSMTDefaultLocalPCBase,
        @"localPCModel": _localPCModel ?: @"auto",
        @"localPCMacAddress": _localPCMacAddress ?: @"",
        @"sourceLanguage": _sourceLanguage ?: @"auto",
        @"uppercaseComicText": @(_uppercaseComicText),
        @"fontScale": @(_fontScale),
        @"autoTranslateOnScroll": @(_autoTranslateOnScroll),
        @"skipOutsideBubbleSFX": @(_skipOutsideBubbleSFX),
        @"autoLearnStoryContext": @(_autoLearnStoryContext),
        @"autoTranslateTitles": @(_autoTranslateTitles),
        @"prefetchNextChapter": @(_prefetchNextChapter)
    };
}

- (NSDictionary *)toDictionary {
    @synchronized (self) {
        return [self toDictionaryUnlocked];
    }
}

@end

@implementation SMTImageCache {
    NSCache<NSString *, NSString *> *_memCache;
    NSString *_diskDir;
    dispatch_queue_t _ioQueue;
    NSLock *_keySetLock;
    NSMutableSet<NSString *> *_knownDiskKeys;
    NSUInteger _writesSincePrune;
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
        _memCache.countLimit = 180;
        _ioQueue = dispatch_queue_create("com.sneaky29.smt.cache", DISPATCH_QUEUE_SERIAL);
        _keySetLock = [[NSLock alloc] init];
        _knownDiskKeys = [NSMutableSet setWithCapacity:256];
        _writesSincePrune = 0;
        _diskDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SMTTranslatedPanelsV7"];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:_diskDir
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
        NSArray<NSString *> *existing = [fm contentsOfDirectoryAtPath:_diskDir error:nil];
        for (NSString *fn in existing) {
            if ([fn hasSuffix:@".txt"] && fn.length > 4) {
                [_knownDiskKeys addObject:[fn substringToIndex:fn.length - 4]];
            }
        }
    }
    return self;
}

+ (NSString *)sha256:(NSString *)input {
    NSData *data = [(input ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [out appendFormat:@"%02x", digest[i]];
    }
    return out;
}

+ (NSString *)cacheKeyForImageID:(NSString *)imageID
                         comicId:(nullable NSString *)comicId
                       chapterId:(nullable NSString *)chapterId
              contextFingerprint:(nullable NSString *)contextFingerprint
                        settings:(SMTSettingsManager *)settings {
    SMTEngineMode effectiveMode = settings.engineMode;
    if (![settings hasActiveAIApiKey]) {
        effectiveMode = SMTEngineModeFreeGoogle;
    }
    NSString *provider = (effectiveMode == SMTEngineModeFreeGoogle) ? @"free" : (settings.aiProvider ?: @"teamsoclo");
    NSString *model = (effectiveMode == SMTEngineModeFreeGoogle) ? @"gtx" : [settings activeModelName];
    if (effectiveMode != SMTEngineModeFreeGoogle && settings.preferLocalPC) {
        provider = [provider stringByAppendingString:@"+localpc"];
    }
    NSString *ctxFp = (effectiveMode == SMTEngineModeFreeGoogle) ? @"none" : (contextFingerprint ?: @"default");
    NSString *glossFp = [[SMTOneDriveGlossary shared] glossaryFingerprint];
    NSString *raw = [NSString stringWithFormat:@"v7|c=%@|ch=%@|img=%@|ctx=%@|gf=%@|m=%ld|prov=%@|model=%@|lang=%@|uc=%d|fs=%.2f|sfx=%d",
                     comicId ?: @"",
                     chapterId ?: @"",
                     imageID ?: @"",
                     ctxFp,
                     glossFp,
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

    // O(1) RAM miss check: avoids 100% of serial _ioQueue & filesystem stat() syscalls on uncached chapters!
    [_keySetLock lock];
    BOOL onDisk = [_knownDiskKeys containsObject:cacheKey];
    [_keySetLock unlock];
    if (!onDisk) return nil;

    NSString *path = [_diskDir stringByAppendingPathComponent:[cacheKey stringByAppendingString:@".txt"]];
    NSString *diskStr = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (diskStr.length > 0) {
        [_memCache setObject:diskStr forKey:cacheKey];
    }
    return diskStr;
}

- (void)storeDataURL:(NSString *)dataURL forKey:(NSString *)cacheKey {
    if (cacheKey.length == 0 || dataURL.length == 0) return;
    [_memCache setObject:dataURL forKey:cacheKey];
    [_keySetLock lock];
    [_knownDiskKeys addObject:cacheKey];
    _writesSincePrune++;
    BOOL shouldPrune = (_writesSincePrune >= 64 && _knownDiskKeys.count > 920);
    if (shouldPrune) _writesSincePrune = 0;
    [_keySetLock unlock];

    NSString *dir = _diskDir;
    dispatch_async(_ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:[cacheKey stringByAppendingString:@".txt"]];
        [dataURL writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];

        if (shouldPrune) {
            NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
                                        includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                           options:NSDirectoryEnumerationSkipsHiddenFiles
                                                             error:nil];
            if (files.count > 900) {
                NSArray<NSURL *> *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
                    NSDate *da = nil, *db = nil;
                    [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
                    [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
                    return [da ?: [NSDate distantPast] compare:db ?: [NSDate distantPast]];
                }];
                NSUInteger toDelete = sorted.count - 720;
                NSMutableArray<NSString *> *evictedKeys = [NSMutableArray arrayWithCapacity:toDelete];
                for (NSUInteger i = 0; i < toDelete; i++) {
                    NSString *lastComp = sorted[i].lastPathComponent;
                    if ([lastComp hasSuffix:@".txt"] && lastComp.length > 4) {
                        [evictedKeys addObject:[lastComp substringToIndex:lastComp.length - 4]];
                    }
                    [fm removeItemAtURL:sorted[i] error:nil];
                }
                [self->_keySetLock lock];
                for (NSString *ek in evictedKeys) [self->_knownDiskKeys removeObject:ek];
                [self->_keySetLock unlock];
            }
        }
    });
}

- (void)clearCache {
    [_memCache removeAllObjects];
    [_keySetLock lock];
    [_knownDiskKeys removeAllObjects];
    _writesSincePrune = 0;
    [_keySetLock unlock];
    [[SMTOCRCache shared] clearCache];

    NSString *dir = _diskDir;
    dispatch_async(_ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:dir error:nil];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    });
}

- (NSUInteger)diskCacheCount {
    [_keySetLock lock];
    NSUInteger count = _knownDiskKeys.count;
    [_keySetLock unlock];
    return count;
}

@end

@implementation SMTOCRCache {
    NSLock *_lock;
    NSMutableSet<NSString *> *_noTextKeys;
    NSMutableDictionary<NSString *, NSArray<SMTTextBlock *> *> *_memBlocks;
    NSMutableArray<NSString *> *_memLRU;
    NSString *_noTextFilePath;
    dispatch_queue_t _persistQueue;
    NSUInteger _pendingNoTextSaves;
}

+ (instancetype)shared {
    static SMTOCRCache *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTOCRCache alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _noTextKeys = [NSMutableSet setWithCapacity:1024];
        _memBlocks = [NSMutableDictionary dictionaryWithCapacity:256];
        _memLRU = [NSMutableArray arrayWithCapacity:256];
        _persistQueue = dispatch_queue_create("com.sneaky29.smt.ocrcache", DISPATCH_QUEUE_SERIAL);
        _pendingNoTextSaves = 0;

        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SMTOCRMetaV2"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        _noTextFilePath = [dir stringByAppendingPathComponent:@"notext_keys.txt"];
        NSString *saved = [NSString stringWithContentsOfFile:_noTextFilePath encoding:NSUTF8StringEncoding error:nil];
        if (saved.length > 0) {
            for (NSString *line in [saved componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
                if (line.length > 0) [_noTextKeys addObject:line];
            }
        }
    }
    return self;
}

+ (NSString *)ocrKeyForImageID:(NSString *)imageID effectiveLanguage:(nullable NSString *)langCode {
    NSString *raw = [NSString stringWithFormat:@"ocr2|%@|%@", langCode ?: @"auto", imageID ?: @""];
    return [[SMTImageCache sha256:raw] substringToIndex:24];
}

- (SMTOCRCacheHitType)lookupBlocksForKey:(NSString *)ocrKey
                               outBlocks:(NSArray<SMTTextBlock *> * _Nullable * _Nullable)outBlocks {
    if (ocrKey.length == 0) return SMTOCRCacheHitTypeMiss;
    [_lock lock];
    if ([_noTextKeys containsObject:ocrKey]) {
        [_lock unlock];
        if (outBlocks) *outBlocks = @[];
        return SMTOCRCacheHitTypeNoText;
    }
    NSArray<SMTTextBlock *> *tpl = _memBlocks[ocrKey];
    if (tpl) {
        NSMutableArray<SMTTextBlock *> *deepCopy = [NSMutableArray arrayWithCapacity:tpl.count];
        for (SMTTextBlock *b in tpl) {
            [deepCopy addObject:[b copy]];
        }
        [_lock unlock];
        if (outBlocks) *outBlocks = deepCopy;
        return SMTOCRCacheHitTypeBlocks;
    }
    [_lock unlock];
    return SMTOCRCacheHitTypeMiss;
}

- (void)storeNoTextForKey:(NSString *)ocrKey {
    if (ocrKey.length == 0) return;
    NSArray<NSString *> *snapshotToSave = nil;
    [_lock lock];
    if (![_noTextKeys containsObject:ocrKey]) {
        if (_noTextKeys.count > 6000) {
            [_noTextKeys removeAllObjects];
        }
        [_noTextKeys addObject:ocrKey];
        _pendingNoTextSaves++;
        if (_pendingNoTextSaves >= 16) {
            _pendingNoTextSaves = 0;
            snapshotToSave = [_noTextKeys allObjects];
        }
    }
    [_lock unlock];

    if (snapshotToSave) {
        NSString *path = _noTextFilePath;
        dispatch_async(_persistQueue, ^{
            [[snapshotToSave componentsJoinedByString:@"\n"] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        });
    }
}

- (void)storeBlocks:(NSArray<SMTTextBlock *> *)blocks forKey:(NSString *)ocrKey {
    if (ocrKey.length == 0) return;
    if (blocks.count == 0) {
        [self storeNoTextForKey:ocrKey];
        return;
    }
    NSMutableArray<SMTTextBlock *> *cleanTpl = [NSMutableArray arrayWithCapacity:blocks.count];
    for (SMTTextBlock *b in blocks) {
        SMTTextBlock *cp = [b copy];
        cp.bubbleId = @"";
        cp.translatedText = @"";
        [cleanTpl addObject:cp];
    }
    [_lock lock];
    if (!_memBlocks[ocrKey]) {
        [_memLRU addObject:ocrKey];
        while (_memLRU.count > 360) {
            NSString *evict = _memLRU.firstObject;
            [_memLRU removeObjectAtIndex:0];
            if (evict) [_memBlocks removeObjectForKey:evict];
        }
    }
    _memBlocks[ocrKey] = cleanTpl;
    [_lock unlock];
}

- (void)clearCache {
    [_lock lock];
    [_noTextKeys removeAllObjects];
    [_memBlocks removeAllObjects];
    [_memLRU removeAllObjects];
    _pendingNoTextSaves = 0;
    [_lock unlock];
    NSString *path = _noTextFilePath;
    dispatch_async(_persistQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

@end

#pragma mark - SMTOneDriveGlossary (Live OneDrive "Kho Từ Điển" .txt Merger & Pre-Engine Applicator)

@implementation SMTOneDriveGlossary {
    NSLock *_lock;
    NSDictionary<NSString *, NSString *> *_entries;
    NSArray<NSString *> *_sortedMultiCharKeysDesc;
    NSString *_fingerprint;
    NSUInteger _fileCount;
    NSString *_folderPath;
    NSString *_updatedAt;
    NSString *_cacheFilePath;
    NSURLSession *_syncSession;
}

+ (instancetype)shared {
    static SMTOneDriveGlossary *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTOneDriveGlossary alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _entries = @{};
        _sortedMultiCharKeysDesc = @[];
        _fingerprint = @"empty";
        _fileCount = 0;
        _folderPath = @"";
        _updatedAt = @"";

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 3.5;
        cfg.timeoutIntervalForResource = 5.0;
        _syncSession = [NSURLSession sessionWithConfiguration:cfg];

        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SMTOneDriveGlossaryV1"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        _cacheFilePath = [dir stringByAppendingPathComponent:@"merged_glossary.json"];
        [self loadPersistedGlossaryFromDisk];
    }
    return self;
}

- (void)applyMergedDictionaryLocked:(NSDictionary<NSString *, NSString *> *)rawDict
                          fileCount:(NSUInteger)fileCount
                         folderPath:(nullable NSString *)folderPath
                          updatedAt:(nullable NSString *)updatedAt {
    NSMutableDictionary<NSString *, NSString *> *clean = [NSMutableDictionary dictionaryWithCapacity:rawDict.count];
    NSMutableArray<NSString *> *multiKeys = [NSMutableArray arrayWithCapacity:rawDict.count];

    for (id kObj in rawDict) {
        if (![kObj isKindOfClass:[NSString class]]) continue;
        NSString *k = [(NSString *)kObj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (k.length == 0) continue;
        id vObj = rawDict[kObj];
        NSString *v = [vObj isKindOfClass:[NSString class]]
            ? [(NSString *)vObj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        clean[k] = v;
        if (k.length >= 2) {
            [multiKeys addObject:k];
        }
    }

    // Sort longest keys first so multi-word phrases ("세게 박아줘", "개새끼", "질내사정 해") match before shorter substrings!
    [multiKeys sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        if (a.length != b.length) {
            return a.length > b.length ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a compare:b];
    }];

    NSArray<NSString *> *sortedAllKeys = [clean.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSMutableString *fpRaw = [NSMutableString stringWithCapacity:sortedAllKeys.count * 12];
    for (NSString *sk in sortedAllKeys) {
        [fpRaw appendFormat:@"%@=%@\n", sk, clean[sk]];
    }
    NSString *fp = clean.count > 0 ? [[SMTImageCache sha256:fpRaw] substringToIndex:10] : @"empty";

    [_lock lock];
    _entries = [clean copy];
    _sortedMultiCharKeysDesc = [multiKeys copy];
    _fingerprint = fp;
    _fileCount = fileCount;
    _folderPath = [folderPath ?: @"" copy];
    _updatedAt = [updatedAt ?: @"" copy];
    [_lock unlock];
}

- (void)loadPersistedGlossaryFromDisk {
    NSData *data = [NSData dataWithContentsOfFile:_cacheFilePath];
    if (data.length == 0) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = (NSDictionary *)json;
    if ([d[@"dictionary"] isKindOfClass:[NSDictionary class]]) {
        [self applyMergedDictionaryLocked:d[@"dictionary"]
                                fileCount:[d[@"fileCount"] unsignedIntegerValue]
                               folderPath:[d[@"folderPath"] isKindOfClass:[NSString class]] ? d[@"folderPath"] : @""
                                updatedAt:[d[@"updatedAt"] isKindOfClass:[NSString class]] ? d[@"updatedAt"] : @""];
    }
}

- (NSUInteger)entryCount {
    [_lock lock];
    NSUInteger c = _entries.count;
    [_lock unlock];
    return c;
}

- (NSUInteger)fileCount {
    [_lock lock];
    NSUInteger c = _fileCount;
    [_lock unlock];
    return c;
}

- (NSString *)glossaryFingerprint {
    [_lock lock];
    NSString *fp = [_fingerprint copy];
    [_lock unlock];
    return fp ?: @"empty";
}

- (NSDictionary *)statusDictionary {
    [_lock lock];
    NSDictionary *st = @{
        @"entryCount": @(_entries.count),
        @"fileCount": @(_fileCount),
        @"folderPath": _folderPath ?: @"",
        @"updatedAt": _updatedAt ?: @"",
        @"fingerprint": _fingerprint ?: @"empty"
    };
    [_lock unlock];
    return st;
}

+ (nullable NSString *)extractHostFromBaseURL:(nullable NSString *)rawURL {
    NSString *s = [(rawURL ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) return nil;
    if (![s hasPrefix:@"http://"] && ![s hasPrefix:@"https://"]) {
        s = [@"http://" stringByAppendingString:s];
    }
    NSURL *u = [NSURL URLWithString:s];
    return u.host.length > 0 ? u.host : nil;
}

- (void)syncFromOneDriveServerWithSettings:(SMTSettingsManager *)settings
                                completion:(void (^)(NSDictionary *result))completion {
    NSMutableArray<NSString *> *hosts = [NSMutableArray array];
    NSString *pcHost = [SMTOneDriveGlossary extractHostFromBaseURL:settings.localPCBaseURL];
    if (pcHost.length > 0 && ![hosts containsObject:pcHost]) {
        [hosts addObject:pcHost];
    }
    if (![hosts containsObject:@"192.168.101.5"]) {
        [hosts addObject:@"192.168.101.5"];
    }
    NSString *customHost = [SMTOneDriveGlossary extractHostFromBaseURL:settings.customApiBaseURL];
    if (customHost.length > 0 &&
        ([customHost hasPrefix:@"192.168."] || [customHost hasPrefix:@"10."] || [customHost hasPrefix:@"172."]) &&
        ![hosts containsObject:customHost]) {
        [hosts addObject:customHost];
    }

    [self probeGlossaryHostAtIndex:0 hosts:hosts completion:completion];
}

- (void)probeGlossaryHostAtIndex:(NSUInteger)idx
                           hosts:(NSArray<NSString *> *)hosts
                      completion:(void (^)(NSDictionary *result))completion {
    if (idx >= hosts.count) {
        NSUInteger cachedCnt = [self entryCount];
        NSUInteger cachedFiles = [self fileCount];
        NSString *hostHint = hosts.firstObject ?: @"192.168.101.5";
        completion(@{
            @"ok": @NO,
            @"unreachable": @YES,
            @"entryCount": @(cachedCnt),
            @"fileCount": @(cachedFiles),
            @"error": [NSString stringWithFormat:@"Không kết nối được tới Kho Từ Điển OneDrive trên PC (%@:11435). Hãy kiểm tra PC đang bật cùng mạng Wi-Fi!", hostHint]
        });
        return;
    }

    NSString *host = hosts[idx];
    NSString *urlStr = [NSString stringWithFormat:@"http://%@:11435/glossary?t=%.0f",
                        host, [[NSDate date] timeIntervalSince1970] * 1000.0];
    NSURL *u = [NSURL URLWithString:urlStr];
    if (!u) {
        [self probeGlossaryHostAtIndex:idx + 1 hosts:hosts completion:completion];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:3.2];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    [[_syncSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || data.length == 0) {
            [self probeGlossaryHostAtIndex:idx + 1 hosts:hosts completion:completion];
            return;
        }

        id jsonObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![jsonObj isKindOfClass:[NSDictionary class]]) {
            [self probeGlossaryHostAtIndex:idx + 1 hosts:hosts completion:completion];
            return;
        }

        NSDictionary *payload = (NSDictionary *)jsonObj;
        BOOL ok = [payload[@"ok"] boolValue];
        if (!ok) {
            // Server explicitly reported missing "Kho Từ Điển" directory or corrupted/empty .txt files!
            NSString *serverErr = [payload[@"error"] isKindOfClass:[NSString class]]
                ? payload[@"error"]
                : @"Không đọc được thư mục Kho Từ Điển trên OneDrive.";
            completion(@{
                @"ok": @NO,
                @"error": serverErr,
                @"entryCount": @([self entryCount]),
                @"fileCount": @([self fileCount])
            });
            return;
        }

        NSDictionary *dict = [payload[@"dictionary"] isKindOfClass:[NSDictionary class]] ? payload[@"dictionary"] : @{};
        NSUInteger fCnt = [payload[@"fileCount"] respondsToSelector:@selector(unsignedIntegerValue)]
            ? [payload[@"fileCount"] unsignedIntegerValue]
            : 0;
        NSUInteger overwCnt = [payload[@"overwrittenCount"] respondsToSelector:@selector(unsignedIntegerValue)]
            ? [payload[@"overwrittenCount"] unsignedIntegerValue]
            : 0;
        NSString *fPath = [payload[@"folderPath"] isKindOfClass:[NSString class]] ? payload[@"folderPath"] : @"";
        NSString *uAt = [payload[@"updatedAt"] isKindOfClass:[NSString class]] ? payload[@"updatedAt"] : @"";
        NSString *warn = [payload[@"warning"] isKindOfClass:[NSString class]] ? payload[@"warning"] : @"";

        [self applyMergedDictionaryLocked:dict fileCount:fCnt folderPath:fPath updatedAt:uAt];
        [data writeToFile:self->_cacheFilePath atomically:YES];

        completion(@{
            @"ok": @YES,
            @"entryCount": @([self entryCount]),
            @"fileCount": @(fCnt),
            @"overwrittenCount": @(overwCnt),
            @"folderPath": fPath,
            @"warning": warn,
            @"fingerprint": [self glossaryFingerprint]
        });
    }] resume];
}

- (nullable NSString *)exactTranslationForBubbleText:(NSString *)rawSourceText {
    NSString *trimmed = [(rawSourceText ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return nil;

    [_lock lock];
    if (_entries.count == 0) {
        [_lock unlock];
        return nil;
    }
    NSString *direct = _entries[trimmed];
    if (direct.length > 0) {
        NSString *res = [direct copy];
        [_lock unlock];
        return res;
    }

    // Strip trailing comic punctuation (! ? . … ~ ,) while preserving it on output
    NSCharacterSet *punctSet = [NSCharacterSet characterSetWithCharactersInString:@"!?.…~,~！？。、"];
    NSUInteger cutIdx = trimmed.length;
    while (cutIdx > 0 && [punctSet characterIsMember:[trimmed characterAtIndex:cutIdx - 1]]) {
        cutIdx--;
    }
    if (cutIdx > 0 && cutIdx < trimmed.length) {
        NSString *core = [[trimmed substringToIndex:cutIdx] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *suffix = [trimmed substringFromIndex:cutIdx];
        NSString *coreHit = core.length > 0 ? _entries[core] : nil;
        if (coreHit.length > 0) {
            NSString *outStr = nil;
            if (([coreHit hasSuffix:@"."] || [coreHit hasSuffix:@"…"]) &&
                ([suffix hasPrefix:@"."] || [suffix hasPrefix:@"…"])) {
                outStr = [coreHit copy];
            } else {
                outStr = [coreHit stringByAppendingString:suffix];
            }
            [_lock unlock];
            return outStr;
        }
    }
    [_lock unlock];
    return nil;
}

- (NSString *)applyPreEngineReplacementsToSourceText:(NSString *)rawSourceText
                                         outExactHit:(BOOL * _Nullable)outExactHit {
    if (outExactHit) *outExactHit = NO;
    if (rawSourceText.length == 0) return @"";

    NSString *exact = [self exactTranslationForBubbleText:rawSourceText];
    if (exact.length > 0) {
        if (outExactHit) *outExactHit = YES;
        return exact;
    }

    [_lock lock];
    NSDictionary<NSString *, NSString *> *dict = _entries;
    NSArray<NSString *> *sortedKeys = _sortedMultiCharKeysDesc;
    [_lock unlock];

    if (dict.count == 0 || sortedKeys.count == 0) return rawSourceText;

    NSMutableString *working = [rawSourceText mutableCopy];
    for (NSString *k in sortedKeys) {
        NSString *v = dict[k];
        if (v.length == 0) continue; // Never delete particles/honorifics blindly in raw text
        if ([working rangeOfString:k].location != NSNotFound) {
            NSString *padded = [NSString stringWithFormat:@" %@ ", v];
            [working replaceOccurrencesOfString:k
                                     withString:padded
                                        options:0
                                          range:NSMakeRange(0, working.length)];
        }
    }
    return working;
}

- (NSString *)buildMatchedPromptRulesForTexts:(NSArray<NSString *> *)sourceTexts
                                     maxRules:(NSUInteger)maxRules {
    if (sourceTexts.count == 0 || maxRules == 0) return @"";

    [_lock lock];
    NSDictionary<NSString *, NSString *> *dict = _entries;
    NSArray<NSString *> *sortedKeys = _sortedMultiCharKeysDesc;
    [_lock unlock];

    if (dict.count == 0) return @"";

    NSMutableArray<NSString *> *matchedRules = [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    NSCharacterSet *punctSet = [NSCharacterSet characterSetWithCharactersInString:@"!?.…~,~！？。、 \t\r\n"];

    // 1. Exact bubble core matches (including 1-char standalone moans/interjections like "아!", "응...")
    for (NSString *raw in sourceTexts) {
        if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
        NSString *core = [raw stringByTrimmingCharactersInSet:punctSet];
        if (core.length > 0 && ![seenKeys containsObject:core]) {
            NSString *val = dict[core];
            if (val.length > 0) {
                [seenKeys addObject:core];
                [matchedRules addObject:[NSString stringWithFormat:@"  • %@ = %@", core, val]];
                if (matchedRules.count >= maxRules) break;
            }
        }
    }

    // 2. Multi-character phrase & Korean verb-stem longest-first scan across the batch's OCR text
    if (matchedRules.count < maxRules && sortedKeys.count > 0) {
        NSString *joined = [sourceTexts componentsJoinedByString:@"\n"];
        for (NSString *k in sortedKeys) {
            if ([seenKeys containsObject:k]) continue;
            NSString *val = dict[k];
            if (val.length == 0) continue;

            BOOL hit = ([joined rangeOfString:k].location != NSNotFound);
            // Match conjugated Korean dictionary verbs/adjectives ending in "-다" / "-하다" (e.g. 박다->박아, 헐떡이다->헐떡이, 축축하다->축축해)
            if (!hit && k.length >= 3 && [k hasSuffix:@"다"]) {
                NSString *stem = ([k hasSuffix:@"하다"] && k.length >= 4)
                    ? [k substringToIndex:k.length - 2]
                    : [k substringToIndex:k.length - 1];
                if (stem.length >= 2 && [joined rangeOfString:stem].location != NSNotFound) {
                    hit = YES;
                }
            }
            if (hit) {
                [seenKeys addObject:k];
                [matchedRules addObject:[NSString stringWithFormat:@"  • %@ = %@", k, val]];
                if (matchedRules.count >= maxRules) break;
            }
        }
    }

    if (matchedRules.count == 0) return @"";

    return [NSString stringWithFormat:@"[TỪ ĐIỂN KHO TỪ ĐIỂN ONEDRIVE — BẮT BUỘC DÙNG ĐÚNG 100%% CÁC NGHĨA TIẾNG VIỆT NÀY KHI DỊCH LÔ TRANG NÀY]:\n%@",
            [matchedRules componentsJoinedByString:@"\n"]];
}

@end
