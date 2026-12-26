#import "SMTTranslatorService.h"
#import <ImageIO/ImageIO.h>

static NSString * const kSMTSafariUserAgent =
    @"Mozilla/5.0 (iPad; CPU OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1";

@interface SMTTranslatorService ()
+ (nullable NSString *)pickPreferredModelFromList:(nullable NSArray<NSString *> *)models excluding:(nullable NSString *)excluded;
- (void)translateBlocksWithOpenAIBase:(NSString *)normalizedBase
                               apiKey:(NSString *)apiKey
                                model:(NSString *)modelName
                         systemPrompt:(NSString *)systemPrompt
                           userPrompt:(NSString *)userPrompt
                       expectedPageId:(NSString *)expectedPageId
                       allowReasoning:(BOOL)allowReasoning
                      allowJsonFormat:(BOOL)allowJsonFormat
                           retryCount:(NSInteger)retryCount
                               blocks:(NSArray<SMTTextBlock *> *)blocks
                           completion:(void (^)(BOOL success, NSInteger httpStatus, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion;
- (void)translateBlocksWithGeminiSystemPrompt:(NSString *)systemPrompt
                                   userPrompt:(NSString *)userPrompt
                               expectedPageId:(NSString *)expectedPageId
                                   retryCount:(NSInteger)retryCount
                                       blocks:(NSArray<SMTTextBlock *> *)blocks
                                     settings:(SMTSettingsManager *)settings
                                   completion:(void (^)(BOOL success, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion;
- (void)translateBlocksWithFreeGoogle:(NSArray<SMTTextBlock *> *)blocks
                          pageContext:(SMTPageTranslationContext *)pageCtx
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
               accumulatedBlocks:(NSMutableArray<SMTTextBlock *> *)accumulatedBlocks
              mergedContextNotes:(NSMutableDictionary *)mergedContextNotes
                      completion:(void (^)(NSString * _Nullable error))completion;
- (void)fetchAvailableModelsFromOpenAIBase:(NSString *)normBase
                                    apiKey:(NSString *)key
                                completion:(void (^)(NSArray<NSString *> * _Nullable models, NSString * _Nullable error))completion;
@end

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

#pragma mark - URL & Strict Structured JSON Helpers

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

+ (nullable NSDictionary *)extractJSONObjectDictionaryFromText:(NSString *)rawText {
    if (rawText.length == 0) return nil;
    NSString *cleaned = rawText;

    // Strip all <think>...</think> reasoning blocks cleanly
    NSRegularExpression *thinkRe = [NSRegularExpression regularExpressionWithPattern:@"<think>[\\s\\S]*?</think>"
                                                                             options:NSRegularExpressionCaseInsensitive
                                                                               error:nil];
    if (thinkRe) {
        cleaned = [thinkRe stringByReplacingMatchesInString:cleaned options:0 range:NSMakeRange(0, cleaned.length) withTemplate:@""];
    }
    cleaned = [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    // Strip markdown code fences ```json ... ```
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

    // Fallback: locate outer JSON object { ... }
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

#pragma mark - Pinned Story Context System Prompt + Sliding Window User Prompt

+ (NSString *)buildPinnedSystemPromptWithStoryContext:(SMTStoryContext *)storyCtx
                                    wantsContextNotes:(BOOL)wantsContextNotes
                                             isVision:(BOOL)isVision {
    NSString *pinnedHeader = [storyCtx pinnedSystemPromptBlock];

    NSMutableString *prompt = [NSMutableString stringWithCapacity:2048];
    // ALWAYS pin Story Context at index 0 of System Prompt so it is never displaced or diluted
    [prompt appendString:pinnedHeader];
    [prompt appendString:@"\n\n"];

    [prompt appendString:@"VAI TRÒ & QUY TẮC DỊCH BẮT BUỘC:\n"];
    [prompt appendString:@"1. Bạn là biên dịch viên truyện tranh chuyên nghiệp sang Tiếng Việt. Mọi câu thoại PHẢI bám sát tuyệt đối [STORY CONTEXT] ở trên (đúng thể loại `genre`, đúng văn phong `tone`, đúng tên riêng trong `glossary`, và đúng cặp đại từ trong `pronouns`).\n"];
    [prompt appendString:@"2. KHÔNG suy diễn lệch thể loại (ví dụ: truyện hành động/cổ trang/học đường tuyệt đối không dùng giọng tán tỉnh 18+; truyện kiếm hiệp/cổ trang không dùng tiếng lóng hiện đại). Nếu có phần [THAM CHIẾU 1-2 TRANG LIỀN TRƯỚC], phải nối tiếp mượt mạch hội thoại và giữ nguyên ngôi xưng hô giữa các nhân vật đang nói chuyện.\n"];
    [prompt appendString:@"3. Câu dịch gọn gàng, tự nhiên như lời nói thật của nhân vật để trình bày vừa khít bên trong khung thoại.\n"];

    if (!isVision) {
        [prompt appendString:@"4. QUY TẮC ÁNH XẠ CHẶT CHẼ (`page_id` & `bubble_id`):\n"];
        [prompt appendString:@"   - Phải sao chép CHÍNH XÁC 100% chuỗi `page_id` và từng `bubble_id` từ Input sang Output.\n"];
        [prompt appendString:@"   - CẤM gộp 2 `bubble_id` làm một, CẤM bỏ sót hay tự đổi tên `bubble_id`. Nếu một `bubble_id` chỉ là ký tự rác OCR vô nghĩa, URL watermark hoặc quảng cáo web, vẫn giữ `bubble_id` đó và đặt `\"vi\": \"\"`.\n"];
        [prompt appendString:@"   - TUYỆT ĐỐI KHÔNG dịch lại các câu nằm trong khối [THAM CHIẾU 1-2 TRANG LIỀN TRƯỚC].\n"];
        [prompt appendString:@"5. ĐỊNH DẠNG ĐẦU RA: Chỉ trả về DUY NHẤT 1 JSON Object hợp lệ theo đúng cấu trúc sau (không thêm văn bản giải thích ngoài JSON):\n"];
        if (wantsContextNotes) {
            [prompt appendString:@"{\n"
                                 @"  \"page_id\": \"<giống hệt page_id đầu vào>\",\n"
                                 @"  \"translations\": [\n"
                                 @"    {\"bubble_id\": \"<giống hệt bubble_id đầu vào>\", \"vi\": \"<bản dịch Tiếng Việt>\"}\n"
                                 @"  ],\n"
                                 @"  \"context_notes\": {\n"
                                 @"    \"detected_genre\": \"<chọn 1: action_system | murim_cultivation | school_slice | romance_drama | fantasy_isekai | thriller_noir | mature_18>\",\n"
                                 @"    \"detected_tone\": \"<chọn 1: natural_comic | casual_street | archaic_wuxia | polite_emotional | bold_intimate>\",\n"
                                 @"    \"scene_summary\": \"<tóm tắt bối cảnh trang hiện tại trong 1 câu ngắn dưới 15 từ>\",\n"
                                 @"    \"glossary\": [\"<Từ gốc> = <Tên riêng/Thuật ngữ Tiếng Việt mới xuất hiện>\"],\n"
                                 @"    \"pronouns\": [\"<Nhân vật A> -> <Nhân vật B>: <Xưng - Hô>\"]\n"
                                 @"  }\n"
                                 @"}"];
        } else {
            [prompt appendString:@"{\n"
                                 @"  \"page_id\": \"<giống hệt page_id đầu vào>\",\n"
                                 @"  \"translations\": [\n"
                                 @"    {\"bubble_id\": \"<giống hệt bubble_id đầu vào>\", \"vi\": \"<bản dịch Tiếng Việt>\"}\n"
                                 @"  ],\n"
                                 @"  \"context_notes\": {\n"
                                 @"    \"scene_summary\": \"<tóm tắt bối cảnh trang hiện tại trong 1 câu ngắn dưới 15 từ>\"\n"
                                 @"  }\n"
                                 @"}"];
        }
    } else {
        [prompt appendString:@"4. QUY TẮC ĐỊNH VỊ KHUNG THOẠI VISION (`box_2d`) & ÁNH XẠ (`page_id` & `bubble_id`):\n"];
        [prompt appendString:@"   - Phát hiện TẤT CẢ các cụm chữ hội thoại và bảng hiệu trong ảnh (hỗ trợ cả chữ dọc tiếng Nhật lẫn chữ ngang Hàn/Trung/Anh).\n"];
        [prompt appendString:@"   - `box_2d` là `[ymin, xmin, ymax, xmax]` (tọa độ chuẩn hóa từ 0 đến 1000) bao SÁT chữ gốc bên trong bóng thoại, TUYỆT ĐỐI KHÔNG bao gồm đường viền đen của bóng thoại.\n"];
        [prompt appendString:@"   - Gộp các dòng thuộc cùng 1 bóng thoại thành 1 mục duy nhất; KHÔNG gộp chữ SFX bên ngoài chung với bóng thoại; bỏ qua logo/watermark trang web.\n"];
        [prompt appendString:@"   - `page_id` trả về PHẢI khớp chính xác 100% với `page_id` được yêu cầu, và mỗi mục có `bubble_id` dạng `<page_id>_b0`, `<page_id>_b1`...\n"];
        [prompt appendString:@"5. ĐỊNH DẠNG ĐẦU RA: Chỉ trả về DUY NHẤT 1 JSON Object hợp lệ:\n"
                             @"{\n"
                             @"  \"page_id\": \"<giống hệt page_id yêu cầu>\",\n"
                             @"  \"bubbles\": [\n"
                             @"    {\"bubble_id\": \"<page_id>_b0\", \"box_2d\": [ymin, xmin, ymax, xmax], \"src\": \"<chữ gốc>\", \"vi\": \"<bản dịch Tiếng Việt>\"}\n"
                             @"  ],\n"
                             @"  \"context_notes\": {\n"
                             @"    \"detected_genre\": \"action_system | murim_cultivation | school_slice | romance_drama | fantasy_isekai | thriller_noir | mature_18\",\n"
                             @"    \"detected_tone\": \"natural_comic | casual_street | archaic_wuxia | polite_emotional | bold_intimate\",\n"
                             @"    \"scene_summary\": \"<tóm tắt ngắn dưới 15 từ>\",\n"
                             @"    \"glossary\": [\"<Từ gốc> = <Tên Việt>\"],\n"
                             @"    \"pronouns\": [\"<Nhân vật A> -> <Nhân vật B>: <Xưng - Hô>\"]\n"
                             @"  }\n"
                             @"}"];
    }
    return prompt;
}

+ (NSString *)buildUserPromptForBlocks:(NSArray<SMTTextBlock *> *)blocks
                           pageContext:(SMTPageTranslationContext *)pageCtx {
    NSMutableArray<NSDictionary *> *bubblesPayload = [NSMutableArray arrayWithCapacity:blocks.count];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        NSString *bid = [NSString stringWithFormat:@"%@_b%lu", pageCtx.pageId, (unsigned long)i];
        blocks[i].bubbleId = bid;
        [bubblesPayload addObject:@{
            @"bubble_id": bid,
            @"text": blocks[i].sourceText ?: @""
        }];
    }

    NSDictionary *inputObj = @{
        @"page_id": pageCtx.pageId,
        @"page_index": @(pageCtx.pageIndex),
        @"bubbles": bubblesPayload
    };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:inputObj options:0 error:nil];
    NSString *inputJSON = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"{}";

    NSMutableString *userMsg = [NSMutableString stringWithCapacity:inputJSON.length + pageCtx.slidingWindowReference.length + 160];
    if (pageCtx.slidingWindowReference.length > 0) {
        [userMsg appendString:pageCtx.slidingWindowReference];
        [userMsg appendString:@"\n"];
    }
    [userMsg appendFormat:@"[TRANG HIỆN TẠI CẦN DỊCH — BẮT BUỘC GIỮ NGUYÊN page_id \"%@\" VÀ TỪNG bubble_id]:\n%@",
     pageCtx.pageId, inputJSON];
    return userMsg;
}

+ (BOOL)validateAndApplyStructuredResponse:(NSString *)rawResponseText
                            expectedPageId:(NSString *)expectedPageId
                                    blocks:(NSArray<SMTTextBlock *> *)blocks
                           outContextNotes:(NSDictionary * _Nullable * _Nullable)outContextNotes
                                  outError:(NSString * _Nullable * _Nullable)outError {
    NSDictionary *dict = [self extractJSONObjectDictionaryFromText:rawResponseText];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        if (outError) *outError = @"AI không trả về JSON Object hợp lệ.";
        return NO;
    }

    NSString *returnedPageId = [dict[@"page_id"] isKindOfClass:[NSString class]]
        ? [(NSString *)dict[@"page_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    if (returnedPageId.length == 0 || ![returnedPageId isEqualToString:expectedPageId]) {
        if (outError) {
            *outError = [NSString stringWithFormat:@"Lệch khóa page_id (mong đợi '%@', nhận '%@').",
                         expectedPageId, returnedPageId ?: @"nil"];
        }
        return NO;
    }

    NSArray *translations = [dict[@"translations"] isKindOfClass:[NSArray class]] ? dict[@"translations"] : nil;
    if (!translations) {
        if (outError) *outError = @"Thiếu mảng 'translations' trong JSON trả về.";
        return NO;
    }

    NSMutableDictionary<NSString *, SMTTextBlock *> *blockByBubbleId = [NSMutableDictionary dictionaryWithCapacity:blocks.count];
    for (SMTTextBlock *b in blocks) {
        if (b.bubbleId.length > 0) {
            blockByBubbleId[b.bubbleId] = b;
        }
    }

    NSUInteger matchedBubbleIds = 0;
    for (NSDictionary *item in translations) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *bid = [item[@"bubble_id"] isKindOfClass:[NSString class]]
            ? [(NSString *)item[@"bubble_id"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        id viVal = item[@"vi"];
        if (bid.length == 0 || ![viVal isKindOfClass:[NSString class]]) continue;

        SMTTextBlock *target = blockByBubbleId[bid];
        if (target) {
            target.translatedText = [(NSString *)viVal stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            matchedBubbleIds++;
        }
    }

    if (blocks.count > 0 && matchedBubbleIds == 0) {
        if (outError) *outError = @"Không khớp được bubble_id nào với khung thoại trên trang.";
        return NO;
    }

    if (outContextNotes && [dict[@"context_notes"] isKindOfClass:[NSDictionary class]]) {
        *outContextNotes = dict[@"context_notes"];
    }
    return YES;
}

#pragma mark - Text Block Translation Dispatcher (Isolated Context, Zero Silent Google Fallback Poisoning)

- (void)translateBlocks:(NSArray<SMTTextBlock *> *)blocks
            pageContext:(SMTPageTranslationContext *)pageCtx
               settings:(SMTSettingsManager *)settings
             completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    if (blocks.count == 0) {
        completion(YES, nil);
        return;
    }

    // Only use Free Google Translate when user explicitly chose Mode 2 (Free) or has not entered any AI API key
    if (settings.engineMode == SMTEngineModeFreeGoogle || ![settings hasActiveAIApiKey]) {
        [self translateBlocksWithFreeGoogle:blocks pageContext:pageCtx settings:settings completion:completion];
        return;
    }

    NSString *systemPrompt = [SMTTranslatorService buildPinnedSystemPromptWithStoryContext:pageCtx.storyContext
                                                                         wantsContextNotes:pageCtx.wantsContextNotes
                                                                                  isVision:NO];
    NSString *userPrompt = [SMTTranslatorService buildUserPromptForBlocks:blocks pageContext:pageCtx];

    NSString *prov = settings.aiProvider ?: @"teamsoclo";
    if ([prov isEqualToString:@"gemini"]) {
        [self translateBlocksWithGeminiSystemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                     expectedPageId:pageCtx.pageId
                                         retryCount:0
                                             blocks:blocks
                                           settings:settings
                                         completion:^(BOOL ok, NSDictionary *ctxNotes, NSString *err) {
            if (ok) {
                [[SMTContextStore shared] recordCompletedPage:pageCtx
                                                       blocks:blocks
                                                 contextNotes:ctxNotes
                                            allowAutoLearning:settings.autoLearnStoryContext];
                completion(YES, nil);
            } else {
                completion(NO, err ?: @"Gemini dịch thất bại.");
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
                           systemPrompt:systemPrompt
                             userPrompt:userPrompt
                         expectedPageId:pageCtx.pageId
                         allowReasoning:YES
                        allowJsonFormat:YES
                             retryCount:0
                                 blocks:blocks
                             completion:^(BOOL ok, NSInteger statusCode, NSDictionary *ctxNotes, NSString *err) {
        if (ok) {
            [[SMTContextStore shared] recordCompletedPage:pageCtx
                                                   blocks:blocks
                                             contextNotes:ctxNotes
                                        allowAutoLearning:settings.autoLearnStoryContext];
            completion(YES, nil);
            return;
        }

        if (statusCode == 401) {
            completion(NO, [NSString stringWithFormat:@"Lỗi API Key (401): %@", err ?: @"Key không hợp lệ hoặc đã hết hạn."]);
            return;
        }

        // Auto-discover available model on key if selected model channel returned 404/400
        BOOL isModelChannelErr = (statusCode == 404 || statusCode == 400 ||
                                  (err && ([err rangeOfString:@"channel" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                           [err rangeOfString:@"model" options:NSCaseInsensitiveSearch].location != NSNotFound)));
        if (isModelChannelErr) {
            [self fetchAvailableModelsFromOpenAIBase:baseURL apiKey:apiKey completion:^(NSArray<NSString *> *models, NSString *mErr) {
                NSString *fallbackModel = [SMTTranslatorService pickPreferredModelFromList:models excluding:model];
                if (fallbackModel.length > 0) {
                    [[SMTSettingsManager shared] updateActiveModelThreadSafe:fallbackModel forProvider:prov];
                    [self translateBlocksWithOpenAIBase:baseURL
                                                 apiKey:apiKey
                                                  model:fallbackModel
                                           systemPrompt:systemPrompt
                                             userPrompt:userPrompt
                                         expectedPageId:pageCtx.pageId
                                         allowReasoning:YES
                                        allowJsonFormat:YES
                                             retryCount:0
                                                 blocks:blocks
                                             completion:^(BOOL ok2, NSInteger sc2, NSDictionary *ctxNotes2, NSString *err2) {
                        if (ok2) {
                            [[SMTContextStore shared] recordCompletedPage:pageCtx
                                                                   blocks:blocks
                                                             contextNotes:ctxNotes2
                                                        allowAutoLearning:settings.autoLearnStoryContext];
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

        completion(NO, err ?: @"Dịch AI thất bại.");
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

#pragma mark - TeamSocLo Grok, xAI Grok & OpenAI-Compatible Client (Stateless Isolated Call + Strict JSON Verification)

- (void)translateBlocksWithOpenAIBase:(NSString *)normalizedBase
                               apiKey:(NSString *)apiKey
                                model:(NSString *)modelName
                         systemPrompt:(NSString *)systemPrompt
                           userPrompt:(NSString *)userPrompt
                       expectedPageId:(NSString *)expectedPageId
                       allowReasoning:(BOOL)allowReasoning
                      allowJsonFormat:(BOOL)allowJsonFormat
                           retryCount:(NSInteger)retryCount
                               blocks:(NSArray<SMTTextBlock *> *)blocks
                           completion:(void (^)(BOOL success, NSInteger httpStatus, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion {
    if (apiKey.length == 0 || normalizedBase.length == 0) {
        completion(NO, 0, nil, @"Thiếu API Key hoặc Base URL.");
        return;
    }

    NSString *endpoint = [normalizedBase stringByAppendingString:@"/chat/completions"];
    NSString *chosenModel = modelName.length > 0 ? modelName : @"grok-4.7";

    // Brand-new immutable messages array per page call — zero shared mutable chat history!
    NSMutableDictionary *body = [@{
        @"model": chosenModel,
        @"temperature": @(0.15),
        @"messages": @[
            @{@"role": @"system", @"content": systemPrompt},
            @{@"role": @"user", @"content": userPrompt}
        ]
    } mutableCopy];

    if (allowJsonFormat) {
        body[@"response_format"] = @{@"type": @"json_object"};
    }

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

        if ((code == 429 || code == 500 || code == 502 || code == 503 || code == 504 || (err && code == 0)) && retryCount < 2) {
            double delaySec = (retryCount == 0) ? 1.6 : 3.2;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [self translateBlocksWithOpenAIBase:normalizedBase
                                             apiKey:apiKey
                                              model:chosenModel
                                       systemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                     expectedPageId:expectedPageId
                                     allowReasoning:allowReasoning
                                    allowJsonFormat:allowJsonFormat
                                         retryCount:retryCount + 1
                                             blocks:blocks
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

        // Compatibility fallbacks if a custom proxy channel rejects reasoning_effort or response_format
        if (code == 400 && apiErr) {
            if (wantsLowReasoning &&
                ([apiErr rangeOfString:@"reasoning" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [apiErr rangeOfString:@"Unsupported" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                [self translateBlocksWithOpenAIBase:normalizedBase
                                             apiKey:apiKey
                                              model:chosenModel
                                       systemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                     expectedPageId:expectedPageId
                                     allowReasoning:NO
                                    allowJsonFormat:allowJsonFormat
                                         retryCount:retryCount
                                             blocks:blocks
                                         completion:completion];
                return;
            }
            if (allowJsonFormat &&
                ([apiErr rangeOfString:@"response_format" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [apiErr rangeOfString:@"json_object" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                [self translateBlocksWithOpenAIBase:normalizedBase
                                             apiKey:apiKey
                                              model:chosenModel
                                       systemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                     expectedPageId:expectedPageId
                                     allowReasoning:allowReasoning
                                    allowJsonFormat:NO
                                         retryCount:retryCount
                                             blocks:blocks
                                         completion:completion];
                return;
            }
        }

        NSString *content = [SMTTranslatorService extractOpenAITextFromResponse:json];
        NSDictionary *ctxNotes = nil;
        NSString *validationErr = nil;
        BOOL valid = [SMTTranslatorService validateAndApplyStructuredResponse:content
                                                               expectedPageId:expectedPageId
                                                                       blocks:blocks
                                                              outContextNotes:&ctxNotes
                                                                     outError:&validationErr];
        if (!valid) {
            // Retry once if model produced malformed JSON or mismatched page_id/bubble_id
            if (code == 200 && retryCount < 1) {
                [self translateBlocksWithOpenAIBase:normalizedBase
                                             apiKey:apiKey
                                              model:chosenModel
                                       systemPrompt:systemPrompt
                                         userPrompt:userPrompt
                                     expectedPageId:expectedPageId
                                     allowReasoning:allowReasoning
                                    allowJsonFormat:allowJsonFormat
                                         retryCount:retryCount + 1
                                             blocks:blocks
                                         completion:completion];
                return;
            }
            completion(NO, code, nil, apiErr ?: validationErr ?: [NSString stringWithFormat:@"Phản hồi AI không hợp lệ (HTTP %ld).", (long)code]);
            return;
        }

        completion(YES, code, ctxNotes, nil);
    }] resume];
}

#pragma mark - Gemini Text Translation (Pinned systemInstruction + 429 Backoff + Strict JSON Verification)

- (void)translateBlocksWithGeminiSystemPrompt:(NSString *)systemPrompt
                                   userPrompt:(NSString *)userPrompt
                               expectedPageId:(NSString *)expectedPageId
                                   retryCount:(NSInteger)retryCount
                                       blocks:(NSArray<SMTTextBlock *> *)blocks
                                     settings:(SMTSettingsManager *)settings
                                   completion:(void (^)(BOOL success, NSDictionary * _Nullable contextNotes, NSString * _Nullable error))completion {
    NSString *model = settings.geminiModel.length > 0 ? settings.geminiModel : @"gemini-2.5-flash";
    NSString *encodedKey = [[settings activeApiKey] stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];

    NSDictionary *body = @{
        @"systemInstruction": @{
            @"parts": @[@{@"text": systemPrompt}]
        },
        @"contents": @[
            @{@"role": @"user", @"parts": @[@{@"text": userPrompt}]}
        ],
        @"safetySettings": [SMTTranslatorService comicSafetySettings],
        @"generationConfig": @{
            @"temperature": @(0.15),
            @"responseMimeType": @"application/json"
        }
    };

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kSMTSafariUserAgent forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;

        if ((code == 429 || code == 500 || code == 502 || code == 503 || code == 504 || (err && code == 0)) && retryCount < 2) {
            double delaySec = (retryCount == 0) ? 1.6 : 3.2;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [self translateBlocksWithGeminiSystemPrompt:systemPrompt
                                                 userPrompt:userPrompt
                                             expectedPageId:expectedPageId
                                                 retryCount:retryCount + 1
                                                     blocks:blocks
                                                   settings:settings
                                                 completion:completion];
            });
            return;
        }

        if (err || !data) {
            completion(NO, nil, err.localizedDescription ?: @"Lỗi kết nối Gemini API.");
            return;
        }

        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *textOut = [SMTTranslatorService extractGeminiTextFromResponse:json];
        NSDictionary *ctxNotes = nil;
        NSString *validationErr = nil;
        BOOL valid = [SMTTranslatorService validateAndApplyStructuredResponse:textOut
                                                               expectedPageId:expectedPageId
                                                                       blocks:blocks
                                                              outContextNotes:&ctxNotes
                                                                     outError:&validationErr];
        if (!valid) {
            if (code == 200 && retryCount < 1) {
                [self translateBlocksWithGeminiSystemPrompt:systemPrompt
                                                 userPrompt:userPrompt
                                             expectedPageId:expectedPageId
                                                 retryCount:retryCount + 1
                                                     blocks:blocks
                                                   settings:settings
                                                 completion:completion];
                return;
            }
            NSString *apiErr = [SMTTranslatorService extractAPIErrorMessage:json];
            completion(NO, nil, apiErr ?: validationErr ?: @"Phản hồi JSON từ Gemini không hợp lệ.");
            return;
        }

        completion(YES, ctxNotes, nil);
    }] resume];
}

#pragma mark - Anchor-Locked Free Google Translate (Zero Line-Shift Bug!)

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

    // Parse explicit [#idx] anchors so merged or extra newlines NEVER shift text to the wrong speech bubble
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

- (void)translateBlocksWithFreeGoogle:(NSArray<SMTTextBlock *> *)blocks
                          pageContext:(SMTPageTranslationContext *)pageCtx
                             settings:(SMTSettingsManager *)settings
                           completion:(void (^)(BOOL success, NSString * _Nullable error))completion {
    NSString *sl = @"auto";
    if ([settings.sourceLanguage isEqualToString:@"ko"]) sl = @"ko";
    else if ([settings.sourceLanguage isEqualToString:@"ja"]) sl = @"ja";
    else if ([settings.sourceLanguage isEqualToString:@"zh"]) sl = @"zh-CN";
    else if ([settings.sourceLanguage isEqualToString:@"en"]) sl = @"en";

    NSMutableArray<SMTTextBlock *> *nonEmptyBlocks = [NSMutableArray array];
    NSMutableArray<NSString *> *anchoredLines = [NSMutableArray array];
    for (NSUInteger i = 0; i < blocks.count; i++) {
        SMTTextBlock *blk = blocks[i];
        blk.bubbleId = [NSString stringWithFormat:@"%@_b%lu", pageCtx.pageId, (unsigned long)i];
        NSString *s = [[blk.sourceText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
        s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length > 0) {
            NSUInteger localIdx = nonEmptyBlocks.count;
            [nonEmptyBlocks addObject:blk];
            [anchoredLines addObject:[NSString stringWithFormat:@"[#%lu] %@", (unsigned long)localIdx, s]];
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
        completion(NO, @"Tất cả máy chủ Google Translate đang bận (429). Hãy bật Grok / Gemini API trong Cài đặt!");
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

#pragma mark - Full Multimodal AI Vision Mode (Sequential Tile Continuity + Pinned Story Context + page_id Validation)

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

    NSString *systemPrompt = [SMTTranslatorService buildPinnedSystemPromptWithStoryContext:pageCtx.storyContext
                                                                         wantsContextNotes:pageCtx.wantsContextNotes
                                                                                  isVision:YES];

    NSMutableArray<SMTTextBlock *> *accumulatedBlocks = [NSMutableArray array];
    NSMutableDictionary *mergedContextNotes = [NSMutableDictionary dictionary];

    // Process tiles SEQUENTIALLY top-to-bottom so tile N+1 inherits exact pronouns/dialogue from tile N!
    [self processVisionTileAtIndex:0
                         tileRects:tileRects
                         fullImage:image
                      systemPrompt:systemPrompt
                       pageContext:pageCtx
                          settings:settings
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
}

- (void)processVisionTileAtIndex:(NSUInteger)tileIdx
                       tileRects:(NSArray<NSValue *> *)tileRects
                       fullImage:(UIImage *)fullImage
                    systemPrompt:(NSString *)systemPrompt
                     pageContext:(SMTPageTranslationContext *)pageCtx
                        settings:(SMTSettingsManager *)settings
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
        [self processVisionTileAtIndex:tileIdx + 1
                             tileRects:tileRects
                             fullImage:fullImage
                          systemPrompt:systemPrompt
                           pageContext:pageCtx
                              settings:settings
                     accumulatedBlocks:accumulatedBlocks
                    mergedContextNotes:mergedContextNotes
                            completion:completion];
        return;
    }
    NSData *jpg = [SMTTranslatorService resizedJPEGDataForImage:subCG maxEdge:1280.0 quality:0.80];
    CGImageRelease(subCG);
    if (!jpg) {
        [self processVisionTileAtIndex:tileIdx + 1
                             tileRects:tileRects
                             fullImage:fullImage
                          systemPrompt:systemPrompt
                           pageContext:pageCtx
                              settings:settings
                     accumulatedBlocks:accumulatedBlocks
                    mergedContextNotes:mergedContextNotes
                            completion:completion];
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
        [userPrompt appendString:@"[PHẦN TRÊN CỦA CÙNG TRANG WEBTOON NÀY (CHỈ ĐỌC ĐỂ NỐI MẠCH XƯNG HÔ — KHÔNG LẶP LẠI)]:\n"];
        NSUInteger startIdx = accumulatedBlocks.count > 6 ? (accumulatedBlocks.count - 6) : 0;
        for (NSUInteger k = startIdx; k < accumulatedBlocks.count; k++) {
            SMTTextBlock *prev = accumulatedBlocks[k];
            [userPrompt appendFormat:@"  • \"%@\" => \"%@\"\n",
             prev.sourceText.length > 0 ? prev.sourceText : @"(trên)", prev.translatedText ?: @""];
        }
        [userPrompt appendString:@"\n"];
    }
    [userPrompt appendFormat:@"Hãy định vị khung chữ và dịch ảnh hiện tại. BẮT BUỘC đặt `\"page_id\": \"%@\"` và `bubble_id` có tiền tố `\"%@_b\"`.",
     tilePageId, tilePageId];

    NSString *b64 = [jpg base64EncodedStringWithOptions:0];
    NSString *prov = settings.aiProvider ?: @"teamsoclo";
    BOOL useOpenAIVision = ![prov isEqualToString:@"gemini"];
    NSMutableURLRequest *req = nil;

    if (useOpenAIVision) {
        NSString *normBase = [SMTTranslatorService normalizeOpenAIBaseURL:[settings activeOpenAIBaseURL]];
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
        [req setValue:[NSString stringWithFormat:@"Bearer %@", [settings activeApiKey]] forHTTPHeaderField:@"Authorization"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    } else {
        NSString *model = settings.geminiModel.length > 0 ? settings.geminiModel : @"gemini-2.5-flash";
        NSString *encodedKey = [[settings activeApiKey] stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@", model, encodedKey];
        NSDictionary *body = @{
            @"systemInstruction": @{
                @"parts": @[@{@"text": systemPrompt}]
            },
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
                if (!mergedContextNotes[k]) {
                    mergedContextNotes[k] = cn[k];
                }
            }
        }

        [self processVisionTileAtIndex:tileIdx + 1
                             tileRects:tileRects
                             fullImage:fullImage
                          systemPrompt:systemPrompt
                           pageContext:pageCtx
                              settings:settings
                     accumulatedBlocks:accumulatedBlocks
                    mergedContextNotes:mergedContextNotes
                            completion:completion];
    }] resume];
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

    NSString *sysPrompt = [SMTTranslatorService buildPinnedSystemPromptWithStoryContext:probeStory wantsContextNotes:NO isVision:NO];
    NSString *usrPrompt = [SMTTranslatorService buildUserPromptForBlocks:@[probe] pageContext:probePage];
    NSString *prov = settings.aiProvider ?: @"teamsoclo";

    if ([prov isEqualToString:@"gemini"]) {
        [self translateBlocksWithGeminiSystemPrompt:sysPrompt
                                         userPrompt:usrPrompt
                                     expectedPageId:probePage.pageId
                                         retryCount:0
                                             blocks:@[probe]
                                           settings:settings
                                         completion:^(BOOL ok, NSDictionary *ctxNotes, NSString *err) {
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
                           systemPrompt:sysPrompt
                             userPrompt:usrPrompt
                         expectedPageId:probePage.pageId
                         allowReasoning:YES
                        allowJsonFormat:YES
                             retryCount:0
                                 blocks:@[probe]
                             completion:^(BOOL ok, NSInteger code, NSDictionary *ctxNotes, NSString *err) {
        if (ok && probe.translatedText.length > 0) {
            completion(YES, [NSString stringWithFormat:@"Kết nối thành công! (%@ → \"%@\")", model, probe.translatedText]);
            return;
        }

        if (code == 401 && [prov isEqualToString:@"teamsoclo"] && ![key hasPrefix:@"sk-"]) {
            completion(NO, @"Key bị từ chối (401). Lưu ý: Key TeamSocLo phải bắt đầu bằng 'sk-...' — nếu bạn đang cầm mã CDK vừa mua thì hãy đổi CDK sang key sk-... tại https://redeem.teamsoclo.site/ trước nhé!");
            return;
        }

        if (code != 401) {
            [self fetchAvailableModelsFromOpenAIBase:baseURL apiKey:key completion:^(NSArray<NSString *> *models, NSString *mErr) {
                NSString *alt = [SMTTranslatorService pickPreferredModelFromList:models excluding:model];
                if (alt.length > 0) {
                    [self translateBlocksWithOpenAIBase:baseURL
                                                 apiKey:key
                                                  model:alt
                                           systemPrompt:sysPrompt
                                             userPrompt:usrPrompt
                                         expectedPageId:probePage.pageId
                                         allowReasoning:YES
                                        allowJsonFormat:YES
                                             retryCount:0
                                                 blocks:@[probe]
                                             completion:^(BOOL ok2, NSInteger code2, NSDictionary *ctxNotes2, NSString *err2) {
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
