#import "SMTImageProcessor.h"
#import "SMTTranslatorService.h"
#import "SMTContextStore.h"
#import "SMTInpaint.h"
#import "SMTComicFontData.h"
#import <Vision/Vision.h>
#import <CoreText/CoreText.h>

typedef struct {
    CGRect unionRect;
    CGRect inscribedRect;
    CGFloat anchorCX;
    CGFloat anchorCY;
    CGFloat bubbleLeft;
    CGFloat bubbleRight;
    CGFloat bubbleTop;
    CGFloat bubbleBottom;
    CGFloat avgOrigLineH;
    BOOL hasClosedBubble;
    BOOL isDark;
    uint8_t bgR;
    uint8_t bgG;
    uint8_t bgB;
    CGFloat maxBubbleW;
    CGFloat maxBubbleH;
    BOOL skipBlock;
} SMTPreparedBlockLayout;

@interface SMTOCRLine : NSObject
@property (nonatomic, assign) CGRect rect;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) uint8_t bgR;
@property (nonatomic, assign) uint8_t bgG;
@property (nonatomic, assign) uint8_t bgB;
@end

@implementation SMTOCRLine
@end

@interface SMTImageProcessor ()
- (void)processSequentialVisionItems:(NSArray *)items
                             atIndex:(NSUInteger)idx
                        sharedParams:(NSDictionary *)sharedParams
                             cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                          accResults:(NSMutableArray *)accResults
                          completion:(void (^)(void))completion;
@end

@implementation SMTImageProcessor {
    NSString *_comicFontName;
    dispatch_queue_t _workQueue;
}

+ (instancetype)shared {
    static SMTImageProcessor *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTImageProcessor alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _workQueue = dispatch_queue_create("com.sneaky29.smt.imageproc", DISPATCH_QUEUE_CONCURRENT);
        [self registerEmbeddedVietnameseComicFont];
    }
    return self;
}

- (void)registerEmbeddedVietnameseComicFont {
    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault,
                                                 kSMTComicFontTTF,
                                                 (CFIndex)kSMTComicFontLen,
                                                 kCFAllocatorNull);
    if (!data) return;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
    CFRelease(data);
    if (!provider) return;

    CGFontRef cgFont = CGFontCreateWithDataProvider(provider);
    CGDataProviderRelease(provider);
    if (!cgFont) return;

    CFErrorRef err = NULL;
    CTFontManagerRegisterGraphicsFont(cgFont, &err);
    if (err) CFRelease(err);

    CFStringRef psName = CGFontCopyPostScriptName(cgFont);
    if (psName) {
        _comicFontName = [(__bridge NSString *)psName copy];
        CFRelease(psName);
    }
    CGFontRelease(cgFont);
}

- (UIFont *)comicFontOfSize:(CGFloat)size {
    if (_comicFontName.length > 0) {
        UIFont *f = [UIFont fontWithName:_comicFontName size:size];
        if (f) return f;
    }
    UIFont *sys = [UIFont systemFontOfSize:size weight:UIFontWeightHeavy];
    UIFontDescriptor *rounded = [sys.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignRounded];
    return rounded ? [UIFont fontWithDescriptor:rounded size:size] : sys;
}

#pragma mark - Watermark & Noise Filter

+ (BOOL)isNoiseOrWatermark:(NSString *)text {
    NSString *t = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (t.length == 0) return YES;
    NSString *low = t.lowercaseString;
    if ([low containsString:@"http://"] || [low containsString:@"https://"] || [low containsString:@"www."]) return YES;
    if ([low containsString:@"newtoki"] || [low containsString:@"manatoki"] || [low containsString:@"booktoki"] ||
        [low containsString:@"newxtoon"] || [low containsString:@"toonkor"] || [low containsString:@"rawkuma"] ||
        [low containsString:@"baozimh"] || [low containsString:@".com"] || [low containsString:@".net"] ||
        [low containsString:@".org"] || [low containsString:@".kr"]) {
        return YES;
    }
    NSCharacterSet *letters = [NSCharacterSet letterCharacterSet];
    if ([t rangeOfCharacterFromSet:letters].location == NSNotFound) {
        return YES;
    }
    return NO;
}

+ (CGFloat)iouRect:(CGRect)a rect:(CGRect)b {
    CGRect inter = CGRectIntersection(a, b);
    if (CGRectIsNull(inter) || inter.size.width <= 0 || inter.size.height <= 0) return 0.0;
    CGFloat ia = inter.size.width * inter.size.height;
    CGFloat ua = a.size.width * a.size.height + b.size.width * b.size.height - ia;
    return ua > 0 ? (ia / ua) : 0.0;
}

+ (CGFloat)containmentRatioRect:(CGRect)a rect:(CGRect)b {
    CGRect inter = CGRectIntersection(a, b);
    if (CGRectIsNull(inter) || inter.size.width <= 0 || inter.size.height <= 0) return 0.0;
    CGFloat ia = inter.size.width * inter.size.height;
    CGFloat minArea = MIN(a.size.width * a.size.height, b.size.width * b.size.height);
    return minArea > 0 ? (ia / minArea) : 0.0;
}

static inline int smt_rgb_diff(uint8_t r1, uint8_t g1, uint8_t b1, uint8_t r2, uint8_t g2, uint8_t b2) {
    int dr = abs((int)r1 - (int)r2);
    int dg = abs((int)g1 - (int)g2);
    int db = abs((int)b1 - (int)b2);
    int m = dr > dg ? dr : dg;
    return m > db ? m : db;
}

static inline int smt_px_diff(const uint8_t *px, uint8_t r, uint8_t g, uint8_t b) {
    return smt_rgb_diff(px[0], px[1], px[2], r, g, b);
}

/* Samples dominant background RGB around an OCR line rect from raw RGBA buffer */
static void smt_estimate_line_bg(const uint8_t *rgba, int imgW, int imgH, int bpr, CGRect r,
                                 uint8_t *outR, uint8_t *outG, uint8_t *outB) {
    int pad = MAX(4, MIN(14, (int)(r.size.height * 0.15)));
    int x0 = MAX(0, (int)r.origin.x - pad);
    int y0 = MAX(0, (int)r.origin.y - pad);
    int x1 = MIN(imgW, (int)CGRectGetMaxX(r) + pad);
    int y1 = MIN(imgH, (int)CGRectGetMaxY(r) + pad);
    if (x1 <= x0 || y1 <= y0) {
        *outR = 255; *outG = 255; *outB = 255;
        return;
    }

    uint32_t binCnt[16] = {0};
    uint64_t binR[16] = {0}, binG[16] = {0}, binB[16] = {0};
    int stepY = MAX(1, (y1 - y0) / 24);
    int stepX = MAX(1, (x1 - x0) / 24);

    for (int y = y0; y < y1; y += stepY) {
        const uint8_t *row = rgba + (size_t)y * (size_t)bpr;
        for (int x = x0; x < x1; x += stepX) {
            const uint8_t *p = row + x * 4;
            int lum = (77 * (int)p[0] + 150 * (int)p[1] + 29 * (int)p[2]) >> 8;
            int b = MAX(0, MIN(15, lum >> 4));
            binCnt[b]++;
            binR[b] += p[0];
            binG[b] += p[1];
            binB[b] += p[2];
        }
    }
    int best = 15;
    uint32_t bestW = 0;
    for (int i = 0; i < 16; i++) {
        uint32_t w = binCnt[i] * 2 + (i > 0 ? binCnt[i - 1] : 0) + (i < 15 ? binCnt[i + 1] : 0);
        if (w >= bestW) { bestW = w; best = i; }
    }
    uint64_t sr = 0, sg = 0, sb = 0, sc = 0;
    for (int i = MAX(0, best - 1); i <= MIN(15, best + 1); i++) {
        sr += binR[i]; sg += binG[i]; sb += binB[i]; sc += binCnt[i];
    }
    *outR = sc ? (uint8_t)(sr / sc) : 255;
    *outG = sc ? (uint8_t)(sg / sc) : 255;
    *outB = sc ? (uint8_t)(sb / sc) : 255;
}

