#import "YTMUPrefs.h"
#import <dispatch/dispatch.h>

NSString *const YTMUPrefsChangedNotification = @"YTMUPrefsChangedNotification";

// Safe-mode bookkeeping lives outside the exported prefs dictionary.
static NSString *const YTMULaunchInProgressKey = @"YTMULaunchInProgress";
static NSString *const YTMUCrashCountKey = @"YTMUCrashCount";
static NSString *const YTMUSafeModeKey = @"YTMUSafeMode";
static const NSInteger YTMUSafeModeCrashThreshold = 2;
static const NSTimeInterval YTMULaunchSettleSeconds = 10.0;

static NSDictionary *cachedPrefs = nil;
static BOOL cacheValid = NO;

static void YTMUInvalidateCache(void) {
    @synchronized ([NSUserDefaults class]) {
        cachedPrefs = nil;
        cacheValid = NO;
    }
}

NSDictionary *YTMUAllPrefs(void) {
    @synchronized ([NSUserDefaults class]) {
        if (!cacheValid) {
            cachedPrefs = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"] ?: @{};
            cacheValid = YES;
        }
        return cachedPrefs;
    }
}

BOOL YTMUBool(NSString *key) { return [YTMUAllPrefs()[key] boolValue]; }
NSInteger YTMUInt(NSString *key) { return [YTMUAllPrefs()[key] integerValue]; }
double YTMUDouble(NSString *key) { return [YTMUAllPrefs()[key] doubleValue]; }
NSString *YTMUString(NSString *key) {
    id value = YTMUAllPrefs()[key];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

void YTMUSetObject(id object, NSString *key) {
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithDictionary:YTMUAllPrefs()];
    if (object) prefs[key] = object; else [prefs removeObjectForKey:key];
    [[NSUserDefaults standardUserDefaults] setObject:prefs forKey:@"YTMUltimate"];
    YTMUInvalidateCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:YTMUPrefsChangedNotification object:nil];
}

void YTMUReplacePrefs(NSDictionary *prefs) {
    [[NSUserDefaults standardUserDefaults] setObject:prefs ?: @{} forKey:@"YTMUltimate"];
    YTMUInvalidateCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:YTMUPrefsChangedNotification object:nil];
}

BOOL YTMUSafeModeActive(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:YTMUSafeModeKey];
}

BOOL YTMUEnabled(void) {
    return !YTMUSafeModeActive() && YTMUBool(@"YTMUltimateIsEnabled");
}

void YTMUResetSafeMode(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:NO forKey:YTMUSafeModeKey];
    [defaults setInteger:0 forKey:YTMUCrashCountKey];
    [defaults setBool:NO forKey:YTMULaunchInProgressKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:YTMUPrefsChangedNotification object:nil];
}

__attribute__((constructor)) static void YTMUPrefsInit(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) { YTMUInvalidateCache(); }];

    // Crash-loop detection: the flag is set at launch and cleared once the
    // app has survived the settle window. Finding it still set on the next
    // launch means the previous run died early.
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults boolForKey:YTMULaunchInProgressKey]) {
        NSInteger crashes = [defaults integerForKey:YTMUCrashCountKey] + 1;
        [defaults setInteger:crashes forKey:YTMUCrashCountKey];
        if (crashes >= YTMUSafeModeCrashThreshold) {
            [defaults setBool:YES forKey:YTMUSafeModeKey];
        }
    }
    [defaults setBool:YES forKey:YTMULaunchInProgressKey];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(YTMULaunchSettleSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setBool:NO forKey:YTMULaunchInProgressKey];
        [defaults setInteger:0 forKey:YTMUCrashCountKey];
    });
}
