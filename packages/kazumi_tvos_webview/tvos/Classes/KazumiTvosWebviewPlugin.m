#import "KazumiTvosWebviewPlugin.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <UIKit/UIKit.h>

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>


// Danmaku overlay for the AVPlayer view controller: scrolling
// comments synced to playback time, parsed from Kazumi's danmaku
// JSON ([{m, p:"time,type,color,source"}]).
@interface KazumiDanmakuOverlay : UIView
@property(nonatomic, strong) NSArray<NSDictionary *> *items;
@property(nonatomic, weak) AVPlayer *player;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, assign) NSInteger nextIndex;
@property(nonatomic, assign) double lastTime;
- (void)startWithPlayer:(AVPlayer *)player json:(NSString *)json;
@end

@implementation KazumiDanmakuOverlay
- (void)startWithPlayer:(AVPlayer *)player json:(NSString *)json {
  self.player = player;
  self.userInteractionEnabled = NO;
  self.backgroundColor = UIColor.clearColor;
  NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
  NSArray *raw = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  NSMutableArray *parsed = [NSMutableArray array];
  for (NSDictionary *entry in raw) {
    NSArray *parts = [entry[@"p"] componentsSeparatedByString:@","];
    if (parts.count < 3 || entry[@"m"] == nil) continue;
    [parsed addObject:@{
      @"t": @([parts[0] doubleValue]),
      @"type": @([parts[1] integerValue]),
      @"color": @([parts[2] integerValue]),
      @"m": entry[@"m"],
    }];
  }
  [parsed sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
    return [a[@"t"] compare:b[@"t"]];
  }];
  self.items = parsed;
  self.nextIndex = 0;
  self.lastTime = -1;
  UILabel *banner = [[UILabel alloc] init];
  banner.text = [NSString stringWithFormat:@"彈幕已載入 %lu 條",
                   (unsigned long)self.items.count];
  banner.font = [UIFont boldSystemFontOfSize:36];
  banner.textColor = UIColor.whiteColor;
  banner.shadowColor = UIColor.blackColor;
  banner.shadowOffset = CGSizeMake(1, 1);
  [banner sizeToFit];
  banner.frame = CGRectMake(80, 60, banner.bounds.size.width, 48);
  [self addSubview:banner];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{ [banner removeFromSuperview]; });
  self.timer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                 target:self
                                               selector:@selector(tick)
                                               userInfo:nil
                                                repeats:YES];
}
- (void)tick {
  if (self.window == nil || self.player == nil) return;
  double now = CMTimeGetSeconds(self.player.currentTime);
  if (now < 0 || isnan(now)) return;
  if (self.lastTime >= 0 && fabs(now - self.lastTime) > 2.0) {
    // Seek: resync index, clear on-screen comments.
    for (UIView *v in [self.subviews copy]) [v removeFromSuperview];
    self.nextIndex = 0;
    while (self.nextIndex < (NSInteger)self.items.count &&
           [self.items[self.nextIndex][@"t"] doubleValue] < now)
      self.nextIndex++;
  }
  self.lastTime = now;
  NSInteger spawned = 0;
  while (self.nextIndex < (NSInteger)self.items.count &&
         [self.items[self.nextIndex][@"t"] doubleValue] <= now &&
         spawned < 12) {
    [self spawn:self.items[self.nextIndex] lane:(self.nextIndex % 10)];
    self.nextIndex++;
    spawned++;
  }
  while (self.nextIndex < (NSInteger)self.items.count &&
         [self.items[self.nextIndex][@"t"] doubleValue] <= now)
    self.nextIndex++;
}
- (void)spawn:(NSDictionary *)item lane:(NSInteger)lane {
  UILabel *label = [[UILabel alloc] init];
  label.text = item[@"m"];
  label.font = [UIFont boldSystemFontOfSize:34];
  NSInteger rgb = [item[@"color"] integerValue];
  label.textColor = rgb == 0 ? UIColor.whiteColor
      : [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                        green:((rgb >> 8) & 0xFF) / 255.0
                         blue:(rgb & 0xFF) / 255.0
                        alpha:1];
  label.shadowColor = UIColor.blackColor;
  label.shadowOffset = CGSizeMake(1, 1);
  [label sizeToFit];
  CGFloat w = self.bounds.size.width;
  CGFloat y = 60 + lane * 46;
  NSInteger type = [item[@"type"] integerValue];
  if (type == 5 || type == 4) {
    if (type == 4) y = self.bounds.size.height - 120 - lane * 46;
    label.frame = CGRectMake((w - label.bounds.size.width) / 2, y,
                             label.bounds.size.width, 44);
    [self addSubview:label];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [label removeFromSuperview]; });
    return;
  }
  label.frame = CGRectMake(w, y, label.bounds.size.width, 44);
  [self addSubview:label];
  [UIView animateWithDuration:9
                        delay:0
                      options:UIViewAnimationOptionCurveLinear
                   animations:^{
                     label.frame = CGRectMake(-label.bounds.size.width, y,
                                              label.bounds.size.width, 44);
                   }
                   completion:^(BOOL done) { [label removeFromSuperview]; }];
}
- (void)removeFromSuperview {
  [self.timer invalidate];
  [super removeFromSuperview];
}
@end

