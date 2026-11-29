#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <CoreLocation/CoreLocation.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonCrypto.h>

static NSString *const kStoreKey = @"rituel.store";
// Fallback when location is denied or unavailable: Nantes
static const double kFallbackLat = 47.2184, kFallbackLon = -1.5536;

@interface WeakHandler : NSObject <WKScriptMessageHandler>
@property (nonatomic, weak) id<WKScriptMessageHandler> target;
@end
@implementation WeakHandler
- (void)userContentController:(WKUserContentController *)c didReceiveScriptMessage:(WKScriptMessage *)m {
    [self.target userContentController:c didReceiveScriptMessage:m];
}
@end

@interface WebVC : UIViewController <WKScriptMessageHandler, WKNavigationDelegate, UIScrollViewDelegate, CLLocationManagerDelegate>
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, strong) CLLocationManager *loc;
@property (nonatomic, assign) BOOL pageReady;
@property (nonatomic, assign) BOOL fetching;
@property (nonatomic, copy) NSString *pendingFeed;
@property (nonatomic, copy) NSString *sentFeed;
@property (nonatomic, assign) BOOL publishScheduled;
@property (nonatomic, assign) BOOL groupOK;
@property (nonatomic, assign) int keychainStatus;
@property (nonatomic, assign) long remoteStatus;
@end

@implementation WebVC

- (NSURL *)backupURL {
    NSURL *docs = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    return [docs URLByAppendingPathComponent:@"Rituel-sauvegarde.json"];
}

- (NSMutableDictionary *)store {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kStoreKey];
    if (d.count == 0) {
        // Defaults empty (fresh install / reset): restore from the backup file if present
        NSData *bk = [NSData dataWithContentsOfURL:[self backupURL]];
        NSDictionary *r = bk ? [NSJSONSerialization JSONObjectWithData:bk options:0 error:nil] : nil;
        if ([r isKindOfClass:[NSDictionary class]] && r.count) {
            [[NSUserDefaults standardUserDefaults] setObject:r forKey:kStoreKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
            d = r;
        }
    }
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

- (void)writeBackup:(NSDictionary *)d {
    NSData *j = [NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingPrettyPrinted error:nil];
    if (j) [j writeToURL:[self backupURL] options:NSDataWritingAtomic error:nil];
}

- (NSString *)groupID {
    NSArray *alt = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"ALTAppGroups"];
    if ([alt isKindOfClass:[NSArray class]] && alt.count) return alt.firstObject;
    return @"group.com.mihol.rituel";
}

- (void)loadView {
    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    WKUserContentController *ucc = [WKUserContentController new];
    WeakHandler *wh = [WeakHandler new];
    wh.target = self;
    [ucc addScriptMessageHandler:wh name:@"store"];
    [ucc addScriptMessageHandler:wh name:@"haptic"];
    [ucc addScriptMessageHandler:wh name:@"weather"];
    [ucc addScriptMessageHandler:wh name:@"widget"];

    NSData *json = [NSJSONSerialization dataWithJSONObject:[self store] options:0 error:nil];
    NSString *js = [NSString stringWithFormat:@"window.__STORE=%@;window.__NATIVE=1;",
                    [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ?: @"{}"];
    [ucc addUserScript:[[WKUserScript alloc] initWithSource:js
                                              injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                           forMainFrameOnly:YES]];
    cfg.userContentController = ucc;

    self.web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
    self.web.opaque = NO;
    self.web.backgroundColor = [UIColor systemBackgroundColor];
    self.web.scrollView.backgroundColor = [UIColor clearColor];
    self.web.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.web.allowsLinkPreview = NO;
    self.web.navigationDelegate = self;
    // No zoom
    self.web.scrollView.delegate = self;
    self.web.scrollView.minimumZoomScale = 1.0;
    self.web.scrollView.maximumZoomScale = 1.0;
    self.web.scrollView.bouncesZoom = NO;
    self.web.scrollView.pinchGestureRecognizer.enabled = NO;
    self.web.scrollView.showsVerticalScrollIndicator = NO;
    self.view = self.web;
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView { return nil; }
- (void)scrollViewDidZoom:(UIScrollView *)scrollView { scrollView.zoomScale = 1.0; }

- (void)viewDidLoad {
    [super viewDidLoad];
    NSURL *www = [[NSBundle mainBundle] URLForResource:@"www" withExtension:nil];
    [self.web loadFileURL:[www URLByAppendingPathComponent:@"index.html"] allowingReadAccessToURL:www];

    self.loc = [CLLocationManager new];
    self.loc.delegate = self;
    self.loc.desiredAccuracy = kCLLocationAccuracyKilometer;

    __weak typeof(self) ws = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            [ws.web evaluateJavaScript:@"(function(){var t=(new Date().getDay()+6)%7;if(typeof render==='function'){if(typeof today!=='undefined'&&t!==today){today=t;sel=t}render()}})()" completionHandler:nil];
            [ws refreshWeather];
        }];
}

