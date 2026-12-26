#import <Foundation/Foundation.h>

// Central, cached access to the "YTMUltimate" preferences dictionary.
// All tweak modules read settings through here instead of hitting
// NSUserDefaults in every hook. The cache is invalidated whenever the
// dictionary changes (our own writes post YTMUPrefsChangedNotification;
// NSUserDefaultsDidChangeNotification covers any other writer).

#ifdef __cplusplus
extern "C" {
#endif

extern NSString *const YTMUPrefsChangedNotification;

NSDictionary *YTMUAllPrefs(void);
BOOL YTMUBool(NSString *key);
NSInteger YTMUInt(NSString *key);
double YTMUDouble(NSString *key);
NSString *YTMUString(NSString *key);
void YTMUSetObject(id object, NSString *key);
void YTMUReplacePrefs(NSDictionary *prefs);

// Master switch, honoring safe mode: after repeated crash launches the
// tweak reports itself disabled so every hook falls back to %orig,
// while the settings page (not gated on this) stays reachable.
BOOL YTMUEnabled(void);
BOOL YTMUSafeModeActive(void);
void YTMUResetSafeMode(void);

#ifdef __cplusplus
}
#endif

// Legacy per-file helper, kept as a one-line wrapper so existing call
// sites stay untouched. The master key goes through YTMUEnabled() so
// safe mode disables all hooks that check it.
static inline BOOL YTMU(NSString *key) {
    if ([key isEqualToString:@"YTMUltimateIsEnabled"]) return YTMUEnabled();
    return YTMUBool(key);
}

// Private-ivar access that cannot crash the app when a YT Music update
// renames or removes the ivar: KVC raises NSUnknownKeyException for a
// missing key, so probe inside @try and fall back to nil / no-op.
static inline id YTMUSafeValue(id object, NSString *key) {
    if (!object) return nil;
    @try { return [object valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static inline void YTMUSafeSetValue(id object, id value, NSString *key) {
    if (!object) return;
    @try { [object setValue:value forKey:key]; } @catch (NSException *e) {}
}