// tvOS ships WebKit but does not expose it in the public SDK. Like
// other sideloaded tvOS browsers, load it at runtime and talk to
// WKWebView through the Objective-C runtime. If loading fails the
// Dart side falls back to HTTP-only resolution.

static BOOL KazumiEnsureWebKitLoaded(void) {
  static dispatch_once_t onceToken;
  static BOOL loaded = NO;
  dispatch_once(&onceToken, ^{
    if (NSClassFromString(@"WKWebView") != Nil) {
      loaded = YES;
      return;
    }
    NSArray<NSString *> *candidates = @[
      @"/System/Library/Frameworks/WebKit.framework/WebKit",
      @"/System/Library/PrivateFrameworks/WebKit.framework/WebKit",
      @"/System/Library/StagedFrameworks/Safari/WebKit.framework/WebKit",
    ];
    for (NSString *path in candidates) {
      if (dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL) != NULL &&
          NSClassFromString(@"WKWebView") != Nil) {
        loaded = YES;
        break;
      }
    }
  });
  return loaded;
}

static id KazumiSend(id target, NSString *selectorName) {
  SEL selector = NSSelectorFromString(selectorName);
  if (target == nil || ![target respondsToSelector:selector]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(target, selector);
}

static void KazumiSendObject(id target, NSString *selectorName, id object) {
  SEL selector = NSSelectorFromString(selectorName);
  if (target == nil || ![target respondsToSelector:selector]) return;
  ((void (*)(id, SEL, id))objc_msgSend)(target, selector, object);
}

static NSString *const kKazumiBridgeScript =
    @"window.__kazumiPost = function(payload) {"
     "  try { window.webkit.messageHandlers.kazumi.postMessage(payload); }"
     "  catch (e) {}"
     "};";

// Hooks fetch/XHR so HLS playlists reveal themselves, mirroring the
// iOS sniffing script. Runs at document start in every frame.
static NSString *const kKazumiSniffScript =
    @"(function() {"
     "  if (window.__kazumiSniffInstalled) return;"
     "  window.__kazumiSniffInstalled = true;"
     "  var post = window.__kazumiPost;"
     "  var fetchMethods = new WeakMap();"
     "  var originalFetch = window.fetch;"
     "  if (originalFetch) {"
     "    window.fetch = function(input, init) {"
     "      var method = String((init && init.method) ||"
     "        (input && input.method) || 'GET').toUpperCase();"
     "      return originalFetch.apply(window, arguments).then(function(r) {"
     "        fetchMethods.set(r, method); return r;"
     "      });"
     "    };"
     "  }"
     "  if (window.Response && window.Response.prototype.text) {"
     "    var originalText = window.Response.prototype.text;"
     "    window.Response.prototype.text = function() {"
     "      var self = this;"
     "      return originalText.call(this).then(function(text) {"
     "        if (text && text.trim().startsWith('#EXTM3U')) {"
     "          post({kind: 'video', url: String(self.url || ''),"
     "                method: fetchMethods.get(self) || 'GET', body: text});"
     "        }"
     "        return text;"
     "      });"
     "    };"
     "  }"
     "  if (window.XMLHttpRequest) {"
     "    var originalOpen = window.XMLHttpRequest.prototype.open;"
     "    window.XMLHttpRequest.prototype.open = function(method, url) {"
     "      this.addEventListener('load', function() {"
     "        try {"
     "          var text = this.responseText;"
     "          if (text && text.trim().startsWith('#EXTM3U')) {"
     "            post({kind: 'video', url: String(url || ''),"
     "                  method: String(method || 'GET'), body: text});"
     "          }"
     "        } catch (e) {}"
     "      });"
     "      return originalOpen.apply(this, arguments);"
     "    };"
     "  }"
     "})();";

// Reports <video>/<source> URLs, including ones added later.
static NSString *const kKazumiVideoTagScript =
    @"(function() {"
     "  var post = window.__kazumiPost;"
     "  function report(video) {"
     "    var src = video.getAttribute('src') || video.currentSrc || '';"
     "    if (src && !src.startsWith('blob:')) {"
     "      post({kind: 'video', url: src}); return;"
     "    }"
     "    var sources = video.getElementsByTagName('source');"
     "    for (var i = 0; i < sources.length; i++) {"
     "      src = sources[i].getAttribute('src') || '';"
     "      if (src && !src.startsWith('blob:')) {"
     "        post({kind: 'video', url: src}); return;"
     "      }"
     "    }"
     "  }"
     "  function scan(root) {"
     "    if (!root || !root.querySelectorAll) return;"
     "    root.querySelectorAll('video').forEach(report);"
     "  }"
     "  scan(document);"
     "  if (document.body && window.MutationObserver) {"
     "    new MutationObserver(function(mutations) {"
     "      mutations.forEach(function(m) {"
     "        if (m.type === 'attributes' && m.target.nodeName === 'VIDEO') {"
     "          report(m.target);"
     "        }"
     "        m.addedNodes.forEach(function(node) {"
     "          if (node.nodeName === 'VIDEO') report(node);"
     "          scan(node);"
     "        });"
     "      });"
     "    }).observe(document.body, {childList: true, subtree: true,"
     "      attributes: true, attributeFilter: ['src']});"
     "  }"
     "})();";

// Legacy parser: report iframe URLs; the Dart side extracts any
// media URL embedded in their query parameters.
static NSString *const kKazumiIframeScript =
    @"(function() {"
     "  var iframes = document.getElementsByTagName('iframe');"
     "  for (var i = 0; i < iframes.length; i++) {"
     "    var src = iframes[i].getAttribute('src');"
     "    if (src) window.__kazumiPost({kind: 'iframe', url: src});"
     "  }"
     "})();";

@interface KazumiSniffMessageHandler : NSObject
@property(nonatomic, copy) void (^onMessage)(NSDictionary *body);
@end

@implementation KazumiSniffMessageHandler
// WKScriptMessageHandler conformance is added at runtime; the
// selector name is what WebKit calls.
- (void)userContentController:(id)controller
      didReceiveScriptMessage:(id)message {
  id body = KazumiSend(message, @"body");
  if ([body isKindOfClass:[NSDictionary class]] && self.onMessage) {
    self.onMessage(body);
  }
}
@end

@interface KazumiTvosWebviewPlugin ()
@property(nonatomic, strong) id webView;
@property(nonatomic, strong) KazumiSniffMessageHandler *handler;
@property(nonatomic, copy) FlutterResult pendingResult;
@property(nonatomic, strong) NSTimer *timeoutTimer;
@end

@implementation KazumiTvosWebviewPlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel =
      [FlutterMethodChannel methodChannelWithName:@"kazumi_tvos_webview"
                                  binaryMessenger:[registrar messenger]];
  KazumiTvosWebviewPlugin *instance = [[KazumiTvosWebviewPlugin alloc] init];
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call
                  result:(FlutterResult)result {
  if ([call.method isEqualToString:@"isAvailable"]) {
    result(@(KazumiEnsureWebKitLoaded()));
  } else if ([call.method isEqualToString:@"canOpenUrl"] ||
             [call.method isEqualToString:@"openUrl"]) {
    NSString *urlString = call.arguments[@"url"];
    NSURL *url = urlString ? [NSURL URLWithString:urlString] : nil;
    id app = ((id (*)(id, SEL))objc_msgSend)(
        NSClassFromString(@"UIApplication"),
        NSSelectorFromString(@"sharedApplication"));
    if (url == nil || app == nil) { result(@NO); return; }
    if ([call.method isEqualToString:@"canOpenUrl"]) {
      BOOL can = ((BOOL (*)(id, SEL, id))objc_msgSend)(
          app, NSSelectorFromString(@"canOpenURL:"), url);
      result(@(can));
    } else {
      // url_launcher_tvos cannot open other apps reliably; use
      // UIApplication directly for external-player handoff.
      SEL openSel = NSSelectorFromString(@"openURL:options:completionHandler:");
      ((void (*)(id, SEL, id, id, id))objc_msgSend)(
          app, openSel, url, @{}, nil);
      result(@YES);
    }
  } else if ([call.method isEqualToString:@"playNative"]) {
    // Internal playback via AVPlayer: media_kit/libmpv ships no
    // tvOS build, so the Flutter player can never load anything.
    NSString *urlString = call.arguments[@"url"];
    NSURL *url = urlString ? [NSURL URLWithString:urlString] : nil;
    if (url == nil) { result(@NO); return; }
    static AVPlayer *retainedPlayer;
    static AVPlayerViewController *retainedVC;
    retainedPlayer = [AVPlayer playerWithURL:url];
    retainedVC = [[AVPlayerViewController alloc] init];
    retainedVC.player = retainedPlayer;
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
      if ([scene isKindOfClass:[UIWindowScene class]]) {
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
          if (w.isKeyWindow) window = w;
        }
        if (window == nil)
          window = ((UIWindowScene *)scene).windows.firstObject;
      }
    }
    UIViewController *root = window.rootViewController;
    while (root.presentedViewController != nil)
      root = root.presentedViewController;
    if (root == nil) { result(@NO); return; }
    NSString *danmakuJson = call.arguments[@"danmaku"];
    [root presentViewController:retainedVC animated:YES completion:^{
      if ([danmakuJson isKindOfClass:[NSString class]] &&
          danmakuJson.length > 2) {
        UIView *host = retainedVC.contentOverlayView ?: retainedVC.view;
        KazumiDanmakuOverlay *overlay = [[KazumiDanmakuOverlay alloc]
            initWithFrame:host.bounds];
        overlay.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:overlay];
        [host bringSubviewToFront:overlay];
        [overlay startWithPlayer:retainedPlayer json:danmakuJson];
      }
      [retainedPlayer play];
    }];
    result(@YES);
  } else if ([call.method isEqualToString:@"resolve"]) {
    [self resolveWithArguments:call.arguments result:result];
  } else {
    result(FlutterMethodNotImplemented);
  }
}

