// The standalone Blood executable is also used by the CLI and unit tests.
// Load Sparkle only from the packaged application's signed Frameworks folder.
#import <AppKit/AppKit.h>

@protocol LBUpdater <NSObject>
@property(nonatomic) BOOL automaticallyChecksForUpdates;
@property(nonatomic,readonly) BOOL canCheckForUpdates;
@property(nonatomic,readonly) BOOL sessionInProgress;
- (BOOL)startUpdater:(NSError **)error;
- (void)checkForUpdatesInBackground;
- (void)checkForUpdateInformation;
@end

@interface SPUStandardUpdaterController : NSObject
- (instancetype)initWithStartingUpdater:(BOOL)start updaterDelegate:(id)delegate userDriverDelegate:(id)driver;
@property(nonatomic,readonly) id<LBUpdater> updater;
- (void)checkForUpdates:(id)sender;
@end

static SPUStandardUpdaterController *controller;
static BOOL testing, testAutomatic;
extern void lb_update_changed(void);

// Mirrored by update_status in preferences_info.blood. Sparkle calls its
// updater delegate on the main thread, for manual and scheduled checks.
typedef NS_ENUM(uint64_t, LBUpdateState) {
    LBUnavailable, LBIdle, LBChecking, LBAvailable, LBNoUpdate, LBFailed,
    LBFeedUnavailable, LBOffline, LBMoveApp, LBInvalidSignature,
    LBLocalAhead, LBPublicMatches, LBPublicAhead
};
static LBUpdateState state;
static void setState(LBUpdateState value) {
    if (state==value) return;
    state=value;
    lb_update_changed();
}

// Sparkle wraps transport errors. Use error codes, never localized strings.
static LBUpdateState failureState(NSError *error) {
    LBUpdateState fallback=LBFailed;
    for (NSError *cause=error; cause; cause=cause.userInfo[NSUnderlyingErrorKey]) {
        if ([cause.domain isEqual:NSURLErrorDomain]) {
            if (cause.code==NSURLErrorCancelled) return LBIdle;
            if (cause.code==NSURLErrorNotConnectedToInternet ||
                cause.code==NSURLErrorNetworkConnectionLost) return LBOffline;
        }
        if ([cause.domain isEqual:NSCocoaErrorDomain] && cause.code==NSUserCancelledError)
            return LBIdle;
        if (![cause.domain isEqual:@"SUSparkleErrorDomain"]) continue;
        switch (cause.code) {
            case 1001: return LBNoUpdate; // SUNoUpdateError
            case 1003: case 1005: return LBMoveApp; // disk image or translocation
            case 1002: case 2001: fallback=LBFeedUnavailable; break;
            case 3001: case 3002: return LBInvalidSignature;
            case 4007: return LBIdle; // SUInstallationCanceledError
        }
    }
    return fallback;
}

// Before the signed feed is published, GitHub can still tell the user
// which builds are public. Only read version labels. Never use this response
// to select an installer, change the feed URL or authorize installation.
static NSURLSessionDataTask *releaseTask;
static NSString *publicVersion;
NSString *lb_public_version(void) {return publicVersion;}

static NSString *releaseVersion(NSData *data) {
    if (!data.length || data.length>1024*1024) return nil;
    id releases=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![releases isKindOfClass:NSArray.class]) return nil;
    NSString *best=nil;
    for (id entry in releases) {
        if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"draft"] isEqual:@NO]) continue;
        NSString *tag=entry[@"tag_name"];
        if (![tag isKindOfClass:NSString.class] || tag.length<6 || tag.length>18 ||
            [tag rangeOfString:@"^v[0-9]{1,5}[.][0-9]{1,5}[.][0-9]{1,5}$"
                       options:NSRegularExpressionSearch].length!=tag.length) continue;
        NSString *version=[tag substringFromIndex:1];
        if (!best || [version compare:best options:NSNumericSearch]==NSOrderedDescending)
            best=version;
    }
    return best;
}

static LBUpdateState releaseStatus(NSString *current, NSString *published) {
    if (!published || !current.length) return LBFeedUnavailable;
    switch ([current compare:published options:NSNumericSearch]) {
        case NSOrderedAscending: return LBPublicAhead;
        case NSOrderedDescending: return LBLocalAhead;
        default: return LBPublicMatches;
    }
}

