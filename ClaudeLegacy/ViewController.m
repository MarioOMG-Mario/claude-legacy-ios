//
//  ViewController.m
//  ClaudePatcher
//
//  Created by Efimov.mg on 23/2/2026.
//
#import <objc/runtime.h>
#import "ViewController.h"
#import "PolyfillsLoader.h"
#import "LoadingOverlayView.h"

#import <WebKit/WebKit.h>

/// Number of modules the previous successful launch had to transpile — used to
/// turn the module counter into a real percentage on every launch but the first.
static NSString *const kModuleCountKey = @"LastModuleCount";

/// Seconds without any module activity before the page is assumed to be ready.
static const NSTimeInterval kSettleAfterReadySignal = 0.3;
static const NSTimeInterval kSettleWithoutReadySignal = 6.0;
/// Claude paints seconds after the last module runs — on claude.ai the first text
/// appears around 15s in, far later than module activity settles, and much later
/// still on an older device. So a JS error logged along the way must not be called
/// a failure until the app has really had time to show something.
/// A module that failed to execute never registered its exports, so everything
/// importing it stays blocked — once activity stops there is nothing left to wait
/// for, and no paint is coming.
static const NSTimeInterval kSettleAfterModuleFailure = 2.5;
static const NSTimeInterval kMinimumElapsedBeforeErrorScreen = 30.0;
/// Hard stop: never keep the overlay up longer than this.
static const NSTimeInterval kLoadingTimeout = 60.0;
/// A second web process crash within this window is shown instead of reloaded,
/// so a page that always runs out of memory cannot cause a reload loop.
static const NSTimeInterval kCrashReloadWindow = 60.0;

/// Link, download, dialog and swipe-back handling. Off while a page load regression
/// against upstream v1.0.11 is being narrowed down.
#define CL_WEBKIT_HOOKS 0

static NSString *const kHomeURL = @"https://claude.ai";
static NSString *const kPageZoomKey = @"PageZoom";

@interface ViewController () <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate>

@property (nonatomic) IBOutlet WKWebView *webView;

@property (nonatomic, strong) LoadingOverlayView *loadingOverlay;
@property (nonatomic, strong) NSTimer *settleTimer;
@property (nonatomic, strong) NSDate *lastActivity;
@property (nonatomic, strong) NSDate *loadingStartedAt;
@property (nonatomic, assign) NSInteger modulesDone;
@property (nonatomic, assign) NSInteger modulesExpected;
@property (nonatomic, assign) NSInteger pendingScripts;
@property (nonatomic, assign) BOOL pageReady;
@property (nonatomic, assign) BOOL navigationFinished;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, copy, nullable) NSString *moduleFailure;
@property (nonatomic, assign) NSInteger errorCount;
@property (nonatomic, copy, nullable) NSString *siteBuild;
@property (nonatomic, assign) BOOL showingFailure;
@property (nonatomic, strong, nullable) NSDate *lastWebProcessCrash;
@property (nonatomic, assign) BOOL startedLoading;
@property (nonatomic, copy, nullable) NSString *pendingShortcut;
/// WKDownload -> local file. Keys are untyped because WKDownload needs iOS 14.5.
@property (nonatomic, strong) NSMapTable<id, NSURL *> *downloadDestinations;

- (BOOL)presentPanel:(UIAlertController *)alert;
- (void)shareItem:(id)item;

@end

API_AVAILABLE(ios(14.5))
@interface ViewController (Downloads) <WKDownloadDelegate>
@end

@implementation ViewController

/// Injects a bundled .js file as a document-start user script, in the order added.
- (void)injectScriptNamed:(NSString *)name {
    NSURL *scriptURL = [NSBundle.mainBundle URLForResource:name withExtension:@"js"];
    NSString *js = scriptURL
        ? [NSString stringWithContentsOfURL:scriptURL encoding:NSUTF8StringEncoding error:nil]
        : nil;
    if (js.length == 0) {
        NSLog(@"[inject] %@.js is missing from the bundle", name);
        return;
    }

    WKUserScript *userScript = [[WKUserScript alloc] initWithSource:js
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:YES];
    [_webView.configuration.userContentController addUserScript:userScript];
}