/* Checks if a high-contrast speech-bubble outline wall separates topRect and bottomRect */
static BOOL smt_has_bubble_wall_between(const uint8_t *rgba, int imgW, int imgH, int bpr,
                                        CGRect topRect, uint8_t rA, uint8_t gA, uint8_t bA,
                                        CGRect botRect, uint8_t rB, uint8_t gB, uint8_t bB) {
    int yStart = (int)CGRectGetMaxY(topRect) + 2;
    int yEnd = (int)CGRectGetMinY(botRect) - 2;
    if (yEnd - yStart < 3) return NO;

    CGFloat overL = MAX(CGRectGetMinX(topRect), CGRectGetMinX(botRect));
    CGFloat overR = MIN(CGRectGetMaxX(topRect), CGRectGetMaxX(botRect));
    CGFloat midX = (overR > overL + 8.0) ? (0.5 * (overL + overR)) : (0.5 * (CGRectGetMidX(topRect) + CGRectGetMidX(botRect)));
    CGFloat span = (overR > overL + 12.0) ? ((overR - overL) * 0.36) : (MIN(topRect.size.width, botRect.size.width) * 0.30);

    int sampleXs[5] = {
        MAX(1, MIN(imgW - 2, (int)(midX - span))),
        MAX(1, MIN(imgW - 2, (int)(midX - span * 0.5))),
        MAX(1, MIN(imgW - 2, (int)midX)),
        MAX(1, MIN(imgW - 2, (int)(midX + span * 0.5))),
        MAX(1, MIN(imgW - 2, (int)(midX + span)))
    };

    int wallRays = 0;
    for (int k = 0; k < 5; k++) {
        int sx = sampleXs[k];
        BOOL hitBorder = NO;
        for (int y = MAX(0, yStart); y <= MIN(imgH - 1, yEnd); y++) {
            const uint8_t *p = rgba + (size_t)y * (size_t)bpr + sx * 4;
            int dA = smt_px_diff(p, rA, gA, bA);
            int dB = smt_px_diff(p, rB, gB, bB);
            if (dA > 62 && dB > 62) {
                hitBorder = YES;
                break;
            }
        }
        if (hitBorder) wallRays++;
    }
    return (wallRays >= 2);
}

/* Checks if a high-contrast vertical bubble-outline wall separates leftRect and rightRect on the same row */
static BOOL smt_has_vertical_bubble_wall_between(const uint8_t *rgba, int imgW, int imgH, int bpr,
                                                 CGRect leftRect, uint8_t rA, uint8_t gA, uint8_t bA,
                                                 CGRect rightRect, uint8_t rB, uint8_t gB, uint8_t bB) {
    int xStart = (int)CGRectGetMaxX(leftRect) + 2;
    int xEnd = (int)CGRectGetMinX(rightRect) - 2;
    if (xEnd - xStart < 3) return NO;

    CGFloat overT = MAX(CGRectGetMinY(leftRect), CGRectGetMinY(rightRect));
    CGFloat overB = MIN(CGRectGetMaxY(leftRect), CGRectGetMaxY(rightRect));
    CGFloat midY = (overB > overT + 4.0) ? (0.5 * (overT + overB)) : (0.5 * (CGRectGetMidY(leftRect) + CGRectGetMidY(rightRect)));
    CGFloat span = (overB > overT + 6.0) ? ((overB - overT) * 0.35) : (MIN(leftRect.size.height, rightRect.size.height) * 0.30);

    int sampleYs[5] = {
        MAX(1, MIN(imgH - 2, (int)(midY - span))),
        MAX(1, MIN(imgH - 2, (int)(midY - span * 0.5))),
        MAX(1, MIN(imgH - 2, (int)midY)),
        MAX(1, MIN(imgH - 2, (int)(midY + span * 0.5))),
        MAX(1, MIN(imgH - 2, (int)(midY + span)))
    };

    int wallRays = 0;
    for (int k = 0; k < 5; k++) {
        int sy = sampleYs[k];
        const uint8_t *row = rgba + (size_t)sy * (size_t)bpr;
        BOOL hitBorder = NO;
        for (int x = MAX(0, xStart); x <= MIN(imgW - 1, xEnd); x++) {
            const uint8_t *p = row + x * 4;
            int dA = smt_px_diff(p, rA, gA, bA);
            int dB = smt_px_diff(p, rB, gB, bB);
            if (dA > 62 && dB > 62) {
                hitBorder = YES;
                break;
            }
        }
        if (hitBorder) wallRays++;
    }
    return (wallRays >= 2);
}

#pragma mark - Tiled Apple Vision OCR + Bubble-Wall-Aware Clustering