- (void)webView:(WKWebView *)w didFinishNavigation:(WKNavigation *)nav {
    self.pageReady = YES;
    [self refreshWeather];
}

#pragma mark - Weather (UV)

- (void)refreshWeather {
    if (!self.pageReady || self.fetching) return;
    CLAuthorizationStatus st;
    if (@available(iOS 14.0, *)) st = self.loc.authorizationStatus; else st = [CLLocationManager authorizationStatus];
    if (st == kCLAuthorizationStatusNotDetermined) { [self.loc requestWhenInUseAuthorization]; return; }
    if (st == kCLAuthorizationStatusAuthorizedWhenInUse || st == kCLAuthorizationStatusAuthorizedAlways) {
        self.fetching = YES;
        [self.loc requestLocation];
    } else {
        [self fetchLat:kFallbackLat lon:kFallbackLon city:@"Nantes"];
    }
}

- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)m { self.fetching = NO; [self refreshWeather]; }
- (void)locationManager:(CLLocationManager *)m didChangeAuthorizationStatus:(CLAuthorizationStatus)s { self.fetching = NO; [self refreshWeather]; }

- (void)locationManager:(CLLocationManager *)m didUpdateLocations:(NSArray<CLLocation *> *)locs {
    CLLocation *l = locs.lastObject;
    if (!l) { self.fetching = NO; [self fetchLat:kFallbackLat lon:kFallbackLon city:@"Nantes"]; return; }
    [[CLGeocoder new] reverseGeocodeLocation:l completionHandler:^(NSArray<CLPlacemark *> *pm, NSError *e) {
        NSString *city = pm.firstObject.locality ?: @"";
        [self fetchLat:l.coordinate.latitude lon:l.coordinate.longitude city:city];
    }];
}

- (void)locationManager:(CLLocationManager *)m didFailWithError:(NSError *)error {
    self.fetching = NO;
    [self fetchLat:kFallbackLat lon:kFallbackLon city:@"Nantes"];
}

- (void)fetchLat:(double)lat lon:(double)lon city:(NSString *)city {
    self.fetching = YES;
    NSString *u = [NSString stringWithFormat:@"https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f&hourly=uv_index&daily=uv_index_max&timezone=auto&forecast_days=3", lat, lon];
    [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:u] completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.fetching = NO;
            if (!data || e) return;
            NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!json) return;
            NSData *cj = [NSJSONSerialization dataWithJSONObject:@[city ?: @""] options:0 error:nil];
            NSString *cityJs = [[NSString alloc] initWithData:cj encoding:NSUTF8StringEncoding];
            NSString *js = [NSString stringWithFormat:@"window.__weather&&window.__weather(%@,%@[0])", json, cityJs];
            [self.web evaluateJavaScript:js completionHandler:nil];
        });
    }] resume];
}


#pragma mark - Widget sharing (App Group, then shared keychain)