- (void)injectIOSVersion {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString *versionString = [NSString stringWithFormat:@"%ld.%ld",
                               (long)version.majorVersion,
                               (long)version.minorVersion];
    
    NSString *js = [NSString stringWithFormat:
                    @"window.iosVersion = %@;",
                    [self jsStringLiteral:versionString]];
    
    WKUserScript *script = [[WKUserScript alloc] initWithSource:js
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                               forMainFrameOnly:YES];
    [_webView.configuration.userContentController addUserScript:script];
}

- (void)injectCustomCSS {
    NSString *css = @"button[data-testid='login-with-google'] { display: none !important; }"
    "button[data-testid='login-with-google'] + p { display: none !important; }"
    ".dframe-root[data-variant='web'][data-collapsed][data-hovering]:not([data-wco]) .dframe-sidebar-body { opacity: 1 !important; }";
    NSString *js = [NSString stringWithFormat:
                    @"(function(){"
                    "var s=document.createElement('style');"
                    "s.textContent=%@;"
                    "document.head.appendChild(s);"
                    "})()", [self jsStringLiteral:css]];
    WKUserScript *script = [[WKUserScript alloc] initWithSource:js
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                               forMainFrameOnly:YES];
    [_webView.configuration.userContentController addUserScript:script];
}

- (NSString *)jsStringLiteral:(NSString *)str {
    NSString *escaped = [str stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return [NSString stringWithFormat:@"'%@'", escaped];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
        ? [UIColor colorWithRed:31/255.0 green:31/255.0 blue:30/255.0 alpha:1.0]   // #1f1f1e
        : [UIColor colorWithRed:0xF8/255.0 green:0xF7/255.0 blue:0xF3/255.0 alpha:1.0];  // #F8F7F3
    }];

    // No pull-to-refresh: it fires by accident while scrolling a chat, and a reload
    // is very slow on old devices. Reload is in the tools menu instead.
    _webView.opaque = NO;
    _webView.backgroundColor = UIColor.clearColor;
    _webView.navigationDelegate = self;
#if CL_WEBKIT_HOOKS
    _webView.UIDelegate = self;
    _webView.allowsBackForwardNavigationGestures = YES;
#endif
    self.downloadDestinations = [NSMapTable strongToStrongObjectsMapTable];

    if (@available(iOS 14.0, *)) {
        double zoom = [NSUserDefaults.standardUserDefaults doubleForKey:kPageZoomKey];
        if (zoom > 0) {
            _webView.pageZoom = zoom;
        }
    }

    UILongPressGestureRecognizer *toolsGesture =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleToolsGesture:)];
    toolsGesture.numberOfTouchesRequired = 2;
    toolsGesture.delegate = self;
    [_webView addGestureRecognizer:toolsGesture];
    _webView.scrollView.scrollEnabled = YES;

    [self.webView.configuration.userContentController addScriptMessageHandler:self name:@"patchScript"];
    [self.webView.configuration.userContentController addScriptMessageHandler:self name:@"loadingStatus"];

    [self.webView addObserver:self forKeyPath:@"estimatedProgress" options:0 context:NULL];

    //[self showLoadingOverlay];

    // Injecting the polyfills reads a few hundred files off disk, so give the
    // overlay a chance to reach the screen before blocking the main thread.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self startLoading];
    });
}

- (void)dealloc {
    [_settleTimer invalidate];
    [_webView removeObserver:self forKeyPath:@"estimatedProgress"];
}

