// Offline boundary tests for the dynamically loaded Sparkle adapter.
#import "../src/macos/updates.m"
#include <assert.h>

void lb_update_changed(void) {}

@interface TestUpdater : NSObject <LBUpdater>
@property(nonatomic) BOOL automaticallyChecksForUpdates, canCheckForUpdates, sessionInProgress;
@property(nonatomic) BOOL started, failStart;
@property(nonatomic) NSUInteger launches, probes;
@end
@implementation TestUpdater
- (BOOL)startUpdater:(NSError **)error { self.started=!self.failStart; return self.started; }
- (void)checkForUpdatesInBackground { assert(self.started); self.launches++; }
- (void)checkForUpdateInformation { self.probes++; self.sessionInProgress=YES; }
@end

@interface TestController : NSObject
@property(nonatomic,strong) TestUpdater *updater;
@property(nonatomic) NSUInteger offers;
@end
@implementation TestController
- (void)checkForUpdates:(id)sender { self.offers++; }
@end

int main(void) {
    @autoreleasepool {
        TestUpdater *updater=[TestUpdater new];
        assert(startScheduler(updater,NULL) && updater.launches==0);
        updater.automaticallyChecksForUpdates=YES;
        updater.failStart=YES;
        assert(!startScheduler(updater,NULL) && updater.launches==0);
        updater.failStart=NO;
        assert(startScheduler(updater,NULL) && updater.launches==1);

        NSString *list=@"[{\"draft\":false,\"tag_name\":\"updates\"},"
            "{\"draft\":true,\"tag_name\":\"v1.0.0\"},"
            "{\"draft\":false,\"tag_name\":\"v0.0.11-rc\"},"
            "{\"draft\":false,\"tag_name\":\"v0.0.9\"},"
            "{\"draft\":false,\"tag_name\":\"v0.0.10\",\"prerelease\":true}]";
        NSString *version=releaseVersion([list dataUsingEncoding:NSUTF8StringEncoding]);
        assert([version isEqual:@"0.0.10"]);
        assert(!releaseVersion([@"not json" dataUsingEncoding:NSUTF8StringEncoding]));
        assert(releaseStatus(@"0.0.9",nil)==LBFeedUnavailable);
        assert(releaseStatus(@"0.0.9",version)==LBPublicAhead);
        assert(releaseStatus(@"0.0.10",version)==LBPublicMatches);
        assert(releaseStatus(@"0.0.11",version)==LBLocalAhead);

        NSError *offline=[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
        NSError *wrapped=[NSError errorWithDomain:@"SUSparkleErrorDomain" code:2001 userInfo:@{NSUnderlyingErrorKey:offline}];
        assert(failureState(wrapped)==LBOffline);
        assert(failureState([NSError errorWithDomain:@"SUSparkleErrorDomain" code:3001 userInfo:nil])==LBInvalidSignature);
        assert(failureState([NSError errorWithDomain:@"SUSparkleErrorDomain" code:1001 userInfo:nil])==LBNoUpdate);

        TestController *fake=[TestController new];
        fake.updater=updater;
        controller=(id)fake;
        updater.canCheckForUpdates=YES;
        state=LBPublicAhead;
        assert(lb_check_updates() && lb_check_updates());
        assert(updater.probes==1 && fake.offers==0);
        updater.sessionInProgress=NO;
        state=LBAvailable;
        assert(lb_check_updates() && fake.offers==1);
        puts("OK  startup scheduling, public versions, errors and update authorization");
    }
}