- (NSArray<SMTTextBlock *> *)detectTextBlocksInImage:(UIImage *)image
                                            settings:(SMTSettingsManager *)settings {
    CGImageRef fullCG = image.CGImage;
    if (!fullCG) return @[];

    size_t imgW = CGImageGetWidth(fullCG);
    size_t imgH = CGImageGetHeight(fullCG);
    if (imgW < 60 || imgH < 60) return @[];

    NSMutableArray<NSValue *> *tiles = [NSMutableArray array];
    // Standard Webtoon slices (e.g. newxtoon5.com 720x2500) run in ONE single fast Neural Engine pass without seam splits!
    if (imgH > 3600 && imgH > (size_t)(imgW * 4.8)) {
        size_t tileH = MIN((size_t)3000, (size_t)(imgW * 4.5));
        if (tileH < 1200) tileH = 1200;
        size_t overlap = 240;
        size_t y = 0;
        while (y < imgH) {
            size_t h = MIN(tileH, imgH - y);
            [tiles addObject:[NSValue valueWithCGRect:CGRectMake(0, y, imgW, h)]];
            if (y + h >= imgH) break;
            y += (h > overlap ? h - overlap : h);
        }
    } else {
        [tiles addObject:[NSValue valueWithCGRect:CGRectMake(0, 0, imgW, imgH)]];
    }

    NSArray<NSString *> *langs = @[@"ko-KR", @"ja-JP", @"zh-Hans", @"zh-Hant", @"en-US"];
    if ([settings.sourceLanguage isEqualToString:@"ko"]) langs = @[@"ko-KR", @"en-US"];
    else if ([settings.sourceLanguage isEqualToString:@"ja"]) langs = @[@"ja-JP", @"en-US"];
    else if ([settings.sourceLanguage isEqualToString:@"zh"]) langs = @[@"zh-Hans", @"zh-Hant", @"en-US"];
    else if ([settings.sourceLanguage isEqualToString:@"en"]) langs = @[@"en-US"];

    NSMutableArray<SMTOCRLine *> *rawLines = [NSMutableArray array];

    for (NSValue *tv in tiles) {
        @autoreleasepool {
            CGRect tileR = [tv CGRectValue];
            CGImageRef subCG = CGImageCreateWithImageInRect(fullCG, tileR);
            if (!subCG) continue;

            VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
            req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
            req.usesLanguageCorrection = YES;
            if (@available(iOS 16.0, *)) {
                req.revision = VNRecognizeTextRequestRevision3;
                req.automaticallyDetectsLanguage = [settings.sourceLanguage isEqualToString:@"auto"];
            }
            req.recognitionLanguages = langs;

            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:subCG options:@{}];
            NSError *ocrErr = nil;
            [handler performRequests:@[req] error:&ocrErr];
            CGImageRelease(subCG);

            if (ocrErr) continue;

            for (VNRecognizedTextObservation *obs in req.results) {
                VNRecognizedText *top = [[obs topCandidates:1] firstObject];
                if (!top || top.confidence < 0.22) continue;
                if ([SMTImageProcessor isNoiseOrWatermark:top.string]) continue;

                CGRect bb = obs.boundingBox;
                CGFloat px = tileR.origin.x + bb.origin.x * tileR.size.width;
                CGFloat py = tileR.origin.y + (1.0 - bb.origin.y - bb.size.height) * tileR.size.height;
                CGFloat pw = bb.size.width * tileR.size.width;
                CGFloat ph = bb.size.height * tileR.size.height;
                if (pw < 5 || ph < 7) continue;

                CGRect lineRect = CGRectIntegral(CGRectMake(px, py, pw, ph));
                NSString *candText = [top.string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (candText.length == 0) continue;

                BOOL dup = NO;
                for (SMTOCRLine *existing in rawLines) {
                    CGFloat iou = [SMTImageProcessor iouRect:lineRect rect:existing.rect];
                    CGFloat cont = [SMTImageProcessor containmentRatioRect:lineRect rect:existing.rect];
                    BOOL sameBandY = fabs(CGRectGetMidY(lineRect) - CGRectGetMidY(existing.rect)) <= MAX(lineRect.size.height, existing.rect.size.height) * 0.55;
                    if (iou > 0.38 || (cont > 0.65 && sameBandY)) {
                        if (candText.length > existing.text.length &&
                            ([candText containsString:existing.text] || iou > 0.55)) {
                            existing.text = candText;
                            existing.rect = CGRectUnion(existing.rect, lineRect);
                        }
                        dup = YES;
                        break;
                    }
                }
                if (!dup) {
                    SMTOCRLine *line = [[SMTOCRLine alloc] init];
                    line.rect = lineRect;
                    line.text = candText;
                    [rawLines addObject:line];
                }
            }
        }
    }

    if (rawLines.count == 0) return @[];

    // Decode quick RGBA buffer to check local background color & bubble walls between candidate lines
    int wInt = (int)imgW;
    int hInt = (int)imgH;
    int bpr = wInt * 4;
    uint8_t *rgba = (uint8_t *)malloc((size_t)bpr * (size_t)hInt);
    if (rgba) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(rgba, wInt, hInt, 8, bpr, cs,
                                                 (uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (ctx) {
            CGContextDrawImage(ctx, CGRectMake(0, 0, wInt, hInt), fullCG);
            CGContextRelease(ctx);
            for (SMTOCRLine *l in rawLines) {
                uint8_t r = 255, g = 255, b = 255;
                smt_estimate_line_bg(rgba, wInt, hInt, bpr, l.rect, &r, &g, &b);
                l.bgR = r; l.bgG = g; l.bgB = b;
            }
        } else {
            free(rgba);
            rgba = NULL;
        }
    }

    [rawLines sortUsingComparator:^NSComparisonResult(SMTOCRLine *a, SMTOCRLine *b) {
        if (fabs(a.rect.origin.y - b.rect.origin.y) > 6.0) {
            return a.rect.origin.y < b.rect.origin.y ? NSOrderedAscending : NSOrderedDescending;
        }
        return a.rect.origin.x < b.rect.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];

    NSMutableArray<SMTTextBlock *> *clusters = [NSMutableArray array];
    NSMutableArray<NSMutableArray<SMTOCRLine *> *> *clusterLines = [NSMutableArray array];

    for (SMTOCRLine *line in rawLines) {
        SMTTextBlock *blk = [[SMTTextBlock alloc] init];
        blk.unionRect = line.rect;
        [blk.lineRects addObject:[NSValue valueWithCGRect:line.rect]];
        [clusters addObject:blk];
        [clusterLines addObject:[NSMutableArray arrayWithObject:line]];
    }

    BOOL mergedAny = YES;
    while (mergedAny) {
        mergedAny = NO;
        for (NSUInteger i = 0; i < clusters.count; i++) {
            for (NSUInteger j = i + 1; j < clusters.count; j++) {
                CGRect ra = clusters[i].unionRect;
                CGRect rb = clusters[j].unionRect;

                // 1. Font/line height ratio check (allows short trailing exclamations like '아...' to merge with Hangul lines, while still rejecting giant SFX)
                CGFloat avgHA = 0, avgHB = 0;
                for (SMTOCRLine *l in clusterLines[i]) avgHA += l.rect.size.height;
                for (SMTOCRLine *l in clusterLines[j]) avgHB += l.rect.size.height;
                avgHA /= (CGFloat)clusterLines[i].count;
                avgHB /= (CGFloat)clusterLines[j].count;

                CGFloat minLineH = MIN(avgHA, avgHB);
                CGFloat maxLineH = MAX(avgHA, avgHB);
                if (maxLineH > minLineH * 2.15) continue;

                // 2. Vertical gap relative to line height
                CGFloat vGap = 0;
                if (CGRectGetMaxY(ra) < CGRectGetMinY(rb)) vGap = CGRectGetMinY(rb) - CGRectGetMaxY(ra);
                else if (CGRectGetMaxY(rb) < CGRectGetMinY(ra)) vGap = CGRectGetMinY(ra) - CGRectGetMaxY(rb);
                if (vGap > minLineH * 1.22) continue;

                // 3. Horizontal alignment: handles centered comic lines, short trailing lines, AND same-row split phrases inside one bubble!
                CGFloat overlapX = MIN(CGRectGetMaxX(ra), CGRectGetMaxX(rb)) - MAX(CGRectGetMinX(ra), CGRectGetMinX(rb));
                CGFloat overlapY = MIN(CGRectGetMaxY(ra), CGRectGetMaxY(rb)) - MAX(CGRectGetMinY(ra), CGRectGetMinY(rb));
                CGFloat hGap = MAX(0.0, MAX(CGRectGetMinX(ra), CGRectGetMinX(rb)) - MIN(CGRectGetMaxX(ra), CGRectGetMaxX(rb)));
                CGFloat minW = MIN(ra.size.width, rb.size.width);
                CGFloat maxW = MAX(ra.size.width, rb.size.width);
                CGFloat centerDistX = fabs(CGRectGetMidX(ra) - CGRectGetMidX(rb));

                CGRect widerR = (ra.size.width >= rb.size.width) ? ra : rb;
                CGRect narrowerR = (ra.size.width >= rb.size.width) ? rb : ra;
                BOOL containedInParagraphSpan =
                    (CGRectGetMinX(narrowerR) >= CGRectGetMinX(widerR) - minLineH * 0.75) &&
                    (CGRectGetMaxX(narrowerR) <= CGRectGetMaxX(widerR) + minLineH * 0.75);
                BOOL sameRowSplitPhrase = (overlapY >= minLineH * 0.55) && (hGap <= minLineH * 1.45);

                BOOL horizAligned = ((overlapX >= minW * 0.25) && (centerDistX <= maxW * 0.52)) ||
                                    containedInParagraphSpan ||
                                    sameRowSplitPhrase;
                if (!horizAligned) continue;

                // 4. Local background color compatibility & 5-ray bubble-outline wall check (both vertical & horizontal)
                if (rgba) {
                    SMTOCRLine *la = clusterLines[i].lastObject;
                    SMTOCRLine *lb = clusterLines[j].firstObject;
                    int bgDiff = smt_rgb_diff(la.bgR, la.bgG, la.bgB, lb.bgR, lb.bgG, lb.bgB);
                    if (bgDiff > 46) continue;

                    if (sameRowSplitPhrase && hGap > 2.0) {
                        CGRect leftR = (CGRectGetMidX(ra) <= CGRectGetMidX(rb)) ? ra : rb;
                        CGRect rightR = (CGRectGetMidX(ra) <= CGRectGetMidX(rb)) ? rb : ra;
                        if (smt_has_vertical_bubble_wall_between(rgba, wInt, hInt, bpr,
                                                                 leftR, la.bgR, la.bgG, la.bgB,
                                                                 rightR, lb.bgR, lb.bgG, lb.bgB)) {
                            continue;
                        }
                    } else {
                        CGRect topR = (CGRectGetMidY(ra) <= CGRectGetMidY(rb)) ? ra : rb;
                        CGRect botR = (CGRectGetMidY(ra) <= CGRectGetMidY(rb)) ? rb : ra;
                        if (smt_has_bubble_wall_between(rgba, wInt, hInt, bpr,
                                                        topR, la.bgR, la.bgG, la.bgB,
                                                        botR, lb.bgR, lb.bgG, lb.bgB)) {
                            continue;
                        }
                    }
                }

                clusters[i].unionRect = CGRectUnion(ra, rb);
                [clusters[i].lineRects addObjectsFromArray:clusters[j].lineRects];
                [clusterLines[i] addObjectsFromArray:clusterLines[j]];
                [clusters removeObjectAtIndex:j];
                [clusterLines removeObjectAtIndex:j];
                mergedAny = YES;
                break;
            }
            if (mergedAny) break;
        }
    }

    if (rgba) free(rgba);

    for (NSUInteger i = 0; i < clusters.count; i++) {
        NSMutableArray<SMTOCRLine *> *lines = clusterLines[i];
        [lines sortUsingComparator:^NSComparisonResult(SMTOCRLine *a, SMTOCRLine *b) {
            if (fabs(a.rect.origin.y - b.rect.origin.y) > a.rect.size.height * 0.5) {
                return a.rect.origin.y < b.rect.origin.y ? NSOrderedAscending : NSOrderedDescending;
            }
            return a.rect.origin.x < b.rect.origin.x ? NSOrderedAscending : NSOrderedDescending;
        }];
        NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:lines.count];
        for (SMTOCRLine *l in lines) {
            if (l.text.length > 0) [parts addObject:l.text];
        }
        clusters[i].sourceText = [parts componentsJoinedByString:@" "];
    }

    // Detect Japanese RTL (Right-to-Left) vs Manhwa/Manhua/Comic LTR reading order for speech bubbles
    BOOL isJapaneseRTL = [settings.sourceLanguage isEqualToString:@"ja"];
    if ([settings.sourceLanguage isEqualToString:@"auto"]) {
        NSUInteger kanaCount = 0;
        NSUInteger hangulCount = 0;
        for (SMTTextBlock *blk in clusters) {
            NSString *txt = blk.sourceText;
            for (NSUInteger ci = 0; ci < txt.length; ci++) {
                unichar ch = [txt characterAtIndex:ci];
                if ((ch >= 0x3040 && ch <= 0x309F) || (ch >= 0x30A0 && ch <= 0x30FF)) {
                    kanaCount++;
                } else if ((ch >= 0xAC00 && ch <= 0xD7AF) || (ch >= 0x3130 && ch <= 0x318F)) {
                    hangulCount++;
                }
            }
        }
        if (kanaCount >= 2 && hangulCount == 0) {
            isJapaneseRTL = YES;
        }
    }

    [clusters sortUsingComparator:^NSComparisonResult(SMTTextBlock *a, SMTTextBlock *b) {
        CGRect ra = a.unionRect;
        CGRect rb = b.unionRect;
        CGFloat minH = MIN(ra.size.height, rb.size.height);
        CGFloat overlapY = MIN(CGRectGetMaxY(ra), CGRectGetMaxY(rb)) - MAX(CGRectGetMinY(ra), CGRectGetMinY(rb));
        BOOL sameReadingBand = (overlapY >= minH * 0.25) || (fabs(CGRectGetMidY(ra) - CGRectGetMidY(rb)) <= MAX(28.0, minH * 0.72));
        if (sameReadingBand) {
            if (isJapaneseRTL) {
                return CGRectGetMidX(ra) > CGRectGetMidX(rb) ? NSOrderedAscending : NSOrderedDescending;
            }
            return CGRectGetMidX(ra) < CGRectGetMidX(rb) ? NSOrderedAscending : NSOrderedDescending;
        }
        return CGRectGetMinY(ra) < CGRectGetMinY(rb) ? NSOrderedAscending : NSOrderedDescending;
    }];

    return clusters;
}

#pragma mark - 2D Flood-Fill Bubble Interior Detection + Spotless Inpainting + Inscribed-Box Vietnamese Typesetting

- (nullable NSString *)renderTranslatedBlocks:(NSArray<SMTTextBlock *> *)blocks
                                    ontoImage:(UIImage *)image
                                     settings:(SMTSettingsManager *)settings {
    CGImageRef srcCG = image.CGImage;
    if (!srcCG) return nil;

    int imgW = (int)CGImageGetWidth(srcCG);
    int imgH = (int)CGImageGetHeight(srcCG);
    if (imgW <= 0 || imgH <= 0) return nil;

    NSMutableArray<SMTTextBlock *> *validBlocks = [NSMutableArray array];
    for (SMTTextBlock *b in blocks) {
        NSString *vi = [b.translatedText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (vi.length > 0) {
            b.translatedText = settings.uppercaseComicText
                ? [vi uppercaseStringWithLocale:[NSLocale localeWithLocaleIdentifier:@"vi_VN"]]
                : vi;
            [validBlocks addObject:b];
        }
    }
    if (validBlocks.count == 0) return nil;

    int bytesPerRow = imgW * 4;
    size_t bufSize = (size_t)bytesPerRow * (size_t)imgH;
    uint8_t *rgba = (uint8_t *)malloc(bufSize);
    if (!rgba) return nil;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef bmpCtx = CGBitmapContextCreate(rgba,
                                                imgW,
                                                imgH,
                                                8,
                                                bytesPerRow,
                                                cs,
                                                (uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!bmpCtx) {
        free(rgba);
        return nil;
    }

    CGContextDrawImage(bmpCtx, CGRectMake(0, 0, imgW, imgH), srcCG);

    NSUInteger n = validBlocks.count;
    SMTPreparedBlockLayout *layouts = (SMTPreparedBlockLayout *)calloc(n, sizeof(SMTPreparedBlockLayout));

    // Pass A: Erase original glyphs + run 2D Magic-Wand Flood-Fill to wipe enclosed punctuation islands & find exact inscribed rectangle!
    for (NSUInteger i = 0; i < n; i++) {
        SMTTextBlock *blk = validBlocks[i];
        CGRect ur = blk.unionRect;

        if (settings.skipOutsideBubbleSFX && blk.lineRects.count <= 1 && blk.sourceText.length <= 3) {
            int cx = MAX(2, MIN(imgW - 3, (int)CGRectGetMidX(ur)));
            int sy = MAX(2, MIN(imgH - 3, (int)MAX(2, ur.origin.y - 4)));
            const uint8_t *row = rgba + (size_t)sy * (size_t)bytesPerRow;
            const uint8_t *ref = row + cx * 4;
            int maxProbe = (int)(imgW * 0.46);
            int ls = 0, rs = 0;
            while (ls < maxProbe && (cx - ls) > 4 && smt_px_diff(row + (cx - ls) * 4, ref[0], ref[1], ref[2]) <= 38) ls++;
            while (rs < maxProbe && (cx + rs) < imgW - 4 && smt_px_diff(row + (cx + rs) * 4, ref[0], ref[1], ref[2]) <= 38) rs++;
            BOOL preEnclosed = (ls < maxProbe && (cx - ls) > 6) && (rs < maxProbe && (cx + rs) < imgW - 6);
            if (!preEnclosed) {
                layouts[i].skipBlock = YES;
                continue;
            }
        }

        CGFloat avgLineH = ur.size.height;
        NSArray<NSValue *> *rects = blk.lineRects.count > 0 ? blk.lineRects : @[[NSValue valueWithCGRect:ur]];
        if (rects.count > 0) {
            CGFloat sumH = 0.0;
            for (NSValue *rv in rects) sumH += [rv CGRectValue].size.height;
            avgLineH = MAX(10.0, sumH / (CGFloat)rects.count);
        }

        SMTIntRect *cLineRects = (SMTIntRect *)malloc(sizeof(SMTIntRect) * rects.count);
        for (NSUInteger ri = 0; ri < rects.count; ri++) {
            CGRect lr = [rects[ri] CGRectValue];
            cLineRects[ri].x = (int)lr.origin.x;
            cLineRects[ri].y = (int)lr.origin.y;
            cLineRects[ri].w = (int)lr.size.width;
            cLineRects[ri].h = (int)lr.size.height;
        }
        SMTIntRect cUnionRect = {(int)ur.origin.x, (int)ur.origin.y, (int)ur.size.width, (int)ur.size.height};
        SMTBubbleMetrics bm = smt_detect_and_clean_bubble_rgba(rgba,
                                                               imgW,
                                                               imgH,
                                                               bytesPerRow,
                                                               cUnionRect,
                                                               cLineRects,
                                                               (int)rects.count);
        free(cLineRects);

        layouts[i].unionRect = ur;
        layouts[i].avgOrigLineH = avgLineH;
        layouts[i].isDark = (bm.is_dark_bg != 0);
        layouts[i].bgR = bm.bg_r;
        layouts[i].bgG = bm.bg_g;
        layouts[i].bgB = bm.bg_b;
        layouts[i].hasClosedBubble = (bm.has_closed_bubble != 0);

        if (bm.has_closed_bubble != 0 && bm.box_w >= 24 && bm.box_h >= 16) {
            CGRect insc = CGRectMake((CGFloat)bm.box_x, (CGFloat)bm.box_y, (CGFloat)bm.box_w, (CGFloat)bm.box_h);
            layouts[i].inscribedRect = insc;
            layouts[i].bubbleLeft = (CGFloat)bm.bubble_left;
            layouts[i].bubbleRight = (CGFloat)bm.bubble_right;
            layouts[i].bubbleTop = (CGFloat)bm.bubble_top;
            layouts[i].bubbleBottom = (CGFloat)bm.bubble_bottom;
            layouts[i].anchorCX = CGRectGetMidX(insc);
            layouts[i].anchorCY = CGRectGetMidY(insc);
            layouts[i].maxBubbleW = MAX(38.0, insc.size.width);
            layouts[i].maxBubbleH = MAX(20.0, insc.size.height);
        } else {
            layouts[i].hasClosedBubble = NO;
            layouts[i].inscribedRect = ur;
            layouts[i].bubbleLeft = 4.0;
            layouts[i].bubbleRight = (CGFloat)imgW - 4.0;
            layouts[i].bubbleTop = 4.0;
            layouts[i].bubbleBottom = (CGFloat)imgH - 4.0;
            layouts[i].anchorCX = CGRectGetMidX(ur);
            layouts[i].anchorCY = CGRectGetMidY(ur);
            CGFloat capW = MIN((CGFloat)imgW * 0.82, MAX(ur.size.width * 1.26, MAX(avgLineH * 3.4, 78.0)));
            CGFloat capH = MIN((CGFloat)imgH * 0.45, MAX(ur.size.height * 1.38, avgLineH * 2.2));
            layouts[i].maxBubbleW = MAX(48.0, capW);
            layouts[i].maxBubbleH = MAX(24.0, capH);
        }
    }

    // Sub-pass A2: If 2+ distinct dialogue clauses live inside the SAME large speech bubble (separated by >1.2x line gap),
    // partition the shared bubble vertically/horizontally around their original positions so they never collapse onto one center!
    for (NSUInteger i = 0; i < n; i++) {
        if (layouts[i].skipBlock || !layouts[i].hasClosedBubble) continue;
        for (NSUInteger j = i + 1; j < n; j++) {
            if (layouts[j].skipBlock || !layouts[j].hasClosedBubble) continue;
            BOOL sameBubble = (fabs(layouts[i].bubbleLeft - layouts[j].bubbleLeft) <= 14.0 &&
                               fabs(layouts[i].bubbleRight - layouts[j].bubbleRight) <= 14.0 &&
                               fabs(layouts[i].bubbleTop - layouts[j].bubbleTop) <= 14.0 &&
                               fabs(layouts[i].bubbleBottom - layouts[j].bubbleBottom) <= 14.0);
            if (!sameBubble) continue;

            CGRect sharedInsc = CGRectIntersection(layouts[i].inscribedRect, layouts[j].inscribedRect);
            if (CGRectIsNull(sharedInsc) || sharedInsc.size.width < 24.0 || sharedInsc.size.height < 24.0) {
                sharedInsc = layouts[i].inscribedRect;
            }
            CGFloat dy = fabs(CGRectGetMidY(layouts[i].unionRect) - CGRectGetMidY(layouts[j].unionRect));
            CGFloat dx = fabs(CGRectGetMidX(layouts[i].unionRect) - CGRectGetMidX(layouts[j].unionRect));
            if (dy >= dx * 0.55) {
                NSUInteger topIdx = (CGRectGetMidY(layouts[i].unionRect) <= CGRectGetMidY(layouts[j].unionRect)) ? i : j;
                NSUInteger botIdx = (topIdx == i) ? j : i;
                CGFloat splitY = 0.5 * (CGRectGetMaxY(layouts[topIdx].unionRect) + CGRectGetMinY(layouts[botIdx].unionRect));
                splitY = MAX(CGRectGetMinY(sharedInsc) + 16.0, MIN(CGRectGetMaxY(sharedInsc) - 16.0, splitY));

                CGRect topBox = CGRectMake(sharedInsc.origin.x, sharedInsc.origin.y,
                                           sharedInsc.size.width, MAX(18.0, splitY - 2.0 - sharedInsc.origin.y));
                CGRect botBox = CGRectMake(sharedInsc.origin.x, splitY + 2.0,
                                           sharedInsc.size.width, MAX(18.0, CGRectGetMaxY(sharedInsc) - (splitY + 2.0)));
                layouts[topIdx].inscribedRect = topBox;
                layouts[topIdx].anchorCY = CGRectGetMidY(topBox);
                layouts[topIdx].maxBubbleH = topBox.size.height;

                layouts[botIdx].inscribedRect = botBox;
                layouts[botIdx].anchorCY = CGRectGetMidY(botBox);
                layouts[botIdx].maxBubbleH = botBox.size.height;
            } else {
                NSUInteger lIdx = (CGRectGetMidX(layouts[i].unionRect) <= CGRectGetMidX(layouts[j].unionRect)) ? i : j;
                NSUInteger rIdx = (lIdx == i) ? j : i;
                CGFloat splitX = 0.5 * (CGRectGetMaxX(layouts[lIdx].unionRect) + CGRectGetMinX(layouts[rIdx].unionRect));
                splitX = MAX(CGRectGetMinX(sharedInsc) + 20.0, MIN(CGRectGetMaxX(sharedInsc) - 20.0, splitX));

                CGRect leftBox = CGRectMake(sharedInsc.origin.x, sharedInsc.origin.y,
                                            MAX(24.0, splitX - 2.0 - sharedInsc.origin.x), sharedInsc.size.height);
                CGRect rightBox = CGRectMake(splitX + 2.0, sharedInsc.origin.y,
                                             MAX(24.0, CGRectGetMaxX(sharedInsc) - (splitX + 2.0)), sharedInsc.size.height);
                layouts[lIdx].inscribedRect = leftBox;
                layouts[lIdx].anchorCX = CGRectGetMidX(leftBox);
                layouts[lIdx].maxBubbleW = leftBox.size.width;

                layouts[rIdx].inscribedRect = rightBox;
                layouts[rIdx].anchorCX = CGRectGetMidX(rightBox);
                layouts[rIdx].maxBubbleW = rightBox.size.width;
            }
        }
    }

    CGImageRef cleanedCG = CGBitmapContextCreateImage(bmpCtx);
    CGContextRelease(bmpCtx);
    free(rgba);

    if (!cleanedCG) {
        free(layouts);
        return nil;
    }

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    // Upscale narrow <600px strips by 1.5x for crisp Retina Vietnamese diacritics; keep 720px+ native 1.0x for blazing speed
    fmt.scale = (imgW < 600) ? 1.5 : 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(imgW, imgH) format:fmt];

    UIImage *finalImg = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull rendererCtx) {
        CGContextRef ctx = rendererCtx.CGContext;
        [[UIImage imageWithCGImage:cleanedCG] drawInRect:CGRectMake(0, 0, imgW, imgH)];

        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        para.lineBreakMode = NSLineBreakByWordWrapping;

        CGFloat *chosenSizes = (CGFloat *)calloc(n, sizeof(CGFloat));
        CGFloat *drawMaxWs = (CGFloat *)calloc(n, sizeof(CGFloat));
        CGRect *drawRects = (CGRect *)calloc(n, sizeof(CGRect));

        // Pass 1: Fit font strictly inside each speech bubble's 2D inscribed rectangle (never crosses curved borders!)
        for (NSUInteger i = 0; i < n; i++) {
            SMTPreparedBlockLayout lay = layouts[i];
            if (lay.skipBlock) continue;

            NSString *txt = validBlocks[i].translatedText;
            CGFloat boxW = lay.maxBubbleW;
            CGFloat boxH = lay.maxBubbleH;

            // Cap maximum font proportionally to artist's original glyph line height so 1-word exclamations look natural
            CGFloat naturalCap = MIN(66.0, MAX(17.0, lay.avgOrigLineH * 1.20));
            CGFloat boxCap = MIN(68.0, MAX(16.0, MIN(boxW, boxH) * 0.44));
            CGFloat maxFont = MIN(72.0, MAX(14.0, MIN(naturalCap, boxCap) * settings.fontScale));
            CGFloat minFont = 9.5;
            CGFloat chosenSize = minFont;

            for (CGFloat sz = maxFont; sz >= minFont; sz -= 1.0) {
                UIFont *f = [self comicFontOfSize:sz];
                para.lineSpacing = MAX(0.8, sz * 0.07);
                CGRect measured = [txt boundingRectWithSize:CGSizeMake(boxW, CGFLOAT_MAX)
                                                    options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                 attributes:@{NSFontAttributeName: f, NSParagraphStyleAttributeName: para}
                                                    context:nil];
                if (ceil(measured.size.width) <= boxW + 1.0 && ceil(measured.size.height) <= boxH + 1.0) {
                    chosenSize = sz;
                    break;
                }
            }

            // If still slightly taller than inscribed box at minFont, widen wrap slightly within outer bubble walls if safe
            CGFloat drawMaxW = boxW;
            if (lay.hasClosedBubble) {
                UIFont *checkF = [self comicFontOfSize:chosenSize];
                para.lineSpacing = MAX(0.8, chosenSize * 0.07);
                CGRect checkB = [txt boundingRectWithSize:CGSizeMake(drawMaxW, CGFLOAT_MAX)
                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                               attributes:@{NSFontAttributeName: checkF, NSParagraphStyleAttributeName: para}
                                                  context:nil];
                CGFloat outerSafeW = MAX(boxW, (lay.bubbleRight - lay.bubbleLeft) * 0.84);
                if (ceil(checkB.size.height) > boxH + 2.0 && outerSafeW > boxW + 4.0) {
                    drawMaxW = MIN((CGFloat)imgW - 8.0, outerSafeW);
                }
            }

            UIFont *finalFont = [self comicFontOfSize:chosenSize];
            para.lineSpacing = MAX(0.8, chosenSize * 0.07);
            CGRect textBounds = [txt boundingRectWithSize:CGSizeMake(drawMaxW, CGFLOAT_MAX)
                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                               attributes:@{NSFontAttributeName: finalFont, NSParagraphStyleAttributeName: para}
                                                  context:nil];

            CGFloat tw = ceil(textBounds.size.width) + 2.0;
            CGFloat th = ceil(textBounds.size.height) + 2.0;
            CGFloat drawX = lay.anchorCX - tw * 0.5;
            CGFloat drawY = lay.anchorCY - th * 0.5;

            if (lay.hasClosedBubble) {
                // Primary clamp: keep strictly inside inscribedRect whenever it fits; secondary clamp: outer bubble walls
                if (lay.inscribedRect.size.width + 2.0 >= tw) {
                    CGFloat minIX = CGRectGetMinX(lay.inscribedRect) - 1.0;
                    CGFloat maxIX = CGRectGetMaxX(lay.inscribedRect) + 1.0 - tw;
                    if (drawX < minIX) drawX = minIX;
                    if (drawX > maxIX) drawX = maxIX;
                } else if ((lay.bubbleRight - lay.bubbleLeft) >= tw + 8.0) {
                    CGFloat minBX = lay.bubbleLeft + 4.0;
                    CGFloat maxBX = lay.bubbleRight - 4.0 - tw;
                    if (drawX < minBX) drawX = minBX;
                    if (drawX > maxBX) drawX = maxBX;
                }

                if (lay.inscribedRect.size.height + 2.0 >= th) {
                    CGFloat minIY = CGRectGetMinY(lay.inscribedRect) - 1.0;
                    CGFloat maxIY = CGRectGetMaxY(lay.inscribedRect) + 1.0 - th;
                    if (drawY < minIY) drawY = minIY;
                    if (drawY > maxIY) drawY = maxIY;
                } else if ((lay.bubbleBottom - lay.bubbleTop) >= th + 6.0) {
                    CGFloat minBY = lay.bubbleTop + 3.0;
                    CGFloat maxBY = lay.bubbleBottom - 3.0 - th;
                    if (drawY < minBY) drawY = minBY;
                    if (drawY > maxBY) drawY = maxBY;
                }
            }

            if (drawX < 3.0) drawX = 3.0;
            if (drawX + tw > imgW - 3.0) drawX = MAX(3.0, imgW - 3.0 - tw);
            if (drawY < 3.0) drawY = 3.0;
            if (drawY + th > imgH - 3.0) drawY = MAX(3.0, imgH - 3.0 - th);

            chosenSizes[i] = chosenSize;
            drawMaxWs[i] = drawMaxW;
            drawRects[i] = CGRectMake(drawX, drawY, tw, th);
        }

        // Pass 2: Pairwise Anti-Overlap Collision Resolver (prevents adjacent/double bubbles from ever drawing text on top of each other!)
        for (int pass = 0; pass < 3; pass++) {
            BOOL hadOverlap = NO;
            for (NSUInteger i = 0; i < n; i++) {
                if (layouts[i].skipBlock) continue;
                for (NSUInteger j = i + 1; j < n; j++) {
                    if (layouts[j].skipBlock) continue;
                    CGRect paddedI = CGRectInset(drawRects[i], -3.0, -2.0);
                    if (!CGRectIntersectsRect(paddedI, drawRects[j])) continue;
                    hadOverlap = YES;

                    // Shrink font slightly on both colliding blocks first so long Vietnamese phrases compact cleanly
                    NSUInteger pair[2] = {i, j};
                    for (int pk = 0; pk < 2; pk++) {
                        NSUInteger idx = pair[pk];
                        if (chosenSizes[idx] > 12.0) {
                            chosenSizes[idx] = MAX(11.5, floor(chosenSizes[idx] * 0.88));
                            UIFont *sf = [self comicFontOfSize:chosenSizes[idx]];
                            para.lineSpacing = MAX(1.0, chosenSizes[idx] * 0.08);
                            CGRect sb = [validBlocks[idx].translatedText boundingRectWithSize:CGSizeMake(drawMaxWs[idx], CGFLOAT_MAX)
                                                                                      options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                                                   attributes:@{NSFontAttributeName: sf, NSParagraphStyleAttributeName: para}
                                                                                      context:nil];
                            CGFloat ntw = ceil(sb.size.width) + 4.0;
                            CGFloat nth = ceil(sb.size.height) + 2.0;
                            CGFloat ndx = CGRectGetMidX(drawRects[idx]) - ntw * 0.5;
                            CGFloat ndy = CGRectGetMidY(drawRects[idx]) - nth * 0.5;
                            drawRects[idx] = CGRectMake(MAX(4.0, MIN((CGFloat)imgW - 4.0 - ntw, ndx)),
                                                        MAX(4.0, MIN((CGFloat)imgH - 4.0 - nth, ndy)),
                                                        ntw, nth);
                        }
                    }

                    if (!CGRectIntersectsRect(CGRectInset(drawRects[i], -2.0, -2.0), drawRects[j])) continue;

                    CGFloat dyOrig = fabs(CGRectGetMidY(layouts[i].unionRect) - CGRectGetMidY(layouts[j].unionRect));
                    CGFloat dxOrig = fabs(CGRectGetMidX(layouts[i].unionRect) - CGRectGetMidX(layouts[j].unionRect));
                    if (dyOrig >= dxOrig * 0.45) {
                        NSUInteger upper = (CGRectGetMidY(layouts[i].unionRect) <= CGRectGetMidY(layouts[j].unionRect)) ? i : j;
                        NSUInteger lower = (upper == i) ? j : i;
                        CGFloat overlapY = (CGRectGetMaxY(drawRects[upper]) + 3.0) - CGRectGetMinY(drawRects[lower]);
                        if (overlapY > 0) {
                            drawRects[upper].origin.y = MAX(3.0, drawRects[upper].origin.y - ceil(overlapY * 0.5));
                            drawRects[lower].origin.y = MIN((CGFloat)imgH - 3.0 - drawRects[lower].size.height,
                                                            drawRects[lower].origin.y + ceil(overlapY * 0.5));
                        }
                    } else {
                        NSUInteger leftIdx = (CGRectGetMidX(layouts[i].unionRect) <= CGRectGetMidX(layouts[j].unionRect)) ? i : j;
                        NSUInteger rightIdx = (leftIdx == i) ? j : i;
                        CGFloat overlapX = (CGRectGetMaxX(drawRects[leftIdx]) + 4.0) - CGRectGetMinX(drawRects[rightIdx]);
                        if (overlapX > 0) {
                            drawRects[leftIdx].origin.x = MAX(3.0, drawRects[leftIdx].origin.x - ceil(overlapX * 0.5));
                            drawRects[rightIdx].origin.x = MIN((CGFloat)imgW - 3.0 - drawRects[rightIdx].size.width,
                                                               drawRects[rightIdx].origin.x + ceil(overlapX * 0.5));
                        }
                    }

                    // Keep closed-bubble text strictly inside its own bubble walls even after anti-overlap adjustment
                    for (int pk = 0; pk < 2; pk++) {
                        NSUInteger idx = pair[pk];
                        if (!layouts[idx].hasClosedBubble) continue;
                        CGRect dr = drawRects[idx];
                        if ((layouts[idx].bubbleRight - layouts[idx].bubbleLeft) >= dr.size.width + 8.0) {
                            dr.origin.x = MAX(layouts[idx].bubbleLeft + 4.0, MIN(layouts[idx].bubbleRight - 4.0 - dr.size.width, dr.origin.x));
                        }
                        if ((layouts[idx].bubbleBottom - layouts[idx].bubbleTop) >= dr.size.height + 6.0) {
                            dr.origin.y = MAX(layouts[idx].bubbleTop + 3.0, MIN(layouts[idx].bubbleBottom - 3.0 - dr.size.height, dr.origin.y));
                        }
                        drawRects[idx] = dr;
                    }
                }
            }
            if (!hadOverlap) break;
        }

        // Pass 3: Render stroke + fill cleanly
        for (NSUInteger i = 0; i < n; i++) {
            SMTPreparedBlockLayout lay = layouts[i];
            if (lay.skipBlock) continue;

            NSString *txt = validBlocks[i].translatedText;
            CGFloat chosenSize = chosenSizes[i];
            CGRect drawRect = drawRects[i];
            UIFont *finalFont = [self comicFontOfSize:chosenSize];
            para.lineSpacing = MAX(1.0, chosenSize * 0.08);

            UIColor *fillColor = lay.isDark
                ? [UIColor whiteColor]
                : [UIColor colorWithRed:0.07 green:0.07 blue:0.09 alpha:1.0];
            UIColor *strokeColor = lay.isDark
                ? [UIColor colorWithRed:0.04 green:0.04 blue:0.06 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.98];
            CGFloat strokePct = lay.isDark ? 20.0 : 15.0;

            CGContextSaveGState(ctx);
            CGContextSetLineJoin(ctx, kCGLineJoinRound);
            CGContextSetLineCap(ctx, kCGLineCapRound);
            [txt drawWithRect:drawRect
                      options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                   attributes:@{
                       NSFontAttributeName: finalFont,
                       NSParagraphStyleAttributeName: para,
                       NSStrokeWidthAttributeName: @(strokePct),
                       NSStrokeColorAttributeName: strokeColor,
                       NSForegroundColorAttributeName: strokeColor
                   }
                      context:nil];

            [txt drawWithRect:drawRect
                      options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                   attributes:@{
                       NSFontAttributeName: finalFont,
                       NSParagraphStyleAttributeName: para,
                       NSForegroundColorAttributeName: fillColor
                   }
                      context:nil];
            CGContextRestoreGState(ctx);
        }

        free(chosenSizes);
        free(drawMaxWs);
        free(drawRects);
    }];

    CGImageRelease(cleanedCG);
    free(layouts);

    CGFloat jpgQuality = (imgW >= 600) ? 0.84 : 0.88;
    NSData *jpgData = UIImageJPEGRepresentation(finalImg, jpgQuality);
    if (!jpgData) return nil;
    NSString *b64 = [jpgData base64EncodedStringWithOptions:0];
    return [@"data:image/jpeg;base64," stringByAppendingString:b64];
}