- (void)startLoading {
    [self.loadingOverlay setStage:@"Preparing compatibility layer" detail:nil];

    [self injectIOSVersion];
    [self injectCustomCSS];
    [self injectScriptNamed:@"legacy-transpiler"];
    [self injectScriptNamed:@"patch"];
    [PolyfillsLoader injectPolyfillsIntoController:_webView.configuration.userContentController];

    [self.loadingOverlay setProgress:0.05 animated:YES];
    [self.loadingOverlay setStage:@"Connecting to claude.ai" detail:nil];

    self.startedLoading = YES;
    NSString *shortcut = self.pendingShortcut;
    self.pendingShortcut = nil;
    if ([shortcut isEqualToString:@"new-chat"] || [shortcut isEqualToString:@"recents"]) {
        [self performShortcut:shortcut];
        return;
    }
    [_webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kHomeURL]]];
    if (shortcut != nil) {
        [self performShortcut:shortcut];
    }
//    [_webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"http://192.168.1.136:3000"]]];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleDefault;
}

/// -reload does nothing when the very first load failed, because there is no
/// committed page yet (e.g. the app was launched offline).
- (void)reloadPage {
    if (self.webView.URL == nil) {
        [self.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kHomeURL]]];
    } else {
        [self.webView reload];
    }
}

#pragma mark - Tools menu

- (void)openPath:(NSString *)path {
    NSURL *url = [NSURL URLWithString:[kHomeURL stringByAppendingString:path]];
    [self.webView loadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)performShortcut:(NSString *)type {
    // At a cold launch the scripts are not injected yet; -startLoading picks this up.
    if (!self.startedLoading) {
        self.pendingShortcut = type;
        return;
    }
    if ([type isEqualToString:@"new-chat"]) {
        [self openPath:@"/new"];
    } else if ([type isEqualToString:@"recents"]) {
        [self openPath:@"/recents"];
    } else if ([type isEqualToString:@"tools"]) {
        [self showToolsMenu];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)handleToolsGesture:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self showToolsMenu];
    }
}

- (void)showToolsMenu {
    if (self.presentedViewController != nil) {
        return;
    }

    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Claude Legacy"
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^add)(NSString *, void (^)(ViewController *)) = ^(NSString *title, void (^work)(ViewController *)) {
        [menu addAction:[UIAlertAction actionWithTitle:title
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *action) {
            ViewController *strongSelf = weakSelf;
            if (strongSelf) {
                work(strongSelf);
            }
        }]];
    };

    add(@"New chat", ^(ViewController *vc) { [vc openPath:@"/new"]; });
    add(@"Reload", ^(ViewController *vc) { [vc reloadPage]; });
    if (@available(iOS 14.0, *)) {
        add(@"Larger text", ^(ViewController *vc) { [vc changeZoomBy:0.1]; });
        add(@"Smaller text", ^(ViewController *vc) { [vc changeZoomBy:-0.1]; });
    }
    add(@"Performance mode on/off", ^(ViewController *vc) {
        [vc.webView evaluateJavaScript:@"window.__claudeLegacyToggleFastMode && window.__claudeLegacyToggleFastMode(); null"
                     completionHandler:nil];
    });
    add(@"Open copied Claude link", ^(ViewController *vc) { [vc openCopiedLink]; });
    add(@"Share this page", ^(ViewController *vc) {
        if (vc.webView.URL != nil) {
            [vc shareItem:vc.webView.URL];
        }
    });
    add(@"Clear cache (stay signed in)", ^(ViewController *vc) { [vc clearCache]; });
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];

    [self anchorPopover:menu];
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)changeZoomBy:(CGFloat)delta API_AVAILABLE(ios(14.0)) {
    CGFloat zoom = MAX(0.7, MIN(1.6, self.webView.pageZoom + delta));
    self.webView.pageZoom = zoom;
    [NSUserDefaults.standardUserDefaults setDouble:zoom forKey:kPageZoomKey];
}

