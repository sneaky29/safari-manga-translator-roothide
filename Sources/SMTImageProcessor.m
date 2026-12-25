#import "SMTImageProcessor.h"
#import "SMTTranslatorService.h"
#import "SMTInpaint.h"
#import "SMTComicFontData.h"
#import <Vision/Vision.h>
#import <CoreText/CoreText.h>

typedef struct {
    CGRect rect;
    BOOL isDark;
    uint8_t bgR;
    uint8_t bgG;
    uint8_t bgB;
    CGFloat maxBubbleW;
    CGFloat maxBubbleH;
} SMTPreparedBlockLayout;

@interface SMTOCRLine : NSObject
@property (nonatomic, assign) CGRect rect;
@property (nonatomic, copy) NSString *text;
@end

@implementation SMTOCRLine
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
        [low containsString:@"toonkor"] || [low containsString:@"rawkuma"] || [low containsString:@"baozimh"] ||
        [low containsString:@".com"] || [low containsString:@".net"] || [low containsString:@".org"]) {
        return YES;
    }
    // Check if string has at least one letter/CJK/Hangul character (ignore pure punctuation/numbers like "12" page numbers if tiny, or "...")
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

#pragma mark - Tiled Apple Vision OCR + Speech Bubble Clustering

- (NSArray<SMTTextBlock *> *)detectTextBlocksInImage:(UIImage *)image
                                            settings:(SMTSettingsManager *)settings {
    CGImageRef fullCG = image.CGImage;
    if (!fullCG) return @[];

    size_t imgW = CGImageGetWidth(fullCG);
    size_t imgH = CGImageGetHeight(fullCG);
    if (imgW < 60 || imgH < 60) return @[];

    // Slice tall webtoon strips so Vision OCR preserves full glyph sharpness
    NSMutableArray<NSValue *> *tiles = [NSMutableArray array];
    if (imgH > 2200 && imgH > (size_t)(imgW * 2.2)) {
        size_t tileH = MIN((size_t)2000, (size_t)(imgW * 2.15));
        if (tileH < 900) tileH = 900;
        size_t overlap = 200;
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
                if (!top || top.confidence < 0.28) continue;
                if ([SMTImageProcessor isNoiseOrWatermark:top.string]) continue;

                CGRect bb = obs.boundingBox; // normalized bottom-left
                CGFloat px = tileR.origin.x + bb.origin.x * tileR.size.width;
                CGFloat py = tileR.origin.y + (1.0 - bb.origin.y - bb.size.height) * tileR.size.height;
                CGFloat pw = bb.size.width * tileR.size.width;
                CGFloat ph = bb.size.height * tileR.size.height;
                if (pw < 8 || ph < 9) continue;

                CGRect lineRect = CGRectIntegral(CGRectMake(px, py, pw, ph));

                // Deduplicate tile overlap seams
                BOOL dup = NO;
                for (SMTOCRLine *existing in rawLines) {
                    if ([SMTImageProcessor iouRect:lineRect rect:existing.rect] > 0.42) {
                        dup = YES;
                        break;
                    }
                }
                if (!dup) {
                    SMTOCRLine *line = [[SMTOCRLine alloc] init];
                    line.rect = lineRect;
                    line.text = [top.string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    [rawLines addObject:line];
                }
            }
        }
    }

    if (rawLines.count == 0) return @[];

    // Sort top-to-bottom
    [rawLines sortUsingComparator:^NSComparisonResult(SMTOCRLine *a, SMTOCRLine *b) {
        if (fabs(a.rect.origin.y - b.rect.origin.y) > 6.0) {
            return a.rect.origin.y < b.rect.origin.y ? NSOrderedAscending : NSOrderedDescending;
        }
        return a.rect.origin.x < b.rect.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];

    // Cluster nearby lines belonging to the same speech bubble or sign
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

                CGFloat avgLineH = 0;
                for (SMTOCRLine *l in clusterLines[i]) avgLineH += l.rect.size.height;
                for (SMTOCRLine *l in clusterLines[j]) avgLineH += l.rect.size.height;
                avgLineH /= (CGFloat)(clusterLines[i].count + clusterLines[j].count);

                // Vertical distance between boxes
                CGFloat vGap = 0;
                if (CGRectGetMaxY(ra) < CGRectGetMinY(rb)) vGap = CGRectGetMinY(rb) - CGRectGetMaxY(ra);
                else if (CGRectGetMaxY(rb) < CGRectGetMinY(ra)) vGap = CGRectGetMinY(ra) - CGRectGetMaxY(rb);

                // Horizontal overlap and center alignment
                CGFloat overlapX = MIN(CGRectGetMaxX(ra), CGRectGetMaxX(rb)) - MAX(CGRectGetMinX(ra), CGRectGetMinX(rb));
                CGFloat minW = MIN(ra.size.width, rb.size.width);
                CGFloat maxW = MAX(ra.size.width, rb.size.width);
                CGFloat centerDistX = fabs(CGRectGetMidX(ra) - CGRectGetMidX(rb));

                BOOL sameBubble = (vGap <= avgLineH * 1.25) &&
                                  ((overlapX >= minW * 0.25) || (centerDistX <= maxW * 0.55 && overlapX >= -avgLineH * 0.8));

                if (sameBubble) {
                    clusters[i].unionRect = CGRectUnion(ra, rb);
                    [clusters[i].lineRects addObjectsFromArray:clusters[j].lineRects];
                    [clusterLines[i] addObjectsFromArray:clusterLines[j]];
                    [clusters removeObjectAtIndex:j];
                    [clusterLines removeObjectAtIndex:j];
                    mergedAny = YES;
                    break;
                }
            }
            if (mergedAny) break;
        }
    }

    // Assemble ordered sourceText per bubble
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

    return clusters;
}

