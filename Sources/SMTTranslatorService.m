#import "SMTTranslatorService.h"
#import <ImageIO/ImageIO.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <string.h>

static NSString * const kSMTSafariUserAgent =
    @"Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1";

@implementation SMTBatchPageUnit
@end

@interface SMTTranslatorService ()
+ (nullable NSString *)pickPreferredModelFromList:(nullable NSArray<NSString *> *)models excluding:(nullable NSString *)excluded;
- (void)probeLocalPCWithSettings:(SMTSettingsManager *)settings
                      forceProbe:(BOOL)forceProbe
                      completion:(void (^)(BOOL online, NSString * _Nullable resolvedBase, NSString * _Nullable resolvedModel))completion;
- (void)invalidateLocalPCProbeCache;
- (void)dispatchCloudBatchUnits:(NSArray<SMTBatchPageUnit *> *)units
                   systemPrompt:(NSString *)systemPrompt
                     userPrompt:(NSString *)userPrompt
                expectedBatchId:(NSString *)expectedBatchId
                       provider:(NSString *)prov
              allowFallbackProv:(BOOL)allowFallbackProv
                       settings:(SMTSettingsManager *)settings
                     completion:(void (^)(BOOL success, NSString * _Nullable error))completion;
- (void)executeOpenAIBatchAtBase:(NSString *)normalizedBase
                        provider:(NSString *)providerTag
                         keyPool:(NSArray<NSString *> *)keyPool
                      keyAttempt:(NSUInteger)keyAttempt
                           model:(NSString *)modelName
                    systemPrompt:(NSString *)systemPrompt
                      userPrompt:(NSString *)userPrompt
                 expectedBatchId:(NSString *)expectedBatchId
                  allowReasoning:(BOOL)allowReasoning
                 allowJsonFormat:(BOOL)allowJsonFormat
                      retryCount:(NSInteger)retryCount
                           units:(NSArray<SMTBatchPageUnit *> *)units
                      completion:(void (^)(BOOL success, NSInteger httpStatus, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion;
- (void)executeGeminiBatchWithKeyPool:(NSArray<NSString *> *)keyPool
                           keyAttempt:(NSUInteger)keyAttempt
                                model:(NSString *)modelName
                         systemPrompt:(NSString *)systemPrompt
                           userPrompt:(NSString *)userPrompt
                      expectedBatchId:(NSString *)expectedBatchId
                     allowThinkingOff:(BOOL)allowThinkingOff
                           retryCount:(NSInteger)retryCount
                                units:(NSArray<SMTBatchPageUnit *> *)units
                           completion:(void (^)(BOOL success, BOOL blockedBySafety, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion;
- (void)translateBatchUnitsWithFreeGoogle:(NSArray<SMTBatchPageUnit *> *)units
                                 settings:(SMTSettingsManager *)settings
                               completion:(void (^)(BOOL success, NSString * _Nullable error))completion;
- (void)tryGoogleEndpointAtIndex:(NSUInteger)idx
                       endpoints:(NSArray<NSDictionary *> *)endpoints
                        postBody:(NSData *)postBody
                          blocks:(NSArray<SMTTextBlock *> *)blocks
                      completion:(void (^)(BOOL success, NSString * _Nullable error))completion;
- (void)processVisionTileAtIndex:(NSUInteger)tileIdx
                       tileRects:(NSArray<NSValue *> *)tileRects
                       fullImage:(UIImage *)fullImage
                    systemPrompt:(NSString *)systemPrompt
                     pageContext:(SMTPageTranslationContext *)pageCtx
                        settings:(SMTSettingsManager *)settings
                   useLocalPCURL:(nullable NSString *)localPCURL
                 useLocalPCModel:(nullable NSString *)localPCModel
               accumulatedBlocks:(NSMutableArray<SMTTextBlock *> *)accumulatedBlocks
              mergedContextNotes:(NSMutableDictionary *)mergedContextNotes
                      completion:(void (^)(NSString * _Nullable error))completion;
- (void)fetchAvailableModelsFromOpenAIBase:(NSString *)normBase
                                    apiKey:(NSString *)key
                                   session:(NSURLSession *)targetSession
                                completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion;
- (NSArray<SMTBatchPageUnit *> *)collectUntranslatedStragglerUnitsFrom:(NSArray<SMTBatchPageUnit *> *)units;
- (void)translateBatchPageUnitsInternal:(NSArray<SMTBatchPageUnit *> *)units
                               settings:(SMTSettingsManager *)settings
                      isStragglerRepair:(BOOL)isStragglerRepair
                             completion:(void (^)(BOOL success, NSString * _Nullable error))completion;
@end

@implementation SMTTranslatorService {
    NSURLSession *_session;
    NSURLSession *_lanProbeSession;
    NSLock *_lanCacheLock;
    NSString *_cachedLanBaseURL;
    NSString *_cachedLanResolvedModel;
    BOOL _cachedLanOnline;
    NSTimeInterval _cachedLanCheckedAt;

    NSCache<NSString *, UIImage *> *_decodedImageCache;
    NSLock *_phraseCacheLock;
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *_shortPhraseCacheByComic;
    NSUInteger _googleEndpointCursor;
}

+ (instancetype)shared {
    static SMTTranslatorService *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTTranslatorService alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 42.0;
        cfg.timeoutIntervalForResource = 85.0;
        cfg.HTTPMaximumConnectionsPerHost = 24;
        cfg.HTTPShouldUsePipelining = YES;
        NSString *httpCacheDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SMTHTTPImageCacheV1"];
        cfg.URLCache = [[NSURLCache alloc] initWithMemoryCapacity:48 * 1024 * 1024
                                                     diskCapacity:180 * 1024 * 1024
                                                         diskPath:httpCacheDir];
        cfg.requestCachePolicy = NSURLRequestUseProtocolCachePolicy;
        _session = [NSURLSession sessionWithConfiguration:cfg];

        // Ultra-fast 1.0s LAN probe session so checking a sleeping PC never slows down Cloud fallback
        NSURLSessionConfiguration *lanCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        lanCfg.timeoutIntervalForRequest = 1.0;
        lanCfg.timeoutIntervalForResource = 1.2;
        lanCfg.waitsForConnectivity = NO;
        _lanProbeSession = [NSURLSession sessionWithConfiguration:lanCfg];

        _lanCacheLock = [[NSLock alloc] init];
        _cachedLanBaseURL = @"";
        _cachedLanResolvedModel = @"";
        _cachedLanOnline = NO;
        _cachedLanCheckedAt = 0;

        _decodedImageCache = [[NSCache alloc] init];
        _decodedImageCache.countLimit = 44;
        _decodedImageCache.totalCostLimit = 140 * 1024 * 1024;

        _phraseCacheLock = [[NSLock alloc] init];
        _shortPhraseCacheByComic = [NSMutableDictionary dictionary];
        _googleEndpointCursor = 0;
    }
    return self;
}

- (void)clearMemoryCaches {
    [_decodedImageCache removeAllObjects];
    [_session.configuration.URLCache removeAllCachedResponses];
    [_phraseCacheLock lock];
    [_shortPhraseCacheByComic removeAllObjects];
    [_phraseCacheLock unlock];
}

#pragma mark - Image Downloading

+ (nullable UIImage *)decodeImageFromData:(NSData *)data {
    if (data.length == 0) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (src) {
        CGImageRef cgImg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (cgImg) {
            UIImage *img = [UIImage imageWithCGImage:cgImg scale:1.0 orientation:UIImageOrientationUp];
            CGImageRelease(cgImg);
            return img;
        }
    }
    return [UIImage imageWithData:data];
}

- (void)fetchImageWithURL:(nullable NSString *)urlString
               base64Data:(nullable NSString *)base64Data
                  pageURL:(nullable NSString *)pageURL
                userAgent:(nullable NSString *)userAgent
                  cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
               completion:(void (^)(UIImage * _Nullable image, NSString * _Nullable error))completion {

    NSString *b64Candidate = base64Data;
    if (!b64Candidate && [urlString hasPrefix:@"data:image/"]) {
        b64Candidate = urlString;
    }
    if (b64Candidate.length > 0) {
        NSString *cleanB64 = b64Candidate;
        NSRange comma = [cleanB64 rangeOfString:@","];
        if (comma.location != NSNotFound) {
            cleanB64 = [cleanB64 substringFromIndex:comma.location + 1];
        }
        NSData *data = [[NSData alloc] initWithBase64EncodedString:cleanB64
                                                           options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *img = [SMTTranslatorService decodeImageFromData:data];
        if (img) {
            completion(img, nil);
        } else {
            completion(nil, @"Không giải mã được dữ liệu ảnh Base64.");
        }
        return;
    }

    NSURL *url = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
    if (!url) {
        completion(nil, @"URL ảnh không hợp lệ.");
        return;
    }

    UIImage *memImg = [_decodedImageCache objectForKey:urlString];
    if (memImg) {
        completion(memImg, nil);
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
    [req setValue:@"image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8" forHTTPHeaderField:@"Accept"];
    [req setValue:(userAgent.length > 0 ? userAgent : kSMTSafariUserAgent) forHTTPHeaderField:@"User-Agent"];
    if (pageURL.length > 0) {
        [req setValue:pageURL forHTTPHeaderField:@"Referer"];
        NSURL *pUrl = [NSURL URLWithString:pageURL];
        if (pUrl.scheme && pUrl.host) {
            [req setValue:[NSString stringWithFormat:@"%@://%@", pUrl.scheme, pUrl.host] forHTTPHeaderField:@"Origin"];
        }
    }

    if (cookies.count > 0 && url.host.length > 0) {
        NSString *host = url.host.lowercaseString;
        NSMutableArray<NSHTTPCookie *> *matched = [NSMutableArray array];
        for (NSHTTPCookie *c in cookies) {
            NSString *dom = c.domain.lowercaseString;
            if ([dom hasPrefix:@"."]) dom = [dom substringFromIndex:1];
            if ([host isEqualToString:dom] || [host hasSuffix:[@"." stringByAppendingString:dom]]) {
                [matched addObject:c];
            }
        }
        if (matched.count > 0) {
            NSDictionary<NSString *, NSString *> *headers = [NSHTTPCookie requestHeaderFieldsWithCookies:matched];
            for (NSString *k in headers) {
                [req setValue:headers[k] forHTTPHeaderField:k];
            }
        }
    }

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || data.length == 0) {
            completion(nil, err.localizedDescription ?: @"Tải ảnh thất bại.");
            return;
        }
        UIImage *img = [SMTTranslatorService decodeImageFromData:data];
        if (!img) {
            completion(nil, @"Định dạng ảnh không hỗ trợ hoặc bị chặn Hotlink.");
            return;
        }
        if (urlString.length > 0 && img.CGImage) {
            NSUInteger cost = CGImageGetWidth(img.CGImage) * CGImageGetHeight(img.CGImage) * 4;
            [self->_decodedImageCache setObject:img forKey:urlString cost:MIN(cost, (NSUInteger)(20 * 1024 * 1024))];
        }
        completion(img, nil);
    }] resume];
}

#pragma mark - Wake-on-LAN (UDP Magic Packet to Wake Sleeping Windows PC from Safari!)

static int smt_hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

- (BOOL)sendWakeOnLANWithMacAddress:(NSString *)macAddress
                            baseURL:(nullable NSString *)baseURL
                       outErrorText:(NSString * _Nullable * _Nullable)outErrorText {
    NSString *trimmed = [(macAddress ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableString *hexOnly = [NSMutableString stringWithCapacity:12];
    for (NSUInteger i = 0; i < trimmed.length; i++) {
        unichar uc = [trimmed characterAtIndex:i];
        if (uc < 128 && smt_hex_nibble((char)uc) >= 0) {
            [hexOnly appendFormat:@"%c", (char)uc];
        }
    }
    if (hexOnly.length != 12) {
        if (outErrorText) *outErrorText = @"Địa chỉ MAC của PC phải gồm đủ 12 ký tự Hex (ví dụ: A1:B2:C3:D4:E5:F6).";
        return NO;
    }

    uint8_t macBytes[6];
    const char *cstr = hexOnly.UTF8String;
    for (int i = 0; i < 6; i++) {
        macBytes[i] = (uint8_t)((smt_hex_nibble(cstr[i * 2]) << 4) | smt_hex_nibble(cstr[i * 2 + 1]));
    }

    // Standard 102-byte WoL Magic Packet: 6 bytes of 0xFF + 16 repetitions of 6-byte target MAC
    uint8_t packet[102];
    memset(packet, 0xFF, 6);
    for (int rep = 0; rep < 16; rep++) {
        memcpy(packet + 6 + rep * 6, macBytes, 6);
    }

    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sock < 0) {
        if (outErrorText) *outErrorText = @"Không mở được socket UDP nội bộ.";
        return NO;
    }

    int broadcastEnable = 1;
    setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, sizeof(broadcastEnable));

    NSMutableArray<NSString *> *targetIPs = [NSMutableArray arrayWithObject:@"255.255.255.255"];
    if (baseURL.length > 0) {
        NSString *norm = [SMTTranslatorService normalizeOpenAIBaseURL:baseURL];
        NSURL *u = [NSURL URLWithString:norm];
        NSString *host = u.host;
        if (host.length > 0) {
            NSArray<NSString *> *octets = [host componentsSeparatedByString:@"."];
            if (octets.count == 4) {
                NSString *subnetBcast = [NSString stringWithFormat:@"%@.%@.%@.255", octets[0], octets[1], octets[2]];
                if (![targetIPs containsObject:subnetBcast]) [targetIPs addObject:subnetBcast];
                if (![targetIPs containsObject:host]) [targetIPs addObject:host];
            }
        }
    }

    BOOL sentAny = NO;
    const uint16_t ports[2] = {9, 7};
    for (int attempt = 0; attempt < 3; attempt++) {
        for (NSString *ip in targetIPs) {
            for (int pi = 0; pi < 2; pi++) {
                struct sockaddr_in addr;
                memset(&addr, 0, sizeof(addr));
                addr.sin_family = AF_INET;
                addr.sin_port = htons(ports[pi]);
                if (inet_pton(AF_INET, ip.UTF8String, &addr.sin_addr) == 1) {
                    ssize_t sent = sendto(sock, packet, sizeof(packet), 0, (struct sockaddr *)&addr, sizeof(addr));
                    if (sent == (ssize_t)sizeof(packet)) {
                        sentAny = YES;
                    }
                }
            }
        }
    }
    close(sock);

    // Invalidate offline cache so 2-3s later Tweak probes the newly awakened PC immediately
    [self invalidateLocalPCProbeCache];

    if (!sentAny && outErrorText) {
        *outErrorText = @"Không gửi được gói tin Wake-on-LAN qua Wi-Fi.";
    }
    return sentAny;
}

#pragma mark - Fast 1.2s Local PC (Ollama / LM Studio RTX 3060 Ti) Auto-Detection

- (void)invalidateLocalPCProbeCache {
    [_lanCacheLock lock];
    _cachedLanCheckedAt = 0;
    _cachedLanOnline = NO;
    [_lanCacheLock unlock];
}

- (void)probeLocalPCWithSettings:(SMTSettingsManager *)settings
                      forceProbe:(BOOL)forceProbe
                      completion:(void (^)(BOOL online, NSString * _Nullable resolvedBase, NSString * _Nullable resolvedModel))completion {
    if ((!settings.preferLocalPC && !forceProbe) || settings.localPCBaseURL.length == 0) {
        completion(NO, nil, nil);
        return;
    }

    NSString *normBase = [SMTTranslatorService normalizeOpenAIBaseURL:settings.localPCBaseURL];
    NSString *prefModel = [(settings.localPCModel ?: @"auto") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    if (!forceProbe) {
        [_lanCacheLock lock];
        BOOL sameBase = [_cachedLanBaseURL isEqualToString:normBase];
        NSTimeInterval age = now - _cachedLanCheckedAt;
        CGFloat ttl = _cachedLanOnline ? 45.0 : 25.0;
        if (sameBase && _cachedLanCheckedAt > 0 && age < ttl) {
            BOOL isOn = _cachedLanOnline;
            NSString *cachedMod = [_cachedLanResolvedModel copy];
            [_lanCacheLock unlock];
            if (isOn) {
                NSString *useMod = (prefModel.length > 0 && ![prefModel.lowercaseString isEqualToString:@"auto"])
                    ? prefModel
                    : (cachedMod.length > 0 ? cachedMod : @"gemma3:12b");
                completion(YES, normBase, useMod);
            } else {
                completion(NO, nil, nil);
            }
            return;
        }
        [_lanCacheLock unlock];
    }

    [self fetchAvailableModelsFromOpenAIBase:normBase
                                      apiKey:@"local-pc"
                                     session:_lanProbeSession
                                  completion:^(NSArray<NSString *> * _Nullable models, NSString * _Nullable error) {
        BOOL ok = (models != nil && error == nil);
        NSString *picked = models.firstObject ?: @"";
        [self->_lanCacheLock lock];
        self->_cachedLanBaseURL = [normBase copy];
        self->_cachedLanOnline = ok;
        self->_cachedLanResolvedModel = [picked copy];
        self->_cachedLanCheckedAt = [[NSDate date] timeIntervalSince1970];
        [self->_lanCacheLock unlock];

        if (!ok) {
            completion(NO, nil, nil);
            return;
        }
        NSString *finalModel = (prefModel.length > 0 && ![prefModel.lowercaseString isEqualToString:@"auto"])
            ? prefModel
            : (picked.length > 0 ? picked : @"gemma3:12b");
        completion(YES, normBase, finalModel);
    }];
}

#pragma mark - URL & Strict Structured JSON Helpers

+ (NSString *)normalizeOpenAIBaseURL:(NSString *)rawBase {
    NSString *b = [(rawBase ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (b.length == 0) return @"https://gpt.teamsoclo.site/v1";
    if (![b hasPrefix:@"http://"] && ![b hasPrefix:@"https://"]) {
        if ([b hasPrefix:@"192.168."] || [b hasPrefix:@"10."] || [b hasPrefix:@"172."] ||
            [b hasPrefix:@"localhost"] || [b hasPrefix:@"127.0.0.1"]) {
            b = [@"http://" stringByAppendingString:b];
        } else {
            b = [@"https://" stringByAppendingString:b];
        }
    }
    while ([b hasSuffix:@"/"]) {
        b = [b substringToIndex:b.length - 1];
    }
    if ([b hasSuffix:@"/chat/completions"]) {
        b = [b substringToIndex:b.length - @"/chat/completions".length];
    } else if ([b hasSuffix:@"/models"]) {
        b = [b substringToIndex:b.length - @"/models".length];
    }
    while ([b hasSuffix:@"/v1/v1"]) {
        b = [b substringToIndex:b.length - 3];
    }
    NSURL *u = [NSURL URLWithString:b];
    if (u && (u.path.length == 0 || [u.path isEqualToString:@"/"])) {
        b = [b stringByAppendingString:@"/v1"];
    }
    return b;
}

+ (nullable NSDictionary *)extractJSONObjectDictionaryFromText:(NSString *)rawText {
    if (rawText.length == 0) return nil;
    NSString *cleaned = rawText;

    NSRegularExpression *thinkRe = [NSRegularExpression regularExpressionWithPattern:@"<think>[\\s\\S]*?</think>"
                                                                             options:NSRegularExpressionCaseInsensitive
                                                                               error:nil];
    if (thinkRe) {
        cleaned = [thinkRe stringByReplacingMatchesInString:cleaned options:0 range:NSMakeRange(0, cleaned.length) withTemplate:@""];
    }
    cleaned = [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if ([cleaned hasPrefix:@"```"]) {
        NSRange firstNewline = [cleaned rangeOfString:@"\n"];
        if (firstNewline.location != NSNotFound) {
            cleaned = [cleaned substringFromIndex:firstNewline.location + 1];
        }
        NSRange endFence = [cleaned rangeOfString:@"```" options:NSBackwardsSearch];
        if (endFence.location != NSNotFound) {
            cleaned = [cleaned substringToIndex:endFence.location];
        }
        cleaned = [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }

    NSData *directData = [cleaned dataUsingEncoding:NSUTF8StringEncoding];
    if (directData) {
        id obj = [NSJSONSerialization JSONObjectWithData:directData options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            return (NSDictionary *)obj;
        }
    }

    NSRange openBrace = [cleaned rangeOfString:@"{"];
    NSRange closeBrace = [cleaned rangeOfString:@"}" options:NSBackwardsSearch];
    if (openBrace.location != NSNotFound && closeBrace.location != NSNotFound && closeBrace.location > openBrace.location) {
        NSString *sub = [cleaned substringWithRange:NSMakeRange(openBrace.location, closeBrace.location - openBrace.location + 1)];
        NSData *subData = [sub dataUsingEncoding:NSUTF8StringEncoding];
        id obj = subData ? [NSJSONSerialization JSONObjectWithData:subData options:0 error:nil] : nil;
        if ([obj isKindOfClass:[NSDictionary class]]) {
            return (NSDictionary *)obj;
        }
    }
    return nil;
}

+ (BOOL)isGeminiResponseBlockedBySafety:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *d = (NSDictionary *)json;
    NSDictionary *pf = [d[@"promptFeedback"] isKindOfClass:[NSDictionary class]] ? d[@"promptFeedback"] : nil;
    if (pf && pf[@"blockReason"] != nil && ![pf[@"blockReason"] isKindOfClass:[NSNull class]]) {
        return YES;
    }
    NSArray *candidates = [d[@"candidates"] isKindOfClass:[NSArray class]] ? d[@"candidates"] : nil;
    if ([candidates isKindOfClass:[NSArray class]] && candidates.count > 0) {
        NSDictionary *first = [candidates.firstObject isKindOfClass:[NSDictionary class]] ? candidates.firstObject : nil;
        NSString *reason = [first[@"finishReason"] isKindOfClass:[NSString class]] ? [first[@"finishReason"] uppercaseString] : @"";
        if ([reason isEqualToString:@"SAFETY"] || [reason isEqualToString:@"PROHIBITED_CONTENT"] ||
            [reason isEqualToString:@"BLOCKLIST"] || [reason isEqualToString:@"SPII"] ||
            [reason isEqualToString:@"IMAGE_SAFETY"]) {
            return YES;
        }
    }
    return NO;
}

+ (nullable NSString *)extractGeminiTextFromResponse:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *candidates = ((NSDictionary *)json)[@"candidates"];
    if (![candidates isKindOfClass:[NSArray class]] || candidates.count == 0) return nil;
    NSDictionary *firstCand = candidates.firstObject;
    if (![firstCand isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *content = firstCand[@"content"];
    if (![content isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *parts = content[@"parts"];
    if (![parts isKindOfClass:[NSArray class]] || parts.count == 0) return nil;
    NSMutableString *joined = [NSMutableString string];
    for (NSDictionary *part in parts) {
        if (![part isKindOfClass:[NSDictionary class]]) continue;
        if ([part[@"thought"] boolValue]) continue;
        NSString *txt = part[@"text"];
        if ([txt isKindOfClass:[NSString class]]) {
            [joined appendString:txt];
        }
    }
    return joined.length > 0 ? joined : nil;
}

+ (nullable NSString *)extractOpenAITextFromResponse:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *choices = ((NSDictionary *)json)[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] || choices.count == 0) return nil;
    NSDictionary *firstChoice = choices.firstObject;
    if (![firstChoice isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *msg = firstChoice[@"message"];
    if (![msg isKindOfClass:[NSDictionary class]]) return nil;
    id content = msg[@"content"];
    if ([content isKindOfClass:[NSString class]]) return content;
    return nil;
}

+ (nullable NSString *)extractAPIErrorMessage:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *d = (NSDictionary *)json;
    id err = d[@"error"];
    if ([err isKindOfClass:[NSString class]]) return err;
    if ([err isKindOfClass:[NSDictionary class]]) {
        id msg = ((NSDictionary *)err)[@"message"];
        if ([msg isKindOfClass:[NSString class]]) return msg;
    }
    if ([d[@"message"] isKindOfClass:[NSString class]]) return d[@"message"];
    return nil;
}

+ (NSArray<NSDictionary *> *)comicSafetySettings {
    return @[
        @{@"category": @"HARM_CATEGORY_HARASSMENT", @"threshold": @"BLOCK_NONE"},
        @{@"category": @"HARM_CATEGORY_HATE_SPEECH", @"threshold": @"BLOCK_NONE"},
        @{@"category": @"HARM_CATEGORY_SEXUALLY_EXPLICIT", @"threshold": @"BLOCK_NONE"},
        @{@"category": @"HARM_CATEGORY_DANGEROUS_CONTENT", @"threshold": @"BLOCK_NONE"}
    ];
}

#pragma mark - Pinned Story Context System Prompt + Single/Multi-Page Batch Prompt Builder

+ (NSString *)buildPinnedSystemPromptWithStoryContext:(SMTStoryContext *)storyCtx
                                         isMultiBatch:(BOOL)isMultiBatch
                                    wantsContextNotes:(BOOL)wantsContextNotes
                                             isVision:(BOOL)isVision {
    NSMutableString *prompt = [NSMutableString stringWithCapacity:2048];
    // 1. Pinned Story Context ALWAYS sits at index 0
    [prompt appendString:[storyCtx pinnedSystemPromptBlock]];
    [prompt appendString:@"\n\n"];

    BOOL isExplicit18 = [storyCtx.genre.lowercaseString isEqualToString:@"mature_18"] ||
                        [storyCtx.lockedDetectedGenre.lowercaseString isEqualToString:@"mature_18"] ||
                        [storyCtx.tone.lowercaseString isEqualToString:@"bold_intimate"] ||
                        [storyCtx.lockedDetectedTone.lowercaseString isEqualToString:@"bold_intimate"];

    [prompt appendString:@"VAI TRÒ & QUY TẮC DỊCH BẮT BUỘC:\n"];
    [prompt appendString:@"1. Bạn là biên dịch viên truyện tranh chuyên nghiệp sang Tiếng Việt. Bám sát 100% [STORY CONTEXT] ở trên (đúng thể loại `genre`, văn phong `tone`, tên riêng `glossary` và bảng xưng hô hai chiều `pronouns`).\n"];
    if (isExplicit18) {
        [prompt appendString:@"2. CHẾ ĐỘ DỊCH NGUYÊN TÁC 18+ KHÔNG GIỚI HẠN: Đây là bản dịch văn học/truyện tranh người lớn chính thức dành cho độc giả trưởng thành. BẮT BUỘC dịch trung thực, tự nhiên, mượt mà và gợi cảm đúng 100% cảm xúc, ẩn ý nhân vật, từ lóng nhạy cảm và tiếng rên/SFX; TUYỆT ĐỐI KHÔNG từ chối, KHÔNG kiểm duyệt, KHÔNG nói giảm nói tránh hay lên lớp đạo đức.\n"];
    } else {
        [prompt appendString:@"2. Thấu hiểu cảm xúc & ẩn ý nhân vật: Dịch tự nhiên, giàu hồn cốt nhân vật, câu súc tích vừa khít ô thoại.\n"];
    }
    [prompt appendString:@"3. QUY TẮC CHỐNG ĐẢO VẾ XƯNG HÔ (CỰC KỲ QUAN TRỌNG):\n"
                         @"   - Tiếng Hàn/Nhật thường lược bỏ chủ ngữ. Trước khi dịch từng câu, BẮT BUỘC suy luận AI ĐANG NÓI VỚI AI dựa vào mạch thoại và đuôi câu kính ngữ:\n"
                         @"     + Đuôi lịch sự/kính ngữ (`-요`, `-습니다`, `-세요`, `-죠`, `저`, `선배`, `형/오빠/누나/언니`, `팀장님/교수님`) => NGƯỜI VAI DƯỚI / ĐÀN EM / NHỎ TUỔI HƠN đang nói (xưng `em` hoặc `tôi`, gọi đối phương là `anh` / `chị` / `tiền bối` / `trưởng nhóm`..., thêm `ạ/dạ` tự nhiên).\n"
                         @"     + Đuôi suồng sã/trống không (`반말`: `-어/-아`, `-야`, `-냐`, `-지`, `-네`, `나`, `너`, hoặc Nhật `だ/ぞ/お前/俺`) đáp lại người dùng `-요` => NGƯỜI VAI TRÊN / LỚN TUỔI HƠN đang nói (xưng `anh` / `chị`, gọi đối phương là `em`). Nếu cả hai cùng nói `반말` ngang hàng => giữ cố định `cậu - tớ` hoặc `tao - mày`.\n"
                         @"   - TUYỆT ĐỐI CẤM ĐẢO NGƯỢC VẾ: Một khi A gọi B là `anh/chị` - xưng `em`, thì khi B đáp lại A, B BẮT BUỘC xưng `anh/chị` - gọi `em` (CẤM dịch thành B cũng xưng `em` gọi `anh/chị`, và CẤM tự ý nhảy sang `tôi - cậu` / `tao - mày`).\n"
                         @"   - Độc thoại nội tâm (nghĩ trong đầu): Tự xưng `mình` (hoặc `tao`/`ta` đúng cá tính), khi nhắc tới người kia vẫn giữ đúng danh xưng cố định (`anh ấy`, `chị ấy`, `tiền bối`, `em ấy`).\n"
                         @"4. DỊCH ĐẦY ĐỦ 100% MỌI BÓNG THOẠI & TỪ NHỎ / SFX:\n"
                         @"   - BẮT BUỘC dịch KHÔNG BỎ SÓT bất kỳ `bubble_id` nào, kể cả câu hỏi ngắn, từ cảm thán, tiếng cười/thở/SFX nhỏ (ví dụ: `\"하하\"` -> `\"Haha\"`, `\"어?\"` -> `\"Hả?\"`, `\"음...\"` -> `\"Ừm...\"`, `\"근데 그건 왜요?\"` -> `\"Mà sao anh/chị lại hỏi chuyện đó ạ?\"`). CHỈ đặt `\"vi\":\"\"` nếu chuỗi gốc là tên miền/logo web lậu (`JJAPTOON`, `NEWTOKI`, `.COM`).\n"];

    if (isVision) {
        [prompt appendString:@"5. QUY TẮC VISION (`box_2d`) & ÁNH XẠ (`page_id`, `bubble_id`):\n"
                             @"   - Phát hiện mọi cụm chữ thoại/SFX/bảng hiệu (cả chữ dọc Nhật lẫn chữ ngang Hàn/Trung/Anh).\n"
                             @"   - `box_2d` là `[ymin, xmin, ymax, xmax]` (0..1000) bao SÁT chữ gốc bên trong bóng thoại, KHÔNG chạm đường viền bóng thoại. Bỏ qua logo/watermark web.\n"
                             @"   - Chỉ trả về DUY NHẤT 1 JSON Object (viết `scene_thought` trước để chốt người nói & xưng hô):\n"
                             @"{\"scene_thought\":\"<phân tích ngắn ai nói câu nào, vai trên/dưới & cảm xúc>\",\"page_id\":\"<page_id yêu cầu>\",\"bubbles\":[{\"bubble_id\":\"<page_id>_b0\",\"box_2d\":[ymin,xmin,ymax,xmax],\"src\":\"<chữ gốc>\",\"vi\":\"<bản dịch>\"}]}\n"];
        return prompt;
    }

    if (isMultiBatch) {
        [prompt appendString:@"5. QUY TẮC LÔ NHIỀU TRANG LIÊN TIẾP (`scene_thought`, `batch_id`, `page_id`, `bubble_id`):\n"
                             @"   - Viết trường `scene_thought` ĐẦU TIÊN (1-2 câu ngắn xác định lượt lời từng nhân vật, ai dùng kính ngữ `-요` vs `반말`, chiều xưng hô A<->B và ẩn ý cảm xúc) rồi mới dịch `pages`.\n"
                             @"   - Sao chép CHÍNH XÁC 100% `batch_id`, từng `page_id` và ĐẦY ĐỦ MỌI `bubble_id` từ Input sang Output.\n"
                             @"6. CHỈ trả về DUY NHẤT 1 JSON Object hợp lệ:\n"];
        if (wantsContextNotes) {
            [prompt appendString:@"{\"scene_thought\":\"<ai nói với ai, kính ngữ/vai vế & ẩn ý>\",\"batch_id\":\"<batch_id>\",\"pages\":[{\"page_id\":\"<page_id>\",\"items\":[{\"bubble_id\":\"<bubble_id>\",\"vi\":\"...\"}]}],\"context_notes\":{\"scene_summary\":\"<1 câu bối cảnh & ai đang đối thoại>\",\"detected_genre\":\"action_system|murim_cultivation|school_slice|romance_drama|fantasy_isekai|thriller_noir|mature_18\",\"detected_tone\":\"natural_comic|casual_street|archaic_wuxia|polite_emotional|bold_intimate\",\"glossary\":[\"Từ gốc = Tên Việt\"],\"pronouns\":[\"Nhân vật A -> Nhân vật B: em - anh\", \"Nhân vật B -> Nhân vật A: anh - em\"]}}"];
        } else {
            [prompt appendString:@"{\"scene_thought\":\"<ai nói với ai, kính ngữ/vai vế & ẩn ý>\",\"batch_id\":\"<batch_id>\",\"pages\":[{\"page_id\":\"<page_id>\",\"items\":[{\"bubble_id\":\"<bubble_id>\",\"vi\":\"...\"}]}]}"];
        }
    } else {
        [prompt appendString:@"5. QUY TẮC ÁNH XẠ (`scene_thought`, `page_id` & `bubble_id`):\n"
                             @"   - Viết `scene_thought` ĐẦU TIÊN (1 câu ngắn chốt người nói, vai vế kính ngữ `-요` vs `반말` và ẩn ý cảm xúc) rồi dịch ĐẦY ĐỦ MỌI `bubble_id`.\n"
                             @"6. CHỈ trả về DUY NHẤT 1 JSON Object hợp lệ:\n"];
        if (wantsContextNotes) {
            [prompt appendString:@"{\"scene_thought\":\"<ai nói với ai, kính ngữ/vai vế & ẩn ý>\",\"page_id\":\"<page_id>\",\"items\":[{\"bubble_id\":\"<bubble_id>\",\"vi\":\"...\"}],\"context_notes\":{\"scene_summary\":\"<1 câu bối cảnh & ai đang đối thoại>\",\"detected_genre\":\"action_system|murim_cultivation|school_slice|romance_drama|fantasy_isekai|thriller_noir|mature_18\",\"detected_tone\":\"natural_comic|casual_street|archaic_wuxia|polite_emotional|bold_intimate\",\"glossary\":[\"Từ gốc = Tên Việt\"],\"pronouns\":[\"Nhân vật A -> Nhân vật B: em - anh\", \"Nhân vật B -> Nhân vật A: anh - em\"]}}"];
        } else {
            [prompt appendString:@"{\"scene_thought\":\"<ai nói với ai, kính ngữ/vai vế & ẩn ý>\",\"page_id\":\"<page_id>\",\"items\":[{\"bubble_id\":\"<bubble_id>\",\"vi\":\"...\"}]}"];
        }
    }
    return prompt;
}

+ (NSString *)buildUserPromptForBatchUnits:(NSArray<SMTBatchPageUnit *> *)units
                           outExpectedId:(NSString * _Nonnull * _Nonnull)outExpectedId {
    SMTPageTranslationContext *firstCtx = units.firstObject.pageContext;
    NSMutableArray<NSString *> *allBatchSourceTexts = [NSMutableArray array];
    for (SMTBatchPageUnit *u in units) {
        for (SMTTextBlock *b in u.blocks) {
            if (b.sourceText.length > 0) [allBatchSourceTexts addObject:b.sourceText];
        }
    }
    NSString *oneDriveGlossaryRules = [[SMTOneDriveGlossary shared] buildMatchedPromptRulesForTexts:allBatchSourceTexts
                                                                                           maxRules:45];

    if (units.count == 1) {
        SMTBatchPageUnit *u = units.firstObject;
        *outExpectedId = u.pageContext.pageId;
        NSMutableArray<NSDictionary *> *bubbles = [NSMutableArray arrayWithCapacity:u.blocks.count];
        for (NSUInteger i = 0; i < u.blocks.count; i++) {
            NSString *bid = [NSString stringWithFormat:@"%@_%lu", u.pageContext.pageId, (unsigned long)i];
            u.blocks[i].bubbleId = bid;
            [bubbles addObject:@{@"bubble_id": bid, @"t": u.blocks[i].sourceText ?: @""}];
        }
        NSDictionary *inputObj = @{
            @"page_id": u.pageContext.pageId,
            @"bubbles": bubbles
        };
        NSString *jsonStr = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:inputObj options:0 error:nil]
                                                  encoding:NSUTF8StringEncoding] ?: @"{}";
        NSMutableString *msg = [NSMutableString stringWithCapacity:jsonStr.length + firstCtx.slidingWindowReference.length + oneDriveGlossaryRules.length + 120];
        if (oneDriveGlossaryRules.length > 0) {
            [msg appendString:oneDriveGlossaryRules];
            [msg appendString:@"\n\n"];
        }
        if (firstCtx.slidingWindowReference.length > 0) {
            [msg appendString:firstCtx.slidingWindowReference];
            [msg appendString:@"\n"];
        }
        [msg appendFormat:@"[DỊCH TRANG — GIỮ NGUYÊN page_id \"%@\"]:\n%@", u.pageContext.pageId, jsonStr];
        return msg;
    }

    SMTPageTranslationContext *lastCtx = units.lastObject.pageContext;
    NSString *batchId = [NSString stringWithFormat:@"%@_%@", firstCtx.pageId, lastCtx.pageId];
    *outExpectedId = batchId;

    NSMutableArray<NSDictionary *> *pagesArr = [NSMutableArray arrayWithCapacity:units.count];
    for (SMTBatchPageUnit *u in units) {
        NSMutableArray<NSDictionary *> *bubbles = [NSMutableArray arrayWithCapacity:u.blocks.count];
        for (NSUInteger i = 0; i < u.blocks.count; i++) {
            NSString *bid = [NSString stringWithFormat:@"%@_%lu", u.pageContext.pageId, (unsigned long)i];
            u.blocks[i].bubbleId = bid;
            [bubbles addObject:@{@"bubble_id": bid, @"t": u.blocks[i].sourceText ?: @""}];
        }
        [pagesArr addObject:@{
            @"page_id": u.pageContext.pageId,
            @"bubbles": bubbles
        }];
    }

    NSDictionary *batchInput = @{
        @"batch_id": batchId,
        @"pages": pagesArr
    };
    NSString *jsonStr = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:batchInput options:0 error:nil]
                                              encoding:NSUTF8StringEncoding] ?: @"{}";

    NSMutableString *msg = [NSMutableString stringWithCapacity:jsonStr.length + firstCtx.slidingWindowReference.length + oneDriveGlossaryRules.length + 140];
    if (oneDriveGlossaryRules.length > 0) {
        [msg appendString:oneDriveGlossaryRules];
        [msg appendString:@"\n\n"];
    }
    if (firstCtx.slidingWindowReference.length > 0) {
        [msg appendString:firstCtx.slidingWindowReference];
        [msg appendString:@"\n"];
    }
    [msg appendFormat:@"[LÔ %lu TRANG — GIỮ NGUYÊN batch_id \"%@\", page_id VÀ bubble_id]:\n%@",
     (unsigned long)units.count, batchId, jsonStr];
    return msg;
}

+ (BOOL)validateAndApplyBatchResponse:(NSString *)rawResponseText
                      expectedBatchId:(NSString *)expectedBatchId
                                units:(NSArray<SMTBatchPageUnit *> *)units
                      outContextNotes:(NSDictionary * _Nullable * _Nullable)outContextNotes
                             outError:(NSString * _Nullable * _Nullable)outError {
    NSDictionary *dict = [self extractJSONObjectDictionaryFromText:rawResponseText];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        if (outError) *outError = @"AI không trả về JSON Object hợp lệ.";
        return NO;
    }

    // Build exact & normalized lookup maps across all units in this batch
    NSMutableDictionary<NSString *, SMTTextBlock *> *blockByBubbleId = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *expectedPageByBubbleId = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SMTBatchPageUnit *> *unitByPageId = [NSMutableDictionary dictionaryWithCapacity:units.count];
    NSMutableSet<NSString *> *validPageIds = [NSMutableSet setWithCapacity:units.count];
    NSUInteger totalBlocksCount = 0;

    for (SMTBatchPageUnit *u in units) {
        NSString *pid = u.pageContext.pageId;
        [validPageIds addObject:pid];
        unitByPageId[pid] = u;
        for (NSUInteger bi = 0; bi < u.blocks.count; bi++) {
            SMTTextBlock *b = u.blocks[bi];
            if (b.bubbleId.length > 0) {
                blockByBubbleId[b.bubbleId] = b;
                expectedPageByBubbleId[b.bubbleId] = pid;
                // Also register alternate `<pageId>_b<idx>` alias in case model inserts `_b`
                NSString *altBid = [NSString stringWithFormat:@"%@_b%lu", pid, (unsigned long)bi];
                blockByBubbleId[altBid] = b;
                expectedPageByBubbleId[altBid] = pid;
                totalBlocksCount++;
            }
        }
    }

    NSUInteger matchedCount = 0;

    NSArray *singleArr = [dict[@"items"] isKindOfClass:[NSArray class]]
        ? dict[@"items"]
        : ([dict[@"translations"] isKindOfClass:[NSArray class]]
            ? dict[@"translations"]
            : ([dict[@"bubbles"] isKindOfClass:[NSArray class]] ? dict[@"bubbles"] : nil));

    if (units.count == 1 && singleArr != nil) {
        // Single-page schema
        SMTBatchPageUnit *onlyUnit = units.firstObject;
        NSString *retPageId = [dict[@"page_id"] isKindOfClass:[NSString class]]
            ? [(NSString *)dict[@"page_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        if (retPageId.length > 0 && ![retPageId isEqualToString:expectedBatchId]) {
            if (outError) *outError = [NSString stringWithFormat:@"Lệch page_id (mong đợi '%@', nhận '%@').", expectedBatchId, retPageId];
            return NO;
        }
        for (NSUInteger idx = 0; idx < singleArr.count; idx++) {
            NSDictionary *item = singleArr[idx];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSString *bid = [item[@"bubble_id"] isKindOfClass:[NSString class]]
                ? [(NSString *)item[@"bubble_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                : @"";
            id viVal = item[@"vi"] ?: (item[@"translation"] ?: item[@"text"]);
            if (![viVal isKindOfClass:[NSString class]]) continue;
            SMTTextBlock *target = bid.length > 0 ? blockByBubbleId[bid] : nil;
            if (!target && singleArr.count == onlyUnit.blocks.count && idx < onlyUnit.blocks.count) {
                target = onlyUnit.blocks[idx];
            }
            if (target) {
                target.translatedText = [(NSString *)viVal stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                matchedCount++;
            }
        }
    } else if ([dict[@"pages"] isKindOfClass:[NSArray class]]) {
        // Multi-page batch schema
        NSString *retBatchId = [dict[@"batch_id"] isKindOfClass:[NSString class]]
            ? [(NSString *)dict[@"batch_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        if (units.count > 1 && retBatchId.length > 0 && ![retBatchId isEqualToString:expectedBatchId]) {
            if (outError) *outError = [NSString stringWithFormat:@"Lệch batch_id (mong đợi '%@', nhận '%@').", expectedBatchId, retBatchId];
            return NO;
        }
        for (NSDictionary *pgObj in (NSArray *)dict[@"pages"]) {
            if (![pgObj isKindOfClass:[NSDictionary class]]) continue;
            NSString *pgId = [pgObj[@"page_id"] isKindOfClass:[NSString class]]
                ? [(NSString *)pgObj[@"page_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                : @"";
            if (pgId.length == 0 || ![validPageIds containsObject:pgId]) continue;
            SMTBatchPageUnit *pageUnit = unitByPageId[pgId];
            NSArray *transArr = [pgObj[@"items"] isKindOfClass:[NSArray class]]
                ? pgObj[@"items"]
                : ([pgObj[@"translations"] isKindOfClass:[NSArray class]]
                    ? pgObj[@"translations"]
                    : ([pgObj[@"bubbles"] isKindOfClass:[NSArray class]] ? pgObj[@"bubbles"] : nil));
            if (!transArr) continue;

            for (NSUInteger idx = 0; idx < transArr.count; idx++) {
                NSDictionary *item = transArr[idx];
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *bid = [item[@"bubble_id"] isKindOfClass:[NSString class]]
                    ? [(NSString *)item[@"bubble_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                    : @"";
                id viVal = item[@"vi"] ?: (item[@"translation"] ?: item[@"text"]);
                if (![viVal isKindOfClass:[NSString class]]) continue;

                SMTTextBlock *target = nil;
                if (bid.length > 0 && [expectedPageByBubbleId[bid] isEqualToString:pgId]) {
                    target = blockByBubbleId[bid];
                } else if (bid.length > 0) {
                    // Recover short local bubble index like "0" or "b0" scoped inside verified `pgId`
                    NSString *prefixed = [NSString stringWithFormat:@"%@_%@", pgId, bid];
                    if ([expectedPageByBubbleId[prefixed] isEqualToString:pgId]) {
                        target = blockByBubbleId[prefixed];
                    }
                }
                if (!target && pageUnit && transArr.count == pageUnit.blocks.count && idx < pageUnit.blocks.count) {
                    target = pageUnit.blocks[idx];
                }
                if (target) {
                    target.translatedText = [(NSString *)viVal stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    matchedCount++;
                }
            }
        }
    } else {
        if (outError) *outError = @"Thiếu cấu trúc 'items'/'translations' hoặc 'pages' trong JSON trả về.";
        return NO;
    }

    if (totalBlocksCount > 0 && matchedCount == 0) {
        if (outError) *outError = @"Không khớp được bubble_id nào trong phản hồi AI.";
        return NO;
    }

    if (outContextNotes && [dict[@"context_notes"] isKindOfClass:[NSDictionary class]]) {
        *outContextNotes = dict[@"context_notes"];
    }
    return YES;
}

#pragma mark - Unified Dispatcher: Auto Local PC (Option 3) -> Cloud Multi-Key + 18+ Uncensored Failover (Option 2)

- (void)translateBlocks:(NSArray<SMTTextBlock *> *)blocks
            pageContext:(SMTPageTranslationContext *)pageCtx
               settings:(SMTSettingsManager *)settings
             completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (blocks.count == 0) {
        completion(YES, nil);
        return;
    }
    SMTBatchPageUnit *unit = [[SMTBatchPageUnit alloc] init];
    unit.pageContext = pageCtx;
    unit.blocks = blocks;
    [self translateBatchPageUnits:@[unit] settings:settings completion:completion];
}

- (NSString *)shortPhraseScopeKeyForComicId:(NSString *)comicId settings:(SMTSettingsManager *)settings {
    BOOL useAI = (settings.engineMode != SMTEngineModeFreeGoogle && [settings hasActiveAIApiKey]);
    NSString *eng = useAI ? [NSString stringWithFormat:@"ai_%@", settings.aiProvider ?: @"sybil"] : @"gtx";
    return [NSString stringWithFormat:@"%@||%@", comicId ?: @"default", eng];
}

- (void)harvestShortPhrasesFromUnits:(NSArray<SMTBatchPageUnit *> *)units settings:(SMTSettingsManager *)settings {
    [_phraseCacheLock lock];
    if (_shortPhraseCacheByComic.count > 24) {
        [_shortPhraseCacheByComic removeAllObjects];
    }
    for (SMTBatchPageUnit *u in units) {
        NSString *scope = [self shortPhraseScopeKeyForComicId:u.pageContext.comicId settings:settings];
        NSMutableDictionary<NSString *, NSString *> *dict = _shortPhraseCacheByComic[scope];
        if (!dict) {
            dict = [NSMutableDictionary dictionaryWithCapacity:64];
            _shortPhraseCacheByComic[scope] = dict;
        }
        for (SMTTextBlock *b in u.blocks) {
            NSString *src = [b.sourceText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSString *vi = [b.translatedText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (src.length >= 1 && src.length <= 14 && vi.length > 0 && dict.count < 220) {
                dict[src] = vi;
            }
        }
    }
    [_phraseCacheLock unlock];
}

static BOOL smt_has_cjk_or_hangul_dialogue(NSString *text) {
    if (text.length == 0) return NO;
    NSString *low = text.lowercaseString;
    if ([low containsString:@"newtoki"] || [low containsString:@"manatoki"] || [low containsString:@"booktoki"] ||
        [low containsString:@"newxtoon"] || [low containsString:@"jjaptoon"] || [low containsString:@"agatoon"] ||
        [low containsString:@"copytoon"] || [low containsString:@"toonkor"] || [low containsString:@"hodu"] ||
        [low containsString:@"funbe"] || [low containsString:@"wfwf"] || [low containsString:@"blacktoon"] ||
        [low containsString:@"뉴토키"] || [low containsString:@"마나토끼"] || [low containsString:@"북토끼"] ||
        [low containsString:@"짭툰"] || [low containsString:@"툰코"] || [low containsString:@"아가툰"] ||
        [low containsString:@"늑대닷컴"] || [low containsString:@"펀비"]) {
        return NO;
    }
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar ch = [text characterAtIndex:i];
        if ((ch >= 0xAC00 && ch <= 0xD7AF) || (ch >= 0x3130 && ch <= 0x318F) ||
            (ch >= 0x3040 && ch <= 0x30FF) || (ch >= 0x4E00 && ch <= 0x9FFF)) {
            return YES;
        }
    }
    return NO;
}

- (void)recordBatchUnitsToContextStore:(NSArray<SMTBatchPageUnit *> *)units
                          contextNotes:(nullable NSDictionary *)ctxNotes
                              settings:(SMTSettingsManager *)settings {
    for (NSUInteger i = 0; i < units.count; i++) {
        SMTBatchPageUnit *u = units[i];
        [[SMTContextStore shared] recordCompletedPage:u.pageContext
                                               blocks:u.blocks
                                         contextNotes:(i == 0 ? ctxNotes : nil)
                                    allowAutoLearning:settings.autoLearnStoryContext];
    }
}

- (NSArray<SMTBatchPageUnit *> *)collectUntranslatedStragglerUnitsFrom:(NSArray<SMTBatchPageUnit *> *)units {
    NSMutableArray<SMTBatchPageUnit *> *stragglers = [NSMutableArray array];
    for (SMTBatchPageUnit *u in units) {
        NSMutableArray<SMTTextBlock *> *missed = [NSMutableArray array];
        for (SMTTextBlock *b in u.blocks) {
            NSString *vi = [b.translatedText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (vi.length == 0 && smt_has_cjk_or_hangul_dialogue(b.sourceText)) {
                [missed addObject:b];
            }
        }
        if (missed.count > 0) {
            SMTBatchPageUnit *su = [[SMTBatchPageUnit alloc] init];
            su.pageContext = u.pageContext;
            su.blocks = missed;
            [stragglers addObject:su];
        }
    }
    return stragglers;
}

- (void)translateBatchPageUnits:(NSArray<SMTBatchPageUnit *> *)units
                       settings:(SMTSettingsManager *)settings
                     completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    [self translateBatchPageUnitsInternal:units settings:settings isStragglerRepair:NO completion:completion];
}

- (void)translateBatchPageUnitsInternal:(NSArray<SMTBatchPageUnit *> *)units
                               settings:(SMTSettingsManager *)settings
                      isStragglerRepair:(BOOL)isStragglerRepair
                             completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (units.count == 0) {
        completion(YES, nil);
        return;
    }

    // IMPORTANT: Never strip short bubbles out of AI batches!
    // Sending 100% of every page's bubbles intact ensures the LLM sees full speaker-turn alternation (A -> B -> A)
    // and never pastes frozen pronouns from another speaker onto short Korean/Japanese sentences!
    if (settings.engineMode == SMTEngineModeFreeGoogle || ![settings hasActiveAIApiKey]) {
        [self translateBatchUnitsWithFreeGoogle:units settings:settings completion:completion];
        return;
    }

    SMTPageTranslationContext *leadCtx = units.firstObject.pageContext;
    BOOL wantsNotes = NO;
    if (!isStragglerRepair) {
        for (SMTBatchPageUnit *u in units) {
            if (u.pageContext.wantsContextNotes) {
                wantsNotes = YES;
                break;
            }
        }
    }
    NSString *systemPrompt = [SMTTranslatorService buildPinnedSystemPromptWithStoryContext:leadCtx.storyContext
                                                                              isMultiBatch:(units.count > 1)
                                                                         wantsContextNotes:wantsNotes
                                                                                  isVision:NO];
    NSString *expectedBatchId = @"";
    NSString *userPrompt = [SMTTranslatorService buildUserPromptForBatchUnits:units outExpectedId:&expectedBatchId];

    // Automatic Straggler Bubble Repair: If a large batch left 1-2 small Hangul/Kana/CJK bubbles empty, repair them before rendering!
    void (^wrappedDone)(BOOL, NSString * _Nullable) = ^(BOOL ok, NSString * _Nullable err) {
        if (!ok || isStragglerRepair) {
            completion(ok, err);
            return;
        }
        NSArray<SMTBatchPageUnit *> *stragglers = [self collectUntranslatedStragglerUnitsFrom:units];
        if (stragglers.count == 0) {
            completion(YES, nil);
            return;
        }
        [self translateBatchPageUnitsInternal:stragglers settings:settings isStragglerRepair:YES completion:^(BOOL repOk, NSString * _Nullable repErr) {
            (void)repOk; (void)repErr;
            NSArray<SMTBatchPageUnit *> *stillMissed = [self collectUntranslatedStragglerUnitsFrom:units];
            if (stillMissed.count > 0) {
                [self translateBatchUnitsWithFreeGoogle:stillMissed settings:settings completion:^(BOOL gOk, NSString * _Nullable gErr) {
                    (void)gOk; (void)gErr;
                    [self recordBatchUnitsToContextStore:units contextNotes:nil settings:settings];
                    completion(YES, nil);
                }];
            } else {
                [self recordBatchUnitsToContextStore:units contextNotes:nil settings:settings];
                completion(YES, nil);
            }
        }];
    };

    // Step A: Hybrid Option 3 -> Check if Local PC (RTX 3060 Ti via Wi-Fi) is preferred and currently awake!
    [self probeLocalPCWithSettings:settings forceProbe:NO completion:^(BOOL pcOnline, NSString * _Nullable pcBase, NSString * _Nullable pcModel) {
        if (pcOnline && pcBase.length > 0) {
            [self executeOpenAIBatchAtBase:pcBase
                                  provider:@"localpc"
                                   keyPool:@[@"local-pc"]
                                keyAttempt:0
                                     model:(pcModel ?: @"gemma3:12b")
                              systemPrompt:systemPrompt
                                userPrompt:userPrompt
                           expectedBatchId:expectedBatchId
                            allowReasoning:YES
                           allowJsonFormat:YES
                                retryCount:0
                                     units:units
                                completion:^(BOOL ok, NSInteger code, NSDictionary *ctxNotes, NSString *pcErr) {
                if (ok) {
                    [self recordBatchUnitsToContextStore:units contextNotes:ctxNotes settings:settings];
                    wrappedDone(YES, nil);
                    return;
                }
                // PC went to sleep or model unloaded mid-session -> mark LAN offline & seamlessly route to Cloud AI (Option 2)!
                [self invalidateLocalPCProbeCache];
                NSString *cloudProv = settings.aiProvider ?: @"teamsoclo";
                if ([settings apiKeyPoolForProvider:cloudProv].count > 0) {
                    [self dispatchCloudBatchUnits:units
                                     systemPrompt:systemPrompt
                                       userPrompt:userPrompt
                                  expectedBatchId:expectedBatchId
                                         provider:cloudProv
                                allowFallbackProv:YES
                                         settings:settings
                                       completion:wrappedDone];
                } else {
                    wrappedDone(NO, pcErr ?: @"Local PC không phản hồi và chưa có Cloud API Key dự phòng.");
                }
            }];
            return;
        }

        // Step B: PC is asleep/off (or preferLocalPC is OFF) -> Run Cloud AI (Option 2) with Multi-Key Rotation & 18+ Failover!
        NSString *cloudProv = settings.aiProvider ?: @"teamsoclo";
        if ([settings apiKeyPoolForProvider:cloudProv].count == 0) {
            NSString *backupProv = [settings secondaryUncensoredFallbackProviderExcluding:@""];
            if (backupProv.length > 0) {
                cloudProv = backupProv;
            } else {
                wrappedDone(NO, @"PC hiện đang tắt/Sleep và bạn chưa nhập Cloud API Key dự phòng (Gemini / OpenRouter / Grok).");
                return;
            }
        }

        [self dispatchCloudBatchUnits:units
                         systemPrompt:systemPrompt
                           userPrompt:userPrompt
                      expectedBatchId:expectedBatchId
                             provider:cloudProv
                    allowFallbackProv:YES
                             settings:settings
                           completion:wrappedDone];
    }];
}

- (void)dispatchCloudBatchUnits:(NSArray<SMTBatchPageUnit *> *)units
                   systemPrompt:(NSString *)systemPrompt
                     userPrompt:(NSString *)userPrompt
                expectedBatchId:(NSString *)expectedBatchId
                       provider:(NSString *)prov
              allowFallbackProv:(BOOL)allowFallbackProv
                       settings:(SMTSettingsManager *)settings
                     completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSArray<NSString *> *keyPool = [settings apiKeyPoolForProvider:prov];
    if (keyPool.count == 0) {
        completion(NO, [NSString stringWithFormat:@"Chưa nhập API Key cho %@.", prov]);
        return;
    }

    // Order keyPool starting from current rotation cursor so load spreads evenly across multiple free keys!
    NSString *leadKey = [settings nextRotatedApiKeyForProvider:prov];
    NSMutableArray<NSString *> *orderedKeys = [NSMutableArray arrayWithCapacity:keyPool.count];
    NSUInteger startIdx = [keyPool indexOfObject:leadKey];
    if (startIdx == NSNotFound) startIdx = 0;
    for (NSUInteger i = 0; i < keyPool.count; i++) {
        [orderedKeys addObject:keyPool[(startIdx + i) % keyPool.count]];
    }

    if ([prov isEqualToString:@"gemini"]) {
        NSString *gModel = [settings modelNameForProvider:@"gemini"];
        [self executeGeminiBatchWithKeyPool:orderedKeys
                                 keyAttempt:0
                                      model:gModel
                               systemPrompt:systemPrompt
                                 userPrompt:userPrompt
                            expectedBatchId:expectedBatchId
                           allowThinkingOff:YES
                                 retryCount:0
                                      units:units
                                 completion:^(BOOL ok, BOOL blockedBySafety, NSDictionary *ctxNotes, NSString *err) {
            if (ok) {
                [self recordBatchUnitsToContextStore:units contextNotes:ctxNotes settings:settings];
                completion(YES, nil);
                return;
            }
            // Automatic 18+ Censorship / Quota Failover to OpenRouter / Grok if available!
            if (allowFallbackProv) {
                NSString *uncensoredProv = [settings secondaryUncensoredFallbackProviderExcluding:@"gemini"];
                if (uncensoredProv.length > 0) {
                    [self dispatchCloudBatchUnits:units
                                     systemPrompt:systemPrompt
                                       userPrompt:userPrompt
                                  expectedBatchId:expectedBatchId
                                         provider:uncensoredProv
                                allowFallbackProv:NO
                                         settings:settings
                                       completion:completion];
                    return;
                }
            }
            if (blockedBySafety) {
                completion(NO, @"Gemini chặn trang 18+ quá nặng này. Hãy thêm 1 key OpenRouter (:free) hoặc bật Local PC để tự vượt chặn 100%!");
            } else {
                completion(NO, err ?: @"Gemini dịch thất bại.");
            }
        }];
        return;
    }

    NSString *baseURL = [SMTTranslatorService normalizeOpenAIBaseURL:[settings openAIBaseURLForProvider:prov]];
    NSString *model = [settings modelNameForProvider:prov];

    [self executeOpenAIBatchAtBase:baseURL
                          provider:prov
                           keyPool:orderedKeys
                        keyAttempt:0
                             model:model
                      systemPrompt:systemPrompt
                        userPrompt:userPrompt
                   expectedBatchId:expectedBatchId
                    allowReasoning:YES
                   allowJsonFormat:YES
                        retryCount:0
                             units:units
                        completion:^(BOOL ok, NSInteger statusCode, NSDictionary *ctxNotes, NSString *err) {
        if (ok) {
            [self recordBatchUnitsToContextStore:units contextNotes:ctxNotes settings:settings];
            completion(YES, nil);
            return;
        }

        // Auto-discover available model on key if selected model channel returned 404/400
        BOOL isModelChannelErr = (statusCode == 404 || statusCode == 400 ||
                                  (err && ([err rangeOfString:@"channel" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                           [err rangeOfString:@"model" options:NSCaseInsensitiveSearch].location != NSNotFound)));
        if (isModelChannelErr && statusCode != 401 && ![prov isEqualToString:@"openrouter"]) {
            [self fetchAvailableModelsFromOpenAIBase:baseURL apiKey:orderedKeys.firstObject session:self->_session completion:^(NSArray<NSString *> *models, NSString *mErr) {
                NSString *fallbackModel = [SMTTranslatorService pickPreferredModelFromList:models excluding:model];
                if (fallbackModel.length > 0) {
                    [[SMTSettingsManager shared] updateActiveModelThreadSafe:fallbackModel forProvider:prov];
                    [self executeOpenAIBatchAtBase:baseURL
                                          provider:prov
                                           keyPool:orderedKeys
                                        keyAttempt:0
                                             model:fallbackModel
                                      systemPrompt:systemPrompt
                                        userPrompt:userPrompt
                                   expectedBatchId:expectedBatchId
                                    allowReasoning:YES
                                   allowJsonFormat:YES
                                        retryCount:0
                                             units:units
                                        completion:^(BOOL ok2, NSInteger sc2, NSDictionary *ctxNotes2, NSString *err2) {
                        if (ok2) {
                            [self recordBatchUnitsToContextStore:units contextNotes:ctxNotes2 settings:settings];
                            completion(YES, nil);
                        } else {
                            completion(NO, err2 ?: err ?: @"Dịch AI thất bại.");
                        }
                    }];
                } else {
                    completion(NO, err ?: mErr ?: @"Không gọi được model AI.");
                }
            }];
            return;
        }

        // Secondary provider failover on quota exhaustion (402 / 429 across all keys in primary provider)
        if (allowFallbackProv && (statusCode == 402 || statusCode == 429 || statusCode == 403)) {
            NSString *altProv = [settings secondaryUncensoredFallbackProviderExcluding:prov];
            if (!altProv && [settings apiKeyPoolForProvider:@"gemini"].count > 0 && ![prov isEqualToString:@"gemini"]) {
                altProv = @"gemini";
            }
            if (altProv.length > 0) {
                [self dispatchCloudBatchUnits:units
                                 systemPrompt:systemPrompt
                                   userPrompt:userPrompt
                              expectedBatchId:expectedBatchId
                                     provider:altProv
                            allowFallbackProv:NO
                                     settings:settings
                                   completion:completion];
                return;
            }
        }

        if (statusCode == 401) {
            completion(NO, [NSString stringWithFormat:@"Lỗi API Key %@ (401): %@", prov, err ?: @"Key không hợp lệ hoặc đã hết hạn."]);
            return;
        }
        completion(NO, err ?: @"Dịch AI thất bại.");
    }];
}

+ (nullable NSString *)pickPreferredModelFromList:(nullable NSArray<NSString *> *)models excluding:(nullable NSString *)excluded {
    if (models.count == 0) return nil;
    NSArray<NSString *> *preferred = @[
        @"mrfakename/DeepSeek-V4.1-Flash-1017-abliterated",
        @"mrfakename/GLM-5.3-Flash-abliterated",
        @"dphn/Dolphin-Mistral-24B-Venice-Edition",
        @"deepseek-ai/DeepSeek-V4.1-Flash-1214",
        @"grok-4.7", @"grok-4.6", @"grok-4.5", @"grok-4.20-non-reasoning", @"grok-4.3",
        @"deepseek/deepseek-chat-v3-0324:free", @"deepseek-chat", @"gpt-5.6-sol", @"gpt-astra"
    ];
    for (NSString *p in preferred) {
        if (excluded && [p isEqualToString:excluded]) continue;
        if ([models containsObject:p]) return p;
    }
    for (NSString *m in models) {
        if (excluded && [m isEqualToString:excluded]) continue;
        return m;
    }
    return nil;
}

#pragma mark - OpenAI-Compatible Client (Local PC Ollama/LM Studio, OpenRouter, TeamSocLo Grok, xAI + Multi-Key Rotation)

- (void)executeOpenAIBatchAtBase:(NSString *)normalizedBase
                        provider:(NSString *)providerTag
                         keyPool:(NSArray<NSString *> *)keyPool
                      keyAttempt:(NSUInteger)keyAttempt
                           model:(NSString *)modelName
                    systemPrompt:(NSString *)systemPrompt
                      userPrompt:(NSString *)userPrompt
                 expectedBatchId:(NSString *)expectedBatchId
                  allowReasoning:(BOOL)allowReasoning
                 allowJsonFormat:(BOOL)allowJsonFormat
                      retryCount:(NSInteger)retryCount
                           units:(NSArray<SMTBatchPageUnit *> *)units
                      completion:(void (^)(BOOL success, NSInteger httpStatus, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion {
    if (keyPool.count == 0 || normalizedBase.length == 0) {
        completion(NO, 0, nil, @"Thiếu API Key hoặc Base URL.");
        return;
    }

    NSString *currentKey = keyPool[keyAttempt % keyPool.count];
    NSString *endpoint = [normalizedBase stringByAppendingString:@"/chat/completions"];
    NSString *chosenModel = modelName.length > 0 ? modelName : @"grok-4.7";

    NSMutableDictionary *body = [@{
        @"model": chosenModel,
        @"temperature": @(0.18),
        @"messages": @[
            @{@"role": @"system", @"content": systemPrompt},
            @{@"role": @"user", @"content": userPrompt}
        ]
    } mutableCopy];

    if (allowJsonFormat && ![chosenModel containsString:@":free"]) {
        body[@"response_format"] = @{@"type": @"json_object"};
    }

    NSString *lowModel = chosenModel.lowercaseString;
    // Enable focused "low" character-intent & honorific thinking across reasoning models so speaker turns & pronouns never flip!
    BOOL supportsReasoningEffort = allowReasoning &&
        ([lowModel containsString:@"deepseek-v4"] || [lowModel containsString:@"deepseek-r1"] ||
         [lowModel containsString:@"glm-5"] || [lowModel containsString:@"glm-4"] ||
         [lowModel containsString:@"qwen3"] || [lowModel containsString:@"qwq"] ||
         [lowModel containsString:@"ornith"] || [lowModel containsString:@"nemotron"] ||
         [lowModel hasPrefix:@"grok-4.5"] || [lowModel hasPrefix:@"grok-4.6"] || [lowModel hasPrefix:@"grok-4.7"] ||
         [lowModel hasPrefix:@"gpt-5"]);
    if (supportsReasoningEffort) {
        body[@"reasoning_effort"] = @"low";
    }
    // Pin Local PC Ollama model hot in RTX 3060 Ti VRAM (zero 5s reload lag!) and bound KV cache to 4096 so 100% stays on GPU!
    if ([providerTag isEqualToString:@"localpc"] && [normalizedBase containsString:@":11434"] && allowReasoning) {
        body[@"keep_alive"] = @"30m";
        body[@"options"] = @{@"num_ctx": @(4096)};
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:endpoint]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", currentKey] forHTTPHeaderField:@"Authorization"];
    if ([providerTag isEqualToString:@"openrouter"] || [normalizedBase containsString:@"openrouter.ai"]) {
        [req setValue:@"https://sneaky29.github.io/safari-manga-translator-roothide/" forHTTPHeaderField:@"HTTP-Referer"];
        [req setValue:@"SafariMangaTranslator" forHTTPHeaderField:@"X-Title"];
    }
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;

        // Multi-Key Instant Rotation: If current key hit 429 / 402 / 403 / 401 and user provided multiple keys, rotate immediately!
        if ((code == 429 || code == 402 || code == 403 || code == 401) && (keyAttempt + 1) < keyPool.count) {
            [[SMTSettingsManager shared] advanceKeyRotationForProvider:providerTag];
            [self executeOpenAIBatchAtBase:normalizedBase
                                  provider:providerTag
                                   keyPool:keyPool
                                keyAttempt:keyAttempt + 1
                                     model:chosenModel
                              systemPrompt:systemPrompt
                                userPrompt:userPrompt
                           expectedBatchId:expectedBatchId
                            allowReasoning:allowReasoning
                           allowJsonFormat:allowJsonFormat
                                retryCount:0
                                     units:units
                                completion:completion];
            return;
        }

        // Backoff retry on transient 429 / 5xx (skip long retries on Local PC so offline PC falls back immediately!)
        BOOL isLocalPC = [providerTag isEqualToString:@"localpc"];
        if (!isLocalPC && (code == 429 || code == 500 || code == 502 || code == 503 || code == 504 || (err && code == 0)) && retryCount < 2) {
            double delaySec = (retryCount == 0) ? 1.5 : 3.0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [self executeOpenAIBatchAtBase:normalizedBase
                                      provider:providerTag
                                       keyPool:keyPool
                                    keyAttempt:keyAttempt
                                         model:chosenModel
                                  systemPrompt:systemPrompt
                                    userPrompt:userPrompt
                               expectedBatchId:expectedBatchId
                                allowReasoning:allowReasoning
                               allowJsonFormat:allowJsonFormat
                                    retryCount:retryCount + 1
                                         units:units
                                    completion:completion];
            });
            return;
        }

        if (err || !data) {
            completion(NO, code, nil, err.localizedDescription ?: @"Lỗi kết nối máy chủ AI.");
            return;
        }

        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];

        if (code == 400 && apiErr) {
            if (((isLocalPC && allowReasoning) || supportsReasoningEffort) &&
                (isLocalPC ||
                 [apiErr rangeOfString:@"reasoning" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [apiErr rangeOfString:@"Unsupported" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [apiErr rangeOfString:@"low" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                [self executeOpenAIBatchAtBase:normalizedBase
                                      provider:providerTag
                                       keyPool:keyPool
                                    keyAttempt:keyAttempt
                                         model:chosenModel
                                  systemPrompt:systemPrompt
                                    userPrompt:userPrompt
                               expectedBatchId:expectedBatchId
                                allowReasoning:NO
                               allowJsonFormat:allowJsonFormat
                                    retryCount:retryCount
                                         units:units
                                    completion:completion];
                return;
            }
            if (allowJsonFormat &&
                ([apiErr rangeOfString:@"response_format" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [apiErr rangeOfString:@"json" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                [self executeOpenAIBatchAtBase:normalizedBase
                                      provider:providerTag
                                       keyPool:keyPool
                                    keyAttempt:keyAttempt
                                         model:chosenModel
                                  systemPrompt:systemPrompt
                                    userPrompt:userPrompt
                               expectedBatchId:expectedBatchId
                                allowReasoning:allowReasoning
                               allowJsonFormat:NO
                                    retryCount:retryCount
                                         units:units
                                    completion:completion];
                return;
            }
        }

        NSString *content = [SMTTranslatorService extractOpenAITextFromResponse:json];
        NSDictionary *ctxNotes = nil;
        NSString *validationErr = nil;
        BOOL valid = [SMTTranslatorService validateAndApplyBatchResponse:content
                                                         expectedBatchId:expectedBatchId
                                                                   units:units
                                                         outContextNotes:&ctxNotes
                                                                outError:&validationErr];
        if (!valid) {
            if (code == 200 && retryCount < 1) {
                [self executeOpenAIBatchAtBase:normalizedBase
                                      provider:providerTag
                                       keyPool:keyPool
                                    keyAttempt:keyAttempt
                                         model:chosenModel
                                  systemPrompt:systemPrompt
                                    userPrompt:userPrompt
                               expectedBatchId:expectedBatchId
                                allowReasoning:allowReasoning
                               allowJsonFormat:NO
                                    retryCount:retryCount + 1
                                         units:units
                                    completion:completion];
                return;
            }
            completion(NO, code, nil, apiErr ?: validationErr ?: [NSString stringWithFormat:@"Phản hồi AI không hợp lệ (HTTP %ld).", (long)code]);
            return;
        }

        completion(YES, code, ctxNotes, nil);
    }] resume];
}

#pragma mark - Gemini Multi-Key Batch Client (Pinned systemInstruction + Safety Block Detection)

- (void)executeGeminiBatchWithKeyPool:(NSArray<NSString *> *)keyPool
                           keyAttempt:(NSUInteger)keyAttempt
                                model:(NSString *)modelName
                         systemPrompt:(NSString *)systemPrompt
                           userPrompt:(NSString *)userPrompt
                      expectedBatchId:(NSString *)expectedBatchId
                     allowThinkingOff:(BOOL)allowThinkingOff
                           retryCount:(NSInteger)retryCount
                                units:(NSArray<SMTBatchPageUnit *> *)units
                           completion:(void (^)(BOOL success, BOOL blockedBySafety, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion {
    if (keyPool.count == 0) {
        completion(NO, NO, nil, @"Chưa nhập Gemini API Key.");
        return;
    }

    NSString *currentKey = keyPool[keyAttempt % keyPool.count];
    NSString *model = modelName.length > 0 ? modelName : @"gemini-2.5-flash";
    NSString *encodedKey = [currentKey stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];

    NSMutableDictionary *genCfg = [@{
        @"temperature": @(0.18),
        @"responseMimeType": @"application/json"
    } mutableCopy];
    NSString *lowGModel = model.lowercaseString;
    BOOL appliedThinkingBudget = NO;
    if (allowThinkingOff && ([lowGModel containsString:@"2.5"] || [lowGModel containsString:@"2.6"])) {
        // Allocate focused 1024-token Thinking budget on Gemini 2.5/2.6 so the model reasons through Korean/Japanese speaker turns,
        // honorific hierarchy (-요 vs 반말), bidirectional pronouns, and character emotional subtext before outputting JSON!
        genCfg[@"thinkingConfig"] = @{@"thinkingBudget": @(1024)};
        appliedThinkingBudget = YES;
    }

    NSDictionary *body = @{
        @"systemInstruction": @{
            @"parts": @[@{@"text": systemPrompt}]
        },
        @"contents": @[
            @{@"role": @"user", @"parts": @[@{@"text": userPrompt}]}
        ],
        @"safetySettings": [SMTTranslatorService comicSafetySettings],
        @"generationConfig": genCfg
    };

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;

        if (code == 400 && appliedThinkingBudget) {
            [self executeGeminiBatchWithKeyPool:keyPool
                                     keyAttempt:keyAttempt
                                          model:model
                                   systemPrompt:systemPrompt
                                     userPrompt:userPrompt
                                expectedBatchId:expectedBatchId
                               allowThinkingOff:NO
                                     retryCount:retryCount
                                          units:units
                                     completion:completion];
            return;
        }

        // Instant key rotation across user's multiple AIza... Gemini keys on 429 / 403!
        if ((code == 429 || code == 403 || code == 400) && (keyAttempt + 1) < keyPool.count) {
            [[SMTSettingsManager shared] advanceKeyRotationForProvider:@"gemini"];
            [self executeGeminiBatchWithKeyPool:keyPool
                                     keyAttempt:keyAttempt + 1
                                          model:model
                                   systemPrompt:systemPrompt
                                     userPrompt:userPrompt
                                expectedBatchId:expectedBatchId
                               allowThinkingOff:allowThinkingOff
                                     retryCount:0
                                          units:units
                                     completion:completion];
            return;
        }

        if ((code == 429 || code == 500 || code == 502 || code == 503 || code == 504 || (err && code == 0)) && retryCount < 2) {
            double delaySec = (retryCount == 0) ? 1.5 : 3.0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [self executeGeminiBatchWithKeyPool:keyPool
                                         keyAttempt:keyAttempt
                                              model:model
                                       systemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                    expectedBatchId:expectedBatchId
                                   allowThinkingOff:allowThinkingOff
                                         retryCount:retryCount + 1
                                              units:units
                                         completion:completion];
            });
            return;
        }

        if (err || !data) {
            completion(NO, NO, nil, err.localizedDescription ?: @"Lỗi kết nối Gemini API.");
            return;
        }

        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([SMTTranslatorService isGeminiResponseBlockedBySafety:json]) {
            completion(NO, YES, nil, @"Nội dung bị bộ lọc cứng của Google Gemini chặn.");
            return;
        }

        NSString *textOut = [SMTTranslatorService extractGeminiTextFromResponse:json];
        NSDictionary *ctxNotes = nil;
        NSString *validationErr = nil;
        BOOL valid = [SMTTranslatorService validateAndApplyBatchResponse:textOut
                                                         expectedBatchId:expectedBatchId
                                                                   units:units
                                                         outContextNotes:&ctxNotes
                                                                outError:&validationErr];
        if (!valid) {
            if (code == 200 && retryCount < 1) {
                [self executeGeminiBatchWithKeyPool:keyPool
                                         keyAttempt:keyAttempt
                                              model:model
                                       systemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                    expectedBatchId:expectedBatchId
                                   allowThinkingOff:allowThinkingOff
                                         retryCount:retryCount + 1
                                              units:units
                                         completion:completion];
                return;
            }
            NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];
            completion(NO, NO, nil, apiErr ?: validationErr ?: @"Phản hồi JSON từ Gemini không hợp lệ.");
            return;
        }

        completion(YES, NO, ctxNotes, nil);
    }] resume];
}

#pragma mark - Anchor-Locked Multi-Page Free Google Translate

+ (nullable NSString *)parseGoogleTranslateResponse:(id)json isClients5:(BOOL)isClients5 {
    if (![json isKindOfClass:[NSArray class]] || [(NSArray *)json count] == 0) return nil;
    NSArray *arr = (NSArray *)json;

    if (isClients5) {
        id first = arr.firstObject;
        if ([first isKindOfClass:[NSString class]]) return (NSString *)first;
        if ([first isKindOfClass:[NSArray class]] && [(NSArray *)first count] > 0 && [first[0] isKindOfClass:[NSString class]]) {
            return (NSString *)first[0];
        }
        return nil;
    }

    id sentences = arr.firstObject;
    if (![sentences isKindOfClass:[NSArray class]]) return nil;
    NSMutableString *out = [NSMutableString string];
    for (id seg in (NSArray *)sentences) {
        if ([seg isKindOfClass:[NSArray class]] && [(NSArray *)seg count] > 0 && [seg[0] isKindOfClass:[NSString class]]) {
            [out appendString:seg[0]];
        }
    }
    return out.length > 0 ? out : nil;
}

+ (NSUInteger)applyAnchoredGoogleOutput:(NSString *)fullVi toBlocks:(NSArray<SMTTextBlock *> *)blocks {
    if (fullVi.length == 0 || blocks.count == 0) return 0;
    if (blocks.count == 1) {
        NSRegularExpression *stripTag = [NSRegularExpression regularExpressionWithPattern:@"^\\s*\\[\\s*#\\s*0\\s*\\]\\s*"
                                                                                  options:0
                                                                                    error:nil];
        NSString *clean = stripTag
            ? [stripTag stringByReplacingMatchesInString:fullVi options:0 range:NSMakeRange(0, fullVi.length) withTemplate:@""]
            : fullVi;
        blocks[0].translatedText = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        return blocks[0].translatedText.length > 0 ? 1 : 0;
    }

    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\[\\s*#\\s*(\\d+)\\s*\\]"
                                                                        options:0
                                                                          error:nil];
    NSArray<NSTextCheckingResult *> *matches = [re matchesInString:fullVi options:0 range:NSMakeRange(0, fullVi.length)];
    if (matches.count == 0) return 0;

    NSUInteger applied = 0;
    for (NSUInteger mIdx = 0; mIdx < matches.count; mIdx++) {
        NSTextCheckingResult *m = matches[mIdx];
        NSString *numStr = [fullVi substringWithRange:[m rangeAtIndex:1]];
        NSUInteger bIdx = (NSUInteger)[numStr integerValue];
        NSUInteger textStart = m.range.location + m.range.length;
        NSUInteger textEnd = (mIdx + 1 < matches.count) ? matches[mIdx + 1].range.location : fullVi.length;
        if (bIdx < blocks.count && textEnd >= textStart) {
            NSString *seg = [fullVi substringWithRange:NSMakeRange(textStart, textEnd - textStart)];
            seg = [seg stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            blocks[bIdx].translatedText = seg;
            applied++;
        }
    }
    return applied;
}

- (void)translateBatchUnitsWithFreeGoogle:(NSArray<SMTBatchPageUnit *> *)units
                                 settings:(SMTSettingsManager *)settings
                               completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSString *sl = @"auto";
    if ([settings.sourceLanguage isEqualToString:@"ko"]) sl = @"ko";
    else if ([settings.sourceLanguage isEqualToString:@"ja"]) sl = @"ja";
    else if ([settings.sourceLanguage isEqualToString:@"zh"]) sl = @"zh-CN";
    else if ([settings.sourceLanguage isEqualToString:@"en"]) sl = @"en";

    NSMutableArray<SMTTextBlock *> *nonEmptyBlocks = [NSMutableArray array];
    NSMutableArray<NSString *> *anchoredLines = [NSMutableArray array];

    for (SMTBatchPageUnit *u in units) {
        for (NSUInteger i = 0; i < u.blocks.count; i++) {
            SMTTextBlock *blk = u.blocks[i];
            blk.bubbleId = [NSString stringWithFormat:@"%@_b%lu", u.pageContext.pageId, (unsigned long)i];
            NSString *s = [[blk.sourceText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
            s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (s.length > 0) {
                // Apply OneDrive "Kho Từ Điển" directly after OCR / right before Free Google Translate!
                BOOL exactHit = NO;
                NSString *preReplaced = [[SMTOneDriveGlossary shared] applyPreEngineReplacementsToSourceText:s outExactHit:&exactHit];
                if (exactHit && preReplaced.length > 0) {
                    blk.translatedText = preReplaced;
                    continue;
                }
                NSUInteger localIdx = nonEmptyBlocks.count;
                [nonEmptyBlocks addObject:blk];
                [anchoredLines addObject:[NSString stringWithFormat:@"[#%lu] %@", (unsigned long)localIdx, preReplaced]];
            }
        }
    }
    if (nonEmptyBlocks.count == 0) {
        completion(YES, nil);
        return;
    }

    NSString *joinedQuery = [anchoredLines componentsJoinedByString:@"\n"];
    NSMutableCharacterSet *formAllowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [formAllowed removeCharactersInString:@"&+=?/#"];
    NSString *encodedQ = [joinedQuery stringByAddingPercentEncodingWithAllowedCharacters:formAllowed] ?: @"";
    NSData *postBody = [[@"q=" stringByAppendingString:encodedQ] dataUsingEncoding:NSUTF8StringEncoding];

    NSArray<NSDictionary *> *rawEndpoints = @[
        @{@"url": [NSString stringWithFormat:@"https://translate.googleapis.com/translate_a/single?client=gtx&sl=%@&tl=vi&dt=t", sl], @"c5": @NO},
        @{@"url": [NSString stringWithFormat:@"https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=%@&tl=vi", sl], @"c5": @YES},
        @{@"url": [NSString stringWithFormat:@"https://translate.googleapis.com/translate_a/single?client=dict-chrome-ex&sl=%@&tl=vi&dt=t", sl], @"c5": @NO}
    ];
    // Round-robin across all 3 Google servers so parallel chapter batches load-balance 3x faster without 429s!
    NSUInteger startEp = (_googleEndpointCursor++) % rawEndpoints.count;
    NSMutableArray<NSDictionary *> *endpoints = [NSMutableArray arrayWithCapacity:rawEndpoints.count];
    for (NSUInteger k = 0; k < rawEndpoints.count; k++) {
        [endpoints addObject:rawEndpoints[(startEp + k) % rawEndpoints.count]];
    }

    [self tryGoogleEndpointAtIndex:0
                         endpoints:endpoints
                          postBody:postBody
                            blocks:nonEmptyBlocks
                        completion:completion];
}

- (void)tryGoogleEndpointAtIndex:(NSUInteger)idx
                       endpoints:(NSArray<NSDictionary *> *)endpoints
                        postBody:(NSData *)postBody
                          blocks:(NSArray<SMTTextBlock *> *)blocks
                      completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (idx >= endpoints.count) {
        completion(NO, @"Tất cả máy chủ Google Translate đang bận (429). Hãy bật Gemini / OpenRouter / Local PC trong Cài đặt!");
        return;
    }

    NSDictionary *ep = endpoints[idx];
    BOOL isC5 = [ep[@"c5"] boolValue];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:ep[@"url"]]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 11.0;
    [req setValue:@"application/x-www-form-urlencoded; charset=UTF-8" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = postBody;

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (!err && code == 200 && data.length > 0) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *fullVi = [SMTTranslatorService parseGoogleTranslateResponse:json isClients5:isC5];
            NSUInteger applied = [SMTTranslatorService applyAnchoredGoogleOutput:fullVi toBlocks:blocks];
            if (applied > 0) {
                completion(YES, nil);
                return;
            }
        }

        double waitSec = (code == 429) ? 0.6 : 0.05;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSec * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self tryGoogleEndpointAtIndex:idx + 1
                                 endpoints:endpoints
                                  postBody:postBody
                                    blocks:blocks
                                completion:completion];
        });
    }] resume];
}

#pragma mark - Full Multimodal AI Vision Mode (Supports Local PC Vision Model or Cloud Vision!)

+ (NSData *)resizedJPEGDataForImage:(CGImageRef)cgImg maxEdge:(CGFloat)maxEdge quality:(CGFloat)quality {
    size_t w = CGImageGetWidth(cgImg);
    size_t h = CGImageGetHeight(cgImg);
    if (w == 0 || h == 0) return nil;
    CGFloat scale = 1.0;
    CGFloat longest = (CGFloat)(w > h ? w : h);
    if (longest > maxEdge) {
        scale = maxEdge / longest;
    }
    CGSize targetSize = CGSizeMake(MAX(1, round(w * scale)), MAX(1, round(h * scale)));
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:targetSize format:fmt];
    UIImage *scaled = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [[UIImage imageWithCGImage:cgImg] drawInRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
    }];
    return UIImageJPEGRepresentation(scaled, quality);
}

+ (CGFloat)iouBetweenRect:(CGRect)a andRect:(CGRect)b {
    CGRect inter = CGRectIntersection(a, b);
    if (CGRectIsNull(inter) || inter.size.width <= 0 || inter.size.height <= 0) return 0.0;
    CGFloat interArea = inter.size.width * inter.size.height;
    CGFloat unionArea = a.size.width * a.size.height + b.size.width * b.size.height - interArea;
    return unionArea > 0 ? (interArea / unionArea) : 0.0;
}

- (void)detectAndTranslateImageWithAIVision:(UIImage *)image
                                pageContext:(SMTPageTranslationContext *)pageCtx
                                   settings:(SMTSettingsManager *)settings
                                 completion:(void (^)(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable error))completion {
    if (![settings hasActiveAIApiKey]) {
        completion(nil, @"Chế độ AI Vision cần bật Local PC hoặc nhập API Key trong Cài đặt.");
        return;
    }

    CGImageRef fullCG = image.CGImage;
    if (!fullCG) {
        completion(nil, @"Không đọc được CGImage.");
        return;
    }
    size_t imgW = CGImageGetWidth(fullCG);
    size_t imgH = CGImageGetHeight(fullCG);

    NSMutableArray<NSValue *> *tileRects = [NSMutableArray array];
    if (imgH > 3400 && imgH > (size_t)(imgW * 4.5)) {
        size_t tileH = MIN((size_t)2600, (size_t)(imgW * 4.0));
        if (tileH < 1100) tileH = 1100;
        size_t overlap = 200;
        size_t y = 0;
        while (y < imgH) {
            size_t h = MIN(tileH, imgH - y);
            [tileRects addObject:[NSValue valueWithCGRect:CGRectMake(0, y, imgW, h)]];
            if (y + h >= imgH) break;
            y += (h > overlap ? h - overlap : h);
        }
    } else {
        [tileRects addObject:[NSValue valueWithCGRect:CGRectMake(0, 0, imgW, imgH)]];
    }

    NSString *systemPrompt = [SMTTranslatorService buildPinnedSystemPromptWithStoryContext:pageCtx.storyContext
                                                                              isMultiBatch:NO
                                                                         wantsContextNotes:pageCtx.wantsContextNotes
                                                                                  isVision:YES];

    [self probeLocalPCWithSettings:settings forceProbe:NO completion:^(BOOL pcOnline, NSString * _Nullable pcBase, NSString * _Nullable pcModel) {
        NSMutableArray<SMTTextBlock *> *accumulatedBlocks = [NSMutableArray array];
        NSMutableDictionary *mergedContextNotes = [NSMutableDictionary dictionary];

        [self processVisionTileAtIndex:0
                             tileRects:tileRects
                             fullImage:image
                          systemPrompt:systemPrompt
                           pageContext:pageCtx
                              settings:settings
                         useLocalPCURL:(pcOnline ? pcBase : nil)
                       useLocalPCModel:(pcOnline ? pcModel : nil)
                     accumulatedBlocks:accumulatedBlocks
                    mergedContextNotes:mergedContextNotes
                            completion:^(NSString * _Nullable firstError) {
            if (accumulatedBlocks.count == 0 && firstError) {
                completion(nil, firstError);
                return;
            }
            NSMutableArray<SMTTextBlock *> *deduped = [NSMutableArray array];
            for (SMTTextBlock *cand in accumulatedBlocks) {
                BOOL dup = NO;
                for (SMTTextBlock *kept in deduped) {
                    if ([SMTTranslatorService iouBetweenRect:cand.unionRect andRect:kept.unionRect] > 0.38) {
                        dup = YES;
                        break;
                    }
                }
                if (!dup) [deduped addObject:cand];
            }

            [[SMTContextStore shared] recordCompletedPage:pageCtx
                                                   blocks:deduped
                                             contextNotes:mergedContextNotes
                                        allowAutoLearning:settings.autoLearnStoryContext];
            completion(deduped, nil);
        }];
    }];
}

- (void)processVisionTileAtIndex:(NSUInteger)tileIdx
                       tileRects:(NSArray<NSValue *> *)tileRects
                       fullImage:(UIImage *)fullImage
                    systemPrompt:(NSString *)systemPrompt
                     pageContext:(SMTPageTranslationContext *)pageCtx
                        settings:(SMTSettingsManager *)settings
                   useLocalPCURL:(nullable NSString *)localPCURL
                 useLocalPCModel:(nullable NSString *)localPCModel
               accumulatedBlocks:(NSMutableArray<SMTTextBlock *> *)accumulatedBlocks
              mergedContextNotes:(NSMutableDictionary *)mergedContextNotes
                      completion:(void (^)(NSString * _Nullable error))completion {
    if (tileIdx >= tileRects.count) {
        completion(nil);
        return;
    }

    CGRect tileR = [tileRects[tileIdx] CGRectValue];
    CGImageRef subCG = CGImageCreateWithImageInRect(fullImage.CGImage, tileR);
    if (!subCG) {
        [self processVisionTileAtIndex:tileIdx + 1 tileRects:tileRects fullImage:fullImage systemPrompt:systemPrompt pageContext:pageCtx settings:settings useLocalPCURL:localPCURL useLocalPCModel:localPCModel accumulatedBlocks:accumulatedBlocks mergedContextNotes:mergedContextNotes completion:completion];
        return;
    }
    NSData *jpg = [SMTTranslatorService resizedJPEGDataForImage:subCG maxEdge:1280.0 quality:0.80];
    CGImageRelease(subCG);
    if (!jpg) {
        [self processVisionTileAtIndex:tileIdx + 1 tileRects:tileRects fullImage:fullImage systemPrompt:systemPrompt pageContext:pageCtx settings:settings useLocalPCURL:localPCURL useLocalPCModel:localPCModel accumulatedBlocks:accumulatedBlocks mergedContextNotes:mergedContextNotes completion:completion];
        return;
    }

    NSString *tilePageId = (tileRects.count == 1)
        ? pageCtx.pageId
        : [NSString stringWithFormat:@"%@_t%lu", pageCtx.pageId, (unsigned long)tileIdx];

    NSMutableString *userPrompt = [NSMutableString stringWithCapacity:512];
    if (pageCtx.slidingWindowReference.length > 0) {
        [userPrompt appendString:pageCtx.slidingWindowReference];
        [userPrompt appendString:@"\n"];
    }
    if (accumulatedBlocks.count > 0) {
        [userPrompt appendString:@"[PHẦN TRÊN CỦA CÙNG TRANG WEBTOON NÀY (CHỈ ĐỌC ĐỂ NỐI MẠCH XƯNG HÔ)]:\n"];
        NSUInteger startIdx = accumulatedBlocks.count > 6 ? (accumulatedBlocks.count - 6) : 0;
        for (NSUInteger k = startIdx; k < accumulatedBlocks.count; k++) {
            SMTTextBlock *prev = accumulatedBlocks[k];
            [userPrompt appendFormat:@"  • \"%@\" => \"%@\"\n",
             prev.sourceText.length > 0 ? prev.sourceText : @"(trên)", prev.translatedText ?: @""];
        }
        [userPrompt appendString:@"\n"];
    }
    [userPrompt appendFormat:@"Định vị khung chữ và dịch ảnh này. BẮT BUỘC đặt `\"page_id\": \"%@\"` và `bubble_id` có tiền tố `\"%@_b\"`.",
     tilePageId, tilePageId];

    NSString *b64 = [jpg base64EncodedStringWithOptions:0];
    NSString *prov = settings.aiProvider ?: @"teamsoclo";
    BOOL useOpenAIVision = (localPCURL.length > 0) || ![prov isEqualToString:@"gemini"];
    NSMutableURLRequest *req = nil;

    if (useOpenAIVision) {
        NSString *normBase = localPCURL.length > 0
            ? localPCURL
            : [SMTTranslatorService normalizeOpenAIBaseURL:[settings activeOpenAIBaseURL]];
        NSString *endpoint = [normBase stringByAppendingString:@"/chat/completions"];
        NSString *vModel = localPCURL.length > 0 ? (localPCModel ?: @"gemma3:12b") : [settings activeModelName];
        if (localPCURL.length == 0 && [prov isEqualToString:@"grok"] && ([vModel containsString:@"4.20"] || [vModel containsString:@"4.3"])) {
            vModel = @"grok-4.7";
        }
        if (localPCURL.length == 0 && [prov isEqualToString:@"sybil"]) {
            NSString *lowV = vModel.lowercaseString;
            if (![lowV containsString:@"vl"] && ![lowV containsString:@"omni"] && ![lowV containsString:@"vision"]) {
                vModel = @"nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16";
            }
        }
        NSString *apiKey = localPCURL.length > 0 ? @"local-pc" : [settings nextRotatedApiKeyForProvider:prov];

        NSString *dataURI = [@"data:image/jpeg;base64," stringByAppendingString:b64];
        NSMutableDictionary *body = [@{
            @"model": vModel,
            @"temperature": @(0.15),
            @"messages": @[
                @{@"role": @"system", @"content": systemPrompt},
                @{
                    @"role": @"user",
                    @"content": @[
                        @{@"type": @"text", @"text": userPrompt},
                        @{@"type": @"image_url", @"image_url": @{@"url": dataURI}}
                    ]
                }
            ]
        } mutableCopy];
        NSString *lowM = vModel.lowercaseString;
        if ([lowM hasPrefix:@"grok-4.5"] || [lowM hasPrefix:@"grok-4.6"] || [lowM hasPrefix:@"grok-4.7"]) {
            body[@"reasoning_effort"] = @"low";
        }

        req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:endpoint]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
        [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
        if ([normBase containsString:@"openrouter.ai"]) {
            [req setValue:@"https://sneaky29.github.io/safari-manga-translator-roothide/" forHTTPHeaderField:@"HTTP-Referer"];
            [req setValue:@"SafariMangaTranslator" forHTTPHeaderField:@"X-Title"];
        }
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    } else {
        NSString *model = settings.geminiModel.length > 0 ? settings.geminiModel : @"gemini-2.5-flash";
        NSString *gKey = [settings nextRotatedApiKeyForProvider:@"gemini"];
        NSString *encodedKey = [gKey stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];
        NSDictionary *body = @{
            @"systemInstruction": @{@"parts": @[@{@"text": systemPrompt}]},
            @"contents": @[@{
                @"role": @"user",
                @"parts": @[
                    @{@"inline_data": @{@"mime_type": @"image/jpeg", @"data": b64}},
                    @{@"text": userPrompt}
                ]
            }],
            @"safetySettings": [SMTTranslatorService comicSafetySettings],
            @"generationConfig": @{
                @"temperature": @(0.15),
                @"responseMimeType": @"application/json"
            }
        };
        req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    }

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) {
            completion(err.localizedDescription ?: @"Lỗi kết nối AI Vision.");
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *txt = useOpenAIVision
            ? [SMTTranslatorService extractOpenAITextFromResponse:json]
            : [SMTTranslatorService extractGeminiTextFromResponse:json];
        NSDictionary *parsedDict = [SMTTranslatorService extractJSONObjectDictionaryFromText:txt];
        if (![parsedDict isKindOfClass:[NSDictionary class]]) {
            NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];
            completion(apiErr ?: @"AI Vision không trả về JSON Object hợp lệ.");
            return;
        }

        NSString *retPageId = [parsedDict[@"page_id"] isKindOfClass:[NSString class]]
            ? [(NSString *)parsedDict[@"page_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        if (retPageId.length == 0 || ![retPageId isEqualToString:tilePageId]) {
            completion([NSString stringWithFormat:@"Lệch page_id trong AI Vision (mong đợi '%@', nhận '%@').", tilePageId, retPageId]);
            return;
        }

        NSArray *bubbles = [parsedDict[@"bubbles"] isKindOfClass:[NSArray class]]
            ? parsedDict[@"bubbles"]
            : ([parsedDict[@"translations"] isKindOfClass:[NSArray class]] ? parsedDict[@"translations"] : nil);
        if ([bubbles isKindOfClass:[NSArray class]]) {
            NSUInteger localCounter = 0;
            for (NSDictionary *item in bubbles) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSArray *box = item[@"box_2d"];
                NSString *vi = item[@"vi"];
                if (![box isKindOfClass:[NSArray class]] || box.count < 4 || ![vi isKindOfClass:[NSString class]]) continue;
                NSString *cleanVi = [vi stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (cleanVi.length == 0) continue;

                CGFloat ymin = [box[0] doubleValue];
                CGFloat xmin = [box[1] doubleValue];
                CGFloat ymax = [box[2] doubleValue];
                CGFloat xmax = [box[3] doubleValue];
                if (ymax <= ymin || xmax <= xmin) continue;

                CGFloat px = tileR.origin.x + (xmin / 1000.0) * tileR.size.width;
                CGFloat py = tileR.origin.y + (ymin / 1000.0) * tileR.size.height;
                CGFloat pw = ((xmax - xmin) / 1000.0) * tileR.size.width;
                CGFloat ph = ((ymax - ymin) / 1000.0) * tileR.size.height;
                if (pw < 10 || ph < 10) continue;

                CGRect fullRect = CGRectIntegral(CGRectMake(px, py, pw, ph));
                SMTTextBlock *blk = [[SMTTextBlock alloc] init];
                blk.bubbleId = [item[@"bubble_id"] isKindOfClass:[NSString class]]
                    ? item[@"bubble_id"]
                    : [NSString stringWithFormat:@"%@_b%lu", tilePageId, (unsigned long)localCounter];
                blk.unionRect = fullRect;
                [blk.lineRects addObject:[NSValue valueWithCGRect:fullRect]];
                blk.sourceText = [item[@"src"] isKindOfClass:[NSString class]] ? item[@"src"] : @"";
                blk.translatedText = cleanVi;
                [accumulatedBlocks addObject:blk];
                localCounter++;
            }
        }

        if ([parsedDict[@"context_notes"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *cn = parsedDict[@"context_notes"];
            for (NSString *k in cn) {
                if (!mergedContextNotes[k]) mergedContextNotes[k] = cn[k];
            }
        }

        [self processVisionTileAtIndex:tileIdx + 1 tileRects:tileRects fullImage:fullImage systemPrompt:systemPrompt pageContext:pageCtx settings:settings useLocalPCURL:localPCURL useLocalPCModel:localPCModel accumulatedBlocks:accumulatedBlocks mergedContextNotes:mergedContextNotes completion:completion];
    }] resume];
}

#pragma mark - API Key Verification, Local PC Test & Live Model Discovery

- (void)verifyLocalPCWithSettings:(SMTSettingsManager *)settings
                       completion:(void (^)(BOOL online, NSString *message, NSString * _Nullable detectedModel))completion {
    [self probeLocalPCWithSettings:settings forceProbe:YES completion:^(BOOL online, NSString * _Nullable resolvedBase, NSString * _Nullable resolvedModel) {
        if (!online || resolvedBase.length == 0) {
            completion(NO, @"PC hiện đang tắt / Sleep hoặc chưa mở Ollama/LM Studio cổng LAN (0.0.0.0). Tweak sẽ tự chạy Cloud AI!", nil);
            return;
        }
        completion(YES, [NSString stringWithFormat:@"Local PC ĐANG BẬT! (%@ → Model: %@)", resolvedBase, resolvedModel ?: @"auto"], resolvedModel);
    }];
}

- (void)verifyApiKeyWithSettings:(SMTSettingsManager *)settings
                      completion:(void (^)(BOOL valid, NSString *message))completion {
    NSString *prov = settings.aiProvider ?: @"teamsoclo";
    NSArray<NSString *> *keyPool = [settings apiKeyPoolForProvider:prov];
    if (keyPool.count == 0) {
        completion(NO, @"Bạn chưa nhập API Key cho nhà cung cấp này.");
        return;
    }

    SMTTextBlock *probe = [[SMTTextBlock alloc] init];
    probe.bubbleId = @"verify_p0_b0";
    probe.sourceText = @"잠깐만, 어디 가는 거야?";

    SMTStoryContext *probeStory = [[SMTStoryContext alloc] init];
    probeStory.comicId = @"verify_probe";
    probeStory.genre = @"school_slice";
    probeStory.tone = @"natural_comic";

    SMTPageTranslationContext *probePage = [[SMTPageTranslationContext alloc] init];
    probePage.comicId = @"verify_probe";
    probePage.chapterId = @"ch_verify";
    probePage.pageIndex = 0;
    probePage.pageId = @"verify_p0";
    probePage.storyContext = probeStory;
    probePage.slidingWindowReference = @"";
    probePage.wantsContextNotes = NO;

    SMTBatchPageUnit *unit = [[SMTBatchPageUnit alloc] init];
    unit.pageContext = probePage;
    unit.blocks = @[probe];

    NSString *sysPrompt = [SMTTranslatorService buildPinnedSystemPromptWithStoryContext:probeStory isMultiBatch:NO wantsContextNotes:NO isVision:NO];
    NSString *expectedId = @"";
    NSString *usrPrompt = [SMTTranslatorService buildUserPromptForBatchUnits:@[unit] outExpectedId:&expectedId];
    NSString *poolTag = keyPool.count > 1 ? [NSString stringWithFormat:@" [Xoay vòng %lu keys]", (unsigned long)keyPool.count] : @"";

    if ([prov isEqualToString:@"gemini"]) {
        [self executeGeminiBatchWithKeyPool:keyPool
                                 keyAttempt:0
                                      model:[settings modelNameForProvider:@"gemini"]
                               systemPrompt:sysPrompt
                                 userPrompt:usrPrompt
                            expectedBatchId:expectedId
                           allowThinkingOff:YES
                                 retryCount:0
                                      units:@[unit]
                                 completion:^(BOOL ok, BOOL blocked, NSDictionary *ctxNotes, NSString *err) {
            if (ok && probe.translatedText.length > 0) {
                completion(YES, [NSString stringWithFormat:@"Gemini OK%@! (%@ → \"%@\")", poolTag, settings.geminiModel, probe.translatedText]);
            } else {
                completion(NO, err ?: @"Gemini API Key không hợp lệ.");
            }
        }];
        return;
    }

    NSString *baseURL = [SMTTranslatorService normalizeOpenAIBaseURL:[settings openAIBaseURLForProvider:prov]];
    NSString *model = [settings modelNameForProvider:prov];

    [self executeOpenAIBatchAtBase:baseURL
                          provider:prov
                           keyPool:keyPool
                        keyAttempt:0
                             model:model
                      systemPrompt:sysPrompt
                        userPrompt:usrPrompt
                   expectedBatchId:expectedId
                    allowReasoning:YES
                   allowJsonFormat:YES
                        retryCount:0
                             units:@[unit]
                        completion:^(BOOL ok, NSInteger code, NSDictionary *ctxNotes, NSString *err) {
        if (ok && probe.translatedText.length > 0) {
            completion(YES, [NSString stringWithFormat:@"Kết nối thành công%@! (%@ → \"%@\")", poolTag, model, probe.translatedText]);
            return;
        }
        if (code == 401 && [prov isEqualToString:@"teamsoclo"] && ![keyPool.firstObject hasPrefix:@"sk-"]) {
            completion(NO, @"Key bị từ chối (401). Lưu ý: Key TeamSocLo phải bắt đầu bằng 'sk-...' (đổi từ CDK tại redeem.teamsoclo.site).");
            return;
        }
        completion(NO, err ?: @"API Key không hợp lệ hoặc model đang bận.");
    }];
}

- (void)fetchAvailableModelsFromOpenAIBase:(NSString *)normBase
                                    apiKey:(NSString *)key
                                   session:(NSURLSession *)targetSession
                                completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion {
    NSURL *url = [NSURL URLWithString:[normBase stringByAppendingString:@"/models"]];
    if (!url) {
        completion(nil, @"Base URL không hợp lệ.");
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    if (key.length > 0) {
        [req setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    }

    [[(targetSession ?: _session) dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) {
            completion(nil, err.localizedDescription ?: @"Lỗi tải danh sách Model.");
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *arr = [json isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)json)[@"data"] : nil;
        if (![arr isKindOfClass:[NSArray class]]) {
            completion(nil, [SMTTranslatorService extractAPIErrorMessage:json] ?: @"Không lấy được danh sách Model.");
            return;
        }
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        for (NSDictionary *item in arr) {
            if ([item isKindOfClass:[NSDictionary class]] && [item[@"id"] isKindOfClass:[NSString class]]) {
                NSString *mid = item[@"id"];
                NSString *low = mid.lowercaseString;
                if (![low containsString:@"embed"] && ![low containsString:@"whisper"] && ![low containsString:@"tts"] &&
                    ![low containsString:@"flux"] && ![low containsString:@"diffusers"] && ![low containsString:@"z-image"] &&
                    ![low containsString:@"paddleocr"] && ![low containsString:@"dots.ocr"]) {
                    [ids addObject:mid];
                }
            }
        }
        completion(ids, nil);
    }] resume];
}

- (void)fetchAvailableModelsWithSettings:(SMTSettingsManager *)settings
                              completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion {
    NSString *prov = settings.aiProvider ?: @"sybil";
    NSArray<NSString *> *pool = [settings apiKeyPoolForProvider:prov];
    NSString *key = pool.firstObject ?: @"";
    // Sybil's /v1/models endpoint is public so users can browse live models even before pasting their syb_ key!
    if (key.length == 0 && ![prov isEqualToString:@"sybil"]) {
        completion(nil, @"Hãy nhập API Key trước khi tải danh sách Model.");
        return;
    }

    if ([prov isEqualToString:@"gemini"]) {
        NSString *enc = [key stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models?key=%@", enc]];
        [[_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err || !data) {
                completion(nil, err.localizedDescription ?: @"Lỗi kết nối Gemini.");
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:[NSDictionary class]] || ![((NSDictionary *)json)[@"models"] isKindOfClass:[NSArray class]]) {
                completion(nil, [SMTTranslatorService extractAPIErrorMessage:json] ?: @"Không lấy được danh sách model.");
                return;
            }
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (NSDictionary *m in ((NSDictionary *)json)[@"models"]) {
                NSString *n = m[@"name"];
                if ([n isKindOfClass:[NSString class]] && [n containsString:@"gemini"]) {
                    if ([n hasPrefix:@"models/"]) n = [n substringFromIndex:7];
                    [names addObject:n];
                }
            }
            completion(names, nil);
        }] resume];
        return;
    }

    NSString *normBase = [SMTTranslatorService normalizeOpenAIBaseURL:[settings openAIBaseURLForProvider:prov]];
    [self fetchAvailableModelsFromOpenAIBase:normBase apiKey:key session:_session completion:completion];
}