/// Sign-in links from emails open in Safari, where claude.ai cannot run. Copying
/// the link and opening it here completes the sign-in inside the app instead.
- (void)openCopiedLink {
    NSString *text = [UIPasteboard.generalPasteboard.string
                      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *url = text.length > 0 ? [NSURL URLWithString:text] : nil;
    NSString *host = url.host.lowercaseString;
    if ([url.scheme.lowercaseString isEqualToString:@"https"] &&
        ([host isEqualToString:@"claude.ai"] || [host hasSuffix:@".claude.ai"])) {
        [self.webView loadRequest:[NSURLRequest requestWithURL:url]];
        return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"No Claude link copied"
                                                                   message:@"Copy a link that starts with https://claude.ai and try again."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentPanel:alert];
}

/// Leaves cookies and local storage alone, so the user stays signed in.
- (void)clearCache {
    NSSet *types = [NSSet setWithObjects:WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, nil];
    __weak typeof(self) weakSelf = self;
    [self.webView.configuration.websiteDataStore removeDataOfTypes:types
                                                     modifiedSince:[NSDate dateWithTimeIntervalSince1970:0]
                                                 completionHandler:^{
        [weakSelf reloadPage];
    }];
}

/// Required on iPad, ignored on iPhone.
- (void)anchorPopover:(UIViewController *)controller {
    UIPopoverPresentationController *popover = controller.popoverPresentationController;
    popover.sourceView = self.view;
    popover.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    popover.permittedArrowDirections = 0;
}

- (void)shareItem:(id)item {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[item]
                                                                        applicationActivities:nil];
    [self anchorPopover:share];
    [self presentViewController:share animated:YES completion:nil];
}

#pragma mark - Loading overlay

- (void)showLoadingOverlay {
    if (self.loadingOverlay.superview != nil) {
        return;
    }

    LoadingOverlayView *overlay = [[LoadingOverlayView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:overlay];
    self.loadingOverlay = overlay;

    [overlay setStage:@"Starting" detail:nil];

    self.modulesExpected = [[NSUserDefaults standardUserDefaults] integerForKey:kModuleCountKey];
    [self resetLoadingProgress];
}

- (void)resetLoadingProgress {
    self.modulesDone = 0;
    self.pendingScripts = 0;
    self.pageReady = NO;
    self.navigationFinished = NO;
    self.showingFailure = NO;
    self.moduleFailure = nil;
    self.lastErrorMessage = nil;
    self.errorCount = 0;
    self.lastActivity = [NSDate date];
    self.loadingStartedAt = [NSDate date];

    [self.settleTimer invalidate];
    self.settleTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                        target:self
                                                      selector:@selector(checkIfSettled)
                                                      userInfo:nil
                                                       repeats:YES];
}

- (BOOL)isLoadingOverlayVisible {
    return self.loadingOverlay.superview != nil;
}

- (void)noteActivity {
    self.lastActivity = [NSDate date];
}

/// Dismisses the overlay once module activity has stopped, or after a hard timeout.
- (void)checkIfSettled {
    if (![self isLoadingOverlayVisible]) {
        [self.settleTimer invalidate];
        self.settleTimer = nil;
        return;
    }

    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:self.loadingStartedAt];

    if (elapsed > kLoadingTimeout) {
        NSLog(@"[loading] timed out after %.0fs", kLoadingTimeout);
        // Out of time. If application code did run, the app is most likely just slow
        // — show it rather than accusing it of failing.
        if (self.pageReady || self.modulesDone > 0) {
            [self finishLoading];
        } else {
            [self showFailure:@"Claude is taking longer than expected to load."
                      details:[self errorDetails]];
        }
        return;
    }

    if (self.pendingScripts > 0) {
        return;
    }

    NSTimeInterval idle = [[NSDate date] timeIntervalSinceDate:self.lastActivity];
    if (self.pageReady) {
        if (idle >= kSettleAfterReadySignal) {
            [self finishLoading];
        }
        return;
    }

    // No ready signal from the page: wait until the navigation itself finished
    // and nothing has been transpiled for a while, then decide whether the page
    // simply had nothing to transpile or actually failed.
    if (!self.navigationFinished) {
        return;
    }

    // A module failed to execute, so the import graph is stuck: waiting for a paint
    // that cannot happen only delays telling the user. A late "ready" still cancels
    // this, see -handleLoadingStatus:.
    if (self.moduleFailure != nil && idle >= kSettleAfterModuleFailure) {
        [self showFailure:@"Claude could not be started on this iOS version."
                  details:[self errorDetails]];
        return;
    }

    if (idle < kSettleWithoutReadySignal) {
        return;
    }

    if (self.modulesDone == 0) {
        [self showFailure:@"The page loaded but no application code was executed."
                  details:@"No script was intercepted by the transpiler."];
        return;
    }

    if (self.lastErrorMessage != nil) {
        // Modules ran but nothing is on screen yet. Errors are common on the way up
        // and harmless — only conclude failure once the app has had long enough to
        // paint, and let a late "ready" cancel it (see -handleLoadingStatus:).
        if (elapsed >= kMinimumElapsedBeforeErrorScreen) {
            [self showFailure:@"Claude could not be started on this iOS version."
                      details:[self errorDetails]];
        }
        return;
    }

    [self finishLoading];
}

