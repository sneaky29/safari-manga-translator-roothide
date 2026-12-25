#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import "SMTModels.h"
#import "SMTTranslatorService.h"
#import "SMTImageProcessor.h"
#import "SMTUserScript.h"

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

    if ([action isEqualToString:@"getSettings"]) {
        NSDictionary *resp = @{
            @"ok": @YES,
            @"settings": [[SMTSettingsManager shared] toDictionary],
            @"cacheCount": @([[SMTImageCache shared] diskCacheCount])
        };
        replyHandler(resp, nil);
        return;
    }

    if ([action isEqualToString:@"saveSettings"]) {
        if ([body[@"settings"] isKindOfClass:[NSDictionary class]]) {
            [[SMTSettingsManager shared] updateFromDictionary:body[@"settings"]];
        }
        replyHandler(@{
            @"ok": @YES,
            @"settings": [[SMTSettingsManager shared] toDictionary]
        }, nil);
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
