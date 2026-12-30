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
    NSString *_earlyCSSPolyfillSource;
    NSArray<NSHTTPCookie *> *_cachedCookies;
    NSTimeInterval _cachedCookiesAt;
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
        _earlyCSSPolyfillSource =
            @"(function(){"
            @"if(window!==window.top||window.__SMT_MQ_POLYFILL__)return;"
            @"if(window.matchMedia&&window.matchMedia('(width >= 1px)').matches)return;"
            @"window.__SMT_MQ_POLYFILL__=true;"
            @"var rescue=document.createElement('style');"
            @"rescue.id='smt-early-mq-rescue';"
            @"rescue.textContent='"
            @"@media (min-width:48rem){.md\\\\:hidden,[data-mobile-comic-feed]{display:none!important}main.md\\\\:block,.md\\\\:block{display:block!important}.md\\\\:flex{display:flex!important}.md\\\\:inline-flex{display:inline-flex!important}.md\\\\:grid{display:grid!important}.md\\\\:inline{display:inline!important}}"
            @"@media (max-width:767px){body.immersive-mobile{overscroll-behavior:none;background:#101014;overflow:hidden}body.immersive-mobile>.related-sites,body.immersive-mobile>.site-footer{display:none!important}body.immersive-mobile>.site-header{z-index:40;padding-top:env(safe-area-inset-top);color:#fff;background:0 0;border-color:transparent;position:fixed;inset:0 0 auto}body.immersive-mobile .mobile-comic-feed{height:100vh;height:100dvh;overflow-y:auto;scroll-snap-type:y mandatory}body.immersive-mobile .mobile-comic-stage,body.immersive-mobile .mobile-related-comic{height:100%;scroll-snap-align:start;scroll-snap-stop:always}body.immersive-mobile .mobile-cover-ad{position:absolute;inset:0 0 auto;z-index:8}}"
            @"';"
            @"(document.head||document.documentElement).appendChild(rescue);"
            @"function adjBound(val,isStrict,isMin){"
            @"var v=val.trim();if(!isStrict)return v;"
            @"var num=parseFloat(v),u=v.replace(/^[0-9.]+/,'').trim();"
            @"if(isNaN(num)||(u!=='px'&&u!=='rem'&&u!=='em'))return v;"
            @"var d=u==='px'?0.02:0.001;"
            @"return (isMin?(num+d):Math.max(0,num-d))+u;"
            @"}"
            @"function hasRangeMQ(css){return /@media[^{]*(?:width|height)\\s*(?:>=|<=|>|<)|(?:px|rem|em)\\s*(?:<=|<|>=|>)\\s*(?:width|height)/i.test(css);}"
            @"function rewriteCSS(css,baseHref){"
            @"var out=css;"
            @"if(baseHref){out=out.replace(/url\\(\\s*(['\"]?)([^)'\"]+)\\1\\s*\\)/g,function(m,q,u){"
            @"var t=u.trim();if(!t||/^(?:data:|blob:|#|https?:|\\/)/i.test(t))return m;"
            @"try{return 'url('+q+new URL(t,baseHref).href+q+')';}catch(_){return m;}"
            @"});}"
            @"out=out.replace(/\\(\\s*([0-9.]+\\s*(?:px|rem|em))\\s*(<=|<)\\s*(width|height)\\s*(<=|<)\\s*([0-9.]+\\s*(?:px|rem|em))\\s*\\)/gi,function(_,v1,op1,p,op2,v2){"
            @"return '(min-'+p.toLowerCase()+':'+adjBound(v1,op1==='<',true)+') and (max-'+p.toLowerCase()+':'+adjBound(v2,op2==='<',false)+')';"
            @"});"
            @"out=out.replace(/\\(\\s*([0-9.]+\\s*(?:px|rem|em))\\s*(<=|<|>=|>)\\s*(width|height)\\s*\\)/gi,function(_,v,op,p){"
            @"var isMin=(op==='<='||op==='<');var strict=(op==='<'||op==='>');"
            @"return '('+(isMin?'min-':'max-')+p.toLowerCase()+':'+adjBound(v,strict,isMin)+')';"
            @"});"
            @"out=out.replace(/\\(\\s*(width|height)\\s*(>=|<=|>|<)\\s*([^)]+?)\\s*\\)/gi,function(m,p,op,v){"
            @"var isMin=(op==='>='||op==='>');var strict=(op==='>'||op==='<');"
            @"return '('+(isMin?'min-':'max-')+p.toLowerCase()+':'+adjBound(v,strict,isMin)+')';"
            @"});"
            @"return out;"
            @"}"
            @"var doneLinks=new WeakSet(),doneStyles=new WeakSet();"
            @"function applyPatchedLink(link,cssText,href){"
            @"if(!cssText||!hasRangeMQ(cssText))return;"
            @"var fixed=rewriteCSS(cssText,href);"
            @"var st=document.createElement('style');"
            @"st.setAttribute('data-smt-mq-patched',href||'inline');"
            @"st.textContent=fixed;"
            @"if(link.parentNode)link.parentNode.insertBefore(st,link.nextSibling);"
            @"else(document.head||document.documentElement).appendChild(st);"
            @"if(rescue&&rescue.parentNode)rescue.parentNode.removeChild(rescue);"
            @"}"
            @"function processLink(link){"
            @"if(!link||doneLinks.has(link))return;"
            @"var rel=(link.getAttribute('rel')||'').toLowerCase();"
            @"if(rel.indexOf('stylesheet')===-1)return;"
            @"var href=link.href;if(!href)return;"
            @"doneLinks.add(link);"
            @"fetch(href,{credentials:'same-origin'}).then(function(r){if(!r.ok)throw new Error('http');return r.text();}).then(function(txt){applyPatchedLink(link,txt,href);}).catch(function(){"
            @"var br=window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.smtBridge;"
            @"if(br)br.postMessage({action:'fetchStylesheet',url:href,pageUrl:location.href}).then(function(res){if(res&&res.ok&&res.css)applyPatchedLink(link,res.css,href);}).catch(function(){});"
            @"});"
            @"}"
            @"function processStyle(st){"
            @"if(!st||doneStyles.has(st)||st.id==='smt-early-mq-rescue'||st.hasAttribute('data-smt-mq-patched'))return;"
            @"var txt=st.textContent||'';if(!txt)return;"
            @"doneStyles.add(st);"
            @"if(hasRangeMQ(txt))st.textContent=rewriteCSS(txt,location.href);"
            @"}"
            @"function scanAll(){"
            @"var ls=document.querySelectorAll('link[rel~=\"stylesheet\"],link[rel=\"stylesheet\"]');"
            @"for(var i=0;i<ls.length;i++)processLink(ls[i]);"
            @"var ss=document.querySelectorAll('style');"
            @"for(var j=0;j<ss.length;j++)processStyle(ss[j]);"
            @"}"
            @"var mo=new MutationObserver(function(muts){"
            @"for(var i=0;i<muts.length;i++){var ns=muts[i].addedNodes;"
            @"for(var k=0;k<ns.length;k++){var n=ns[k];if(!n||n.nodeType!==1)continue;"
            @"if(n.tagName==='LINK')processLink(n);"
            @"else if(n.tagName==='STYLE')processStyle(n);"
            @"else if(n.querySelectorAll){var sub=n.querySelectorAll('link,style');for(var m=0;m<sub.length;m++){if(sub[m].tagName==='LINK')processLink(sub[m]);else processStyle(sub[m]);}}"
            @"}}});"
            @"mo.observe(document.documentElement,{childList:true,subtree:true});"
            @"scanAll();"
            @"document.addEventListener('DOMContentLoaded',scanAll,{once:true});"
            @"window.addEventListener('load',function(){scanAll();setTimeout(function(){mo.disconnect();},4000);},{once:true});"
            @"})();";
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
        if (_earlyCSSPolyfillSource.length > 0) {
            WKUserScript *earlyCSS = [[WKUserScript alloc] initWithSource:_earlyCSSPolyfillSource
                                                            injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                         forMainFrameOnly:YES
                                                           inContentWorld:world];
            [ucc addUserScript:earlyCSS];
        }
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
            @"cacheCount": @([[SMTImageCache shared] diskCacheCount]),
            @"oneDriveGlossary": [[SMTOneDriveGlossary shared] statusDictionary]
        };
        replyHandler(resp, nil);
        return;
    }

    if ([action isEqualToString:@"updateGlossary"]) {
        SMTSettingsManager *snap = [[SMTSettingsManager shared] snapshotCopy];
        [[SMTOneDriveGlossary shared] syncFromOneDriveServerWithSettings:snap
                                                              completion:^(NSDictionary *res) {
            dispatch_async(dispatch_get_main_queue(), ^{
                replyHandler(res ?: @{@"ok": @NO, @"error": @"Không thể cập nhật từ điển OneDrive."}, nil);
            });
        }];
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
        [[SMTImageProcessor shared] cancelAllStreams];
        [[SMTImageCache shared] clearCache];
        [[SMTOCRCache shared] clearCache];
        [[SMTTranslatorService shared] clearMemoryCaches];
        @synchronized (self) {
            _cachedCookies = nil;
            _cachedCookiesAt = 0;
        }
        replyHandler(@{@"ok": @YES}, nil);
        return;
    }

    if ([action isEqualToString:@"cancelChapterStream"]) {
        NSString *sid = [body[@"streamId"] isKindOfClass:[NSString class]] ? body[@"streamId"] : nil;
        if (sid.length > 0) {
            [[SMTImageProcessor shared] cancelStreamWithId:sid];
        } else {
            [[SMTImageProcessor shared] cancelAllStreams];
        }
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

    if ([action isEqualToString:@"fetchStylesheet"]) {
        NSString *cssURLStr = [body[@"url"] isKindOfClass:[NSString class]] ? body[@"url"] : @"";
        NSURL *cssURL = [NSURL URLWithString:cssURLStr];
        if (!cssURL || (![cssURL.scheme.lowercaseString isEqualToString:@"https"] && ![cssURL.scheme.lowercaseString isEqualToString:@"http"])) {
            replyHandler(@{@"ok": @NO}, nil);
            return;
        }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:cssURL
                                                           cachePolicy:NSURLRequestReturnCacheDataElseLoad
                                                       timeoutInterval:12.0];
        [req setValue:@"text/css,*/*;q=0.1" forHTTPHeaderField:@"Accept"];
        if (pageUrl.length > 0) {
            [req setValue:pageUrl forHTTPHeaderField:@"Referer"];
        }
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSString *cssText = (data.length > 0 && !err)
                ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding])
                : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (cssText.length > 0) {
                    replyHandler(@{@"ok": @YES, @"css": cssText}, nil);
                } else {
                    replyHandler(@{@"ok": @NO}, nil);
                }
            });
        }] resume];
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

    if ([action isEqualToString:@"translateChapterStream"]) {
        WKWebView *wv = message.webView;
        __weak WKWebView *weakWV = wv;
        NSString *streamId = [body[@"streamId"] isKindOfClass:[NSString class]] ? body[@"streamId"] : @"";
        BOOL silentPrefetch = [body[@"silentPrefetch"] boolValue];

        void (^startStreamWithCookies)(NSArray<NSHTTPCookie *> * _Nullable) = ^(NSArray<NSHTTPCookie *> * _Nullable cookies) {
            [[SMTImageProcessor shared] processChapterHyperStreamWithParams:body
                                                                    cookies:cookies
                                                                onItemReady:^(NSDictionary *itemResult) {
                if (silentPrefetch || !itemResult) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    WKWebView *strongWV = weakWV;
                    if (!strongWV) return;
                    NSDictionary *evt = @{
                        @"streamId": streamId,
                        @"item": itemResult
                    };
                    NSData *jData = [NSJSONSerialization dataWithJSONObject:evt options:0 error:nil];
                    if (!jData) return;
                    NSString *jStr = [[NSString alloc] initWithData:jData encoding:NSUTF8StringEncoding];
                    if (jStr.length == 0) return;
                    jStr = [[jStr stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"]
                                  stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
                    NSString *jsCall = [NSString stringWithFormat:@"window.__SMT_ON_STREAM_ITEM__&&window.__SMT_ON_STREAM_ITEM__(%@);", jStr];
                    [strongWV evaluateJavaScript:jsCall
                                         inFrame:nil
                                  inContentWorld:[WKContentWorld defaultClientWorld]
                               completionHandler:nil];
                });
            }
                                                                 completion:^(NSDictionary *summary) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    replyHandler(summary ?: @{@"ok": @YES, @"streamed": @YES}, nil);
                });
            }];
        };

        NSArray<NSHTTPCookie *> *snapCookies = nil;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        @synchronized (self) {
            if (_cachedCookies && (now - _cachedCookiesAt) < 25.0) {
                snapCookies = _cachedCookies;
            }
        }
        if (snapCookies) {
            startStreamWithCookies(snapCookies);
        } else if (wv) {
            WKHTTPCookieStore *cookieStore = wv.configuration.websiteDataStore.httpCookieStore;
            [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> * _Nonnull cookies) {
                @synchronized (self) {
                    self->_cachedCookies = [cookies copy];
                    self->_cachedCookiesAt = [[NSDate date] timeIntervalSince1970];
                }
                startStreamWithCookies(cookies);
            }];
        } else {
            startStreamWithCookies(nil);
        }
        return;
    }

    if ([action isEqualToString:@"translateImageBatch"]) {
        WKWebView *wv = message.webView;
        NSArray<NSHTTPCookie *> *snapCookies = nil;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        @synchronized (self) {
            if (_cachedCookies && (now - _cachedCookiesAt) < 25.0) {
                snapCookies = _cachedCookies;
            }
        }
        if (snapCookies) {
            [[SMTImageProcessor shared] processMangaImageBatchWithParams:body
                                                                 cookies:snapCookies
                                                              completion:^(NSDictionary *result) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    replyHandler(result ?: @{@"ok": @NO}, nil);
                });
            }];
        } else if (wv) {
            WKHTTPCookieStore *cookieStore = wv.configuration.websiteDataStore.httpCookieStore;
            [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> * _Nonnull cookies) {
                @synchronized (self) {
                    self->_cachedCookies = [cookies copy];
                    self->_cachedCookiesAt = [[NSDate date] timeIntervalSince1970];
                }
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
        NSArray<NSHTTPCookie *> *snapCookies = nil;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        @synchronized (self) {
            if (_cachedCookies && (now - _cachedCookiesAt) < 25.0) {
                snapCookies = _cachedCookies;
            }
        }
        if (snapCookies) {
            [[SMTImageProcessor shared] processMangaImageWithParams:body
                                                            cookies:snapCookies
                                                         completion:^(NSDictionary *result) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    replyHandler(result ?: @{@"ok": @NO}, nil);
                });
            }];
        } else if (wv) {
            WKHTTPCookieStore *cookieStore = wv.configuration.websiteDataStore.httpCookieStore;
            [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> * _Nonnull cookies) {
                @synchronized (self) {
                    self->_cachedCookies = [cookies copy];
                    self->_cachedCookiesAt = [[NSDate date] timeIntervalSince1970];
                }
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