- (void)finishLoading {
    [self.settleTimer invalidate];
    self.settleTimer = nil;

    if (self.modulesDone > 0) {
        [[NSUserDefaults standardUserDefaults] setInteger:self.modulesDone forKey:kModuleCountKey];
    }

    [self.loadingOverlay setStage:@"Ready" detail:nil];
    [self.loadingOverlay setProgress:1.0 animated:YES];
    [self.loadingOverlay dismiss];
}

- (void)updateModuleProgress {
    if (![self isLoadingOverlayVisible]) {
        return;
    }

    float progress;
    if (self.modulesExpected > 0) {
        float ratio = MIN(1.0f, (float)self.modulesDone / (float)self.modulesExpected);
        progress = 0.28f + 0.67f * ratio;
    } else {
        // First launch: no estimate of the module count, approach 0.88 asymptotically.
        progress = 0.28f + 0.6f * (1.0f - expf(-(float)self.modulesDone / 30.0f));
    }
    [self.loadingOverlay setProgress:progress animated:YES];
}

- (NSString *)moduleStageText {
    if (self.modulesExpected > 0) {
        return [NSString stringWithFormat:@"Compiling modules · %ld/%ld",
                (long)MIN(self.modulesDone, self.modulesExpected), (long)self.modulesExpected];
    }
    if (self.modulesDone > 0) {
        return [NSString stringWithFormat:@"Compiling modules · %ld", (long)self.modulesDone];
    }
    return @"Compiling modules";
}

/// Turns the overlay into an error screen. Keeps the overlay up on purpose: a
/// failed load leaves a blank web view behind, which tells the user nothing.
- (void)showFailure:(NSString *)message details:(NSString *)details {
    if (![self isLoadingOverlayVisible]) {
        return;
    }

    NSLog(@"[loading] failed: %@ (%@)", message, details);

    self.showingFailure = YES;
    [self.settleTimer invalidate];
    self.settleTimer = nil;

    __weak typeof(self) weakSelf = self;
    [self.loadingOverlay showErrorWithMessage:message details:details retryHandler:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        [strongSelf.loadingOverlay resetToLoading];
        [strongSelf.loadingOverlay setStage:@"Connecting to claude.ai" detail:nil];
        [strongSelf resetLoadingProgress];
        [strongSelf reloadPage];
    } continueHandler:^{
        typeof(self) strongSelf = weakSelf;
        [strongSelf.loadingOverlay dismiss];
    }];
}