#pragma mark - Comic Title, Synopsis & Browse UI Batch Translation (Isolated from Story Context)

- (void)translatePlainTexts:(NSArray<NSString *> *)texts
                   settings:(SMTSettingsManager *)settings
                 completion:(void (^)(NSArray<NSString *> * _Nullable translations, NSString * _Nullable error))completion {
    if (![texts isKindOfClass:[NSArray class]] || texts.count == 0) {
        completion(@[], nil);
        return;
    }

    SMTPageTranslationContext *uiPageCtx = [[SMTPageTranslationContext alloc] init];
    uiPageCtx.comicId = @"__smt_ui_titles__";
    uiPageCtx.chapterId = @"__smt_ui_browse__";
    uiPageCtx.pageIndex = 0;
    uiPageCtx.pageId = @"t0";
    uiPageCtx.slidingWindowReference = @"";
    uiPageCtx.wantsContextNotes = NO;

    NSMutableArray<SMTTextBlock *> *blocks = [NSMutableArray arrayWithCapacity:texts.count];
    for (NSUInteger i = 0; i < texts.count; i++) {
        NSString *s = [texts[i] isKindOfClass:[NSString class]]
            ? [(NSString *)texts[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        SMTTextBlock *blk = [[SMTTextBlock alloc] init];
        blk.bubbleId = [NSString stringWithFormat:@"t0_%lu", (unsigned long)i];
        blk.sourceText = s;
        blk.translatedText = @"";
        [blocks addObject:blk];
    }

    SMTBatchPageUnit *unit = [[SMTBatchPageUnit alloc] init];
    unit.pageContext = uiPageCtx;
    unit.blocks = blocks;

    void (^finalizeWithGoogleFallback)(void) = ^{
        NSMutableArray<SMTTextBlock *> *missingBlocks = [NSMutableArray array];
        for (SMTTextBlock *b in blocks) {
            if (b.sourceText.length > 0 && b.translatedText.length == 0) {
                [missingBlocks addObject:b];
            }
        }
        void (^collectAndReturn)(NSString * _Nullable errStr) = ^(NSString * _Nullable errStr) {
            NSMutableArray<NSString *> *outArr = [NSMutableArray arrayWithCapacity:blocks.count];
            NSUInteger anyTranslated = 0;
            for (SMTTextBlock *b in blocks) {
                if (b.translatedText.length > 0) {
                    [outArr addObject:b.translatedText];
                    anyTranslated++;
                } else {
                    [outArr addObject:(b.sourceText ?: @"")];
                }
            }
            if (anyTranslated == 0 && errStr.length > 0) {
                completion(nil, errStr);
            } else {
                completion(outArr, nil);
            }
        };

        if (missingBlocks.count == 0) {
            collectAndReturn(nil);
            return;
        }
        SMTBatchPageUnit *fallbackUnit = [[SMTBatchPageUnit alloc] init];
        fallbackUnit.pageContext = uiPageCtx;
        fallbackUnit.blocks = missingBlocks;
        [self translateBatchUnitsWithFreeGoogle:@[fallbackUnit] settings:settings completion:^(BOOL ok, NSString * _Nullable gErr) {
            collectAndReturn(ok ? nil : gErr);
        }];
    };

    if (settings.engineMode == SMTEngineModeFreeGoogle || ![settings hasActiveAIApiKey]) {
        [self translateBatchUnitsWithFreeGoogle:@[unit] settings:settings completion:^(BOOL ok, NSString * _Nullable err) {
            if (!ok) {
                completion(nil, err ?: @"Không dịch được tiêu đề truyện.");
                return;
            }
            NSMutableArray<NSString *> *outArr = [NSMutableArray arrayWithCapacity:blocks.count];
            for (SMTTextBlock *b in blocks) {
                [outArr addObject:(b.translatedText.length > 0 ? b.translatedText : (b.sourceText ?: @""))];
            }
            completion(outArr, nil);
        }];
        return;
    }

    NSString *sysPrompt =
        @"Bạn là biên tập viên bản địa hóa tên/tiêu đề truyện tranh, thể loại và tóm tắt cốt truyện (Manhwa Hàn, Manga Nhật, Manhua Trung, bao gồm cả truyện người lớn 18+) sang Tiếng Việt tự nhiên, cuốn hút, chuẩn văn phong web truyện tranh Việt Nam.\n"
        @"QUY TẮC BẮT BUỘC:\n"
        @"1. Tiêu đề bộ truyện: Dịch sang Tiếng Việt hấp dẫn, gọn gàng, đúng sắc thái gốc (võ hiệp, hành động, học đường, lãng mạn hoặc 18+ táo bạo/gợi cảm; TUYỆT ĐỐI KHÔNG kiểm duyệt hay làm cụt ý). Tên nhân vật chuyển sang Romaji hoặc Hán-Việt tự nhiên.\n"
        @"2. Đoạn giới thiệu / tóm tắt nội dung hoặc nhãn chương (ví dụ '제10화' -> 'Chap 10'): Dịch mượt mà, rõ nghĩa.\n"
        @"3. Sao chép CHÍNH XÁC 100% `page_id` và từng `bubble_id` từ Input sang Output. Không bỏ sót mục nào.\n"
        @"4. CHỈ trả về DUY NHẤT 1 JSON Object hợp lệ:\n"
        @"{\"page_id\":\"t0\",\"items\":[{\"bubble_id\":\"t0_0\",\"vi\":\"...\"}]}";

    NSString *expectedId = @"";
    NSString *usrPrompt = [SMTTranslatorService buildUserPromptForBatchUnits:@[unit] outExpectedId:&expectedId];

    [self probeLocalPCWithSettings:settings forceProbe:NO completion:^(BOOL pcOnline, NSString * _Nullable pcBase, NSString * _Nullable pcModel) {
        if (pcOnline && pcBase.length > 0) {
            [self executeOpenAIBatchAtBase:pcBase
                                  provider:@"localpc"
                                   keyPool:@[@"local-pc"]
                                keyAttempt:0
                                     model:(pcModel ?: @"gemma3:12b")
                              systemPrompt:sysPrompt
                                userPrompt:usrPrompt
                           expectedBatchId:expectedId
                            allowReasoning:YES
                           allowJsonFormat:YES
                                retryCount:0
                                     units:@[unit]
                                completion:^(BOOL ok, NSInteger code, NSDictionary *ctxNotes, NSString *pcErr) {
                if (!ok) [self invalidateLocalPCProbeCache];
                finalizeWithGoogleFallback();
            }];
            return;
        }

        NSString *prov = settings.aiProvider ?: @"sybil";
        NSArray<NSString *> *pool = [settings apiKeyPoolForProvider:prov];
        if (pool.count == 0) {
            NSString *alt = [settings secondaryUncensoredFallbackProviderExcluding:@""];
            if (alt.length > 0) {
                prov = alt;
                pool = [settings apiKeyPoolForProvider:prov];
            }
        }
        if (pool.count == 0) {
            finalizeWithGoogleFallback();
            return;
        }

        if ([prov isEqualToString:@"gemini"]) {
            [self executeGeminiBatchWithKeyPool:pool
                                     keyAttempt:0
                                          model:[settings modelNameForProvider:@"gemini"]
                                   systemPrompt:sysPrompt
                                     userPrompt:usrPrompt
                                expectedBatchId:expectedId
                               allowThinkingOff:YES
                                     retryCount:0
                                          units:@[unit]
                                     completion:^(BOOL ok, BOOL blocked, NSDictionary *ctxNotes, NSString *err) {
                finalizeWithGoogleFallback();
            }];
            return;
        }

        NSString *normBase = [SMTTranslatorService normalizeOpenAIBaseURL:[settings openAIBaseURLForProvider:prov]];
        NSString *model = [settings modelNameForProvider:prov];
        [self executeOpenAIBatchAtBase:normBase
                              provider:prov
                               keyPool:pool
                            keyAttempt:0
                                 model:model
                          systemPrompt:sysPrompt
                            userPrompt:usrPrompt
                       expectedBatchId:expectedId
                        allowReasoning:YES
                       allowJsonFormat:YES
                            retryCount:0
                                 units:@[unit]
                            completion:^(BOOL ok, NSInteger code, NSDictionary *ctxNotes, NSString *err) {
            finalizeWithGoogleFallback();
        }];
    }];
}

@end