#pragma mark - Full End-to-End Image Pipeline

- (void)processMangaImageWithParams:(NSDictionary *)params
                            cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                         completion:(void (^)(NSDictionary *result))completion {
    NSString *imageURL = [params[@"imageUrl"] isKindOfClass:[NSString class]] ? params[@"imageUrl"] : nil;
    NSString *base64Data = [params[@"imageBase64"] isKindOfClass:[NSString class]] ? params[@"imageBase64"] : nil;
    NSString *pageURL = [params[@"pageUrl"] isKindOfClass:[NSString class]] ? params[@"pageUrl"] : nil;
    NSString *userAgent = [params[@"userAgent"] isKindOfClass:[NSString class]] ? params[@"userAgent"] : nil;
    NSString *rawComicId = [params[@"comicId"] isKindOfClass:[NSString class]] ? params[@"comicId"] : nil;
    NSString *comicTitle = [params[@"comicTitle"] isKindOfClass:[NSString class]] ? params[@"comicTitle"] : nil;
    NSString *rawChapterId = [params[@"chapterId"] isKindOfClass:[NSString class]] ? params[@"chapterId"] : nil;
    NSInteger pageIndex = [params[@"pageIndex"] respondsToSelector:@selector(integerValue)] ? [params[@"pageIndex"] integerValue] : 0;
    NSString *explicitPageId = [params[@"pageId"] isKindOfClass:[NSString class]] ? params[@"pageId"] : nil;
    BOOL skipCache = [params[@"forceRefresh"] boolValue];

    // Snapshot immutable settings so concurrent tasks never race on shared singleton properties
    SMTSettingsManager *settings = [[SMTSettingsManager shared] snapshotCopy];

    NSString *normComicId = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChapterId = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    NSString *canonPageId = [SMTContextStore canonicalPageIdForChapterId:normChapterId
                                                               pageIndex:pageIndex
                                                          explicitPageId:explicitPageId];
    SMTStoryContext *initialStory = [[SMTContextStore shared] storyContextForComicId:normComicId
                                                                          comicTitle:comicTitle
                                                                             pageURL:pageURL];

    // Full SHA-256 hash on Base64/Canvas payloads eliminates 128-char JPEG header collisions across pages!
    NSString *imageID = nil;
    if (imageURL.length > 0) {
        imageID = imageURL;
    } else if (base64Data.length > 0) {
        imageID = [@"b64_" stringByAppendingString:[SMTImageCache sha256:base64Data]];
    } else {
        imageID = canonPageId;
    }

    NSString *cacheKey = [SMTImageCache cacheKeyForImageID:imageID
                                                   comicId:normComicId
                                                 chapterId:normChapterId
                                        contextFingerprint:[initialStory contextFingerprint]
                                                  settings:settings];

    if (!skipCache) {
        NSString *cached = [[SMTImageCache shared] cachedDataURLForKey:cacheKey];
        if (cached.length > 0) {
            completion(@{
                @"ok": @YES,
                @"cached": @YES,
                @"pageId": canonPageId,
                @"comicId": normComicId,
                @"chapterId": normChapterId,
                @"pageIndex": @(pageIndex),
                @"dataUrl": cached,
                @"blocksCount": @(1)
            });
            return;
        }
    }

    [[SMTTranslatorService shared] fetchImageWithURL:imageURL
                                          base64Data:base64Data
                                             pageURL:pageURL
                                           userAgent:userAgent
                                             cookies:cookies
                                          completion:^(UIImage * _Nullable image, NSString * _Nullable error) {
        if (!image) {
            completion(@{
                @"ok": @NO,
                @"pageId": canonPageId,
                @"comicId": normComicId,
                @"chapterId": normChapterId,
                @"pageIndex": @(pageIndex),
                @"error": error ?: @"Không tải được ảnh."
            });
            return;
        }

        dispatch_async(self->_workQueue, ^{
            SMTEngineMode mode = settings.engineMode;
            if (mode == SMTEngineModeFullAIVision && [settings hasActiveAIApiKey]) {
                SMTPageTranslationContext *pageCtx = [[SMTContextStore shared] preparePageContextForComicId:normComicId
                                                                                                 comicTitle:comicTitle
                                                                                                  chapterId:normChapterId
                                                                                                  pageIndex:pageIndex
                                                                                             explicitPageId:canonPageId
                                                                                                    pageURL:pageURL
                                                                                                   settings:settings];
                [[SMTTranslatorService shared] detectAndTranslateImageWithAIVision:image
                                                                       pageContext:pageCtx
                                                                          settings:settings
                                                                        completion:^(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable vErr) {
                    if (!blocks) {
                        completion(@{
                            @"ok": @NO,
                            @"pageId": canonPageId,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": @(pageIndex),
                            @"error": vErr ?: @"Lỗi AI Vision."
                        });
                        return;
                    }
                    if (blocks.count == 0) {
                        completion(@{
                            @"ok": @YES,
                            @"noText": @YES,
                            @"pageId": canonPageId,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": @(pageIndex),
                            @"blocksCount": @(0)
                        });
                        return;
                    }
                    NSString *rendered = [self renderTranslatedBlocks:blocks ontoImage:image settings:settings];
                    if (rendered.length > 0) {
                        [[SMTImageCache shared] storeDataURL:rendered forKey:cacheKey];
                        completion(@{
                            @"ok": @YES,
                            @"pageId": canonPageId,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": @(pageIndex),
                            @"dataUrl": rendered,
                            @"blocksCount": @(blocks.count)
                        });
                    } else {
                        completion(@{
                            @"ok": @YES,
                            @"noText": @YES,
                            @"pageId": canonPageId,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": @(pageIndex),
                            @"blocksCount": @(0)
                        });
                    }
                }];
                return;
            }

            // Hybrid AI (Grok / Gemini / Custom) or Free Google: Run A12Z Neural Engine Vision OCR first
            NSArray<SMTTextBlock *> *ocrBlocks = [self detectTextBlocksInImage:image settings:settings];
            if (ocrBlocks.count == 0) {
                completion(@{
                    @"ok": @YES,
                    @"noText": @YES,
                    @"pageId": canonPageId,
                    @"comicId": normComicId,
                    @"chapterId": normChapterId,
                    @"pageIndex": @(pageIndex),
                    @"blocksCount": @(0)
                });
                return;
            }

            // Snapshot isolated Story Context + 1-2 preceding pages' Sliding Window right before LLM call
            SMTPageTranslationContext *pageCtx = [[SMTContextStore shared] preparePageContextForComicId:normComicId
                                                                                             comicTitle:comicTitle
                                                                                              chapterId:normChapterId
                                                                                              pageIndex:pageIndex
                                                                                         explicitPageId:canonPageId
                                                                                                pageURL:pageURL
                                                                                               settings:settings];

            [[SMTTranslatorService shared] translateBlocks:ocrBlocks
                                               pageContext:pageCtx
                                                  settings:settings
                                                completion:^(BOOL success, NSString * _Nullable tErr) {
                if (!success) {
                    completion(@{
                        @"ok": @NO,
                        @"pageId": canonPageId,
                        @"comicId": normComicId,
                        @"chapterId": normChapterId,
                        @"pageIndex": @(pageIndex),
                        @"error": tErr ?: @"Dịch văn bản thất bại."
                    });
                    return;
                }
                dispatch_async(self->_workQueue, ^{
                    NSString *rendered = [self renderTranslatedBlocks:ocrBlocks ontoImage:image settings:settings];
                    if (rendered.length > 0) {
                        [[SMTImageCache shared] storeDataURL:rendered forKey:cacheKey];
                        completion(@{
                            @"ok": @YES,
                            @"pageId": canonPageId,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": @(pageIndex),
                            @"dataUrl": rendered,
                            @"blocksCount": @(ocrBlocks.count)
                        });
                    } else {
                        completion(@{
                            @"ok": @YES,
                            @"noText": @YES,
                            @"pageId": canonPageId,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": @(pageIndex),
                            @"blocksCount": @(0)
                        });
                    }
                });
            }];
        });
    }];
}