- (void)showFailureForError:(NSError *)error {
    BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    // 102 is "frame load interrupted": the navigation became a download or was
    // handed to another app, which is not a failure.
    BOOL interrupted = [error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102;
    if (cancelled || interrupted) {
        return;
    }

    // The overlay is normally hidden, and -showFailure: is a no-op without it.
    [self showLoadingOverlay];
    NSString *details = error.userInfo[@"WKJavaScriptExceptionMessage"] ?: error.localizedDescription;
    [self showFailure:@"Could not load claude.ai." details:details];
}

/// claude.ai ships no version number, and its entry chunk is served as
/// `index-<hash>.js` with the hash changing on every deploy — so that hash is the
/// closest thing to a build identifier. The module file names already reach us
/// through the loading messages, so it is picked out of those.
- (void)noteSiteBuildFromFile:(NSString *)file {
    if (![file isKindOfClass:NSString.class] ||
        ![file hasPrefix:@"index-"] || ![file hasSuffix:@".js"]) {
        return;
    }

    NSUInteger prefix = @"index-".length;
    NSUInteger suffix = @".js".length;
    if (file.length <= prefix + suffix) {
        return;
    }

    NSString *build = [file substringWithRange:NSMakeRange(prefix, file.length - prefix - suffix)];
    if (build.length == 0 || [build isEqualToString:self.siteBuild]) {
        return;
    }

    self.siteBuild = build;
    [self.loadingOverlay setSiteBuild:build];
    NSLog(@"[loading] claude.ai build %@", build);
}

/// Remembers the first failure seen while loading; -checkIfSettled decides
/// whether it actually kept the page from starting.
- (void)recordErrorMessage:(NSString *)message {
    if (message.length == 0 || self.pageReady) {
        return;
    }
    NSLog(@"[loading] error while loading: %@", message);
    self.errorCount += 1;
    if (self.lastErrorMessage == nil) {
        self.lastErrorMessage = message;
    }
}

/// First error plus how many followed it — the rest are usually the same cause.
- (NSString *)errorDetails {
    if (self.lastErrorMessage == nil) {
        return nil;
    }
    if (self.errorCount > 1) {
        return [NSString stringWithFormat:@"%@\n\n+ %ld more error(s)",
                self.lastErrorMessage, (long)(self.errorCount - 1)];
    }
    return self.lastErrorMessage;
}

#pragma mark - KVO

- (void)observeValueForKeyPath:(NSString *)keyPath
                     ofObject:(id)object
                       change:(NSDictionary *)change
                      context:(void *)context {
    if (![keyPath isEqualToString:@"estimatedProgress"]) {
        return;
    }
    if (![self isLoadingOverlayVisible] || self.modulesDone > 0) {
        return;
    }
    // The page fetch itself only accounts for the first quarter of the bar.
    [self.loadingOverlay setProgress:0.05f + 0.20f * self.webView.estimatedProgress animated:YES];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    if ([self isLoadingOverlayVisible]) {
        [self.loadingOverlay setStage:@"Connecting to claude.ai" detail:webView.URL.host];
        [self noteActivity];
    }
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    if ([self isLoadingOverlayVisible] && self.modulesDone == 0) {
        [self.loadingOverlay setStage:@"Loading page" detail:webView.URL.path];
        [self noteActivity];
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [webView.scrollView.refreshControl endRefreshing];

    self.navigationFinished = YES;
    if ([self isLoadingOverlayVisible] && self.modulesDone == 0) {
        [self.loadingOverlay setStage:@"Starting Claude" detail:nil];
        [self.loadingOverlay setProgress:0.28 animated:YES];
    }
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [webView.scrollView.refreshControl endRefreshing];
    [self showFailureForError:error];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [webView.scrollView.refreshControl endRefreshing];
    [self showFailureForError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    [webView.scrollView.refreshControl endRefreshing];

    NSDate *previousCrash = self.lastWebProcessCrash;
    self.lastWebProcessCrash = [NSDate date];
    if (previousCrash == nil || -previousCrash.timeIntervalSinceNow > kCrashReloadWindow) {
        NSLog(@"[loading] web process terminated, reloading");
        [self reloadPage];
        return;
    }

    [self showLoadingOverlay];
    [self showFailure:@"The web process stopped — the device may have run out of memory."
              details:nil];
}

#if CL_WEBKIT_HOOKS
- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    if (@available(iOS 14.5, *)) {
        if (navigationAction.shouldPerformDownload) {
            decisionHandler(WKNavigationActionPolicyDownload);
            return;
        }
    }

    NSURL *url = navigationAction.request.URL;
    NSString *scheme = url.scheme.lowercaseString;
    if (navigationAction.navigationType == WKNavigationTypeLinkActivated &&
        ([scheme isEqualToString:@"mailto"] || [scheme isEqualToString:@"tel"])) {
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    if (@available(iOS 14.5, *)) {
        BOOL attachment = NO;
        if ([navigationResponse.response isKindOfClass:NSHTTPURLResponse.class]) {
            NSString *disposition = [(NSHTTPURLResponse *)navigationResponse.response
                                     valueForHTTPHeaderField:@"Content-Disposition"];
            attachment = [disposition.lowercaseString hasPrefix:@"attachment"];
        }
        if (attachment || !navigationResponse.canShowMIMEType) {
            decisionHandler(WKNavigationResponsePolicyDownload);
            return;
        }
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}
#endif

- (void)webView:(WKWebView *)webView
navigationAction:(WKNavigationAction *)navigationAction
didBecomeDownload:(WKDownload *)download API_AVAILABLE(ios(14.5)) {
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView
navigationResponse:(WKNavigationResponse *)navigationResponse
didBecomeDownload:(WKDownload *)download API_AVAILABLE(ios(14.5)) {
    download.delegate = self;
}

#pragma mark - WKUIDelegate

/// target=_blank links and window.open() do nothing unless this is implemented.
- (WKWebView *)webView:(WKWebView *)webView
createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
forNavigationAction:(WKNavigationAction *)navigationAction
windowFeatures:(WKWindowFeatures *)windowFeatures {
    NSURL *url = navigationAction.request.URL;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    NSString *host = url.host.lowercaseString;
    if (![@[@"http", @"https", @"mailto", @"tel"] containsObject:scheme]) {
        return nil;
    }

    if ([host isEqualToString:@"claude.ai"] || [host hasSuffix:@".claude.ai"]) {
        [webView loadRequest:navigationAction.request];
    } else {
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    }
    return nil;
}

/// WebKit raises an exception if a panel's completion handler is never called, so
/// callers must answer it themselves when this returns NO.
- (BOOL)presentPanel:(UIAlertController *)alert {
    if (self.presentedViewController != nil || self.view.window == nil) {
        return NO;
    }
    [self presentViewController:alert animated:YES completion:nil];
    return YES;
}

- (void)webView:(WKWebView *)webView
runJavaScriptAlertPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(void))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) { completionHandler(); }]];
    if (![self presentPanel:alert]) {
        completionHandler();
    }
}

