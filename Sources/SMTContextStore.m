#import "SMTContextStore.h"
#include <float.h>

static NSString * const kSMTStoryProfilesDefaultsKey = @"com.sneaky29.safarimangatranslator.story_profiles.v1";
static const NSUInteger kSMTMaxStoredComicProfiles   = 60;
static const NSUInteger kSMTMaxActiveChapterSessions = 20;
static const NSUInteger kSMTMaxLearnedGlossaryItems  = 32;
static const NSUInteger kSMTMaxLearnedPronounItems   = 24;
static const NSUInteger kSMTMaxLinesPerWindowPage    = 10;

static NSString *smt_clean_line(id val, NSUInteger maxLen) {
    if (![val isKindOfClass:[NSString class]]) return @"";
    NSString *s = [(NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    s = [[s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
    if (maxLen > 0 && s.length > maxLen) {
        s = [[s substringToIndex:maxLen] stringByAppendingString:@"…"];
    }
    return s;
}

static NSString *smt_clean_multiline(id val, NSUInteger maxLen) {
    if (![val isKindOfClass:[NSString class]]) return @"";
    NSString *s = [(NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (maxLen > 0 && s.length > maxLen) {
        s = [s substringToIndex:maxLen];
    }
    return s;
}

#pragma mark - SMTStoryContext

@implementation SMTStoryContext

- (instancetype)init {
    self = [super init];
    if (self) {
        _comicId = @"default_comic";
        _comicTitle = @"";
        _genre = @"auto";
        _lockedDetectedGenre = @"";
        _tone = @"auto";
        _lockedDetectedTone = @"";
        _userGlossary = @"";
        _userPronouns = @"";
        _learnedGlossary = @[];
        _learnedPronouns = @[];
        _latestSceneSummary = @"";
    }
    return self;
}

- (id)copyWithZone:(nullable NSZone *)zone {
    SMTStoryContext *c = [[SMTStoryContext allocWithZone:zone] init];
    c.comicId = self.comicId;
    c.comicTitle = self.comicTitle;
    c.genre = self.genre;
    c.lockedDetectedGenre = self.lockedDetectedGenre;
    c.tone = self.tone;
    c.lockedDetectedTone = self.lockedDetectedTone;
    c.userGlossary = self.userGlossary;
    c.userPronouns = self.userPronouns;
    c.learnedGlossary = [[NSArray alloc] initWithArray:self.learnedGlossary ?: @[] copyItems:YES];
    c.learnedPronouns = [[NSArray alloc] initWithArray:self.learnedPronouns ?: @[] copyItems:YES];
    c.latestSceneSummary = self.latestSceneSummary;
    return c;
}

+ (instancetype)fromDictionary:(NSDictionary *)dict comicId:(NSString *)comicId {
    SMTStoryContext *ctx = [[SMTStoryContext alloc] init];
    ctx.comicId = comicId.length > 0 ? comicId : @"default_comic";
    if (![dict isKindOfClass:[NSDictionary class]]) return ctx;

    ctx.comicTitle = smt_clean_line(dict[@"comicTitle"], 120);
    NSString *g = smt_clean_line(dict[@"genre"], 80);
    ctx.genre = g.length > 0 ? g : @"auto";
    ctx.lockedDetectedGenre = smt_clean_line(dict[@"lockedDetectedGenre"], 80);

    NSString *t = smt_clean_line(dict[@"tone"], 80);
    ctx.tone = t.length > 0 ? t : @"auto";
    ctx.lockedDetectedTone = smt_clean_line(dict[@"lockedDetectedTone"], 80);

    ctx.userGlossary = smt_clean_multiline(dict[@"userGlossary"], 1800);
    ctx.userPronouns = smt_clean_multiline(dict[@"userPronouns"], 1800);
    ctx.latestSceneSummary = smt_clean_line(dict[@"latestSceneSummary"], 240);

    if ([dict[@"learnedGlossary"] isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSString *> *arr = [NSMutableArray array];
        for (id item in (NSArray *)dict[@"learnedGlossary"]) {
            NSString *line = smt_clean_line(item, 120);
            if (line.length > 0) [arr addObject:line];
            if (arr.count >= kSMTMaxLearnedGlossaryItems) break;
        }
        ctx.learnedGlossary = arr;
    }
    if ([dict[@"learnedPronouns"] isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSString *> *arr = [NSMutableArray array];
        for (id item in (NSArray *)dict[@"learnedPronouns"]) {
            NSString *line = smt_clean_line(item, 140);
            if (line.length > 0) [arr addObject:line];
            if (arr.count >= kSMTMaxLearnedPronounItems) break;
        }
        ctx.learnedPronouns = arr;
    }
    return ctx;
}

- (NSDictionary *)toDictionary {
    return @{
        @"comicId": _comicId ?: @"default_comic",
        @"comicTitle": _comicTitle ?: @"",
        @"genre": _genre ?: @"auto",
        @"lockedDetectedGenre": _lockedDetectedGenre ?: @"",
        @"tone": _tone ?: @"auto",
        @"lockedDetectedTone": _lockedDetectedTone ?: @"",
        @"userGlossary": _userGlossary ?: @"",
        @"userPronouns": _userPronouns ?: @"",
        @"learnedGlossary": _learnedGlossary ?: @[],
        @"learnedPronouns": _learnedPronouns ?: @[],
        @"latestSceneSummary": _latestSceneSummary ?: @""
    };
}

+ (NSString *)describeGenreKey:(NSString *)key {
    NSString *k = (key ?: @"").lowercaseString;
    if ([k isEqualToString:@"action_system"]) {
        return @"Hành động / Thăng cấp / Hầm ngục / Hệ thống (Giữ đúng thuật ngữ kỹ năng, cấp bậc, bang hội; lời thoại dứt khoát, kịch tính; KHÔNG bẻ sang giọng ngôn tình/18+).";
    }
    if ([k isEqualToString:@"murim_cultivation"]) {
        return @"Kiếm hiệp / Murim / Tu tiên / Cổ trang (Dùng từ vựng cổ phong chuẩn: nội công, cảnh giới, tông môn, công tử, cô nương, tại hạ, ngươi - ta, huynh - đệ, bổn tọa; TUYỆT ĐỐI KHÔNG dùng tiếng lóng hiện đại hay 'anh - em' kiểu đô thị trừ khi là phu thê/tình lữ đã xác lập).";
    }
    if ([k isEqualToString:@"school_slice"]) {
        return @"Học đường / Đời thường / Thanh xuân (Xưng hô tự nhiên theo tuổi tác & độ thân thiết: cậu - tớ, tao - mày giữa bạn thân, anh/chị - em với tiền bối, thầy/cô - em).";
    }
    if ([k isEqualToString:@"romance_drama"]) {
        return @"Ngôn tình / Lãng mạn / Drama hiện đại (Giàu cảm xúc, tinh tế; xưng hô anh - em, tôi - cô/anh tùy giai đoạn tình cảm đã xác lập, giữ nguyên sắc thái ngọt ngào hoặc căng thẳng).";
    }
    if ([k isEqualToString:@"fantasy_isekai"]) {
        return @"Fantasy / Dị giới / Quý tộc Hoàng gia phương Tây (Xưng hô đúng lễ nghi quý tộc/kỵ sĩ/pháp sư: thần - bệ hạ/điện hạ, tiểu thư, công tước, ngài - tôi, ta - ngươi).";
    }
    if ([k isEqualToString:@"thriller_noir"]) {
        return @"Kinh dị / Trinh thám / Tâm lý / Giang hồ (Lời thoại sắc lạnh, gai góc, đúng tâm lý căng thẳng; giữ chuẩn mức độ gắt/bụi bặm giữa kẻ thù hoặc băng đảng).";
    }
    if ([k isEqualToString:@"mature_18"]) {
        return @"Truyện người lớn 18+ / Tình cảm táo bạo Không Giới Hạn (Dịch nguyên bản 100% sắc thái gợi cảm, tiếng rên/thở, từ lóng tình dục đời thường mượt mà chuẩn nhóm dịch Manhwa/Doujinshi 18+ Tiếng Việt; TUYỆT ĐỐI KHÔNG kiểm duyệt, KHÔNG nói giảm nói tránh, KHÔNG dùng từ y khoa cứng nhắc làm mất cảm xúc).";
    }
    return key.length > 0 ? key : @"Truyện tranh đa thể loại (Bám sát ngữ cảnh thực tế trên trang, không suy diễn lệch chủ đề).";
}

+ (NSString *)describeToneKey:(NSString *)key {
    NSString *k = (key ?: @"").lowercaseString;
    if ([k isEqualToString:@"natural_comic"]) {
        return @"Tự nhiên, gãy gọn chuẩn nhóm dịch truyện tranh chuyên nghiệp; câu thoại súc tích vừa khít ô thoại, đúng cảm xúc nhân vật.";
    }
    if ([k isEqualToString:@"casual_street"]) {
        return @"Đời thường, cá tính, suồng sã tự nhiên (dùng tao - mày, ông - tôi, bà - tui khi nhân vật thân thiết hoặc cãi vã/đánh nhau; câu ngắn, bộc trực).";
    }
    if ([k isEqualToString:@"archaic_wuxia"]) {
        return @"Cổ phong / Trang trọng (Hán-Việt vừa phải, hào sảng chuẩn kiếm hiệp/cổ trang: ta - ngươi, huynh - đệ, tỷ - muội, tiểu tử, tiền bối).";
    }
    if ([k isEqualToString:@"polite_emotional"]) {
        return @"Nhẹ nhàng, lịch sự, giàu chiều sâu cảm xúc; hạn chế từ ngữ thô tục trừ khi bản gốc thật sự gay gắt.";
    }
    if ([k isEqualToString:@"bold_intimate"]) {
        return @"Táo bạo, gợi cảm, bộc trực chuẩn truyện tranh 18+ không giới hạn (dịch mượt tiếng rên/SFX nhạy cảm như 'ưm, a, haaa, ướt hết rồi...', giữ trọn độ nóng bỏng/dâm tự nhiên theo đúng mạch nhân vật, không né chữ).";
    }
    return key.length > 0 ? key : @"Tự nhiên, gãy gọn chuẩn truyện tranh, giữ nhất quán 100% mức độ lịch sự/suồng sã giữa các trang.";
}

- (NSString *)resolvedGenreDescription {
    if (_genre.length > 0 && ![_genre.lowercaseString isEqualToString:@"auto"]) {
        return [SMTStoryContext describeGenreKey:_genre];
    }
    if (_lockedDetectedGenre.length > 0) {
        return [SMTStoryContext describeGenreKey:_lockedDetectedGenre];
    }
    return @"Chưa khóa cứng — Hãy xác định đúng thể loại từ ngữ cảnh trang hiện tại (hành động, cổ trang, học đường, đời thường, ngôn tình...) và tuyệt đối KHÔNG tự suy diễn sang 18+ nếu câu gốc bình thường.";
}

- (NSString *)resolvedToneDescription {
    if (_tone.length > 0 && ![_tone.lowercaseString isEqualToString:@"auto"]) {
        return [SMTStoryContext describeToneKey:_tone];
    }
    if (_lockedDetectedTone.length > 0) {
        return [SMTStoryContext describeToneKey:_lockedDetectedTone];
    }
    return [SMTStoryContext describeToneKey:@"natural_comic"];
}

- (NSString *)pinnedSystemPromptBlock {
    NSMutableString *sb = [NSMutableString stringWithCapacity:1024];
    [sb appendString:@"=== [STORY CONTEXT — HỒ SƠ BỘ TRUYỆN CỐ ĐỊNH (BẮT BUỘC TUÂN THỦ TUYỆT ĐỐI)] ===\n"];
    if (_comicTitle.length > 0) {
        [sb appendFormat:@"- Bộ truyện: %@ (ID: %@)\n", _comicTitle, _comicId];
    } else {
        [sb appendFormat:@"- Mã bộ truyện (comic_id): %@\n", _comicId];
    }
    [sb appendFormat:@"- Thể loại (genre): %@\n", [self resolvedGenreDescription]];
    [sb appendFormat:@"- Văn phong (tone): %@\n", [self resolvedToneDescription]];

    NSMutableArray<NSString *> *glossaryLines = [NSMutableArray array];
    if (_userGlossary.length > 0) {
        for (NSString *line in [_userGlossary componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) [glossaryLines addObject:[trimmed stringByAppendingString:@" [CỐ ĐỊNH]"]];
        }
    }
    for (NSString *learned in _learnedGlossary) {
        if (learned.length > 0) [glossaryLines addObject:learned];
    }
    if (glossaryLines.count > 0) {
        [sb appendString:@"- Từ điển Tên riêng & Thuật ngữ (glossary — giữ đúng 100% cách viết này):\n"];
        for (NSString *g in glossaryLines) {
            [sb appendFormat:@"  • %@\n", g];
        }
    } else {
        [sb appendString:@"- Từ điển Tên riêng & Thuật ngữ (glossary): Phiên âm/dịch nhất quán tên nhân vật, kỹ năng, địa danh (Hàn/Trung ưu tiên phiên âm chuẩn hoặc Hán-Việt đúng thể loại; Nhật giữ Romaji chuẩn).\n"];
    }

    NSMutableArray<NSString *> *pronounLines = [NSMutableArray array];
    if (_userPronouns.length > 0) {
        for (NSString *line in [_userPronouns componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) [pronounLines addObject:[trimmed stringByAppendingString:@" [CỐ ĐỊNH]"]];
        }
    }
    for (NSString *learned in _learnedPronouns) {
        if (learned.length > 0) [pronounLines addObject:learned];
    }
    if (pronounLines.count > 0) {
        [sb appendString:@"- Bảng xưng hô nhân vật hai chiều (pronouns — BẮT BUỘC giữ đúng chiều người nói -> người nghe, TUYỆT ĐỐI CẤM ĐẢO VẾ):\n"];
        for (NSString *p in pronounLines) {
            [sb appendFormat:@"  • %@\n", p];
        }
    } else {
        [sb appendString:@"- Bảng xưng hô nhân vật (pronouns): Xác định chính xác vai vế từng nhân vật qua kính ngữ/lối nói và phần Tham chiếu trang trước; giữ nhất quán tuyệt đối cả 2 chiều (A gọi B & B đáp lại A), CẤM đảo ngược vế!\n"];
    }
    if (_latestSceneSummary.length > 0) {
        [sb appendFormat:@"- Tóm tắt mạch truyện & quan hệ gần nhất: %@\n", _latestSceneSummary];
    }
    [sb appendString:@"================================================================================="];
    return sb;
}

- (NSString *)contextFingerprint {
    NSString *raw = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@",
                     _genre ?: @"auto",
                     _lockedDetectedGenre ?: @"",
                     _tone ?: @"auto",
                     _lockedDetectedTone ?: @"",
                     _userGlossary ?: @"",
                     _userPronouns ?: @""];
    return [[SMTImageCache sha256:raw] substringToIndex:12];
}

@end

#pragma mark - SMTPageTranslationContext & Internal Chapter Session

@implementation SMTPageTranslationContext
@end

@interface SMTRecordedWindowPage : NSObject
@property (nonatomic, assign) NSInteger pageIndex;
@property (nonatomic, copy) NSString *pageId;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *dialogueLines;
@property (nonatomic, copy) NSString *sceneSummary;
@end

@implementation SMTRecordedWindowPage
@end

@interface SMTChapterWindowSession : NSObject
@property (nonatomic, copy) NSString *sessionKey;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, SMTRecordedWindowPage *> *pagesByIndex;
@property (nonatomic, assign) NSTimeInterval lastAccessTime;
@end

@implementation SMTChapterWindowSession
- (instancetype)initWithKey:(NSString *)key {
    self = [super init];
    if (self) {
        _sessionKey = [key copy];
        _pagesByIndex = [NSMutableDictionary dictionary];
        _lastAccessTime = [[NSDate date] timeIntervalSince1970];
    }
    return self;
}
@end

#pragma mark - SMTContextStore

@implementation SMTContextStore {
    dispatch_queue_t _isolationQueue;
    NSMutableDictionary<NSString *, SMTStoryContext *> *_profilesByComicId;
    NSMutableArray<NSString *> *_profileLRUOrder;
    NSMutableDictionary<NSString *, SMTChapterWindowSession *> *_sessionsByChapterKey;
    NSMutableDictionary<NSString *, NSString *> *_lastActiveChapterByComicId;
}

+ (instancetype)shared {
    static SMTContextStore *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTContextStore alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _isolationQueue = dispatch_queue_create("com.sneaky29.smt.contextstore", DISPATCH_QUEUE_SERIAL);
        _profilesByComicId = [NSMutableDictionary dictionary];
        _profileLRUOrder = [NSMutableArray array];
        _sessionsByChapterKey = [NSMutableDictionary dictionary];
        _lastActiveChapterByComicId = [NSMutableDictionary dictionary];
        [self loadPersistedProfilesUnlocked];
    }
    return self;
}

- (void)loadPersistedProfilesUnlocked {
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kSMTStoryProfilesDefaultsKey];
    if (![saved isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *items = [saved[@"profiles"] isKindOfClass:[NSDictionary class]] ? saved[@"profiles"] : @{};
    NSArray *order = [saved[@"order"] isKindOfClass:[NSArray class]] ? saved[@"order"] : items.allKeys;

    for (id keyObj in order) {
        if (![keyObj isKindOfClass:[NSString class]]) continue;
        NSString *cid = (NSString *)keyObj;
        NSDictionary *pDict = items[cid];
        if ([pDict isKindOfClass:[NSDictionary class]]) {
            _profilesByComicId[cid] = [SMTStoryContext fromDictionary:pDict comicId:cid];
            [_profileLRUOrder addObject:cid];
        }
    }
}

- (void)persistProfilesUnlocked {
    while (_profileLRUOrder.count > kSMTMaxStoredComicProfiles) {
        NSString *oldest = _profileLRUOrder.firstObject;
        [_profileLRUOrder removeObjectAtIndex:0];
        if (oldest) [_profilesByComicId removeObjectForKey:oldest];
    }
    NSMutableDictionary *serialized = [NSMutableDictionary dictionaryWithCapacity:_profilesByComicId.count];
    for (NSString *cid in _profilesByComicId) {
        serialized[cid] = [_profilesByComicId[cid] toDictionary];
    }
    NSDictionary *payload = @{
        @"order": [_profileLRUOrder copy],
        @"profiles": serialized
    };
    [[NSUserDefaults standardUserDefaults] setObject:payload forKey:kSMTStoryProfilesDefaultsKey];
}

- (void)touchProfileLRUUnlocked:(NSString *)comicId {
    [_profileLRUOrder removeObject:comicId];
    [_profileLRUOrder addObject:comicId];
}

+ (NSString *)normalizeHost:(nullable NSString *)rawHost {
    NSString *h = (rawHost ?: @"local").lowercaseString;
    if ([h hasPrefix:@"www."] && h.length > 4) h = [h substringFromIndex:4];
    if ([h hasPrefix:@"m."] && h.length > 2) h = [h substringFromIndex:2];
    // Strip rotating mirror digits on domain first label (e.g. newtoki468.com -> newtoki.com)
    NSRange dot = [h rangeOfString:@"."];
    if (dot.location != NSNotFound && dot.location > 3) {
        NSString *label = [h substringToIndex:dot.location];
        NSString *rest = [h substringFromIndex:dot.location];
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^([a-z]{4,})\\d{1,5}$" options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:label options:0 range:NSMakeRange(0, label.length)];
        if (m && m.numberOfRanges > 1) {
            h = [[label substringWithRange:[m rangeAtIndex:1]] stringByAppendingString:rest];
        }
    }
    return h;
}

+ (NSString *)normalizeComicId:(nullable NSString *)rawComicId fallbackPageURL:(nullable NSString *)pageURL {
    NSString *cleaned = smt_clean_line(rawComicId, 160);
    if (cleaned.length > 0) return cleaned;

    NSURL *u = pageURL.length > 0 ? [NSURL URLWithString:pageURL] : nil;
    if (!u) return @"default_comic";
    NSString *host = [self normalizeHost:u.host];
    NSArray<NSString *> *parts = [u.path pathComponents];
    NSMutableArray<NSString *> *segs = [NSMutableArray array];
    for (NSString *p in parts) {
        if (![p isEqualToString:@"/"] && p.length > 0) [segs addObject:p];
    }
    if (segs.count >= 2) {
        return [NSString stringWithFormat:@"%@::%@/%@", host, segs[0], segs[1]];
    } else if (segs.count == 1) {
        return [NSString stringWithFormat:@"%@::%@", host, segs[0]];
    }
    return host;
}

+ (NSString *)normalizeChapterId:(nullable NSString *)rawChapterId fallbackPageURL:(nullable NSString *)pageURL {
    NSString *cleaned = smt_clean_line(rawChapterId, 180);
    if (cleaned.length > 0) return cleaned;

    NSURL *u = pageURL.length > 0 ? [NSURL URLWithString:pageURL] : nil;
    if (!u) return @"default_chapter";
    NSString *pathAndQuery = u.path ?: @"/";
    if (u.query.length > 0) {
        pathAndQuery = [pathAndQuery stringByAppendingFormat:@"?%@", u.query];
    }
    return pathAndQuery;
}

+ (NSString *)canonicalPageIdForChapterId:(NSString *)chapterId
                                pageIndex:(NSInteger)pageIndex
                           explicitPageId:(nullable NSString *)explicitPageId {
    NSString *exp = smt_clean_line(explicitPageId, 64);
    if (exp.length > 0) return exp;
    NSString *chapShort = [[SMTImageCache sha256:(chapterId ?: @"ch")] substringToIndex:4];
    NSInteger safeIdx = pageIndex >= 0 ? pageIndex : 0;
    return [NSString stringWithFormat:@"%@_%ld", chapShort, (long)safeIdx];
}

- (SMTStoryContext *)getOrCreateProfileUnlocked:(NSString *)comicId comicTitle:(nullable NSString *)comicTitle {
    SMTStoryContext *profile = _profilesByComicId[comicId];
    if (!profile) {
        profile = [[SMTStoryContext alloc] init];
        profile.comicId = comicId;
        _profilesByComicId[comicId] = profile;
    }
    NSString *cleanTitle = smt_clean_line(comicTitle, 120);
    if (cleanTitle.length > 0 && ![profile.comicTitle isEqualToString:cleanTitle]) {
        profile.comicTitle = cleanTitle;
    }
    [self touchProfileLRUUnlocked:comicId];
    return profile;
}

- (SMTChapterWindowSession *)getOrCreateSessionUnlockedForComicId:(NSString *)comicId chapterId:(NSString *)chapterId {
    NSString *sKey = [NSString stringWithFormat:@"%@||%@", comicId, chapterId];
    SMTChapterWindowSession *sess = _sessionsByChapterKey[sKey];
    if (!sess) {
        if (_sessionsByChapterKey.count >= kSMTMaxActiveChapterSessions) {
            NSString *oldestKey = nil;
            NSTimeInterval oldestTs = DBL_MAX;
            for (NSString *k in _sessionsByChapterKey) {
                SMTChapterWindowSession *cand = _sessionsByChapterKey[k];
                if (cand.lastAccessTime < oldestTs) {
                    oldestTs = cand.lastAccessTime;
                    oldestKey = k;
                }
            }
            if (oldestKey) [_sessionsByChapterKey removeObjectForKey:oldestKey];
        }
        sess = [[SMTChapterWindowSession alloc] initWithKey:sKey];
        _sessionsByChapterKey[sKey] = sess;
    } else {
        sess.lastAccessTime = [[NSDate date] timeIntervalSince1970];
    }
    return sess;
}

- (nullable SMTChapterWindowSession *)findPreviousChapterSessionUnlockedForComicId:(NSString *)comicId
                                                                  currentChapterId:(NSString *)currentChapterId
                                                               explicitPrevChapter:(nullable NSString *)explicitPrevChapter {
    if (explicitPrevChapter.length > 0 && ![explicitPrevChapter isEqualToString:currentChapterId]) {
        NSString *pKey = [NSString stringWithFormat:@"%@||%@", comicId, explicitPrevChapter];
        SMTChapterWindowSession *s = _sessionsByChapterKey[pKey];
        if (s && s.pagesByIndex.count > 0) return s;
    }
    NSString *lastChap = _lastActiveChapterByComicId[comicId];
    if (lastChap.length > 0 && ![lastChap isEqualToString:currentChapterId]) {
        NSString *pKey = [NSString stringWithFormat:@"%@||%@", comicId, lastChap];
        SMTChapterWindowSession *s = _sessionsByChapterKey[pKey];
        if (s && s.pagesByIndex.count > 0) return s;
    }
    NSString *prefix = [comicId stringByAppendingString:@"||"];
    NSString *curKey = [NSString stringWithFormat:@"%@||%@", comicId, currentChapterId];
    SMTChapterWindowSession *best = nil;
    NSTimeInterval bestTs = -1.0;
    for (NSString *k in _sessionsByChapterKey) {
        if ([k hasPrefix:prefix] && ![k isEqualToString:curKey]) {
            SMTChapterWindowSession *cand = _sessionsByChapterKey[k];
            if (cand.pagesByIndex.count > 0 && cand.lastAccessTime > bestTs) {
                bestTs = cand.lastAccessTime;
                best = cand;
            }
        }
    }
    return best;
}

- (NSString *)buildSlidingWindowUnlocked:(SMTChapterWindowSession *)session
                             prevSession:(nullable SMTChapterWindowSession *)prevSession
                         beforePageIndex:(NSInteger)pageIndex {
    // 1. Collect up to 3 nearest dialogue-bearing pages in current chapter strictly preceding `pageIndex`
    // (Scans across silent/action no-text slices up to 24 pages back so dialogue continuity never drops!)
    NSMutableArray<SMTRecordedWindowPage *> *recentCurrent = [NSMutableArray arrayWithCapacity:3];
    if (session && pageIndex > 0 && session.pagesByIndex.count > 0) {
        NSArray<NSNumber *> *sortedKeys = [session.pagesByIndex.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSInteger ki = (NSInteger)sortedKeys.count - 1; ki >= 0; ki--) {
            NSInteger idx = sortedKeys[(NSUInteger)ki].integerValue;
            if (idx >= pageIndex) continue;
            if (pageIndex - idx > 28 && recentCurrent.count > 0) break;
            SMTRecordedWindowPage *rec = session.pagesByIndex[@(idx)];
            if (rec && (rec.dialogueLines.count > 0 || rec.sceneSummary.length > 0)) {
                [recentCurrent insertObject:rec atIndex:0];
                if (recentCurrent.count >= 3) break;
            }
        }
    }

    // 2. Cross-Chapter Context Handoff: When translating/prefetching the start of Next Chapter (fewer than 2 preceding dialogue pages in current chapter),
    // automatically pull the final 3 dialogue-bearing pages & scene context from the previous chapter of the SAME comic!
    NSMutableArray<SMTRecordedWindowPage *> *prevTail = [NSMutableArray arrayWithCapacity:3];
    if (recentCurrent.count < 2 && prevSession && prevSession.pagesByIndex.count > 0) {
        NSArray<NSNumber *> *sortedPrev = [prevSession.pagesByIndex.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSInteger ki = (NSInteger)sortedPrev.count - 1; ki >= 0; ki--) {
            SMTRecordedWindowPage *rec = prevSession.pagesByIndex[sortedPrev[(NSUInteger)ki]];
            if (rec && (rec.dialogueLines.count > 0 || rec.sceneSummary.length > 0)) {
                [prevTail insertObject:rec atIndex:0];
                if (prevTail.count >= 3) break;
            }
        }
    }

    if (recentCurrent.count == 0 && prevTail.count == 0) return @"";

    NSMutableString *sb = [NSMutableString stringWithCapacity:768];
    if (prevTail.count > 0) {
        [sb appendString:@"[BỐI CẢNH & CÂU TỪ XƯNG HÔ TỪ CHAP HIỆN TẠI/TRƯỚC ĐÓ CỦA CÙNG BỘ TRUYỆN (CHỈ ĐỌC ĐỂ GIỮ NGUYÊN 100% VẾ XƯNG HÔ & MẠCH TRUYỆN KHI SANG CHAP KẾ TIẾP — KHÔNG ĐƯA VÀO JSON)]:\n"];
        for (SMTRecordedWindowPage *pg in prevTail) {
            if (pg.sceneSummary.length > 0) {
                [sb appendFormat:@"- Chap trước Trang #%ld [ Bối cảnh: %@ ]:\n", (long)pg.pageIndex, pg.sceneSummary];
            } else {
                [sb appendFormat:@"- Chap trước Trang #%ld:\n", (long)pg.pageIndex];
            }
            for (NSDictionary<NSString *, NSString *> *pair in pg.dialogueLines) {
                [sb appendFormat:@"  • \"%@\" => \"%@\"\n", pair[@"src"] ?: @"", pair[@"vi"] ?: @""];
            }
        }
    }

    if (recentCurrent.count > 0) {
        [sb appendString:@"[THAM CHIẾU CÁC TRANG THOẠI LIỀN TRƯỚC TRONG CÙNG CHAPTER (CHỈ ĐỌC ĐỂ GIỮ ĐÚNG VẾ XƯNG HÔ A<->B & MẠCH TRUYỆN — TUYỆT ĐỐI KHÔNG ĐƯA VÀO KẾT QUẢ JSON)]:\n"];
        for (SMTRecordedWindowPage *pg in recentCurrent) {
            if (pg.sceneSummary.length > 0) {
                [sb appendFormat:@"- Trang #%ld (%@) [ Bối cảnh: %@ ]:\n", (long)pg.pageIndex, pg.pageId, pg.sceneSummary];
            } else {
                [sb appendFormat:@"- Trang #%ld (%@):\n", (long)pg.pageIndex, pg.pageId];
            }
            for (NSDictionary<NSString *, NSString *> *pair in pg.dialogueLines) {
                [sb appendFormat:@"  • \"%@\" => \"%@\"\n", pair[@"src"] ?: @"", pair[@"vi"] ?: @""];
            }
        }
    }
    return [sb copy];
}

- (BOOL)hasEstablishedContextForComicId:(nullable NSString *)rawComicId
                              chapterId:(nullable NSString *)rawChapterId
                          prevChapterId:(nullable NSString *)rawPrevChapterId
                                pageURL:(nullable NSString *)pageURL {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChap = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    NSString *normPrev = rawPrevChapterId.length > 0 ? [SMTContextStore normalizeChapterId:rawPrevChapterId fallbackPageURL:nil] : nil;

    __block BOOL established = NO;
    dispatch_sync(_isolationQueue, ^{
        SMTStoryContext *profile = _profilesByComicId[normComic];
        if (profile && (profile.userPronouns.length > 0 || profile.learnedPronouns.count >= 2)) {
            established = YES;
            return;
        }
        NSString *sKey = [NSString stringWithFormat:@"%@||%@", normComic, normChap];
        SMTChapterWindowSession *sess = _sessionsByChapterKey[sKey];
        if (sess && sess.pagesByIndex.count > 0) {
            established = YES;
            return;
        }
        SMTChapterWindowSession *prevSess = [self findPreviousChapterSessionUnlockedForComicId:normComic
                                                                              currentChapterId:normChap
                                                                           explicitPrevChapter:normPrev];
        if (prevSess && prevSess.pagesByIndex.count > 0) {
            established = YES;
        }
    });
    return established;
}

- (SMTPageTranslationContext *)preparePageContextForComicId:(nullable NSString *)rawComicId
                                                 comicTitle:(nullable NSString *)comicTitle
                                                  chapterId:(nullable NSString *)rawChapterId
                                                  pageIndex:(NSInteger)pageIndex
                                             explicitPageId:(nullable NSString *)explicitPageId
                                                    pageURL:(nullable NSString *)pageURL
                                                   settings:(SMTSettingsManager *)settings {
    return [self preparePageContextForComicId:rawComicId
                                   comicTitle:comicTitle
                                    chapterId:rawChapterId
                                prevChapterId:nil
                                    pageIndex:pageIndex
                               explicitPageId:explicitPageId
                                      pageURL:pageURL
                                     settings:settings];
}

- (SMTPageTranslationContext *)preparePageContextForComicId:(nullable NSString *)rawComicId
                                                 comicTitle:(nullable NSString *)comicTitle
                                                  chapterId:(nullable NSString *)rawChapterId
                                              prevChapterId:(nullable NSString *)rawPrevChapterId
                                                  pageIndex:(NSInteger)pageIndex
                                             explicitPageId:(nullable NSString *)explicitPageId
                                                    pageURL:(nullable NSString *)pageURL
                                                   settings:(SMTSettingsManager *)settings {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChap = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    NSString *normPrev = rawPrevChapterId.length > 0 ? [SMTContextStore normalizeChapterId:rawPrevChapterId fallbackPageURL:nil] : nil;
    NSInteger safeIdx = pageIndex >= 0 ? pageIndex : 0;
    NSString *canonPageId = [SMTContextStore canonicalPageIdForChapterId:normChap
                                                               pageIndex:safeIdx
                                                          explicitPageId:explicitPageId];

    __block SMTStoryContext *storySnapshot = nil;
    __block NSString *windowRef = @"";

    dispatch_sync(_isolationQueue, ^{
        SMTStoryContext *profile = [self getOrCreateProfileUnlocked:normComic comicTitle:comicTitle];
        storySnapshot = [profile copy];
        SMTChapterWindowSession *sess = [self getOrCreateSessionUnlockedForComicId:normComic chapterId:normChap];
        SMTChapterWindowSession *prevSess = [self findPreviousChapterSessionUnlockedForComicId:normComic
                                                                              currentChapterId:normChap
                                                                           explicitPrevChapter:normPrev];
        windowRef = [self buildSlidingWindowUnlocked:sess prevSession:prevSess beforePageIndex:safeIdx];
    });

    SMTPageTranslationContext *ctx = [[SMTPageTranslationContext alloc] init];
    ctx.comicId = normComic;
    ctx.comicTitle = storySnapshot.comicTitle ?: @"";
    ctx.chapterId = normChap;
    ctx.pageIndex = safeIdx;
    ctx.pageId = canonPageId;
    ctx.storyContext = storySnapshot;
    ctx.slidingWindowReference = windowRef;

    BOOL needsGenreLock = [storySnapshot.genre.lowercaseString isEqualToString:@"auto"] && storySnapshot.lockedDetectedGenre.length == 0;
    // Keep learning active until real character pronouns (>= 4 bidirectional entries) are locked (never starved by Page 0 title banners!),
    // at the start of every new chapter (safeIdx <= 3), and every 10th slice thereafter to keep pronouns & scene_summary up to date!
    BOOL needsInitialPronounLock = (storySnapshot.userPronouns.length == 0 && storySnapshot.learnedPronouns.count < 4);
    BOOL periodicRefreshDue = (safeIdx <= 3) || ((safeIdx % 10) == 0);
    BOOL canStillLearn = settings.autoLearnStoryContext &&
        (needsGenreLock ||
         needsInitialPronounLock ||
         (periodicRefreshDue &&
          (storySnapshot.learnedGlossary.count < kSMTMaxLearnedGlossaryItems ||
           storySnapshot.learnedPronouns.count < kSMTMaxLearnedPronounItems)));
    ctx.wantsContextNotes = canStillLearn;
    return ctx;
}

static NSString *smt_extract_lhs_key(NSString *entry, NSString *sep) {
    NSRange r = [entry rangeOfString:sep];
    NSString *lhs = (r.location != NSNotFound) ? [entry substringToIndex:r.location] : entry;
    return [[lhs stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
}

- (void)recordCompletedPage:(SMTPageTranslationContext *)pageCtx
                     blocks:(NSArray<SMTTextBlock *> *)blocks
               contextNotes:(nullable NSDictionary *)contextNotes
          allowAutoLearning:(BOOL)allowAutoLearning {
    if (!pageCtx || pageCtx.comicId.length == 0 || pageCtx.chapterId.length == 0) return;

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *pairs = [NSMutableArray array];
    for (SMTTextBlock *b in blocks) {
        NSString *vi = smt_clean_line(b.translatedText, 96);
        if (vi.length == 0) continue;
        NSString *src = smt_clean_line(b.sourceText, 80);
        [pairs addObject:@{
            @"src": src.length > 0 ? src : @"(vision)",
            @"vi": vi
        }];
        if (pairs.count >= kSMTMaxLinesPerWindowPage) break;
    }

    NSString *sceneNote = [contextNotes isKindOfClass:[NSDictionary class]]
        ? smt_clean_line(contextNotes[@"scene_summary"], 120)
        : @"";

    dispatch_sync(_isolationQueue, ^{
        // 1. Store immutable page record into isolated (comic_id, chapter_id) session at exact page_index
        if (pairs.count > 0 || sceneNote.length > 0) {
            SMTChapterWindowSession *sess = [self getOrCreateSessionUnlockedForComicId:pageCtx.comicId
                                                                             chapterId:pageCtx.chapterId];
            SMTRecordedWindowPage *rec = [[SMTRecordedWindowPage alloc] init];
            rec.pageIndex = pageCtx.pageIndex;
            rec.pageId = pageCtx.pageId;
            rec.dialogueLines = [pairs copy];
            rec.sceneSummary = sceneNote;
            sess.pagesByIndex[@(pageCtx.pageIndex)] = rec;
            if (pairs.count > 0) {
                self->_lastActiveChapterByComicId[pageCtx.comicId] = pageCtx.chapterId;
            }

            // Keep chapter window dictionary bounded if a chapter has 150+ images
            if (sess.pagesByIndex.count > 56) {
                NSArray<NSNumber *> *sortedIdx = [sess.pagesByIndex.allKeys sortedArrayUsingSelector:@selector(compare:)];
                NSUInteger excess = sortedIdx.count - 44;
                for (NSUInteger i = 0; i < excess; i++) {
                    [sess.pagesByIndex removeObjectForKey:sortedIdx[i]];
                }
            }
        }

        // 2. First-write-wins auto-learning into the comic's Story Context (never overwrites user rules or existing locks)
        if (!allowAutoLearning || ![contextNotes isKindOfClass:[NSDictionary class]]) {
            return;
        }
        SMTStoryContext *profile = [self getOrCreateProfileUnlocked:pageCtx.comicId comicTitle:pageCtx.comicTitle];
        BOOL changedProfile = NO;

        if (sceneNote.length >= 8 && ![sceneNote containsString:@"tóm tắt"] && ![profile.latestSceneSummary isEqualToString:sceneNote]) {
            profile.latestSceneSummary = sceneNote;
            changedProfile = YES;
        }

        if ([profile.genre.lowercaseString isEqualToString:@"auto"] && profile.lockedDetectedGenre.length == 0 && pairs.count >= 2) {
            NSString *detG = smt_clean_line(contextNotes[@"detected_genre"], 64);
            if (detG.length > 0 && ![detG.lowercaseString isEqualToString:@"auto"]) {
                profile.lockedDetectedGenre = detG;
                changedProfile = YES;
            }
        }
        if ([profile.tone.lowercaseString isEqualToString:@"auto"] && profile.lockedDetectedTone.length == 0 && pairs.count >= 2) {
            NSString *detT = smt_clean_line(contextNotes[@"detected_tone"], 64);
            if (detT.length > 0 && ![detT.lowercaseString isEqualToString:@"auto"]) {
                profile.lockedDetectedTone = detT;
                changedProfile = YES;
            }
        }

        // Append-only Glossary
        id rawGloss = contextNotes[@"glossary"];
        NSMutableArray<NSString *> *candGloss = [NSMutableArray array];
        if ([rawGloss isKindOfClass:[NSDictionary class]]) {
            for (id k in (NSDictionary *)rawGloss) {
                NSString *ks = smt_clean_line(k, 45);
                NSString *vs = smt_clean_line(((NSDictionary *)rawGloss)[k], 55);
                if (ks.length >= 2 && vs.length >= 2) {
                    [candGloss addObject:[NSString stringWithFormat:@"%@ = %@", ks, vs]];
                }
            }
        } else if ([rawGloss isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)rawGloss) {
                NSString *line = smt_clean_line(item, 100);
                if ([line containsString:@"="] && line.length >= 5) [candGloss addObject:line];
            }
        }
        if (candGloss.count > 0 && profile.learnedGlossary.count < kSMTMaxLearnedGlossaryItems) {
            NSMutableSet<NSString *> *existingKeys = [NSMutableSet set];
            for (NSString *ul in [profile.userGlossary componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
                NSString *k = smt_extract_lhs_key(ul, @"=");
                if (k.length > 0) [existingKeys addObject:k];
            }
            NSMutableArray<NSString *> *updatedGloss = [profile.learnedGlossary mutableCopy];
            for (NSString *ll in updatedGloss) {
                NSString *k = smt_extract_lhs_key(ll, @"=");
                if (k.length > 0) [existingKeys addObject:k];
            }
            for (NSString *cand in candGloss) {
                if (updatedGloss.count >= kSMTMaxLearnedGlossaryItems) break;
                NSRange eqR = [cand rangeOfString:@"="];
                if (eqR.location == NSNotFound) continue;
                NSString *lhs = [[cand substringToIndex:eqR.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSString *rhs = [[cand substringFromIndex:eqR.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSString *k = lhs.lowercaseString;
                NSString *vLow = rhs.lowercaseString;
                // Filter out prompt placeholder echoes ('Từ gốc = Tên Việt'), identical untranslated Hangul, or pure numbers
                if (k.length < 2 || vLow.length < 2) continue;
                if ([k isEqualToString:vLow] || [k containsString:@"từ gốc"] || [vLow containsString:@"tên việt"]) continue;
                BOOL rhsHasHangul = NO;
                for (NSUInteger ci = 0; ci < rhs.length; ci++) {
                    unichar uch = [rhs characterAtIndex:ci];
                    if (uch >= 0xAC00 && uch <= 0xD7AF) { rhsHasHangul = YES; break; }
                }
                if (rhsHasHangul) continue;

                if (![existingKeys containsObject:k]) {
                    [existingKeys addObject:k];
                    [updatedGloss addObject:[NSString stringWithFormat:@"%@ = %@", lhs, rhs]];
                    changedProfile = YES;
                }
            }
            if (changedProfile) profile.learnedGlossary = [updatedGloss copy];
        }

        // Append-only Pronouns
        id rawPron = contextNotes[@"pronouns"];
        if ([rawPron isKindOfClass:[NSArray class]] && profile.learnedPronouns.count < kSMTMaxLearnedPronounItems) {
            NSMutableSet<NSString *> *existingPairs = [NSMutableSet set];
            for (NSString *up in [profile.userPronouns componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
                NSString *k = smt_extract_lhs_key(up, @":");
                if (k.length > 0) [existingPairs addObject:k];
            }
            NSMutableArray<NSString *> *updatedPron = [profile.learnedPronouns mutableCopy];
            for (NSString *lp in updatedPron) {
                NSString *k = smt_extract_lhs_key(lp, @":");
                if (k.length > 0) [existingPairs addObject:k];
            }
            for (id item in (NSArray *)rawPron) {
                if (updatedPron.count >= kSMTMaxLearnedPronounItems) break;
                NSString *line = smt_clean_line(item, 130);
                if (![line containsString:@":"]) continue;
                NSString *lowLine = line.lowercaseString;
                if ([lowLine containsString:@"a -> b"] || [lowLine containsString:@"xưng - hô"]) continue;
                NSString *pairKey = smt_extract_lhs_key(line, @":");
                if (pairKey.length >= 3 && ![existingPairs containsObject:pairKey]) {
                    [existingPairs addObject:pairKey];
                    [updatedPron addObject:line];
                    changedProfile = YES;
                }
            }
            if (changedProfile) profile.learnedPronouns = [updatedPron copy];
        }

        if (changedProfile) {
            [self persistProfilesUnlocked];
        }
    });
}

- (SMTStoryContext *)storyContextForComicId:(nullable NSString *)rawComicId
                                 comicTitle:(nullable NSString *)comicTitle
                                    pageURL:(nullable NSString *)pageURL {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    __block SMTStoryContext *snap = nil;
    dispatch_sync(_isolationQueue, ^{
        SMTStoryContext *p = [self getOrCreateProfileUnlocked:normComic comicTitle:comicTitle];
        snap = [p copy];
    });
    return snap;
}

- (NSUInteger)windowPageCountForComicId:(nullable NSString *)rawComicId
                              chapterId:(nullable NSString *)rawChapterId
                                pageURL:(nullable NSString *)pageURL {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChap = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    NSString *sKey = [NSString stringWithFormat:@"%@||%@", normComic, normChap];
    __block NSUInteger count = 0;
    dispatch_sync(_isolationQueue, ^{
        SMTChapterWindowSession *sess = self->_sessionsByChapterKey[sKey];
        count = sess ? sess.pagesByIndex.count : 0;
    });
    return count;
}

- (SMTStoryContext *)updateUserStoryContext:(NSDictionary *)dict
                                 forComicId:(nullable NSString *)rawComicId
                                  chapterId:(nullable NSString *)rawChapterId
                                    pageURL:(nullable NSString *)pageURL {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChap = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    __block SMTStoryContext *snap = nil;

    dispatch_sync(_isolationQueue, ^{
        SMTStoryContext *p = [self getOrCreateProfileUnlocked:normComic comicTitle:dict[@"comicTitle"]];
        if ([dict[@"genre"] isKindOfClass:[NSString class]]) {
            NSString *newG = smt_clean_line(dict[@"genre"], 80);
            if (![newG isEqualToString:p.genre]) {
                p.genre = newG.length > 0 ? newG : @"auto";
                p.lockedDetectedGenre = @"";
            }
        }
        if ([dict[@"tone"] isKindOfClass:[NSString class]]) {
            NSString *newT = smt_clean_line(dict[@"tone"], 80);
            if (![newT isEqualToString:p.tone]) {
                p.tone = newT.length > 0 ? newT : @"auto";
                p.lockedDetectedTone = @"";
            }
        }
        if (dict[@"userGlossary"] != nil) {
            p.userGlossary = smt_clean_multiline(dict[@"userGlossary"], 1800);
        }
        if (dict[@"userPronouns"] != nil) {
            p.userPronouns = smt_clean_multiline(dict[@"userPronouns"], 1800);
        }

        // Clear chapter sliding window for this chapter so re-translation cleanly adopts updated Story Context
        NSString *sKey = [NSString stringWithFormat:@"%@||%@", normComic, normChap];
        [self->_sessionsByChapterKey removeObjectForKey:sKey];

        [self persistProfilesUnlocked];
        snap = [p copy];
    });
    return snap;
}

- (SMTStoryContext *)resetStoryContextForComicId:(nullable NSString *)rawComicId
                                       chapterId:(nullable NSString *)rawChapterId
                                         pageURL:(nullable NSString *)pageURL
                                clearLearnedOnly:(BOOL)clearLearnedOnly {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChap = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    __block SMTStoryContext *snap = nil;

    dispatch_sync(_isolationQueue, ^{
        SMTStoryContext *p = [self getOrCreateProfileUnlocked:normComic comicTitle:nil];
        p.lockedDetectedGenre = @"";
        p.lockedDetectedTone = @"";
        p.learnedGlossary = @[];
        p.learnedPronouns = @[];
        p.latestSceneSummary = @"";
        [self->_lastActiveChapterByComicId removeObjectForKey:normComic];
        if (!clearLearnedOnly) {
            p.genre = @"auto";
            p.tone = @"auto";
            p.userGlossary = @"";
            p.userPronouns = @"";
        }
        // Clear all sliding windows belonging to this comicId
        NSString *prefix = [normComic stringByAppendingString:@"||"];
        NSArray<NSString *> *allKeys = [self->_sessionsByChapterKey.allKeys copy];
        for (NSString *k in allKeys) {
            if ([k hasPrefix:prefix]) {
                [self->_sessionsByChapterKey removeObjectForKey:k];
            }
        }
        NSString *sKey = [NSString stringWithFormat:@"%@||%@", normComic, normChap];
        [self->_sessionsByChapterKey removeObjectForKey:sKey];

        [self persistProfilesUnlocked];
        snap = [p copy];
    });
    return snap;
}

- (void)clearChapterWindowForComicId:(nullable NSString *)rawComicId
                           chapterId:(nullable NSString *)rawChapterId
                             pageURL:(nullable NSString *)pageURL {
    NSString *normComic = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChap = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    NSString *sKey = [NSString stringWithFormat:@"%@||%@", normComic, normChap];
    dispatch_sync(_isolationQueue, ^{
        [self->_sessionsByChapterKey removeObjectForKey:sKey];
    });
}

@end