#pragma mark - Inpainting + Bubble Interior Probing + 2-Pass Vietnamese Comic Typesetting

static inline int smt_color_diff(const uint8_t *px, uint8_t r, uint8_t g, uint8_t b) {
    int dr = abs((int)px[0] - (int)r);
    int dg = abs((int)px[1] - (int)g);
    int db = abs((int)px[2] - (int)b);
    int m = dr > dg ? dr : dg;
    return m > db ? m : db;
}

- (nullable NSString *)renderTranslatedBlocks:(NSArray<SMTTextBlock *> *)blocks
                                    ontoImage:(UIImage *)image
                                     settings:(SMTSettingsManager *)settings {
    CGImageRef srcCG = image.CGImage;
    if (!srcCG) return nil;

    int imgW = (int)CGImageGetWidth(srcCG);
    int imgH = (int)CGImageGetHeight(srcCG);
    if (imgW <= 0 || imgH <= 0) return nil;

    // Filter blocks that actually have non-empty Vietnamese text
    NSMutableArray<SMTTextBlock *> *validBlocks = [NSMutableArray array];
    for (SMTTextBlock *b in blocks) {
        NSString *vi = [b.translatedText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (vi.length > 0) {
            b.translatedText = settings.uppercaseComicText ? [vi uppercaseStringWithLocale:[NSLocale localeWithLocaleIdentifier:@"vi_VN"]] : vi;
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
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!bmpCtx) {
        free(rgba);
        return nil;
    }

    CGContextDrawImage(bmpCtx, CGRectMake(0, 0, imgW, imgH), srcCG);

    NSUInteger n = validBlocks.count;
    SMTPreparedBlockLayout *layouts = (SMTPreparedBlockLayout *)calloc(n, sizeof(SMTPreparedBlockLayout));

    // Step 1: Surgically clean every tight lineRect in C
    for (NSUInteger i = 0; i < n; i++) {
        SMTTextBlock *blk = validBlocks[i];
        SMTRegionStyle repStyle = {255, 255, 255, 0};
        BOOL gotStyle = NO;

        NSArray<NSValue *> *rects = blk.lineRects.count > 0 ? blk.lineRects : @[[NSValue valueWithCGRect:blk.unionRect]];
        for (NSValue *rv in rects) {
            CGRect lr = [rv CGRectValue];
            SMTRegionStyle st = smt_clean_text_region_rgba(rgba,
                                                           imgW,
                                                           imgH,
                                                           bytesPerRow,
                                                           (int)lr.origin.x,
                                                           (int)lr.origin.y,
                                                           (int)lr.size.width,
                                                           (int)lr.size.height);
            if (!gotStyle) {
                repStyle = st;
                gotStyle = YES;
            }
        }

        // Step 2: Probe actual speech-bubble/sign horizontal & vertical interior clear space around center
        CGRect ur = blk.unionRect;
        int cx = (int)CGRectGetMidX(ur);
        int cy = (int)CGRectGetMidY(ur);
        cx = MAX(0, MIN(imgW - 1, cx));
        cy = MAX(0, MIN(imgH - 1, cy));

        int maxProbeX = (int)(imgW * 0.44);
        int leftSpan = 0;
        const uint8_t *midRow = rgba + (size_t)cy * (size_t)bytesPerRow;
        while (leftSpan < maxProbeX && (cx - leftSpan) > 2) {
            const uint8_t *px = midRow + (cx - leftSpan) * 4;
            if (smt_color_diff(px, repStyle.bg_r, repStyle.bg_g, repStyle.bg_b) > 34) break;
            leftSpan++;
        }
        int rightSpan = 0;
        while (rightSpan < maxProbeX && (cx + rightSpan) < imgW - 2) {
            const uint8_t *px = midRow + (cx + rightSpan) * 4;
            if (smt_color_diff(px, repStyle.bg_r, repStyle.bg_g, repStyle.bg_b) > 34) break;
            rightSpan++;
        }

        int maxProbeY = (int)(imgH * 0.30);
        int upSpan = 0;
        while (upSpan < maxProbeY && (cy - upSpan) > 2) {
            const uint8_t *px = rgba + (size_t)(cy - upSpan) * (size_t)bytesPerRow + cx * 4;
            if (smt_color_diff(px, repStyle.bg_r, repStyle.bg_g, repStyle.bg_b) > 34) break;
            upSpan++;
        }
        int downSpan = 0;
        while (downSpan < maxProbeY && (cy + downSpan) < imgH - 2) {
            const uint8_t *px = rgba + (size_t)(cy + downSpan) * (size_t)bytesPerRow + cx * 4;
            if (smt_color_diff(px, repStyle.bg_r, repStyle.bg_g, repStyle.bg_b) > 34) break;
            downSpan++;
        }

        CGFloat symHalfW = (CGFloat)MIN(leftSpan, rightSpan) * 0.86;
        CGFloat symHalfH = (CGFloat)MIN(upSpan, downSpan) * 0.88;

        CGFloat targetW = MAX(ur.size.width * 1.06, symHalfW * 2.0);
        CGFloat capW = MIN((CGFloat)imgW * 0.86, MAX(ur.size.width * 2.4, ur.size.height * 1.55));
        if (targetW > capW) targetW = capW;
        if (targetW < MAX(ur.size.width, 72.0)) targetW = MIN((CGFloat)imgW * 0.90, MAX(ur.size.width, 72.0));

        CGFloat targetH = MAX(ur.size.height * 1.38, symHalfH * 2.0);
        CGFloat capH = MIN((CGFloat)imgH * 0.45, MAX(ur.size.height * 2.2, ur.size.width * 1.6));
        if (targetH > capH) targetH = capH;

        layouts[i].rect = ur;
        layouts[i].isDark = (repStyle.is_dark_bg != 0);
        layouts[i].bgR = repStyle.bg_r;
        layouts[i].bgG = repStyle.bg_g;
        layouts[i].bgB = repStyle.bg_b;
        layouts[i].maxBubbleW = targetW;
        layouts[i].maxBubbleH = targetH;
    }

    CGImageRef cleanedCG = CGBitmapContextCreateImage(bmpCtx);
    CGContextRelease(bmpCtx);
    free(rgba);

    if (!cleanedCG) {
        free(layouts);
        return nil;
    }

    // Step 3: Draw crisp 2-pass Vietnamese Comic Typography onto cleaned image
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(imgW, imgH) format:fmt];

    UIImage *finalImg = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull rendererCtx) {
        CGContextRef ctx = rendererCtx.CGContext;
        [[UIImage imageWithCGImage:cleanedCG] drawInRect:CGRectMake(0, 0, imgW, imgH)];

        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        para.lineBreakMode = NSLineBreakByWordWrapping;

        for (NSUInteger i = 0; i < n; i++) {
            NSString *txt = validBlocks[i].translatedText;
            SMTPreparedBlockLayout lay = layouts[i];

            CGFloat boxW = lay.maxBubbleW;
            CGFloat boxH = lay.maxBubbleH;

            CGFloat maxFont = MIN(68.0, MAX(22.0, MIN(boxW, boxH) * 0.48));
            CGFloat minFont = 13.0;
            CGFloat chosenSize = minFont;

            for (CGFloat sz = maxFont; sz >= minFont; sz -= 1.5) {
                UIFont *f = [self comicFontOfSize:sz];
                para.lineSpacing = MAX(1.0, sz * 0.08);
                NSDictionary *attrs = @{
                    NSFontAttributeName: f,
                    NSParagraphStyleAttributeName: para
                };
                CGRect measured = [txt boundingRectWithSize:CGSizeMake(boxW, CGFLOAT_MAX)
                                                    options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                 attributes:attrs
                                                    context:nil];
                if (ceil(measured.size.width) <= boxW + 2.0 && ceil(measured.size.height) <= boxH + 2.0) {
                    chosenSize = sz;
                    break;
                }
            }

            chosenSize = MAX(12.0, MIN(74.0, chosenSize * settings.fontScale));
            UIFont *finalFont = [self comicFontOfSize:chosenSize];
            para.lineSpacing = MAX(1.0, chosenSize * 0.08);

            UIColor *fillColor = lay.isDark
                ? [UIColor whiteColor]
                : [UIColor colorWithRed:0.07 green:0.07 blue:0.09 alpha:1.0];
            UIColor *strokeColor = lay.isDark
                ? [UIColor colorWithRed:0.04 green:0.04 blue:0.06 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.98];

            NSDictionary *measureAttrs = @{
                NSFontAttributeName: finalFont,
                NSParagraphStyleAttributeName: para
            };
            CGFloat drawMaxW = MIN((CGFloat)imgW - 8.0, MAX(boxW, boxW * settings.fontScale));
            CGRect textBounds = [txt boundingRectWithSize:CGSizeMake(drawMaxW, CGFLOAT_MAX)
                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                               attributes:measureAttrs
                                                  context:nil];

            CGFloat tw = ceil(textBounds.size.width) + 4.0;
            CGFloat th = ceil(textBounds.size.height) + 2.0;
            CGFloat drawX = CGRectGetMidX(lay.rect) - tw * 0.5;
            CGFloat drawY = CGRectGetMidY(lay.rect) - th * 0.5;

            // Clamp safely inside image bounds
            if (drawX < 4.0) drawX = 4.0;
            if (drawX + tw > imgW - 4.0) drawX = MAX(4.0, imgW - 4.0 - tw);
            if (drawY < 4.0) drawY = 4.0;
            if (drawY + th > imgH - 4.0) drawY = MAX(4.0, imgH - 4.0 - th);

            CGRect drawRect = CGRectMake(drawX, drawY, tw, th);
            // In UIKit NSAttributedString, positive NSStrokeWidthAttributeName = percentage of font point size (stroke-only)
            CGFloat strokePct = lay.isDark ? 20.0 : 15.0;

            // Pass 1: Outer Comic Stroke Halo (positive NSStrokeWidthAttributeName forces pure stroke)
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

            // Pass 2: Crisp Full-Thickness Inner Solid Fill on top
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
    }];

    CGImageRelease(cleanedCG);
    free(layouts);

    NSData *jpgData = UIImageJPEGRepresentation(finalImg, 0.88);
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
    BOOL skipCache = [params[@"forceRefresh"] boolValue];

    SMTSettingsManager *settings = [SMTSettingsManager shared];
    NSString *imageID = imageURL.length > 0 ? imageURL : (base64Data.length > 128 ? [base64Data substringToIndex:128] : @"inline");
    NSString *cacheKey = [SMTImageCache cacheKeyForImageID:imageID settings:settings];

    if (!skipCache) {
        NSString *cached = [[SMTImageCache shared] cachedDataURLForKey:cacheKey];
        if (cached.length > 0) {
            completion(@{@"ok": @YES, @"cached": @YES, @"dataUrl": cached, @"blocksCount": @(1)});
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
            completion(@{@"ok": @NO, @"error": error ?: @"Không tải được ảnh."});
            return;
        }

        dispatch_async(self->_workQueue, ^{
            SMTEngineMode mode = settings.engineMode;
            if (mode == SMTEngineModeFullGeminiVision && settings.geminiApiKey.length > 0) {
                [[SMTTranslatorService shared] detectAndTranslateImageWithGeminiVision:image
                                                                              settings:settings
                                                                            completion:^(NSArray<SMTTextBlock *> * _Nullable blocks, NSString * _Nullable vErr) {
                    if (!blocks) {
                        completion(@{@"ok": @NO, @"error": vErr ?: @"Lỗi Gemini Vision."});
                        return;
                    }
                    if (blocks.count == 0) {
                        completion(@{@"ok": @YES, @"noText": @YES, @"blocksCount": @(0)});
                        return;
                    }
                    NSString *rendered = [self renderTranslatedBlocks:blocks ontoImage:image settings:settings];
                    if (rendered.length > 0) {
                        [[SMTImageCache shared] storeDataURL:rendered forKey:cacheKey];
                        completion(@{@"ok": @YES, @"dataUrl": rendered, @"blocksCount": @(blocks.count)});
                    } else {
                        completion(@{@"ok": @YES, @"noText": @YES, @"blocksCount": @(0)});
                    }
                }];
                return;
            }

            // Hybrid Gemini or Free Google: Run fast on-device A12Z Neural Engine Vision OCR first
            NSArray<SMTTextBlock *> *ocrBlocks = [self detectTextBlocksInImage:image settings:settings];
            if (ocrBlocks.count == 0) {
                completion(@{@"ok": @YES, @"noText": @YES, @"blocksCount": @(0)});
                return;
            }

            [[SMTTranslatorService shared] translateBlocks:ocrBlocks
                                                  settings:settings
                                                completion:^(BOOL success, NSString * _Nullable tErr) {
                if (!success) {
                    completion(@{@"ok": @NO, @"error": tErr ?: @"Dịch văn bản thất bại."});
                    return;
                }
                dispatch_async(self->_workQueue, ^{
                    NSString *rendered = [self renderTranslatedBlocks:ocrBlocks ontoImage:image settings:settings];
                    if (rendered.length > 0) {
                        [[SMTImageCache shared] storeDataURL:rendered forKey:cacheKey];
                        completion(@{@"ok": @YES, @"dataUrl": rendered, @"blocksCount": @(ocrBlocks.count)});
                    } else {
                        completion(@{@"ok": @YES, @"noText": @YES, @"blocksCount": @(0)});
                    }
                });
            }];
        });
    }];
}

@end