- (void)webView:(WKWebView *)webView
runJavaScriptConfirmPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(BOOL))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) { completionHandler(NO); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) { completionHandler(YES); }]];
    if (![self presentPanel:alert]) {
        completionHandler(NO);
    }
}

#pragma mark - WKScriptMessageHandler

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
{
    if ([message.name isEqualToString:@"loadingStatus"]) {
        [self handleLoadingStatus:message.body];
        return;
    }

    if (![message.name isEqualToString:@"patchScript"]) {
        return;
    }

    NSString *code = message.body;
    NSString *file = nil;
    if ([message.body isKindOfClass:NSDictionary.class]) {
        code = message.body[@"code"];
        file = message.body[@"file"];
    }
    if (![code isKindOfClass:NSString.class]) {
        return;
    }

    [self noteActivity];
    [self noteSiteBuildFromFile:file];
    if ([self isLoadingOverlayVisible]) {
        self.pendingScripts += 1;
        [self.loadingOverlay setStage:[self moduleStageText] detail:file];
    }

    NSString *wrapped = [NSString stringWithFormat:@"%@\n;'ok'", code];

    __weak typeof(self) weakSelf = self;
    [self.webView evaluateJavaScript:wrapped completionHandler:^(id res, NSError *err) {
        if (err) {
            // Never log the code itself: a module can be megabytes long.
            NSLog(@"[evaluateJavaScript]: %@ failed: %@", file ?: @"module",
                  err.userInfo[@"WKJavaScriptExceptionMessage"] ?: err.localizedDescription);
        }

        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        if (err) {
            NSString *reason = err.userInfo[@"WKJavaScriptExceptionMessage"] ?: err.localizedDescription;
            NSString *detail = [NSString stringWithFormat:@"%@: %@", file ?: @"module", reason];
            [strongSelf recordErrorMessage:detail];
            if (strongSelf.moduleFailure == nil) {
                strongSelf.moduleFailure = detail;
            }
        }
        [strongSelf noteActivity];
        strongSelf.modulesDone += 1;
        if ([strongSelf isLoadingOverlayVisible]) {
            strongSelf.pendingScripts = MAX(0, strongSelf.pendingScripts - 1);
            [strongSelf.loadingOverlay setStage:[strongSelf moduleStageText] detail:file];
            [strongSelf updateModuleProgress];
        }
    }];
}