- (NSString *)teamPrefix {
    NSDictionary *q = @{(id)kSecClass:(id)kSecClassGenericPassword, (id)kSecAttrService:@"rituel.probe",
                        (id)kSecAttrAccount:@"probe", (id)kSecReturnAttributes:@YES};
    CFTypeRef res = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &res);
    if (st == errSecItemNotFound) {
        NSDictionary *a = @{(id)kSecClass:(id)kSecClassGenericPassword, (id)kSecAttrService:@"rituel.probe",
                            (id)kSecAttrAccount:@"probe", (id)kSecValueData:[@"1" dataUsingEncoding:NSUTF8StringEncoding],
                            (id)kSecAttrAccessible:(id)kSecAttrAccessibleAfterFirstUnlock, (id)kSecReturnAttributes:@YES};
        st = SecItemAdd((__bridge CFDictionaryRef)a, &res);
    }
    if (st != errSecSuccess || !res) return nil;
    NSDictionary *attrs = (__bridge_transfer NSDictionary *)res;
    NSString *g = attrs[(id)kSecAttrAccessGroup];
    NSRange r = [g rangeOfString:@"."];
    return (g && r.location != NSNotFound) ? [g substringToIndex:r.location] : nil;
}

- (void)shareWithWidget:(NSString *)json {
    // 1) App Group (works when the signing profile allows it)
    NSString *gid = [self groupID];
    BOOL groupOK = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:gid] != nil;
    if (groupOK) {
        NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:gid];
        [g setObject:json forKey:@"widget"];
        [g synchronize];
    }
    // 2) Keychain item in the app's own access group (TEAMID.bundleid), readable by the widget
    //    when the profile grants TEAMID.* (typical for paid/enterprise certificates).
    OSStatus kst = -1;
    NSString *prefix = [self teamPrefix];
    if (prefix) {
        for (NSString *ag in @[[prefix stringByAppendingString:@".rituel.shared"],
                               [NSString stringWithFormat:@"%@.%@", prefix, [NSBundle mainBundle].bundleIdentifier]]) {
            NSDictionary *base = @{(id)kSecClass:(id)kSecClassGenericPassword, (id)kSecAttrService:@"rituel",
                                   (id)kSecAttrAccount:@"widget", (id)kSecAttrAccessGroup:ag};
            SecItemDelete((__bridge CFDictionaryRef)base);
            NSMutableDictionary *add = [base mutableCopy];
            add[(id)kSecValueData] = [json dataUsingEncoding:NSUTF8StringEncoding];
            add[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlock;
            OSStatus st = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
            if (kst != errSecSuccess) kst = st;
        }
    }
    self.groupOK = groupOK;
    self.keychainStatus = (int)kst;
    Class wb = NSClassFromString(@"RituelWidgetBridge");
    if (wb && [wb respondsToSelector:@selector(reload)]) [wb performSelector:@selector(reload)];
    [self schedulePublish:json];
}


#pragma mark - Online relay (works with any certificate)

