#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import "SMTModels.h"
#import "SMTContextStore.h"
#import "SMTTranslatorService.h"
#import "SMTImageProcessor.h"
#import "SMTUserScript.h"
#import "SMTBuildInfo.h"

static const char kSMTAttachedControllerKey = 0;

@interface SMTBridgeHandler : NSObject <WKScriptMessageHandlerWithReply>
+ (instancetype)shared;
- (void)attachToConfiguration:(WKWebViewConfiguration *)configuration;
@end

@implementation SMTBridgeHandler {
    NSString *_cachedScriptSource;
}

+ (instancetype)shared {
    static SMTBridgeHandler *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SMTBridgeHandler alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _cachedScriptSource = [[NSString alloc] initWithBytes:kSMTUserScriptJS
                                                       length:kSMTUserScriptJSLen
                                                     encoding:NSUTF8StringEncoding];
    }
    return self;
}

- (void)attachToConfiguration:(WKWebViewConfiguration *)configuration {
    if (!configuration || _cachedScriptSource.length == 0) return;

    WKUserContentController *ucc = configuration.userContentController;
    if (!ucc) {
        ucc = [[WKUserContentController alloc] init];
        configuration.userContentController = ucc;
    }

    if ([objc_getAssociatedObject(ucc, &kSMTAttachedControllerKey) boolValue]) {
        return;
    }
    objc_setAssociatedObject(ucc, &kSMTAttachedControllerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    @try {
        WKContentWorld *world = [WKContentWorld defaultClientWorld];
        WKUserScript *script = [[WKUserScript alloc] initWithSource:_cachedScriptSource
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                   forMainFrameOnly:YES
                                                     inContentWorld:world];
        [ucc addUserScript:script];
        [ucc addScriptMessageHandlerWithReply:self contentWorld:world name:@"smtBridge"];
    } @catch (NSException *exception) {
        // Ignore if already registered on shared controller
    }
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id _Nullable reply, NSString * _Nullable errorMessage))replyHandler {

    if (![message.body isKindOfClass:[NSDictionary class]]) {
        replyHandler(@{@"ok": @NO, @"error": @"Payload không hợp lệ."}, nil);
        return;
    }

    NSDictionary *body = (NSDictionary *)message.body;
    NSString *action = [body[@"action"] isKindOfClass:[NSString class]] ? body[@"action"] : @"";
    NSString *comicId = [body[@"comicId"] isKindOfClass:[NSString class]] ? body[@"comicId"] : nil;
    NSString *comicTitle = [body[@"comicTitle"] isKindOfClass:[NSString class]] ? body[@"comicTitle"] : nil;
    NSString *chapterId = [body[@"chapterId"] isKindOfClass:[NSString class]] ? body[@"chapterId"] : nil;
    NSString *pageUrl = [body[@"pageUrl"] isKindOfClass:[NSString class]] ? body[@"pageUrl"] : nil;

    if ([action isEqualToString:@"getSettings"]) {
        SMTStoryContext *storyCtx = [[SMTContextStore shared] storyContextForComicId:comicId
                                                                          comicTitle:comicTitle
                                                                             pageURL:pageUrl];
        NSUInteger winCount = [[SMTContextStore shared] windowPageCountForComicId:comicId
                                                                        chapterId:chapterId
                                                                          pageURL:pageUrl];
        NSDictionary *resp = @{
            @"ok": @YES,
            @"settings": [[SMTSettingsManager shared] toDictionary],
            @"storyContext": [storyCtx toDictionary],
            @"windowPageCount": @(winCount),
            @"cacheCount": @([[SMTImageCache shared] diskCacheCount])
        };
        replyHandler(resp, nil);
        return;
    }

    if ([action isEqualToString:@"saveSettings"]) {
        if ([body[@"settings"] isKindOfClass:[NSDictionary class]]) {
            [[SMTSettingsManager shared] updateFromDictionary:body[@"settings"]];
        }
        SMTStoryContext *updatedStory = nil;
        if ([body[@"storyContext"] isKindOfClass:[NSDictionary class]]) {
            updatedStory = [[SMTContextStore shared] updateUserStoryContext:body[@"storyContext"]
                                                                 forComicId:comicId
                                                                  chapterId:chapterId
                                                                    pageURL:pageUrl];
        } else {
            updatedStory = [[SMTContextStore shared] storyContextForComicId:comicId
                                                                 comicTitle:comicTitle
                                                                    pageURL:pageUrl];
        }
        replyHandler(@{
            @"ok": @YES,
            @"settings": [[SMTSettingsManager shared] toDictionary],
            @"storyContext": [updatedStory toDictionary]
        }, nil);
        return;
    }

    if ([action isEqualToString:@"resetStoryContext"]) {
        BOOL learnedOnly = [body[@"learnedOnly"] boolValue];
        SMTStoryContext *resetCtx = [[SMTContextStore shared] resetStoryContextForComicId:comicId
                                                                                chapterId:chapterId
                                                                                  pageURL:pageUrl
                                                                         clearLearnedOnly:learnedOnly];
        replyHandler(@{
            @"ok": @YES,
            @"storyContext": [resetCtx toDictionary]
        }, nil);
        return;
    }

    if ([action isEqualToString:@"clearChapterWindow"]) {
        [[SMTContextStore shared] clearChapterWindowForComicId:comicId
                                                     chapterId:chapterId
                                                       pageURL:pageUrl];
        replyHandler(@{@"ok": @YES}, nil);
        return;
    }

    if ([action isEqualToString:@"clearCache"]) {
        [[SMTImageCache shared] clearCache];
        replyHandler(@{@"ok": @YES}, nil);
        return;
    }

    if ([action isEqualToString:@"verifyApiKey"]) {
        NSDictionary *draft = [body[@"settings"] isKindOfClass:[NSDictionary class]] ? body[@"settings"] : @{};
        SMTSettingsManager *tempSettings = [SMTSettingsManager temporaryWithDictionary:draft];
        [[SMTTranslatorService shared] verifyApiKeyWithSettings:tempSettings
                                                     completion:^(BOOL valid, NSString *msg) {
            dispatch_async(dispatch_get_main_queue(), ^{
                replyHandler(@{@"valid": @(valid), @"message": msg ?: @""}, nil);
            });
        }];
        return;
    }

    if ([action isEqualToString:@"testLocalPC"]) {
        NSDictionary *draft = [body[@"settings"] isKindOfClass:[NSDictionary class]] ? body[@"settings"] : @{};
        SMTSettingsManager *tempSettings = [SMTSettingsManager temporaryWithDictionary:draft];
        [[SMTTranslatorService shared] verifyLocalPCWithSettings:tempSettings
                                                      completion:^(BOOL online, NSString *msg, NSString * _Nullable detectedModel) {
            dispatch_async(dispatch_get_main_queue(), ^{
                replyHandler(@{
                    @"online": @(online),
                    @"message": msg ?: @"",
                    @"detectedModel": detectedModel ?: @""
                }, nil);
            });
        }];
        return;
    }

    if ([action isEqualToString:@"wakeLocalPC"]) {
        NSString *mac = [body[@"macAddress"] isKindOfClass:[NSString class]] ? body[@"macAddress"] : @"";
        NSString *baseURL = [body[@"baseURL"] isKindOfClass:[NSString class]] ? body[@"baseURL"] : @"";
        NSString *errTxt = nil;
        BOOL sent = [[SMTTranslatorService shared] sendWakeOnLANWithMacAddress:mac baseURL:baseURL outErrorText:&errTxt];
        replyHandler(@{
            @"ok": @(sent),
            @"message": sent ? @"Đã bắn gói tin Wake-on-LAN qua Wi-Fi! Đợi ~3-5 giây để PC thức dậy từ Sleep." : (errTxt ?: @"Không gửi được Wake-on-LAN.")
        }, nil);
        return;
    }

    if ([action isEqualToString:@"listModels"]) {
        NSDictionary *draft = [body[@"settings"] isKindOfClass:[NSDictionary class]] ? body[@"settings"] : @{};
        SMTSettingsManager *tempSettings = [SMTSettingsManager temporaryWithDictionary:draft];
        [[SMTTranslatorService shared] fetchAvailableModelsWithSettings:tempSettings
                                                             completion:^(NSArray<NSString *> * _Nullable models, NSString * _Nullable err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (models.count > 0) {
                    replyHandler(@{@"ok": @YES, @"models": models}, nil);
                } else {
                    replyHandler(@{@"ok": @NO, @"error": err ?: @"Không lấy được danh sách Model."}, nil);
                }
            });
        }];
        return;
    }

    if ([action isEqualToString:@"checkUpdate"]) {
        NSString *urlStr = [NSString stringWithFormat:@"https://sneaky29.github.io/safari-manga-translator-roothide/version.json?t=%.0f",
                            [[NSDate date] timeIntervalSince1970]];
        NSURL *u = [NSURL URLWithString:urlStr];
        NSURLRequest *req = [NSURLRequest requestWithURL:u
                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                         timeoutInterval:10.0];
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSString *latest = nil;
            if (data && !err) {
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:[NSDictionary class]] && [((NSDictionary *)json)[@"version"] isKindOfClass:[NSString class]]) {
                    latest = ((NSDictionary *)json)[@"version"];
                }
            }
            BOOL hasUpdate = (latest.length > 0 && ![latest isEqualToString:SMT_INSTALLED_VERSION] &&
                              [latest compare:SMT_INSTALLED_VERSION options:NSNumericSearch] == NSOrderedDescending);
            dispatch_async(dispatch_get_main_queue(), ^{
                replyHandler(@{
                    @"ok": @(latest.length > 0),
                    @"installed": SMT_INSTALLED_VERSION,
                    @"latest": latest ?: SMT_INSTALLED_VERSION,
                    @"hasUpdate": @(hasUpdate)
                }, nil);
            });
        }] resume];
        return;
    }

    if ([action isEqualToString:@"openSileo"]) {
        NSString *schemeURL = [body[@"url"] isKindOfClass:[NSString class]] ? body[@"url"] : @"sileo://package/com.sneaky29.safarimangatranslator";
        NSURL *target = [NSURL URLWithString:schemeURL];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (target && ([target.scheme isEqualToString:@"sileo"] || [target.scheme isEqualToString:@"zbra"])) {
                [[UIApplication sharedApplication] openURL:target options:@{} completionHandler:^(BOOL success) {
                    replyHandler(@{@"ok": @(success)}, nil);
                }];
            } else {
                replyHandler(@{@"ok": @NO}, nil);
            }
        });
        return;
    }

    if ([action isEqualToString:@"translateTexts"]) {
        NSArray *rawTexts = [body[@"texts"] isKindOfClass:[NSArray class]] ? body[@"texts"] : @[];
        SMTSettingsManager *snap = [[SMTSettingsManager shared] snapshotCopy];
        [[SMTTranslatorService shared] translatePlainTexts:rawTexts
                                                  settings:snap
                                                completion:^(NSArray<NSString *> * _Nullable translations, NSString * _Nullable err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (translations) {
                    replyHandler(@{@"ok": @YES, @"translations": translations}, nil);
                } else {
                    replyHandler(@{@"ok": @NO, @"error": err ?: @"Dịch tiêu đề thất bại."}, nil);
                }
            });
        }];
        return;
    }

    if ([action isEqualToString:@"translateImageBatch"]) {
        WKWebView *wv = message.webView;
        if (wv) {
            WKHTTPCookieStore *cookieStore = wv.configuration.websiteDataStore.httpCookieStore;
            [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> * _Nonnull cookies) {
                [[SMTImageProcessor shared] processMangaImageBatchWithParams:body
                                                                     cookies:cookies
                                                                  completion:^(NSDictionary *result) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        replyHandler(result ?: @{@"ok": @NO}, nil);
                    });
                }];
            }];
        } else {
            [[SMTImageProcessor shared] processMangaImageBatchWithParams:body
                                                                 cookies:nil
                                                              completion:^(NSDictionary *result) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    replyHandler(result ?: @{@"ok": @NO}, nil);
                });
            }];
        }
        return;
    }

    if ([action isEqualToString:@"translateImage"]) {
        WKWebView *wv = message.webView;
        if (wv) {
            WKHTTPCookieStore *cookieStore = wv.configuration.websiteDataStore.httpCookieStore;
            [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> * _Nonnull cookies) {
                [[SMTImageProcessor shared] processMangaImageWithParams:body
                                                                cookies:cookies
                                                             completion:^(NSDictionary *result) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        replyHandler(result ?: @{@"ok": @NO}, nil);
                    });
                }];
            }];
        } else {
            [[SMTImageProcessor shared] processMangaImageWithParams:body
                                                            cookies:nil
                                                         completion:^(NSDictionary *result) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    replyHandler(result ?: @{@"ok": @NO}, nil);
                });
            }];
        }
        return;
    }

    replyHandler(@{@"ok": @NO, @"error": @"Action không xác định."}, nil);
}

@end

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    if (!configuration) {
        configuration = [[WKWebViewConfiguration alloc] init];
    }
    [[SMTBridgeHandler shared] attachToConfiguration:configuration];
    return %orig(frame, configuration);
}

%end

%ctor {
    @autoreleasepool {
        // Warm up embedded Vietnamese comic font registration lazily on first image,
        // and initialize Logos WKWebView hook inside Safari UI process
        %init;
    }
}
