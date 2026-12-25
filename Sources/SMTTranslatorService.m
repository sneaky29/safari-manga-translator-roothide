#import "SMTTranslatorService.h"
#import <ImageIO/ImageIO.h>

static NSString * const kSMTGrokBaseURL = @"https://api.x.ai/v1";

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
        cfg.timeoutIntervalForRequest = 40.0;
        cfg.timeoutIntervalForResource = 75.0;
        cfg.HTTPMaximumConnectionsPerHost = 8;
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
    if (userAgent.length > 0) {
        [req setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    }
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

#pragma mark - JSON Parsing Helpers

+ (nullable id)extractJSONFromText:(NSString *)rawText {
    if (rawText.length == 0) return nil;
    NSString *trimmed = [rawText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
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
        // Unwrap {"items": [...]} or {"translations": [...]} if model wrapped array in an object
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
           @"1. Dịch sang lời thoại Tiếng Việt tự nhiên, giàu cảm xúc, đúng ngữ cảnh nói chuyện đời thường trong truyện tranh (KHÔNG dịch máy cứng nhắc kiểu 'Hãy cho tôi thấy điều đó, trái tim tôi đập' — ví dụ '그거 보여줘' dịch là 'Cho em/anh xem cái đó đi', chữ SFX '두근' dịch là 'Thình thịch').\n"
           @"2. Xưng hô tự nhiên, nhất quán giữa các câu trong cùng trang; câu ngắn gọn để đặt vừa bên trong ô thoại.\n"
           @"3. Nếu mục nào chỉ là ký tự rác OCR vô nghĩa hoặc địa chỉ web/watermark, đặt \"vi\": \"\".\n"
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

    NSString *prov = settings.aiProvider ?: @"grok";
    if ([prov isEqualToString:@"grok"]) {
        NSString *model = settings.grokModel.length > 0 ? settings.grokModel : @"grok-4.20-non-reasoning";
        [self translateBlocksWithOpenAICompatibleBase:kSMTGrokBaseURL
                                               apiKey:settings.grokApiKey
                                                model:model
                                               isGrok:YES
                                               blocks:blocks
                                           completion:^(BOOL ok, NSString *err) {
            if (ok) {
                completion(YES, nil);
            } else if (![model isEqualToString:@"latest"]) {
                // Retry once with xAI's universal 'latest' alias in case specific model ID was retired
                [self translateBlocksWithOpenAICompatibleBase:kSMTGrokBaseURL
                                                       apiKey:settings.grokApiKey
                                                        model:@"latest"
                                                       isGrok:YES
                                                       blocks:blocks
                                                   completion:^(BOOL ok2, NSString *err2) {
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

    if ([prov isEqualToString:@"custom"] && settings.customApiBaseURL.length > 0) {
        [self translateBlocksWithOpenAICompatibleBase:settings.customApiBaseURL
                                               apiKey:[settings activeApiKey]
                                                model:[settings activeModelName]
                                               isGrok:NO
                                               blocks:blocks
                                           completion:^(BOOL ok, NSString *err) {
            if (ok) {
                completion(YES, nil);
            } else {
                [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
            }
        }];
        return;
    }

    [self translateBlocksWithGemini:blocks settings:settings completion:^(BOOL ok, NSString *err) {
        if (ok) {
            completion(YES, nil);
        } else {
            [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
        }
    }];
}

#pragma mark - Grok (xAI) & OpenAI-Compatible Text Translation

- (void)translateBlocksWithOpenAICompatibleBase:(NSString *)baseURL
                                         apiKey:(NSString *)apiKey
                                          model:(NSString *)modelName
                                         isGrok:(BOOL)isGrok
                                         blocks:(NSArray<SMTTextBlock *> *)blocks
                                     completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (apiKey.length == 0 || baseURL.length == 0) {
        completion(NO, @"Thiếu API Key hoặc Base URL.");
        return;
    }

    NSMutableArray *items = [NSMutableArray arrayWithCapacity:blocks.count];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        [items addObject:@{@"id": @(i), @"text": blocks[i].sourceText ?: @""}];
    }
    NSString *itemsJSON = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:items options:0 error:nil]
                                                encoding:NSUTF8StringEncoding];

    NSString *base = baseURL;
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSString *endpoint = [base hasSuffix:@"/chat/completions"] ? base : [base stringByAppendingString:@"/chat/completions"];

    NSString *chosenModel = modelName.length > 0 ? modelName : (isGrok ? @"grok-4.20-non-reasoning" : @"gpt-4o-mini");
    NSMutableDictionary *body = [@{
        @"model": chosenModel,
        @"temperature": @(0.2),
        @"messages": @[
            @{@"role": @"system", @"content": [SMTTranslatorService vietnameseScanlationSystemPrompt]},
            @{@"role": @"user", @"content": itemsJSON}
        ]
    } mutableCopy];

    // On Grok 4.6 / 4.7 reasoning models, constrain reasoning_effort to "low" for sub-second speed
    if (isGrok) {
        NSString *lowModel = chosenModel.lowercaseString;
        if (([lowModel hasPrefix:@"grok-4.7"] || [lowModel hasPrefix:@"grok-4.6"]) &&
            ![lowModel containsString:@"non-reasoning"]) {
            body[@"reasoning_effort"] = @"low";
        }
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:endpoint]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) {
            completion(NO, err.localizedDescription ?: @"Lỗi kết nối máy chủ AI.");
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *content = [SMTTranslatorService extractOpenAITextFromResponse:json];
        id parsed = [SMTTranslatorService extractJSONFromText:content];
        if (![parsed isKindOfClass:[NSArray class]]) {
            NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];
            completion(NO, apiErr ?: @"Phản hồi JSON từ AI không hợp lệ.");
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
        completion(appliedAny, appliedAny ? nil : @"Không nhận được bản dịch từ AI.");
    }] resume];
}

#pragma mark - Gemini Text Translation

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

#pragma mark - Free Google Translate

- (void)translateBlocksWithFreeGoogle:(NSArray<SMTTextBlock *> *)blocks
                             settings:(SMTSettingsManager *)settings
                           completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSString *sl = @"auto";
    if ([settings.sourceLanguage isEqualToString:@"ko"]) sl = @"ko";
    else if ([settings.sourceLanguage isEqualToString:@"ja"]) sl = @"ja";
    else if ([settings.sourceLanguage isEqualToString:@"zh"]) sl = @"zh-CN";
    else if ([settings.sourceLanguage isEqualToString:@"en"]) sl = @"en";

    dispatch_group_t grp = dispatch_group_create();
    __block BOOL anySuccess = NO;

    NSMutableCharacterSet *strictSet = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [strictSet removeCharactersInString:@"&+=?/#"];

    for (SMTTextBlock *blk in blocks) {
        NSString *q = [blk.sourceText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (q.length == 0) continue;

        dispatch_group_enter(grp);
        NSString *encQ = [q stringByAddingPercentEncodingWithAllowedCharacters:strictSet];
        NSString *urlStr = [NSString stringWithFormat:@"https://translate.googleapis.com/translate_a/single?client=gtx&sl=%@&tl=vi&dt=t&q=%@", sl, encQ ?: @""];
        NSURLRequest *req = [NSURLRequest requestWithURL:[NSURL URLWithString:urlStr]];

        [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (data.length > 0 && !err) {
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:[NSArray class]] && [(NSArray *)json count] > 0) {
                    id sentences = json[0];
                    if ([sentences isKindOfClass:[NSArray class]]) {
                        NSMutableString *vi = [NSMutableString string];
                        for (id seg in (NSArray *)sentences) {
                            if ([seg isKindOfClass:[NSArray class]] && [(NSArray *)seg count] > 0 && [seg[0] isKindOfClass:[NSString class]]) {
                                [vi appendString:seg[0]];
                            }
                        }
                        if (vi.length > 0) {
                            blk.translatedText = [vi stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                            anySuccess = YES;
                        }
                    }
                }
            }
            dispatch_group_leave(grp);
        }] resume];
    }

    dispatch_group_notify(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        completion(anySuccess || blocks.count == 0, anySuccess ? nil : @"Lỗi kết nối Google Translate.");
    });
}