- (NSData *)sha256:(NSString *)s {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char h[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, h);
    return [NSData dataWithBytes:h length:CC_SHA256_DIGEST_LENGTH];
}
- (NSString *)hex:(NSData *)d {
    NSMutableString *m = [NSMutableString string];
    const unsigned char *b = d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) [m appendFormat:@"%02x", b[i]];
    return m;
}
- (NSString *)vendorID { return [self syncCode]; }
// Pairing code shown in the app and typed once in the widget settings.
- (NSString *)syncCode {
    NSString *c = [[NSUserDefaults standardUserDefaults] stringForKey:@"rituel.syncCode"];
    if (c.length == 10) return c;
    const char *al = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    uint8_t r[10]; char b[11];
    SecRandomCopyBytes(kSecRandomDefault, 10, r);
    for (int i = 0; i < 10; i++) b[i] = al[r[i] % 32];
    b[10] = 0;
    c = [NSString stringWithUTF8String:b];
    [[NSUserDefaults standardUserDefaults] setObject:c forKey:@"rituel.syncCode"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    return c;
}
- (NSString *)ifvSecret {
    NSString *u = [UIDevice currentDevice].identifierForVendor.UUIDString ?: @"none";
    return [[u stringByReplacingOccurrencesOfString:@"-" withString:@""] uppercaseString];
}
- (NSString *)topicFor:(NSString *)secret {
    return [@"rituel_" stringByAppendingString:[[self hex:[self sha256:[@"topic|" stringByAppendingString:secret]]] substringToIndex:28]];
}
- (NSString *)syncTopic { return [self topicFor:[self vendorID]]; }
- (NSData *)encrypt:(NSData *)plain secret:(NSString *)secret {
    NSData *key = [self sha256:[@"key|" stringByAppendingString:secret]];
    uint8_t iv[16];
    if (SecRandomCopyBytes(kSecRandomDefault, 16, iv) != errSecSuccess) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:plain.length + kCCBlockSizeAES128];
    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, key.bytes, kCCKeySizeAES256, iv,
                                 plain.bytes, plain.length, out.mutableBytes, out.length, &outLen);
    if (st != kCCSuccess) return nil;
    out.length = outLen;
    NSMutableData *r = [NSMutableData dataWithBytes:iv length:16];
    [r appendData:out];
    return r;
}
- (void)schedulePublish:(NSString *)json {
    self.pendingFeed = json;
    if (self.publishScheduled) return;
    self.publishScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.publishScheduled = NO;
        [self publishNow];
    });
}
- (void)publishNow {
    NSString *json = self.pendingFeed;
    if (!json || [json isEqualToString:self.sentFeed]) { [self reportSync]; return; }
    NSArray *secrets = @[[self ifvSecret], [self syncCode]];
    __block NSInteger left = secrets.count;
    __block long best = 0;
    for (NSString *secret in secrets) {
        NSData *enc = [self encrypt:[json dataUsingEncoding:NSUTF8StringEncoding] secret:secret];
        if (!enc) { left--; continue; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://ntfy.sh/" stringByAppendingString:[self topicFor:secret]]]];
        req.HTTPMethod = @"POST";
        req.HTTPBody = [[enc base64EncodedStringWithOptions:0] dataUsingEncoding:NSUTF8StringEncoding];
        [req setValue:@"text/plain" forHTTPHeaderField:@"Content-Type"];
        req.timeoutInterval = 15;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            dispatch_async(dispatch_get_main_queue(), ^{
                long code = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : -1;
                if (code == 200 || best == 0) best = code;
                if (--left > 0) return;
                self.remoteStatus = best;
                if (best == 200) self.sentFeed = json;
                Class wb = NSClassFromString(@"RituelWidgetBridge");
                if (wb && [wb respondsToSelector:@selector(reload)]) [wb performSelector:@selector(reload)];
                [self reportSync];
            });
        }] resume];
    }
}
- (void)reportSync {
    NSString *t = [self topicFor:[self ifvSecret]];
    NSString *code = [t substringFromIndex:t.length - 4];
    NSString *js = [NSString stringWithFormat:@"window.__widgetSync&&window.__widgetSync({group:%@,keychain:%d,remote:%ld,code:'%@'})",
                    self.groupOK ? @"true" : @"false", self.keychainStatus, self.remoteStatus, code];
    [self.web evaluateJavaScript:js completionHandler:nil];
}

#pragma mark - Bridge

- (void)userContentController:(WKUserContentController *)c didReceiveScriptMessage:(WKScriptMessage *)m {
    if ([m.name isEqualToString:@"store"] && [m.body isKindOfClass:[NSDictionary class]]) {
        NSString *k = m.body[@"k"]; NSString *v = m.body[@"v"];
        if (![k isKindOfClass:[NSString class]] || ![v isKindOfClass:[NSString class]]) return;
        NSMutableDictionary *d = [self store];
        d[k] = v;
        [[NSUserDefaults standardUserDefaults] setObject:d forKey:kStoreKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
        [self writeBackup:d];
    } else if ([m.name isEqualToString:@"haptic"]) {
        if ([m.body isEqual:@"success"]) {
            [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
        } else {
            UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [g impactOccurred];
        }
    } else if ([m.name isEqualToString:@"widget"] && [m.body isKindOfClass:[NSString class]]) {
        [self shareWithWidget:m.body];
    } else if ([m.name isEqualToString:@"weather"]) {
        [self refreshWeather];
    }
}

- (void)webView:(WKWebView *)w decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))h {
    NSURL *u = a.request.URL;
    if (a.navigationType == WKNavigationTypeLinkActivated && ![u isFileURL]) {
        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
        h(WKNavigationActionPolicyCancel);
        return;
    }
    h(WKNavigationActionPolicyAllow);
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = [UIColor systemBackgroundColor];
    self.window.rootViewController = [WebVC new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