static void fetchReleaseInfo(void) {
    // /latest excludes prereleases. Use a bounded list and skip the feed tag.
    NSURL *url=[NSURL URLWithString:@"https://api.github.com/repos/Jet-SI/limbri/releases?per_page=10"];
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10];
    [request setValue:@"Limbri" forHTTPHeaderField:@"User-Agent"];
    NSURLSession *session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    setState(LBChecking);
    __block __weak NSURLSessionDataTask *task;
    releaseTask=[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        BOOL valid=!error && [response isKindOfClass:NSHTTPURLResponse.class] &&
            [(NSHTTPURLResponse *)response statusCode]==200;
        NSString *version=valid ? releaseVersion(data) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!releaseTask || releaseTask!=task) return;
            releaseTask=nil;
            publicVersion=version;
            NSString *current=[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
            setState(releaseStatus(current,version));
        });
    }];
    task=releaseTask;
    [releaseTask resume];
    [session finishTasksAndInvalidate];
}

@interface LBUpdateDelegate : NSObject
@end
@implementation LBUpdateDelegate
- (BOOL)updater:(id)updater mayPerformUpdateCheck:(NSInteger)kind error:(NSError **)error {
    [releaseTask cancel];
    releaseTask=nil;
    publicVersion=nil;
    setState(LBChecking);
    return YES;
}
- (void)updater:(id)updater didFindValidUpdate:(id)item {
    setState(LBAvailable);
}
- (void)updaterDidNotFindUpdate:(id)updater error:(NSError *)error {
    // Includes releases that do not support this Mac.
    setState(LBNoUpdate);
}
- (void)updater:(id)updater didFinishUpdateCycleForUpdateCheck:(NSInteger)kind error:(NSError *)error {
    if (error) {
        LBUpdateState result=failureState(error);
        if (result==LBFeedUnavailable && state==LBChecking && !testing) fetchReleaseInfo();
        else setState(result);
    } else if (state==LBChecking) setState(LBIdle);
}
@end
static LBUpdateDelegate *observer; // Sparkle holds a weak reference.

uint64_t lb_update_state(void) {
    return controller ? state : LBUnavailable;
}

static BOOL startScheduler(id<LBUpdater> updater, NSError **error) {
    if (![updater startUpdater:error]) return NO;
    // Start before Sparkle schedules its first run-loop turn. Sparkle owns
    // subsequent checks, including rescheduling on preference changes.
    if (updater.automaticallyChecksForUpdates) [updater checkForUpdatesInBackground];
    return YES;
}

bool lb_start_updates(void) {
    if (controller) return true;
    NSBundle *app=NSBundle.mainBundle;
    if (![app.bundleIdentifier isEqual:@"app.limbri.blood"]) return false;
    NSURL *url=[app.privateFrameworksURL URLByAppendingPathComponent:@"Sparkle.framework"];
    NSBundle *framework=[NSBundle bundleWithURL:url];
    NSError *error=nil;
    if (![framework loadAndReturnError:&error]) {
        NSLog(@"Cannot load Sparkle: %@",error);
        return false;
    }
    Class updaterClass=[framework classNamed:@"SPUStandardUpdaterController"];
    observer=[LBUpdateDelegate new];
    SPUStandardUpdaterController *instance=[[updaterClass alloc] initWithStartingUpdater:NO
        updaterDelegate:observer userDriverDelegate:nil];
    if (!instance.updater) return false;
    testing=[NSProcessInfo.processInfo.arguments containsObject:@"--smoke"];
    state=LBIdle;
    // Hidden UI tests never schedule a check or touch user update preferences.
    if (!testing && !startScheduler(instance.updater, &error)) {
        NSLog(@"Cannot start Sparkle: %@",error);
        return false;
    }
    controller=instance;
    return true;
}

bool lb_check_updates(void) {
    if (!controller || testing) return false;
    id<LBUpdater> updater=controller.updater;
    if (state==LBAvailable) {
        if (updater.canCheckForUpdates) [controller checkForUpdates:nil];
    } else if (!releaseTask && !updater.sessionInProgress) {
        // A probe reports its result inline. Only the explicit "View Update"
        // action above presents the standard signed update/install dialog.
        [updater checkForUpdateInformation];
    }
    return true;
}

bool lb_automatic_checks(void) {
    return testing ? testAutomatic : controller.updater.automaticallyChecksForUpdates;
}

bool lb_set_automatic_checks(bool enabled) {
    if (!controller) return false;
    if (testing) {testAutomatic=enabled;return true;}
    controller.updater.automaticallyChecksForUpdates=enabled;
    return true;
}