#pragma mark - Full Multimodal AI Vision Mode (Grok Vision + Gemini Vision + Custom Vision)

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
        @"3. Bỏ qua logo/watermark trang web.\n"
        @"Chỉ trả về đúng JSON array: [{\"box_2d\": [ymin, xmin, ymax, xmax], \"vi\": \"Bản dịch tiếng Việt\"}]";

    NSString *prov = settings.aiProvider ?: @"grok";
    BOOL useOpenAIVision = ([prov isEqualToString:@"grok"] || ([prov isEqualToString:@"custom"] && settings.customApiBaseURL.length > 0));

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
            BOOL isGrok = [prov isEqualToString:@"grok"];
            NSString *base = isGrok ? kSMTGrokBaseURL : settings.customApiBaseURL;
            while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
            NSString *endpoint = [base hasSuffix:@"/chat/completions"] ? base : [base stringByAppendingString:@"/chat/completions"];

            NSString *vModel = [settings activeModelName];
            // For Grok Vision, grok-4.7 / grok-4.6 / grok-4.5 / latest accept multimodal image input
            if (isGrok && ([vModel containsString:@"4.20"] || [vModel containsString:@"build"] || [vModel containsString:@"4.3"])) {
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
                            @{@"type": @"image_url", @"image_url": @{@"url": dataURI, @"detail": @"high"}},
                            @{@"type": @"text", @"text": prompt}
                        ]
                    }
                ]
            } mutableCopy];
            if (isGrok && ([vModel.lowercaseString hasPrefix:@"grok-4.7"] || [vModel.lowercaseString hasPrefix:@"grok-4.6"])) {
                body[@"reasoning_effort"] = @"low";
            }

            req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:endpoint]];
            req.HTTPMethod = @"POST";
            [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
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

#pragma mark - API Key Verification & Live Model Listing

- (void)verifyApiKeyWithSettings:(SMTSettingsManager *)settings
                      completion:(void (^)(BOOL valid, NSString *message))completion {
    NSString *key = [settings activeApiKey];
    if (key.length == 0) {
        completion(NO, @"Bạn chưa nhập API Key.");
        return;
    }

    SMTTextBlock *probe = [[SMTTextBlock alloc] init];
    probe.sourceText = @"그거 보여줘";
    NSString *prov = settings.aiProvider ?: @"grok";

    if ([prov isEqualToString:@"grok"]) {
        NSString *model = [settings activeModelName];
        [self translateBlocksWithOpenAICompatibleBase:kSMTGrokBaseURL
                                               apiKey:key
                                                model:model
                                               isGrok:YES
                                               blocks:@[probe]
                                           completion:^(BOOL ok, NSString *err) {
            if (ok && probe.translatedText.length > 0) {
                completion(YES, [NSString stringWithFormat:@"Grok API hoạt động mượt! (%@ → \"%@\")", model, probe.translatedText]);
            } else {
                completion(NO, err ?: @"Không kết nối được Grok API (kiểm tra Key hoặc tên Model).");
            }
        }];
        return;
    }

    if ([prov isEqualToString:@"custom"]) {
        [self translateBlocksWithOpenAICompatibleBase:settings.customApiBaseURL
                                               apiKey:key
                                                model:[settings activeModelName]
                                               isGrok:NO
                                               blocks:@[probe]
                                           completion:^(BOOL ok, NSString *err) {
            if (ok && probe.translatedText.length > 0) {
                completion(YES, [NSString stringWithFormat:@"Custom API OK! (\"%@\")", probe.translatedText]);
            } else {
                completion(NO, err ?: @"Không kết nối được Custom API.");
            }
        }];
        return;
    }

    [self translateBlocksWithGemini:@[probe] settings:settings completion:^(BOOL ok, NSString *err) {
        if (ok && probe.translatedText.length > 0) {
            completion(YES, [NSString stringWithFormat:@"Gemini API OK! (%@ → \"%@\")", settings.geminiModel, probe.translatedText]);
        } else {
            completion(NO, err ?: @"API Key không hợp lệ hoặc Model không tồn tại.");
        }
    }];
}

- (void)fetchAvailableModelsWithSettings:(SMTSettingsManager *)settings
                              completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion {
    NSString *key = [settings activeApiKey];
    if (key.length == 0) {
        completion(nil, @"Hãy nhập API Key trước khi tải danh sách Model.");
        return;
    }

    NSString *prov = settings.aiProvider ?: @"grok";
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

    NSString *base = [prov isEqualToString:@"grok"] ? kSMTGrokBaseURL : settings.customApiBaseURL;
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    if (base.length == 0) {
        completion(nil, @"Chưa nhập Base URL.");
        return;
    }
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"/models"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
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

@end