- (void)handleLoadingStatus:(id)body {
    if (![body isKindOfClass:NSDictionary.class] || ![self isLoadingOverlayVisible]) {
        return;
    }

    NSString *stage = body[@"stage"];
    NSString *file = body[@"file"];

    if ([stage isEqualToString:@"boot"]) {
        [self noteActivity];
        [self.loadingOverlay setStage:@"Patching JavaScript engine" detail:nil];
    } else if ([stage isEqualToString:@"download"]) {
        [self noteActivity];
        [self noteSiteBuildFromFile:file];
        [self.loadingOverlay setStage:self.modulesDone > 0 ? [self moduleStageText] : @"Downloading modules"
                              detail:file];
    } else if ([stage isEqualToString:@"ready"]) {
        self.pageReady = YES;
        if (self.showingFailure) {
            // The page rendered after all, so the error screen was premature.
            NSLog(@"[loading] page became ready after the error screen — dismissing it");
            [self finishLoading];
        }
    } else if ([stage isEqualToString:@"error"]) {
        NSString *jsMessage = [body[@"message"] isKindOfClass:NSString.class] ? body[@"message"] : @"Unknown JavaScript error";
        [self recordErrorMessage:jsMessage];
        if ([body[@"fatal"] boolValue]) {
            [self showFailure:@"Claude could not be started on this iOS version."
                      details:jsMessage];
        }
    }
}

@end

#pragma mark - WKDownloadDelegate

@implementation ViewController (Downloads)

- (void)download:(WKDownload *)download
decideDestinationUsingResponse:(NSURLResponse *)response
suggestedFilename:(NSString *)suggestedFilename
completionHandler:(void (^)(NSURL *))completionHandler {
    // The destination must not exist yet, hence a fresh directory per download.
    NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:directory
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:&error]) {
        NSLog(@"[download] cannot create directory: %@", error.localizedDescription);
        completionHandler(nil);
        return;
    }

    NSString *name = suggestedFilename.lastPathComponent;
    NSURL *destination = [NSURL fileURLWithPath:
                          [directory stringByAppendingPathComponent:name.length > 0 ? name : @"download"]];
    [self.downloadDestinations setObject:destination forKey:download];
    completionHandler(destination);
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSURL *file = [self.downloadDestinations objectForKey:download];
    [self.downloadDestinations removeObjectForKey:download];
    if (file == nil || self.presentedViewController != nil) {
        return;
    }

    [self shareItem:file];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    [self.downloadDestinations removeObjectForKey:download];
    NSLog(@"[download] failed: %@", error.localizedDescription);

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Download failed"
                                                                   message:error.localizedDescription
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentPanel:alert];
}

@end