- (void)finishWithResult:(NSDictionary *)value {
  FlutterResult result = self.pendingResult;
  self.pendingResult = nil;
  [self.timeoutTimer invalidate];
  self.timeoutTimer = nil;
  if (self.webView != nil) {
    KazumiSend(self.webView, @"stopLoading");
    KazumiSend(self.webView, @"removeFromSuperview");
    id controller =
        KazumiSend(KazumiSend(self.webView, @"configuration"),
                   @"userContentController");
    KazumiSendObject(controller, @"removeScriptMessageHandlerForName:",
                     @"kazumi");
    self.webView = nil;
  }
  self.handler = nil;
  if (result) result(value);
}

- (id)userScriptWithSource:(NSString *)source
           injectionTime:(NSInteger)injectionTime {
  Class scriptClass = NSClassFromString(@"WKUserScript");
  if (scriptClass == Nil) return nil;
  id script = ((id (*)(id, SEL))objc_msgSend)((id)scriptClass, @selector(alloc));
  SEL initializer =
      NSSelectorFromString(@"initWithSource:injectionTime:forMainFrameOnly:");
  return ((id (*)(id, SEL, id, NSInteger, BOOL))objc_msgSend)(
      script, initializer, source, injectionTime, NO);
}

- (void)resolveWithArguments:(NSDictionary *)arguments
                      result:(FlutterResult)result {
  if (!KazumiEnsureWebKitLoaded()) {
    result(nil);
    return;
  }
  // A new request supersedes any pending one.
  if (self.pendingResult) [self finishWithResult:nil];
  self.pendingResult = result;

  NSString *urlString = arguments[@"url"];
  BOOL legacy = [arguments[@"useLegacyParser"] boolValue];
  NSString *userAgent = arguments[@"userAgent"];
  NSTimeInterval timeout =
      MAX(1.0, [arguments[@"timeoutMs"] doubleValue] / 1000.0);

  Class configurationClass = NSClassFromString(@"WKWebViewConfiguration");
  Class webViewClass = NSClassFromString(@"WKWebView");
  if (configurationClass == Nil || webViewClass == Nil) {
    [self finishWithResult:nil];
    return;
  }

  id configuration =
      ((id (*)(id, SEL))objc_msgSend)((id)configurationClass, @selector(new));
  // Sniffing only: never let the page actually play media in the
  // hidden WebView. Autoplaying video in the private tvOS WebKit
  // crashes the process; requiring a user action prevents that
  // while fetch/XHR/<video> sniffing still works.
  SEL inlineSelector = NSSelectorFromString(@"setAllowsInlineMediaPlayback:");
  if ([configuration respondsToSelector:inlineSelector]) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(configuration, inlineSelector, NO);
  }
  SEL mediaActionSelector =
      NSSelectorFromString(@"setMediaTypesRequiringUserActionForPlayback:");
  if ([configuration respondsToSelector:mediaActionSelector]) {
    // WKAudiovisualMediaTypeAll
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(
        configuration, mediaActionSelector, 3);
  }
  SEL suppressSelector =
      NSSelectorFromString(@"setSuppressesIncrementalRendering:");
  if ([configuration respondsToSelector:suppressSelector]) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(
        configuration, suppressSelector, YES);
  }

  id controller = KazumiSend(configuration, @"userContentController");
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    Protocol *protocol = objc_getProtocol("WKScriptMessageHandler");
    if (protocol != NULL) {
      class_addProtocol([KazumiSniffMessageHandler class], protocol);
    }
  });
  self.handler = [[KazumiSniffMessageHandler alloc] init];
  __weak KazumiTvosWebviewPlugin *weakSelf = self;
  self.handler.onMessage = ^(NSDictionary *body) {
    KazumiTvosWebviewPlugin *strongSelf = weakSelf;
    if (strongSelf == nil || strongSelf.pendingResult == nil) return;
    NSString *kind = body[@"kind"];
    NSString *url = body[@"url"];
    if (![url isKindOfClass:[NSString class]] || url.length == 0) return;
    NSString *lower = url.lowercaseString;
    if ([lower containsString:@"googleads"] ||
        [lower containsString:@"googlesyndication.com"] ||
        [lower containsString:@"adtrafficquality"] ||
        [lower containsString:@"prestrain.html"]) {
      return;
    }
    NSMutableDictionary *value = [NSMutableDictionary dictionary];
    value[@"kind"] = kind ?: @"video";
    value[@"url"] = url;
    if ([body[@"method"] isKindOfClass:[NSString class]]) {
      value[@"method"] = body[@"method"];
    }
    if ([body[@"body"] isKindOfClass:[NSString class]]) {
      value[@"body"] = body[@"body"];
    }
    [strongSelf finishWithResult:value];
  };
  SEL addHandlerSelector =
      NSSelectorFromString(@"addScriptMessageHandler:name:");
  if ([controller respondsToSelector:addHandlerSelector]) {
    ((void (*)(id, SEL, id, id))objc_msgSend)(controller, addHandlerSelector,
                                              self.handler, @"kazumi");
  }

  // injectionTime: 0 = document start, 1 = document end.
  KazumiSendObject(controller, @"addUserScript:",
                   [self userScriptWithSource:kKazumiBridgeScript
                              injectionTime:0]);
  if (legacy) {
    KazumiSendObject(controller, @"addUserScript:",
                     [self userScriptWithSource:kKazumiIframeScript
                                injectionTime:1]);
  } else {
    KazumiSendObject(controller, @"addUserScript:",
                     [self userScriptWithSource:kKazumiSniffScript
                                injectionTime:0]);
    KazumiSendObject(controller, @"addUserScript:",
                     [self userScriptWithSource:kKazumiVideoTagScript
                                injectionTime:1]);
  }

  id webView = ((id (*)(id, SEL))objc_msgSend)((id)webViewClass, @selector(alloc));
  SEL initializer = NSSelectorFromString(@"initWithFrame:configuration:");
  webView = ((id (*)(id, SEL, CGRect, id))objc_msgSend)(
      webView, initializer, CGRectMake(0, 0, 1280, 720), configuration);
  if (webView == nil) {
    [self finishWithResult:nil];
    return;
  }
  self.webView = webView;
  // Attach to the key window (invisible): a WKWebView outside the
  // view hierarchy may not load, and can crash on tvOS.
  UIView *hostView = nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if ([scene isKindOfClass:[UIWindowScene class]]) {
      for (UIWindow *window in ((UIWindowScene *)scene).windows) {
        if (window.isKeyWindow) hostView = window;
      }
      if (hostView == nil) {
        hostView = ((UIWindowScene *)scene).windows.firstObject;
      }
    }
  }
  if (hostView != nil) {
    UIView *webViewView = (UIView *)webView;
    webViewView.frame = hostView.bounds;
    webViewView.alpha = 0.01;
    webViewView.userInteractionEnabled = NO;
    [hostView addSubview:webViewView];
  }
  if ([userAgent isKindOfClass:[NSString class]] && userAgent.length > 0) {
    KazumiSendObject(webView, @"setCustomUserAgent:", userAgent);
  }

  self.timeoutTimer =
      [NSTimer scheduledTimerWithTimeInterval:timeout
                                       repeats:NO
                                         block:^(NSTimer *timer) {
                                           [weakSelf finishWithResult:nil];
                                         }];

  NSURL *url = [NSURL URLWithString:urlString];
  if (url == nil) {
    [self finishWithResult:nil];
    return;
  }
  KazumiSendObject(webView, @"loadRequest:", [NSURLRequest requestWithURL:url]);
}

@end