#pragma mark - Turbo Multi-Page Batch Pipeline (Parallel OCR + 1 Unified AI Request + Parallel Render)

- (void)processMangaImageBatchWithParams:(NSDictionary *)params
                                 cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                              completion:(void (^)(NSDictionary *result))completion {
    NSArray *items = [params[@"items"] isKindOfClass:[NSArray class]] ? params[@"items"] : @[];
    if (items.count == 0) {
        completion(@{@"ok": @YES, @"results": @[]});
        return;
    }

    NSString *pageURL = [params[@"pageUrl"] isKindOfClass:[NSString class]] ? params[@"pageUrl"] : nil;
    NSString *userAgent = [params[@"userAgent"] isKindOfClass:[NSString class]] ? params[@"userAgent"] : nil;
    NSString *rawComicId = [params[@"comicId"] isKindOfClass:[NSString class]] ? params[@"comicId"] : nil;
    NSString *comicTitle = [params[@"comicTitle"] isKindOfClass:[NSString class]] ? params[@"comicTitle"] : nil;
    NSString *rawChapterId = [params[@"chapterId"] isKindOfClass:[NSString class]] ? params[@"chapterId"] : nil;
    BOOL skipCache = [params[@"forceRefresh"] boolValue];

    SMTSettingsManager *settings = [[SMTSettingsManager shared] snapshotCopy];

    // If Full Multimodal AI Vision is selected, process items sequentially via single-image Vision pipeline
    if (settings.engineMode == SMTEngineModeFullAIVision && [settings hasActiveAIApiKey]) {
        NSMutableArray *seqResults = [NSMutableArray arrayWithCapacity:items.count];
        [self processSequentialVisionItems:items
                                   atIndex:0
                              sharedParams:params
                                   cookies:cookies
                               accResults:seqResults
                                completion:^{
            completion(@{@"ok": @YES, @"results": seqResults});
        }];
        return;
    }

    NSString *normComicId = [SMTContextStore normalizeComicId:rawComicId fallbackPageURL:pageURL];
    NSString *normChapterId = [SMTContextStore normalizeChapterId:rawChapterId fallbackPageURL:pageURL];
    SMTStoryContext *initialStory = [[SMTContextStore shared] storyContextForComicId:normComicId
                                                                          comicTitle:comicTitle
                                                                             pageURL:pageURL];
    NSString *ctxFp = [initialStory contextFingerprint];

    NSUInteger count = items.count;
    NSMutableArray *finalResults = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSString *> *canonPageIds = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *pageIndices = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSString *> *cacheKeys = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray *downloadedImages = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray *detectedBlocksPerItem = [NSMutableArray arrayWithCapacity:count];

    for (NSUInteger i = 0; i < count; i++) {
        [finalResults addObject:[NSNull null]];
        [downloadedImages addObject:[NSNull null]];
        [detectedBlocksPerItem addObject:[NSNull null]];

        NSDictionary *it = [items[i] isKindOfClass:[NSDictionary class]] ? items[i] : @{};
        NSInteger pIdx = [it[@"pageIndex"] respondsToSelector:@selector(integerValue)] ? [it[@"pageIndex"] integerValue] : (NSInteger)i;
        NSString *expPid = [it[@"pageId"] isKindOfClass:[NSString class]] ? it[@"pageId"] : nil;
        NSString *cPid = [SMTContextStore canonicalPageIdForChapterId:normChapterId pageIndex:pIdx explicitPageId:expPid];
        [canonPageIds addObject:cPid];
        [pageIndices addObject:@(pIdx)];

        NSString *imgURL = [it[@"imageUrl"] isKindOfClass:[NSString class]] ? it[@"imageUrl"] : nil;
        NSString *b64 = [it[@"imageBase64"] isKindOfClass:[NSString class]] ? it[@"imageBase64"] : nil;
        NSString *imgID = imgURL.length > 0 ? imgURL : (b64.length > 0 ? [@"b64_" stringByAppendingString:[SMTImageCache sha256:b64]] : cPid);
        NSString *cKey = [SMTImageCache cacheKeyForImageID:imgID
                                                   comicId:normComicId
                                                 chapterId:normChapterId
                                        contextFingerprint:ctxFp
                                                  settings:settings];
        [cacheKeys addObject:cKey];

        if (!skipCache) {
            NSString *cached = [[SMTImageCache shared] cachedDataURLForKey:cKey];
            if (cached.length > 0) {
                finalResults[i] = @{
                    @"ok": @YES,
                    @"cached": @YES,
                    @"pageId": cPid,
                    @"comicId": normComicId,
                    @"chapterId": normChapterId,
                    @"pageIndex": @(pIdx),
                    @"dataUrl": cached,
                    @"blocksCount": @(1)
                };
            }
        }
    }

    // Stage 1: Parallel image download + Parallel A12Z Neural Engine Vision OCR
    dispatch_group_t ocrGroup = dispatch_group_create();
    NSLock *stageLock = [[NSLock alloc] init];

    for (NSUInteger i = 0; i < count; i++) {
        if (finalResults[i] != [NSNull null]) continue;

        NSDictionary *it = [items[i] isKindOfClass:[NSDictionary class]] ? items[i] : @{};
        NSString *imgURL = [it[@"imageUrl"] isKindOfClass:[NSString class]] ? it[@"imageUrl"] : nil;
        NSString *b64 = [it[@"imageBase64"] isKindOfClass:[NSString class]] ? it[@"imageBase64"] : nil;
        NSString *cPid = canonPageIds[i];
        NSNumber *pIdxNum = pageIndices[i];

        dispatch_group_enter(ocrGroup);
        [[SMTTranslatorService shared] fetchImageWithURL:imgURL
                                              base64Data:b64
                                                 pageURL:pageURL
                                               userAgent:userAgent
                                                 cookies:cookies
                                              completion:^(UIImage * _Nullable image, NSString * _Nullable error) {
            if (!image) {
                [stageLock lock];
                finalResults[i] = @{
                    @"ok": @NO,
                    @"pageId": cPid,
                    @"comicId": normComicId,
                    @"chapterId": normChapterId,
                    @"pageIndex": pIdxNum,
                    @"error": error ?: @"Không tải được ảnh."
                };
                [stageLock unlock];
                dispatch_group_leave(ocrGroup);
                return;
            }

            dispatch_async(self->_workQueue, ^{
                NSArray<SMTTextBlock *> *ocrBlocks = [self detectTextBlocksInImage:image settings:settings];
                [stageLock lock];
                if (ocrBlocks.count == 0) {
                    finalResults[i] = @{
                        @"ok": @YES,
                        @"noText": @YES,
                        @"pageId": cPid,
                        @"comicId": normComicId,
                        @"chapterId": normChapterId,
                        @"pageIndex": pIdxNum,
                        @"blocksCount": @(0)
                    };
                } else {
                    downloadedImages[i] = image;
                    detectedBlocksPerItem[i] = ocrBlocks;
                }
                [stageLock unlock];
                dispatch_group_leave(ocrGroup);
            });
        }];
    }

    // Stage 2: One Single Batched AI Request for all text-bearing pages in this chunk
    dispatch_group_notify(ocrGroup, self->_workQueue, ^{
        NSMutableArray<SMTBatchPageUnit *> *unitsToTranslate = [NSMutableArray array];
        NSMutableArray<NSNumber *> *unitItemIndices = [NSMutableArray array];

        for (NSUInteger i = 0; i < count; i++) {
            if ([detectedBlocksPerItem[i] isKindOfClass:[NSArray class]]) {
                SMTPageTranslationContext *pCtx = [[SMTContextStore shared] preparePageContextForComicId:normComicId
                                                                                              comicTitle:comicTitle
                                                                                               chapterId:normChapterId
                                                                                               pageIndex:[pageIndices[i] integerValue]
                                                                                          explicitPageId:canonPageIds[i]
                                                                                                 pageURL:pageURL
                                                                                                settings:settings];
                SMTBatchPageUnit *unit = [[SMTBatchPageUnit alloc] init];
                unit.pageContext = pCtx;
                unit.blocks = detectedBlocksPerItem[i];
                [unitsToTranslate addObject:unit];
                [unitItemIndices addObject:@(i)];
            }
        }

        if (unitsToTranslate.count == 0) {
            completion(@{@"ok": @YES, @"results": finalResults});
            return;
        }

        [[SMTTranslatorService shared] translateBatchPageUnits:unitsToTranslate
                                                      settings:settings
                                                    completion:^(BOOL success, NSString * _Nullable tErr) {
            if (!success) {
                for (NSNumber *idxNum in unitItemIndices) {
                    NSUInteger idx = [idxNum unsignedIntegerValue];
                    finalResults[idx] = @{
                        @"ok": @NO,
                        @"pageId": canonPageIds[idx],
                        @"comicId": normComicId,
                        @"chapterId": normChapterId,
                        @"pageIndex": pageIndices[idx],
                        @"error": tErr ?: @"Dịch lô trang thất bại."
                    };
                }
                completion(@{@"ok": @NO, @"error": tErr ?: @"Dịch lô trang thất bại.", @"results": finalResults});
                return;
            }

            // Stage 3: Parallel C Harmonic Inpainting + Vietnamese Typesetting across A12Z cores
            dispatch_group_t renderGroup = dispatch_group_create();
            for (NSUInteger uIdx = 0; uIdx < unitsToTranslate.count; uIdx++) {
                NSUInteger itemIdx = [unitItemIndices[uIdx] unsignedIntegerValue];
                SMTBatchPageUnit *unit = unitsToTranslate[uIdx];
                UIImage *img = downloadedImages[itemIdx];
                NSString *cPid = canonPageIds[itemIdx];
                NSNumber *pIdxNum = pageIndices[itemIdx];
                NSString *cKey = cacheKeys[itemIdx];

                dispatch_group_enter(renderGroup);
                dispatch_async(self->_workQueue, ^{
                    NSString *rendered = [self renderTranslatedBlocks:unit.blocks ontoImage:img settings:settings];
                    NSDictionary *resEntry = nil;
                    if (rendered.length > 0) {
                        [[SMTImageCache shared] storeDataURL:rendered forKey:cKey];
                        resEntry = @{
                            @"ok": @YES,
                            @"pageId": cPid,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": pIdxNum,
                            @"dataUrl": rendered,
                            @"blocksCount": @(unit.blocks.count)
                        };
                    } else {
                        resEntry = @{
                            @"ok": @YES,
                            @"noText": @YES,
                            @"pageId": cPid,
                            @"comicId": normComicId,
                            @"chapterId": normChapterId,
                            @"pageIndex": pIdxNum,
                            @"blocksCount": @(0)
                        };
                    }
                    [stageLock lock];
                    finalResults[itemIdx] = resEntry;
                    [stageLock unlock];
                    dispatch_group_leave(renderGroup);
                });
            }

            dispatch_group_notify(renderGroup, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                completion(@{@"ok": @YES, @"results": finalResults});
            });
        }];
    });
}

- (void)processSequentialVisionItems:(NSArray *)items
                             atIndex:(NSUInteger)idx
                        sharedParams:(NSDictionary *)sharedParams
                             cookies:(nullable NSArray<NSHTTPCookie *> *)cookies
                          accResults:(NSMutableArray *)accResults
                          completion:(void (^)(void))completion {
    if (idx >= items.count) {
        completion();
        return;
    }
    NSDictionary *it = [items[idx] isKindOfClass:[NSDictionary class]] ? items[idx] : @{};
    NSMutableDictionary *merged = [sharedParams mutableCopy];
    [merged removeObjectForKey:@"items"];
    [merged addEntriesFromDictionary:it];

    [self processMangaImageWithParams:merged cookies:cookies completion:^(NSDictionary *result) {
        [accResults addObject:(result ?: @{@"ok": @NO})];
        [self processSequentialVisionItems:items
                                   atIndex:idx + 1
                              sharedParams:sharedParams
                                   cookies:cookies
                                accResults:accResults
                                completion:completion];
    }];
}

@end
