#import "KazumiTvosWebviewPlugin.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <UIKit/UIKit.h>

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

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
    [root presentViewController:retainedVC animated:YES completion:^{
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
