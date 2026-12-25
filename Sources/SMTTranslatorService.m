#import "SMTTranslatorService.h"
#import <ImageIO/ImageIO.h>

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
        cfg.timeoutIntervalForRequest = 35.0;
        cfg.timeoutIntervalForResource = 60.0;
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

    // 1. Direct data URL or base64 payload (for blob: / canvas sites)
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

    // Attach matching cookies from Safari's WKHTTPCookieStore (including Cloudflare cf_clearance)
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
    // Strip markdown ```json ... ``` fences if present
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
    if (obj) return obj;

    // Fallback: locate outermost [...] array
    NSRange openArr = [trimmed rangeOfString:@"["];
    NSRange closeArr = [trimmed rangeOfString:@"]" options:NSBackwardsSearch];
    if (openArr.location != NSNotFound && closeArr.location != NSNotFound && closeArr.location > openArr.location) {
        NSString *sub = [trimmed substringWithRange:NSMakeRange(openArr.location, closeArr.location - openArr.location + 1)];
        return [NSJSONSerialization JSONObjectWithData:[sub dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    }
    return nil;
}

#pragma mark - Text Block Translation (Hybrid Gemini / Custom API / Free Google)

- (void)translateBlocks:(NSArray<SMTTextBlock *> *)blocks
               settings:(SMTSettingsManager *)settings
             completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (blocks.count == 0) {
        completion(YES, nil);
        return;
    }

    BOOL hasKey = settings.geminiApiKey.length > 0;
    if (settings.engineMode == SMTEngineModeFreeGoogle || !hasKey) {
        [self translateBlocksWithFreeGoogle:blocks settings:settings completion:completion];
        return;
    }

    if (settings.customApiBaseURL.length > 0) {
        [self translateBlocksWithOpenAICompatible:blocks settings:settings completion:^(BOOL ok, NSString *err) {
            if (ok) {
                completion(YES, nil);
            } else {
                // Graceful fallback so reading isn't broken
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
    NSString *content = msg[@"content"];
    return [content isKindOfClass:[NSString class]] ? content : nil;
}

+ (NSArray<NSDictionary *> *)comicSafetySettings {
    return @[
        @{@"category": @"HARM_CATEGORY_HARASSMENT", @"threshold": @"BLOCK_NONE"},
        @{@"category": @"HARM_CATEGORY_HATE_SPEECH", @"threshold": @"BLOCK_NONE"},
        @{@"category": @"HARM_CATEGORY_SEXUALLY_EXPLICIT", @"threshold": @"BLOCK_NONE"},
        @{@"category": @"HARM_CATEGORY_DANGEROUS_CONTENT", @"threshold": @"BLOCK_NONE"}
    ];
}

- (void)translateBlocksWithGemini:(NSArray<SMTTextBlock *> *)blocks
                         settings:(SMTSettingsManager *)settings
                       completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:blocks.count];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        [items addObject:@{@"id": @(i), @"text": blocks[i].sourceText ?: @""}];
    }
    NSData *itemsData = [NSJSONSerialization dataWithJSONObject:items options:0 error:nil];
    NSString *itemsJSON = [[NSString alloc] initWithData:itemsData encoding:NSUTF8StringEncoding];

    NSString *prompt = [NSString stringWithFormat:
        @"Bạn là biên dịch viên truyện tranh (Manga/Manhwa/Manhua) chuyên nghiệp sang tiếng Việt.\n"
        @"Hãy dịch danh sách bóng thoại dưới đây sang tiếng Việt tự nhiên, đúng ngữ cảnh hội thoại truyện tranh, xưng hô nhất quán giữa các câu, ngắn gọn vừa khung thoại.\n"
        @"Nếu chuỗi gốc chỉ là ký hiệu rác OCR vô nghĩa hoặc watermark trang web, trả về chuỗi rỗng \"\".\n"
        @"Chỉ trả về đúng mảng JSON theo mẫu: [{\"id\": 0, \"vi\": \"...\"}]\n\n"
        @"Input:\n%@", itemsJSON];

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
            NSString *apiErr = [json isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)json)[@"error"][@"message"] : nil;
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

- (void)translateBlocksWithOpenAICompatible:(NSArray<SMTTextBlock *> *)blocks
                                   settings:(SMTSettingsManager *)settings
                                 completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:blocks.count];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        [items addObject:@{@"id": @(i), @"text": blocks[i].sourceText ?: @""}];
    }
    NSString *itemsJSON = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:items options:0 error:nil]
                                                encoding:NSUTF8StringEncoding];
    NSString *base = settings.customApiBaseURL;
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSString *endpoint = [base hasSuffix:@"/chat/completions"] ? base : [base stringByAppendingString:@"/chat/completions"];

    NSDictionary *body = @{
        @"model": settings.geminiModel.length > 0 ? settings.geminiModel : @"gpt-4o-mini",
        @"temperature": @(0.2),
        @"messages": @[
            @{@"role": @"system", @"content": @"Dịch bóng thoại truyện tranh sang tiếng Việt tự nhiên, ngắn gọn. Chỉ trả về JSON array [{\"id\":0,\"vi\":\"...\"}]."},
            @{@"role": @"user", @"content": itemsJSON}
        ]
    };

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:endpoint]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", settings.geminiApiKey] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) {
            completion(NO, err.localizedDescription);
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *content = [SMTTranslatorService extractOpenAITextFromResponse:json];
        id parsed = [SMTTranslatorService extractJSONFromText:content];
        if (![parsed isKindOfClass:[NSArray class]]) {
            completion(NO, @"Lỗi định dạng JSON Custom API.");
            return;
        }
        for (NSDictionary *entry in (NSArray *)parsed) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            NSNumber *idxNum = entry[@"id"];
            NSString *vi = entry[@"vi"];
            if ([idxNum respondsToSelector:@selector(unsignedIntegerValue)] && [vi isKindOfClass:[NSString class]]) {
                NSUInteger idx = [idxNum unsignedIntegerValue];
                if (idx < blocks.count) {
                    blocks[idx].translatedText = [vi stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                }
            }
        }
        completion(YES, nil);
    }] resume];
}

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

    for (SMTTextBlock *blk in blocks) {
        NSString *q = [blk.sourceText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (q.length == 0) continue;

        dispatch_group_enter(grp);
        NSString *encQ = [q stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        // Remove '&' or '+' ambiguity in query parameter
        NSMutableCharacterSet *strictSet = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
        [strictSet removeCharactersInString:@"&+=?/#"];
        encQ = [q stringByAddingPercentEncodingWithAllowedCharacters:strictSet];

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

#pragma mark - Gemini Full Vision Mode (2D Bounding Boxes + Vertical Manga Support + Tall Strip Tiling)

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

- (void)detectAndTranslateImageWithGeminiVision:(UIImage *)image
                                       settings:(SMTSettingsManager *)settings
                                     completion:(void (^)(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable error))completion {
    if (settings.geminiApiKey.length == 0) {
        completion(nil, @"Chế độ Gemini Vision cần nhập Gemini API Key trong Cài đặt.");
        return;
    }
    CGImageRef fullCG = image.CGImage;
    if (!fullCG) {
        completion(nil, @"Không đọc được CGImage.");
        return;
    }
    size_t imgW = CGImageGetWidth(fullCG);
    size_t imgH = CGImageGetHeight(fullCG);

    // Build vertical tiles if this is a tall stitched Webtoon strip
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

    NSString *model = settings.geminiModel.length > 0 ? settings.geminiModel : @"gemini-2.5-flash";
    NSString *encodedKey = [settings.geminiApiKey stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];

    NSString *prompt =
        @"Phát hiện TẤT CẢ các cụm chữ hội thoại và bảng hiệu trong trang truyện tranh này (hỗ trợ cả chữ dọc tiếng Nhật và chữ ngang Hàn/Trung/Anh) và dịch sang tiếng Việt tự nhiên, đúng văn phong truyện tranh.\n"
        @"YÊU CẦU QUAN TRỌNG:\n"
        @"1. `box_2d` là `[ymin, xmin, ymax, xmax]` (tọa độ chuẩn hóa từ 0 đến 1000) bao SÁT phần chữ gốc bên trong bóng thoại, TUYỆT ĐỐI KHÔNG bao gồm đường viền đen của bóng thoại.\n"
        @"2. Gộp các dòng trong cùng 1 bóng thoại thành 1 mục duy nhất.\n"
        @"3. Bỏ qua logo/watermark trang web.\n"
        @"Chỉ trả về JSON array: [{\"box_2d\": [ymin, xmin, ymax, xmax], \"vi\": \"Bản dịch tiếng Việt\"}]";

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

        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

        [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err || !data) {
                [lock lock];
                if (!firstError) firstError = err.localizedDescription ?: @"Lỗi kết nối Gemini Vision.";
                [lock unlock];
                dispatch_group_leave(grp);
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *txt = [SMTTranslatorService extractGeminiTextFromResponse:json];
            id parsed = [SMTTranslatorService extractJSONFromText:txt];
            if (![parsed isKindOfClass:[NSArray class]]) {
                [lock lock];
                NSString *apiErr = [json isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)json)[@"error"][@"message"] : nil;
                if (!firstError) firstError = apiErr ?: @"Gemini Vision không trả về mảng JSON.";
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
        // Deduplicate seam overlaps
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

#pragma mark - API Key Verification

- (void)verifyApiKeyWithSettings:(SMTSettingsManager *)settings
                      completion:(void (^)(BOOL valid, NSString *message))completion {
    if (settings.geminiApiKey.length == 0) {
        completion(NO, @"Bạn chưa nhập API Key.");
        return;
    }
    SMTTextBlock *probe = [[SMTTextBlock alloc] init];
    probe.sourceText = @"안녕하세요";
    if (settings.customApiBaseURL.length > 0) {
        [self translateBlocksWithOpenAICompatible:@[probe] settings:settings completion:^(BOOL ok, NSString *err) {
            if (ok && probe.translatedText.length > 0) {
                completion(YES, [NSString stringWithFormat:@"Kết nối Custom API thành công! (Test: %@)", probe.translatedText]);
            } else {
                completion(NO, err ?: @"Không kết nối được Custom API.");
            }
        }];
    } else {
        [self translateBlocksWithGemini:@[probe] settings:settings completion:^(BOOL ok, NSString *err) {
            if (ok && probe.translatedText.length > 0) {
                completion(YES, [NSString stringWithFormat:@"Gemini API hoạt động tốt! (Model: %@ → \"%@\")", settings.geminiModel, probe.translatedText]);
            } else {
                completion(NO, err ?: @"API Key không hợp lệ hoặc Model không tồn tại.");
            }
        }];
    }
}

@end
