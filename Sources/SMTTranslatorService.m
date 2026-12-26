#import "SMTTranslatorService.h"
#import <ImageIO/ImageIO.h>

static NSString * const kSMTSafariUserAgent =
    @"Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1";

@implementation SMTTranslatorService {
    NSURLSession *_session;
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
        cfg.timeoutIntervalForRequest = 45.0;
        cfg.timeoutIntervalForResource = 90.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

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
        completion(img, nil);
    }] resume];
}

#pragma mark - URL & JSON Helpers

/* Normalizes OpenAI-compatible Base URLs so missing /v1 or doubled /v1/v1 never causes 404 */
+ (NSString *)normalizeOpenAIBaseURL:(NSString *)rawBase {
    NSString *b = [(rawBase ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (b.length == 0) return @"https://gpt.teamsoclo.site/v1";
    if (![b hasPrefix:@"http://"] && ![b hasPrefix:@"https://"]) {
        b = [@"https://" stringByAppendingString:b];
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

+ (nullable id)extractJSONFromText:(NSString *)rawText {
    if (rawText.length == 0) return nil;
    NSString *trimmed = [rawText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Strip <think>...</think> blocks if any proxy model emits reasoning tags inline
    NSRange thinkEnd = [trimmed rangeOfString:@"</think>" options:NSCaseInsensitiveSearch];
    if (thinkEnd.location != NSNotFound) {
        trimmed = [[trimmed substringFromIndex:thinkEnd.location + thinkEnd.length]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if ([trimmed hasPrefix:@"```"]) {
        NSRange firstNewline = [trimmed rangeOfString:@"\n"];
        if (firstNewline.location != NSNotFound) {
            trimmed = [trimmed substringFromIndex:firstNewline.location + 1];
        }
        if ([trimmed hasSuffix:@"```"]) {
            trimmed = [trimmed substringToIndex:trimmed.length - 3];
        }
        trimmed = [trimmed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    NSData *d = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        for (NSString *k in dict) {
            if ([dict[k] isKindOfClass:[NSArray class]]) {
                return dict[k];
            }
        }
    }
    if (obj) return obj;

    NSRange openArr = [trimmed rangeOfString:@"["];
    NSRange closeArr = [trimmed rangeOfString:@"]" options:NSBackwardsSearch];
    if (openArr.location != NSNotFound && closeArr.location != NSNotFound && closeArr.location > openArr.location) {
        NSString *sub = [trimmed substringWithRange:NSMakeRange(openArr.location, closeArr.location - openArr.location + 1)];
        return [NSJSONSerialization JSONObjectWithData:[sub dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    }
    return nil;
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
    NSDictionary *firstPart = parts.firstObject;
    if (![firstPart isKindOfClass:[NSDictionary class]]) return nil;
    NSString *txt = firstPart[@"text"];
    return [txt isKindOfClass:[NSString class]] ? txt : nil;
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

+ (NSString *)vietnameseScanlationSystemPrompt {
    return @"Bạn là biên dịch viên truyện tranh (Manhwa Hàn, Manga Nhật, Manhua Trung, bao gồm cả truyện tình cảm/hành động/18+) chuyên nghiệp sang Tiếng Việt.\n"
           @"QUY TẮC DỊCH:\n"
           @"1. Dịch sang lời thoại Tiếng Việt tự nhiên, giàu cảm xúc, đúng ngữ cảnh nói chuyện đời thường trong truyện tranh (KHÔNG dịch máy cứng nhắc — ví dụ '그거 보여줘' dịch là 'Cho em/anh xem cái đó đi', chữ SFX '두근' dịch là 'Thình thịch').\n"
           @"2. Xưng hô tự nhiên, nhất quán giữa các câu trong cùng trang; câu ngắn gọn để đặt vừa bên trong ô thoại.\n"
           @"3. Nếu mục nào chỉ là ký tự rác OCR vô nghĩa hoặc địa chỉ web/watermark/quảng cáo casino, đặt \"vi\": \"\".\n"
           @"4. CHỈ trả về đúng mảng JSON nguyên bản: [{\"id\": 0, \"vi\": \"...\"}] (không giải thích thêm).";
}

#pragma mark - Text Block Translation Dispatcher

- (void)translateBlocks:(NSArray<SMTTextBlock *> *)blocks
               settings:(SMTSettingsManager *)settings
             completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (blocks.count == 0) {
        completion(YES, nil);
        return;
    }

    if (settings.engineMode == SMTEngineModeFreeGoogle || ![settings hasActiveAIApiKey]) {
        [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
        return;
    }

    NSString *prov = settings.aiProvider ?: @"teamsoclo";
    if ([prov isEqualToString:@"gemini"]) {
        [self translateBlocksWithGemini:blocks settings:settings completion:^(BOOL ok, NSString *err) {
            if (ok) {
                completion(YES, nil);
            } else {
                [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
            }
        }];
        return;
    }

    // OpenAI-compatible providers: TeamSocLo (gpt.teamsoclo.site/v1), Official xAI (api.x.ai/v1), or Custom
    NSString *baseURL = [SMTTranslatorService normalizeOpenAIBaseURL:[settings activeOpenAIBaseURL]];
    NSString *apiKey = [settings activeApiKey];
    NSString *model = [settings activeModelName];

    [self translateBlocksWithOpenAIBase:baseURL
                                 apiKey:apiKey
                                  model:model
                         allowReasoning:YES
                             retryCount:0
                                 blocks:blocks
                             completion:^(BOOL ok, NSInteger statusCode, NSString *err) {
        if (ok) {
            completion(YES, nil);
            return;
        }

        // If TeamSocLo / Grok channel for the chosen model wasn't available on this key, auto-discover from /v1/models!
        BOOL isModelChannelErr = (statusCode == 404 || statusCode == 400 ||
                                  (err && ([err rangeOfString:@"channel" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                           [err rangeOfString:@"model" options:NSCaseInsensitiveSearch].location != NSNotFound)));
        if (isModelChannelErr && statusCode != 401) {
            [self fetchAvailableModelsFromOpenAIBase:baseURL apiKey:apiKey completion:^(NSArray<NSString *> *models, NSString *mErr) {
                NSString *fallbackModel = [SMTTranslatorService pickPreferredModelFromList:models excluding:model];
                if (fallbackModel.length > 0) {
                    if ([prov isEqualToString:@"teamsoclo"]) settings.teamSocloModel = fallbackModel;
                    else if ([prov isEqualToString:@"grok"]) settings.grokModel = fallbackModel;
                    else if ([prov isEqualToString:@"custom"]) settings.customModel = fallbackModel;

                    [self translateBlocksWithOpenAIBase:baseURL
                                                 apiKey:apiKey
                                                  model:fallbackModel
                                         allowReasoning:YES
                                             retryCount:0
                                                 blocks:blocks
                                             completion:^(BOOL ok2, NSInteger sc2, NSString *err2) {
                        if (ok2) {
                            completion(YES, nil);
                        } else {
                            [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
                        }
                    }];
                } else {
                    [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
                }
            }];
            return;
        }

        // If 401 Unauthorized on AI key, surface the exact AI key error instead of confusing user with Google Translate error!
        if (statusCode == 401) {
            completion(NO, [NSString stringWithFormat:@"Lỗi API Key (401): %@", err ?: @"Key không hợp lệ hoặc đã hết hạn."]);
            return;
        }

        [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
    }];
}

+ (nullable NSString *)pickPreferredModelFromList:(nullable NSArray<NSString *> *)models excluding:(nullable NSString *)excluded {
    if (models.count == 0) return nil;
    NSArray<NSString *> *preferred = @[@"grok-4.7", @"grok-4.6", @"grok-4.5", @"grok-4.20-non-reasoning", @"grok-4.3", @"gpt-5.6-sol", @"gpt-astra"];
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

#pragma mark - TeamSocLo Grok, xAI Grok & OpenAI-Compatible Client (with 429 Backoff & Reasoning Fallback)

- (void)translateBlocksWithOpenAIBase:(NSString *)normalizedBase
                               apiKey:(NSString *)apiKey
                                model:(NSString *)modelName
                       allowReasoning:(BOOL)allowReasoning
                           retryCount:(NSInteger)retryCount
                               blocks:(NSArray<SMTTextBlock *> *)blocks
                           completion:(void (^)(BOOL success, NSInteger httpStatus, NSString * _Nullable error))completion {
    if (apiKey.length == 0 || normalizedBase.length == 0) {
        completion(NO, 0, @"Thiếu API Key hoặc Base URL.");
        return;
    }

    NSMutableArray *items = [NSMutableArray arrayWithCapacity:blocks.count];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        [items addObject:@{@"id": @(i), @"text": blocks[i].sourceText ?: @""}];
    }
    NSString *itemsJSON = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:items options:0 error:nil]
                                                encoding:NSUTF8StringEncoding];

    NSString *endpoint = [normalizedBase stringByAppendingString:@"/chat/completions"];
    NSString *chosenModel = modelName.length > 0 ? modelName : @"grok-4.7";

    NSMutableDictionary *body = [@{
        @"model": chosenModel,
        @"temperature": @(0.2),
        @"messages": @[
            @{@"role": @"system", @"content": [SMTTranslatorService vietnameseScanlationSystemPrompt]},
            @{@"role": @"user", @"content": itemsJSON}
        ]
    } mutableCopy];

    // TeamSocLo & xAI Grok 4.5/4.6/4.7 default to high reasoning_effort unless "low" is passed!
    // Setting "low" cuts token cost by ~80% and responds 4x faster.
    NSString *lowModel = chosenModel.lowercaseString;
    BOOL wantsLowReasoning = allowReasoning &&
        ([lowModel hasPrefix:@"grok-4.5"] || [lowModel hasPrefix:@"grok-4.6"] || [lowModel hasPrefix:@"grok-4.7"] ||
         [lowModel hasPrefix:@"gpt-5"]);
    if (wantsLowReasoning) {
        body[@"reasoning_effort"] = @"low";
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:endpoint]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;

        // Automatic exponential backoff retry on HTTP 429 (per-minute RPM limit) or transient 502/503/504
        if ((code == 429 || code == 502 || code == 503 || code == 504 || (err && code == 0)) && retryCount < 2) {
            double delaySec = (retryCount == 0) ? 1.8 : 3.4;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [self translateBlocksWithOpenAIBase:normalizedBase
                                             apiKey:apiKey
                                              model:chosenModel
                                     allowReasoning:allowReasoning
                                         retryCount:retryCount + 1
                                             blocks:blocks
                                         completion:completion];
            });
            return;
        }

        if (err || !data) {
            completion(NO, code, err.localizedDescription ?: @"Lỗi kết nối máy chủ AI.");
            return;
        }

        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];

        // If a proxy channel doesn't accept reasoning_effort parameter, retry immediately without it
        if (code == 400 && wantsLowReasoning && apiErr &&
            ([apiErr rangeOfString:@"reasoning" options:NSCaseInsensitiveSearch].location != NSNotFound ||
             [apiErr rangeOfString:@"Unsupported" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            [self translateBlocksWithOpenAIBase:normalizedBase
                                         apiKey:apiKey
                                          model:chosenModel
                                 allowReasoning:NO
                                     retryCount:retryCount
                                         blocks:blocks
                                     completion:completion];
            return;
        }

        NSString *content = [SMTTranslatorService extractOpenAITextFromResponse:json];
        id parsed = [SMTTranslatorService extractJSONFromText:content];
        if (![parsed isKindOfClass:[NSArray class]]) {
            completion(NO, code, apiErr ?: [NSString stringWithFormat:@"Phản hồi AI không hợp lệ (HTTP %ld).", (long)code]);
            return;
        }

        BOOL appliedAny = NO;
        for (NSDictionary *entry in (NSArray *)parsed) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            NSNumber *idxNum = entry[@"id"];
            NSString *vi = entry[@"vi"];
            if ([idxNum respondsToSelector:@selector(unsignedIntegerValue)] && [vi isKindOfClass:[NSString class]]) {
                NSUInteger idx = [idxNum unsignedIntegerValue];
                if (idx < blocks.count) {
                    blocks[idx].translatedText = [vi stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    appliedAny = YES;
                }
            }
        }
        completion(appliedAny, code, appliedAny ? nil : @"Không nhận được bản dịch từ AI.");
    }] resume];
}

#pragma mark - Gemini Text Translation (with 429 Backoff)

- (void)translateBlocksWithGemini:(NSArray<SMTTextBlock *> *)blocks
                         settings:(SMTSettingsManager *)settings
                       completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:blocks.count];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        [items addObject:@{@"id": @(i), @"text": blocks[i].sourceText ?: @""}];
    }
    NSData *itemsData = [NSJSONSerialization dataWithJSONObject:items options:0 error:nil];
    NSString *itemsJSON = [[NSString alloc] initWithData:itemsData encoding:NSUTF8StringEncoding];

    NSString *prompt = [NSString stringWithFormat:@"%@\n\nInput:\n%@",
                        [SMTTranslatorService vietnameseScanlationSystemPrompt],
                        itemsJSON];

    NSString *model = settings.geminiModel.length > 0 ? settings.geminiModel : @"gemini-2.5-flash";
    NSString *encodedKey = [settings.geminiApiKey stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];

    NSDictionary *body = @{
        @"contents": @[@{@"parts": @[@{@"text": prompt}]}],
        @"safetySettings": [SMTTranslatorService comicSafetySettings],
        @"generationConfig": @{
            @"temperature": @(0.2),
            @"responseMimeType": @"application/json"
        }
    };

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) {
            completion(NO, err.localizedDescription ?: @"Lỗi kết nối Gemini API.");
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *textOut = [SMTTranslatorService extractGeminiTextFromResponse:json];
        id parsed = [SMTTranslatorService extractJSONFromText:textOut];
        if (![parsed isKindOfClass:[NSArray class]]) {
            NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];
            completion(NO, apiErr ?: @"Phản hồi JSON từ Gemini không hợp lệ.");
            return;
        }

        BOOL appliedAny = NO;
        for (NSDictionary *entry in (NSArray *)parsed) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            NSNumber *idxNum = entry[@"id"];
            NSString *vi = entry[@"vi"];
            if ([idxNum respondsToSelector:@selector(unsignedIntegerValue)] && [vi isKindOfClass:[NSString class]]) {
                NSUInteger idx = [idxNum unsignedIntegerValue];
                if (idx < blocks.count) {
                    blocks[idx].translatedText = [vi stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    appliedAny = YES;
                }
            }
        }
        completion(appliedAny, appliedAny ? nil : @"Không nhận được bản dịch.");
    }] resume];
}

#pragma mark - Batched Multi-Endpoint POST Free Google Translate (Zero Rate-Limit Flood!)

+ (nullable NSString *)parseGoogleTranslateResponse:(id)json isClients5:(BOOL)isClients5 {
    if (![json isKindOfClass:[NSArray class]] || [(NSArray *)json count] == 0) return nil;
    NSArray *arr = (NSArray *)json;

    if (isClients5) {
        // clients5 returns ["str"] when sl!=auto, or [["str", "ko"]] when sl=auto
        id first = arr.firstObject;
        if ([first isKindOfClass:[NSString class]]) return (NSString *)first;
        if ([first isKindOfClass:[NSArray class]] && [(NSArray *)first count] > 0 && [first[0] isKindOfClass:[NSString class]]) {
            return (NSString *)first[0];
        }
        return nil;
    }

    // translate_a/single returns [[["seg1", ...], ["seg2", ...]], ...]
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

- (void)translateBlocksWithFreeGoogle:(NSArray<SMTTextBlock *> *)blocks
                             settings:(SMTSettingsManager *)settings
                           completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSString *sl = @"auto";
    if ([settings.sourceLanguage isEqualToString:@"ko"]) sl = @"ko";
    else if ([settings.sourceLanguage isEqualToString:@"ja"]) sl = @"ja";
    else if ([settings.sourceLanguage isEqualToString:@"zh"]) sl = @"zh-CN";
    else if ([settings.sourceLanguage isEqualToString:@"en"]) sl = @"en";

    NSMutableArray<SMTTextBlock *> *nonEmptyBlocks = [NSMutableArray array];
    NSMutableArray<NSString *> *cleanLines = [NSMutableArray array];
    for (SMTTextBlock *blk in blocks) {
        NSString *s = [[blk.sourceText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
        s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length > 0) {
            [nonEmptyBlocks addObject:blk];
            [cleanLines addObject:s];
        }
    }
    if (nonEmptyBlocks.count == 0) {
        completion(YES, nil);
        return;
    }

    // Combine all bubbles on this image into ONE single POST request separated by \n!
    NSString *joinedQuery = [cleanLines componentsJoinedByString:@"\n"];
    NSMutableCharacterSet *formAllowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [formAllowed removeCharactersInString:@"&+=?/#"];
    NSString *encodedQ = [joinedQuery stringByAddingPercentEncodingWithAllowedCharacters:formAllowed] ?: @"";
    NSData *postBody = [[@"q=" stringByAppendingString:encodedQ] dataUsingEncoding:NSUTF8StringEncoding];

    NSArray<NSDictionary *> *endpoints = @[
        @{@"url": [NSString stringWithFormat:@"https://translate.googleapis.com/translate_a/single?client=gtx&sl=%@&tl=vi&dt=t", sl], @"c5": @NO},
        @{@"url": [NSString stringWithFormat:@"https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=%@&tl=vi", sl], @"c5": @YES},
        @{@"url": [NSString stringWithFormat:@"https://translate.googleapis.com/translate_a/single?client=dict-chrome-ex&sl=%@&tl=vi&dt=t", sl], @"c5": @NO}
    ];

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
        completion(NO, @"Tất cả máy chủ Google Translate đang bận (429). Hãy bật Grok API trong Cài đặt!");
        return;
    }

    NSDictionary *ep = endpoints[idx];
    BOOL isC5 = [ep[@"c5"] boolValue];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:ep[@"url"]]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/x-www-form-urlencoded; charset=UTF-8" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = postBody;

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (!err && code == 200 && data.length > 0) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *fullVi = [SMTTranslatorService parseGoogleTranslateResponse:json isClients5:isC5];
            if (fullVi.length > 0) {
                NSArray<NSString *> *viLines = [fullVi componentsSeparatedByString:@"\n"];
                for (NSUInteger i = 0; i < blocks.count; i++) {
                    if (i < viLines.count) {
                        blocks[i].translatedText = [viLines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    } else if (blocks.count == 1) {
                        blocks[0].translatedText = [fullVi stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    }
                }
                completion(YES, nil);
                return;
            }
        }

        // Fail over seamlessly to next Google Translate endpoint (with brief backoff if shifting after 429)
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

#pragma mark - Full Multimodal AI Vision Mode (TeamSocLo Grok Vision + xAI Vision + Gemini Vision)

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
                                   settings:(SMTSettingsManager *)settings
                                 completion:(void (^)(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable error))completion {
    if (![settings hasActiveAIApiKey]) {
        completion(nil, @"Chế độ AI Vision cần nhập API Key (Grok hoặc Gemini) trong Cài đặt.");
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
    if (imgH > 2200 && imgH > (size_t)(imgW * 2.2)) {
        size_t tileH = MIN((size_t)1950, (size_t)(imgW * 2.1));
        if (tileH < 900) tileH = 900;
        size_t overlap = 180;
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

    NSString *prompt =
        @"Phát hiện TẤT CẢ các cụm chữ hội thoại và bảng hiệu trong trang truyện tranh này (hỗ trợ cả chữ dọc tiếng Nhật và chữ ngang Hàn/Trung/Anh) và dịch sang Tiếng Việt tự nhiên, giàu cảm xúc, đúng văn phong truyện tranh.\n"
        @"YÊU CẦU QUAN TRỌNG:\n"
        @"1. `box_2d` là `[ymin, xmin, ymax, xmax]` (tọa độ chuẩn hóa từ 0 đến 1000) bao SÁT phần chữ gốc bên trong bóng thoại, TUYỆT ĐỐI KHÔNG bao gồm đường viền đen của bóng thoại.\n"
        @"2. Gộp các dòng trong cùng 1 bóng thoại thành 1 mục duy nhất. KHÔNG gộp chữ SFX bên ngoài bóng thoại chung với chữ trong bóng thoại.\n"
        @"3. Bỏ qua logo/watermark/quảng cáo trang web.\n"
        @"Chỉ trả về đúng JSON array: [{\"box_2d\": [ymin, xmin, ymax, xmax], \"vi\": \"Bản dịch tiếng Việt\"}]";

    NSString *prov = settings.aiProvider ?: @"teamsoclo";
    BOOL useOpenAIVision = ![prov isEqualToString:@"gemini"];
    NSString *normBase = useOpenAIVision ? [SMTTranslatorService normalizeOpenAIBaseURL:[settings activeOpenAIBaseURL]] : @"";

    NSMutableArray<SMTTextBlock *> *allBlocks = [NSMutableArray array];
    NSLock *lock = [[NSLock alloc] init];
    dispatch_group_t grp = dispatch_group_create();
    __block NSString *firstError = nil;

    for (NSValue *tv in tileRects) {
        CGRect tileR = [tv CGRectValue];
        CGImageRef subCG = CGImageCreateWithImageInRect(fullCG, tileR);
        if (!subCG) continue;
        NSData *jpg = [SMTTranslatorService resizedJPEGDataForImage:subCG maxEdge:1280.0 quality:0.80];
        CGImageRelease(subCG);
        if (!jpg) continue;

        dispatch_group_enter(grp);
        NSString *b64 = [jpg base64EncodedStringWithOptions:0];
        NSMutableURLRequest *req = nil;

        if (useOpenAIVision) {
            NSString *endpoint = [normBase stringByAppendingString:@"/chat/completions"];
            NSString *vModel = [settings activeModelName];
            if ([prov isEqualToString:@"grok"] && ([vModel containsString:@"4.20"] || [vModel containsString:@"4.3"])) {
                vModel = @"grok-4.7";
            }

            NSString *dataURI = [@"data:image/jpeg;base64," stringByAppendingString:b64];
            NSMutableDictionary *body = [@{
                @"model": vModel,
                @"temperature": @(0.15),
                @"messages": @[
                    @{
                        @"role": @"user",
                        @"content": @[
                            @{@"type": @"text", @"text": prompt},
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
            [req setValue:[NSString stringWithFormat:@"Bearer %@", [settings activeApiKey]] forHTTPHeaderField:@"Authorization"];
            req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        } else {
            NSString *model = settings.geminiModel.length > 0 ? settings.geminiModel : @"gemini-2.5-flash";
            NSString *encodedKey = [settings.geminiApiKey stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
            NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];
            NSDictionary *body = @{
                @"contents": @[@{
                    @"parts": @[
                        @{@"inline_data": @{@"mime_type": @"image/jpeg", @"data": b64}},
                        @{@"text": prompt}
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
                [lock lock];
                if (!firstError) firstError = err.localizedDescription ?: @"Lỗi kết nối AI Vision.";
                [lock unlock];
                dispatch_group_leave(grp);
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *txt = useOpenAIVision
                ? [SMTTranslatorService extractOpenAITextFromResponse:json]
                : [SMTTranslatorService extractGeminiTextFromResponse:json];
            id parsed = [SMTTranslatorService extractJSONFromText:txt];
            if (![parsed isKindOfClass:[NSArray class]]) {
                [lock lock];
                NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];
                if (!firstError) firstError = apiErr ?: @"AI Vision không trả về mảng JSON.";
                [lock unlock];
                dispatch_group_leave(grp);
                return;
            }

            [lock lock];
            for (NSDictionary *item in (NSArray *)parsed) {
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
                blk.unionRect = fullRect;
                [blk.lineRects addObject:[NSValue valueWithCGRect:fullRect]];
                blk.translatedText = cleanVi;
                [allBlocks addObject:blk];
            }
            [lock unlock];
            dispatch_group_leave(grp);
        }] resume];
    }

    dispatch_group_notify(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (allBlocks.count == 0 && firstError) {
            completion(nil, firstError);
            return;
        }
        NSMutableArray<SMTTextBlock *> *deduped = [NSMutableArray array];
        for (SMTTextBlock *cand in allBlocks) {
            BOOL dup = NO;
            for (SMTTextBlock *kept in deduped) {
                if ([SMTTranslatorService iouBetweenRect:cand.unionRect andRect:kept.unionRect] > 0.38) {
                    dup = YES;
                    break;
                }
            }
            if (!dup) [deduped addObject:cand];
        }
        completion(deduped, nil);
    });
}

#pragma mark - API Key Verification & Live Model Discovery

- (void)verifyApiKeyWithSettings:(SMTSettingsManager *)settings
                      completion:(void (^)(BOOL valid, NSString *message))completion {
    NSString *key = [settings activeApiKey];
    if (key.length == 0) {
        completion(NO, @"Bạn chưa nhập API Key.");
        return;
    }

    SMTTextBlock *probe = [[SMTTextBlock alloc] init];
    probe.sourceText = @"그거 보여줘";
    NSString *prov = settings.aiProvider ?: @"teamsoclo";

    if ([prov isEqualToString:@"gemini"]) {
        [self translateBlocksWithGemini:@[probe] settings:settings completion:^(BOOL ok, NSString *err) {
            if (ok && probe.translatedText.length > 0) {
                completion(YES, [NSString stringWithFormat:@"Gemini API OK! (%@ → \"%@\")", settings.geminiModel, probe.translatedText]);
            } else {
                completion(NO, err ?: @"Gemini API Key không hợp lệ.");
            }
        }];
        return;
    }

    NSString *baseURL = [SMTTranslatorService normalizeOpenAIBaseURL:[settings activeOpenAIBaseURL]];
    NSString *model = [settings activeModelName];

    [self translateBlocksWithOpenAIBase:baseURL
                                 apiKey:key
                                  model:model
                         allowReasoning:YES
                             retryCount:0
                                 blocks:@[probe]
                             completion:^(BOOL ok, NSInteger code, NSString *err) {
        if (ok && probe.translatedText.length > 0) {
            completion(YES, [NSString stringWithFormat:@"Kết nối thành công! (%@ → \"%@\")", model, probe.translatedText]);
            return;
        }

        // If 401 on TeamSocLo and key doesn't start with sk-, remind user to redeem CDK -> sk-...
        if (code == 401 && [prov isEqualToString:@"teamsoclo"] && ![key hasPrefix:@"sk-"]) {
            completion(NO, @"Key bị từ chối (401). Lưu ý: Key TeamSocLo phải bắt đầu bằng 'sk-...' — nếu bạn đang cầm mã CDK vừa mua thì hãy đổi CDK sang key sk-... tại https://redeem.teamsoclo.site/ trước nhé!");
            return;
        }

        // If model channel mismatch (e.g. key only supports grok-4.6 or grok-4.5), auto-discover from /v1/models!
        if (code != 401) {
            [self fetchAvailableModelsFromOpenAIBase:baseURL apiKey:key completion:^(NSArray<NSString *> *models, NSString *mErr) {
                NSString *alt = [SMTTranslatorService pickPreferredModelFromList:models excluding:model];
                if (alt.length > 0) {
                    [self translateBlocksWithOpenAIBase:baseURL
                                                 apiKey:key
                                                  model:alt
                                         allowReasoning:YES
                                             retryCount:0
                                                 blocks:@[probe]
                                             completion:^(BOOL ok2, NSInteger code2, NSString *err2) {
                        if (ok2 && probe.translatedText.length > 0) {
                            completion(YES, [NSString stringWithFormat:@"Thành công với model %@! (Hãy chọn model '%@' rồi bấm Lưu → \"%@\")", alt, alt, probe.translatedText]);
                        } else {
                            completion(NO, err2 ?: err ?: @"Không gọi được model trên key này.");
                        }
                    }];
                } else {
                    completion(NO, err ?: mErr ?: @"Không kết nối được máy chủ API.");
                }
            }];
            return;
        }

        completion(NO, err ?: @"API Key không hợp lệ hoặc đã hết hạn (401).");
    }];
}

- (void)fetchAvailableModelsFromOpenAIBase:(NSString *)normBase
                                    apiKey:(NSString *)key
                                completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion {
    NSURL *url = [NSURL URLWithString:[normBase stringByAppendingString:@"/models"]];
    if (!url) {
        completion(nil, @"Base URL không hợp lệ.");
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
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
                if (![mid containsString:@"image"] && ![mid containsString:@"video"] && ![mid containsString:@"embed"]) {
                    [ids addObject:mid];
                }
            }
        }
        completion(ids, nil);
    }] resume];
}

- (void)fetchAvailableModelsWithSettings:(SMTSettingsManager *)settings
                              completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion {
    NSString *key = [settings activeApiKey];
    if (key.length == 0) {
        completion(nil, @"Hãy nhập API Key trước khi tải danh sách Model.");
        return;
    }

    NSString *prov = settings.aiProvider ?: @"teamsoclo";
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

    NSString *normBase = [SMTTranslatorService normalizeOpenAIBaseURL:[settings activeOpenAIBaseURL]];
    [self fetchAvailableModelsFromOpenAIBase:normBase apiKey:key completion:completion];
}

@end
