//
//  mobilegestalt.m
//  Cyanide
//
//  Ported from lara by rooootdev (https://github.com/rooootdev/lara,
//  views/tweaks/mobilegestalt/GestaltView.swift), with his permission. lara's
//  editor is based on SparseBox by khanhduytran0 (thanks to @jurre111 and
//  @lunginspector, as credited there); the keys are Nugget's by leminlimez.
//
//  Differences from lara:
//  - Turning a tweak off puts back the device's original value instead of
//    deleting the key, and a capability the device already has is shown as
//    built in rather than offered.
//  - The MobileGestalt cache is updated in place so its inode-bound metadata
//    is preserved. Every write keeps a dated backup, verifies the bytes written,
//    and rolls back in place on failure.
//  - The CacheData offsets come from the OTA blocker's lookup, which checks
//    every step instead of asserting.
//

#import "mobilegestalt.h"
#import "darksword_ota.h"
#import "../LogTextView.h"
#import "../kexploit/vnode.h"
#import <UIKit/UIKit.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <string.h>
#import <sys/utsname.h>
#import <unistd.h>

static NSString * const kMGCacheExtra = @"CacheExtra";
static NSString * const kMGCacheData = @"CacheData";
static NSString * const kMGArtworkKey = @"oPeik/9e8lQWMszEjbPzng";
static NSString * const kMGArtworkSubtype = @"ArtworkDeviceSubType";
static NSString * const kMGArtworkName = @"ArtworkDeviceProductDescription";
static NSString * const kMGProductTypeKey = @"h9jDsbgj7xIVeIQ8S3/X3Q";
static NSString * const kMGDeviceClassKey = @"+3Uf0Pm5F8Xy7Onyvko0vA";
static NSString * const kMGRegionCodeKey = @"h63QSdBCiT/z0WU6rdQv6Q";
static NSString * const kMGRegionInfoKey = @"zHeENZu+wbg7PUprwNwBWg";
// Folder mode to put back if a write that widened it was interrupted.
static NSString * const kMGDirRestoreDefaultsKey = @"MobileGestaltDirModeRestore";
static NSString * const kMGFileRestoreDefaultsKey = @"MobileGestaltFileModeRestore";
static const NSUInteger kMGMaxBackups = 10;

static const char *kMGIPadUIKeys[] = {
    "uKc7FPnEO++lVhHWHFlGbQ",   // iPad
    "mG0AnH/Vy1veoqoLRAIgTA",   // MedusaFloatingLiveAppCapability
    "UCG5MkVahJxG1YULbbd5Bg",   // MedusaOverlayAppCapability
    "ZYqko/XM5zD3XBfN5RmaXA",   // MedusaPinnedAppCapability
    "nVh/gwNpy7Jv1NOk00CMrw",   // MedusaPIPCapability
    "qeaj75wk3HF4DwQ8qbIi7g",   // DeviceSupportsEnhancedMultitasking
    NULL,
};
static const char *kMGIPadUIClassKey = "mtrAoWJ3gsq+I90ZnQ0vQw";   // CacheData: device class number
// China-model restrictions ("green tea": FaceTime Audio, eSIM and others),
// two booleans in CacheData. Idea and values from GestaltX by huamidev, which
// hard-codes their offsets for one iOS 27.3 layout; here they are looked up.
static const char *kMGGreenTeaKey = "iyfxmLogGVIaH7aEgqwcIA";
static const char *kMGNotGreenTeaKey = "4snMZS8LJkSctKypt2m+xA";
// More places the model name is cached (GestaltX writes them too).
static NSString * const kMGModelNameKeys[] = { @"Z/dqyWS6OZTRy10UcmUAhw", @"bbtR9jQx50Fv5Af/affNtA" };
static const char *kMGInternalKeys[] = {
    "EqrsVvjcYDdxHBiQmGhAWw",   // AppleInternalInstallCapability
    "Oji6HRoPi7rH7HPdWVakuw",   // HasInternalSettingsBundle
    "LBJfwOEzExRxzlAnSuI7eg",   // InternalBuild
    NULL,
};

static const MGTweak kMGTweaks[] = {
    // Software
    { "Dynamic Island", "The Dynamic Island on a device without one. May not work on every model.",
      "platter.filled.top.iphone", "Software", MGTweakKindKeys,
      { "YlEtTtHlNesRBMal1CqRaA", NULL }, 0, MGTweakFlagNone, NULL },
    { "Always-On Display", "The dimmed Lock Screen stays on.",
      "sun.max", "Software", MGTweakKindKeys,
      { "j8/Omm6s1lsmTDFsXjsBfA", "2OOJf1VhaM7NxfRok3HbWQ", NULL }, 18.0, MGTweakFlagNone, NULL },
    { "Always-On Vibrancy", "Brighter, more colourful always-on Lock Screen.",
      "rays", "Software", MGTweakKindKeys,
      { "ykpu7qyhqFweVMKtxNylWA", NULL }, 18.0, MGTweakFlagNone, NULL },
    { "Charge Limit", "The 80 % to 100 % charge limit in Battery settings.",
      "battery.100.bolt", "Software", MGTweakKindKeys,
      { "37NVydb//GP/GrhuTN+exg", NULL }, 17.0, MGTweakFlagNone, NULL },
    { "Boot Chime", "The startup sound option in Accessibility → Audio.",
      "speaker.wave.3", "Software", MGTweakKindKeys,
      { "QHxt+hGLaBPbQJbXiUJX3w", NULL }, 0, MGTweakFlagNone, NULL },
    { "Liquid Glass in Low Power Mode", "Keeps the Liquid Glass effects in Low Power Mode.",
      "app.background.dotted", "Software", MGTweakKindKeys,
      { "SAGvsp6O6kAQ4fEfDJpC4Q", NULL }, 26.0, MGTweakFlagNone, NULL },
    { "Disable Wallpaper Parallax", "The wallpaper no longer moves when you tilt the device.",
      "move.3d", "Software", MGTweakKindKeys,
      { "UIParallaxCapability", NULL }, 0, MGTweakFlagValueZero, NULL },

    // Hardware
    { "Camera Control", "The Camera Control settings (there is no button to use them).",
      "camera.shutter.button", "Hardware", MGTweakKindKeys,
      { "CwvKxM2cEogD3p+HYgaW0Q", "oOV1jhJbdV3AddkcCg0AEA", NULL }, 18.0, MGTweakFlagNone, NULL },
    { "Action Button", "The Action Button settings page.",
      "button.vertical.left.press", "Hardware", MGTweakKindKeys,
      { "cT44WE1EohiwRzhsZ8xEsw", NULL }, 17.0, MGTweakFlagNone, NULL },
    { "Crash Detection", "The Crash Detection settings. May not work.",
      "car", "Hardware", MGTweakKindKeys,
      { "HCzWusHQwZDea6nNhaKndw", NULL }, 0, MGTweakFlagNone, NULL },
    { "Tap to Wake", "Tap the screen to wake it (devices with a Home button).",
      "hand.tap", "Hardware", MGTweakKindKeys,
      { "yZf3GTRMGTuwSV/lD7Cagw", NULL }, 0, MGTweakFlagHomeButtonOnly, NULL },
    { "PWM Display Setting", "The Display Pulse Width Modulation option.",
      "eye", "Hardware", MGTweakKindKeys,
      { "6IejgN+1Fmu5/QrZFOIeNw", NULL }, 26.0, MGTweakFlagNone, NULL },

    // Eligibility
    { "Apple Intelligence", "Marks the device as able to run Apple Intelligence.",
      "apple.intelligence", "Eligibility", MGTweakKindKeys,
      { "A62OafQ85EJAiiqKn4agtg", NULL }, 18.1, MGTweakFlagNone, NULL },
    { "Disable Region Restrictions", "Reports a US model (US, LL/A).",
      "globe", "Eligibility", MGTweakKindRegion,
      { NULL }, 0, MGTweakFlagConfirm,
      "Don't use this to get around restrictions your country requires by law (for example the camera shutter sound)." },
    { "Remove China Restrictions (Experimental)", "For mainland China models: FaceTime Audio, eSIM and other features. Restart after applying. May have no effect.",
      "flag.slash", "Eligibility", MGTweakKindGreenTea,
      { NULL }, 0, MGTweakFlagConfirm,
      "Experimental and untested on this iOS version. It only changes what MobileGestalt reports; the hardware, your carrier and Apple's servers can still block these features. Restart the device after applying. Turning it off puts the original values back." },
    { "Security Research Device UI", "Shows the Security Research Device settings.",
      "terminal", "Eligibility", MGTweakKindKeys,
      { "XYlJKKkj2hztRP1NWWnhlw", NULL }, 26.0, MGTweakFlagNone, NULL },

    // iPadOS
    { "Allow Installing iPadOS Apps", "iPad-only apps can be installed.",
      "plus.app", "iPadOS", MGTweakKindKeys,
      { "9MZ5AdH43csAUajl/dU+IQ", NULL }, 0, MGTweakFlagValueIntList12, NULL },
    { "Apple Pencil", "The Apple Pencil settings.",
      "pencil", "iPadOS", MGTweakKindKeys,
      { "yhHcB0iH0d1XzPO/CFd3ow", NULL }, 0, MGTweakFlagNone, NULL },
    { "Stage Manager", "Stage Manager multitasking.",
      "squares.leading.rectangle", "iPadOS", MGTweakKindKeys,
      { "qeaj75wk3HF4DwQ8qbIi7g", NULL }, 0, MGTweakFlagIPadOnly, NULL },
    { "iPadOS Interface", "The iPad interface and multitasking on an iPhone. Unstable.",
      "ipad", "iPadOS", MGTweakKindIPadUI,
      { NULL }, 0, MGTweakFlagIPhoneOnly | MGTweakFlagConfirm,
      "This is risky. Don't use it with an alphanumeric passcode. Never turn off \"Show Dock\" in Stage Manager, or the device bootloops when you rotate it to landscape. Apps can be unstable and app data can disappear." },

    // Internal
    { "Internal Storage Info", "Internal storage details in Settings.",
      "externaldrive", "Internal", MGTweakKindKeys,
      { "LBJfwOEzExRxzlAnSuI7eg", NULL }, 0, MGTweakFlagNone, NULL },
    { "Internal Features", "Apple-internal options in Settings. Turning OTA updates back on in Cyanide clears these flags again.",
      "gearshape", "Internal", MGTweakKindInternal,
      { NULL }, 0, MGTweakFlagNone, NULL },
    { "Metal HUD in All Apps", "Allows the Metal performance overlay in every app. Turning OTA updates back on in Cyanide clears it.",
      "cpu", "Internal", MGTweakKindKeys,
      { "EqrsVvjcYDdxHBiQmGhAWw", NULL }, 0, MGTweakFlagNone, NULL },

    { NULL },
};

const MGTweak *mg_tweaks(void)
{
    return kMGTweaks;
}

#pragma mark - Device

NSString *mg_machine_name(void)
{
    struct utsname info;
    if (uname(&info) != 0) return @"";
    return [NSString stringWithUTF8String:info.machine] ?: @"";
}

double mg_system_version(void)
{
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    return (double)v.majorVersion + (double)v.minorVersion / 10.0;
}

static BOOL mg_has_home_button(void)
{
    UIDevice *device = UIDevice.currentDevice;
    SEL sel = NSSelectorFromString(@"_hasHomeButton");
    if ([device respondsToSelector:sel]) {
        BOOL (*call)(id, SEL) = (BOOL (*)(id, SEL))[device methodForSelector:sel];
        return call(device, sel);
    }
    return NO;
}

static BOOL mg_is_ipad(void)
{
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
}

BOOL mg_tweak_available(const MGTweak *t, NSString **why)
{
    NSString *reason = nil;
    if (t->minVersion > 0 && mg_system_version() + 0.001 < t->minVersion)
        reason = [NSString stringWithFormat:@"Needs iOS %g or later.", t->minVersion];
    else if ((t->flags & MGTweakFlagHomeButtonOnly) && !mg_has_home_button())
        reason = @"Only on devices with a Home button.";
    else if ((t->flags & MGTweakFlagIPadOnly) && !mg_is_ipad())
        reason = @"Only on iPad.";
    else if ((t->flags & MGTweakFlagIPhoneOnly) && mg_is_ipad())
        reason = @"Only on iPhone.";
    if (why) *why = reason;
    return reason == nil;
}

#pragma mark - Backups

static NSString *mg_backup_dir(void)
{
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"MobileGestalt"];
}

NSString *mg_original_backup_path(void)
{
    return [mg_backup_dir() stringByAppendingPathComponent:@"Original.plist"];
}

BOOL mg_has_original_backup(void)
{
    return [NSFileManager.defaultManager fileExistsAtPath:mg_original_backup_path()];
}

static NSDictionary *mg_parse(NSData *data, NSPropertyListMutabilityOptions options)
{
    if (data.length == 0) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:options format:NULL error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) return nil;
    if (![plist[kMGCacheExtra] isKindOfClass:NSDictionary.class] || [plist[kMGCacheExtra] count] == 0) return nil;
    return plist;
}

// The original backup's CacheExtra, read once.
static NSDictionary *mg_original_extra(void)
{
    static NSDictionary *extra;
    @synchronized (NSNull.null) {
        if (!extra) {
            NSDictionary *plist = mg_parse([NSData dataWithContentsOfFile:mg_original_backup_path()],
                                           NSPropertyListImmutable);
            extra = plist[kMGCacheExtra];
        }
        return extra;
    }
}

// The original backup's CacheData, read once.
static NSData *mg_original_cachedata(void)
{
    static NSData *data;
    @synchronized (NSNull.null) {
        if (!data) {
            NSDictionary *plist = mg_parse([NSData dataWithContentsOfFile:mg_original_backup_path()],
                                           NSPropertyListImmutable);
            id d = plist[kMGCacheData];
            if ([d isKindOfClass:NSData.class]) data = d;
        }
        return data;
    }
}

// NO when the dated copy of the current file could not be written: the caller
// must then not write, or "every write is backed up" would not be true.
static BOOL mg_keep_backup(NSData *current)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [mg_backup_dir() stringByAppendingPathComponent:@"Backups"];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSString *path = [dir stringByAppendingPathComponent:
                      [[fmt stringFromDate:NSDate.date] stringByAppendingPathExtension:@"plist"]];
    if (![current writeToFile:path atomically:YES]) {
        printf("[MG] backup of the current file failed\n");
        return NO;
    }
    NSArray *all = [[fm contentsOfDirectoryAtPath:dir error:nil] sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = 0; all.count > kMGMaxBackups && i < all.count - kMGMaxBackups; i++)
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:all[i]] error:nil];
    return YES;
}

#pragma mark - Reading

NSMutableDictionary *mg_load(NSString **error)
{
    if (!darksword_prepare_var_rw()) {
        if (error) *error = @"No access to /private/var (the sandbox could not be lifted).";
        return nil;
    }
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfFile:MG_CACHE_PATH options:0 error:&readError];
    if (!data) {
        if (error) *error = [NSString stringWithFormat:@"The MobileGestalt cache could not be read: %@",
                             readError.localizedDescription ?: @"unknown error"];
        return nil;
    }
    NSMutableDictionary *mg = (NSMutableDictionary *)mg_parse(data, NSPropertyListMutableContainersAndLeaves);
    if (![mg isKindOfClass:NSMutableDictionary.class]) {
        if (error) *error = @"The MobileGestalt cache isn't in the expected format.";
        return nil;
    }
    if (!mg_has_original_backup()) {
        [NSFileManager.defaultManager createDirectoryAtPath:mg_backup_dir()
                                withIntermediateDirectories:YES attributes:nil error:nil];
        if ([data writeToFile:mg_original_backup_path() atomically:YES])
            printf("[MG] kept the original cache (%lu bytes)\n", (unsigned long)data.length);
        else
            printf("[MG] keeping the original cache failed\n");
    }
    if (![mg[kMGCacheData] isKindOfClass:NSMutableData.class] && [mg[kMGCacheData] isKindOfClass:NSData.class])
        mg[kMGCacheData] = [mg[kMGCacheData] mutableCopy];
    printf("[MG] loaded: %lu CacheExtra keys, CacheData %lu bytes\n",
           (unsigned long)[mg[kMGCacheExtra] count], (unsigned long)[mg[kMGCacheData] length]);
    return mg;
}

#pragma mark - Tweaks

static id mg_enable_value(const MGTweak *t)
{
    if (t->flags & MGTweakFlagValueIntList12) return @[@1, @2];
    if (t->flags & MGTweakFlagValueZero) return @0;
    return @1;
}

// Puts back the original value of `key`, or removes it when the original
// cache didn't have it (MobileGestalt then answers from the hardware).
static void mg_restore_key(NSMutableDictionary *extra, NSString *key)
{
    id original = mg_original_extra()[key];
    if (original) extra[key] = original;
    else [extra removeObjectForKey:key];
}

static BOOL mg_cachedata_get(NSDictionary *mg, const char *key, int64_t *out)
{
    NSData *data = mg[kMGCacheData];
    long off = ota_find_mobilegestalt_cachedata_offset(key);
    if (![data isKindOfClass:NSData.class] || off < 0 || (NSUInteger)off + sizeof(int64_t) > data.length) return NO;
    memcpy(out, (const uint8_t *)data.bytes + off, sizeof(int64_t));
    return YES;
}

static BOOL mg_cachedata_set(NSMutableDictionary *mg, const char *key, int64_t value)
{
    NSMutableData *data = mg[kMGCacheData];
    long off = ota_find_mobilegestalt_cachedata_offset(key);
    if (![data isKindOfClass:NSMutableData.class] || off < 0 || (NSUInteger)off + sizeof(int64_t) > data.length) {
        printf("[MG] CacheData slot for %s not found\n", key);
        return NO;
    }
    memcpy((uint8_t *)data.mutableBytes + off, &value, sizeof(value));
    return YES;
}

// Both flags must be plain booleans (0/1 in an otherwise empty 8-byte slot)
// and not overridden in CacheExtra, as GestaltX checks before writing.
static BOOL mg_greentea_read(NSDictionary *mg, NSData *data, int64_t *greenTea, int64_t *notGreenTea)
{
    NSDictionary *extra = mg[kMGCacheExtra];
    for (NSString *k in @[@(kMGGreenTeaKey), @(kMGNotGreenTeaKey), @"green-tea", @"not-green-tea"])
        if (extra[k]) return NO;
    if (![data isKindOfClass:NSData.class]) return NO;
    long offs[2] = { ota_find_mobilegestalt_cachedata_offset(kMGGreenTeaKey),
                     ota_find_mobilegestalt_cachedata_offset(kMGNotGreenTeaKey) };
    int64_t vals[2];
    for (int i = 0; i < 2; i++) {
        if (offs[i] < 0 || (NSUInteger)offs[i] + 8 > data.length) return NO;
        memcpy(&vals[i], (const uint8_t *)data.bytes + offs[i], 8);
        if (vals[i] != 0 && vals[i] != 1) return NO;
    }
    *greenTea = vals[0];
    *notGreenTea = vals[1];
    return YES;
}

BOOL mg_tweak_is_on(NSDictionary *mg, const MGTweak *t)
{
    NSDictionary *extra = mg[kMGCacheExtra];
    switch (t->kind) {
        case MGTweakKindKeys:
            return t->keys[0] && [extra[@(t->keys[0])] isEqual:mg_enable_value(t)];
        case MGTweakKindRegion:
            return [extra[kMGRegionCodeKey] isEqual:@"US"] && [extra[kMGRegionInfoKey] isEqual:@"LL/A"];
        case MGTweakKindInternal: {
            int64_t v = 0;
            return mg_cachedata_get(mg, kMGInternalKeys[0], &v) && v == 1;
        }
        case MGTweakKindIPadUI:
            return [extra[@(kMGIPadUIKeys[0])] isEqual:@1];
        case MGTweakKindGreenTea: {
            int64_t g = 0, n = 0;
            NSDictionary *original = @{ kMGCacheExtra: @{} };
            BOOL restricted = mg_greentea_read(original, mg_original_cachedata(), &g, &n) && g == 1;
            return restricted && mg_greentea_read(mg, mg[kMGCacheData], &g, &n) && g == 0 && n == 1;
        }
    }
    return NO;
}

BOOL mg_tweak_builtin(const MGTweak *t)
{
    if (t->kind == MGTweakKindGreenTea) {
        int64_t g = 0, n = 0;
        return mg_greentea_read(@{ kMGCacheExtra: @{} }, mg_original_cachedata(), &g, &n) && g == 0;
    }
    if (t->kind != MGTweakKindKeys || !t->keys[0]) return NO;
    return [mg_original_extra()[@(t->keys[0])] isEqual:mg_enable_value(t)];
}

BOOL mg_tweak_set(NSMutableDictionary *mg, const MGTweak *t, BOOL on, NSString **error)
{
    NSMutableDictionary *extra = mg[kMGCacheExtra];
    if (![extra isKindOfClass:NSMutableDictionary.class]) {
        if (error) *error = @"The cache has no CacheExtra.";
        return NO;
    }
    switch (t->kind) {
        case MGTweakKindKeys:
            for (int i = 0; t->keys[i]; i++) {
                if (on) extra[@(t->keys[i])] = mg_enable_value(t);
                else mg_restore_key(extra, @(t->keys[i]));
            }
            return YES;
        case MGTweakKindRegion:
            if (on) {
                extra[kMGRegionCodeKey] = @"US";
                extra[kMGRegionInfoKey] = @"LL/A";
            } else {
                mg_restore_key(extra, kMGRegionCodeKey);
                mg_restore_key(extra, kMGRegionInfoKey);
            }
            return YES;
        case MGTweakKindInternal:
            for (int i = 0; kMGInternalKeys[i]; i++) {
                if (!mg_cachedata_set(mg, kMGInternalKeys[i], on ? 1 : 0)) {
                    if (error) *error = @"This iOS version keeps the internal flags somewhere Cyanide can't find.";
                    return NO;
                }
            }
            return YES;
        case MGTweakKindIPadUI:
            if (on && ![extra[kMGDeviceClassKey] isEqual:@"iPhone"]) {
                if (error) *error = @"Only on iPhone.";
                return NO;
            }
            if (!mg_cachedata_set(mg, kMGIPadUIClassKey, on ? 3 : 1)) {
                if (error) *error = @"This iOS version keeps the device class somewhere Cyanide can't find.";
                return NO;
            }
            for (int i = 0; kMGIPadUIKeys[i]; i++) {
                if (on) extra[@(kMGIPadUIKeys[i])] = @1;
                else mg_restore_key(extra, @(kMGIPadUIKeys[i]));
            }
            return YES;
        case MGTweakKindGreenTea: {
            int64_t g = 0, n = 0, og = 1, on0 = 0;
            if (!mg_greentea_read(mg, mg[kMGCacheData], &g, &n)) {
                if (error) *error = @"This cache doesn't have the restriction flags in the expected form; nothing was changed.";
                return NO;
            }
            // Off: the device's original values (same iOS build), else restricted.
            NSData *orig = mg_original_cachedata();
            if (!(orig.length == [mg[kMGCacheData] length] &&
                  mg_greentea_read(@{ kMGCacheExtra: @{} }, orig, &og, &on0))) { og = 1; on0 = 0; }
            if (!mg_cachedata_set(mg, kMGGreenTeaKey, on ? 0 : og) ||
                !mg_cachedata_set(mg, kMGNotGreenTeaKey, on ? 1 : on0)) {
                if (error) *error = @"The restriction flags could not be found in this cache.";
                return NO;
            }
            return YES;
        }
    }
    return NO;
}

#pragma mark - Artwork and model

static NSMutableDictionary *mg_artwork(NSDictionary *mg, BOOL create)
{
    NSMutableDictionary *extra = mg[kMGCacheExtra];
    NSMutableDictionary *art = extra[kMGArtworkKey];
    if (![art isKindOfClass:NSMutableDictionary.class]) {
        if (!create || ![extra isKindOfClass:NSMutableDictionary.class]) return nil;
        art = [art isKindOfClass:NSDictionary.class] ? [art mutableCopy] : [NSMutableDictionary dictionary];
        extra[kMGArtworkKey] = art;
    }
    return art;
}

NSNumber *mg_artwork_subtype(NSDictionary *mg)
{
    id v = mg_artwork(mg, NO)[kMGArtworkSubtype];
    return [v isKindOfClass:NSNumber.class] ? v : nil;
}

void mg_set_artwork_subtype(NSMutableDictionary *mg, NSNumber *subtype)
{
    NSMutableDictionary *art = mg_artwork(mg, YES);
    if (subtype) art[kMGArtworkSubtype] = subtype;
    else [art removeObjectForKey:kMGArtworkSubtype];
}

NSString *mg_device_name(NSDictionary *mg)
{
    id v = mg_artwork(mg, NO)[kMGArtworkName];
    return [v isKindOfClass:NSString.class] ? v : nil;
}

void mg_set_device_name(NSMutableDictionary *mg, NSString *name)
{
    NSMutableDictionary *art = mg_artwork(mg, YES);
    NSString *value = name.length ? name : mg_original_device_name();
    if (value) art[kMGArtworkName] = value;
    else [art removeObjectForKey:kMGArtworkName];
    NSMutableDictionary *extra = mg[kMGCacheExtra];
    for (size_t i = 0; i < sizeof(kMGModelNameKeys) / sizeof(kMGModelNameKeys[0]); i++) {
        if (name.length) extra[kMGModelNameKeys[i]] = name;
        else mg_restore_key(extra, kMGModelNameKeys[i]);
    }
}

NSString *mg_product_type(NSDictionary *mg)
{
    id v = mg[kMGCacheExtra][kMGProductTypeKey];
    return [v isKindOfClass:NSString.class] && [v length] ? v : mg_machine_name();
}

void mg_set_product_type(NSMutableDictionary *mg, NSString *productType)
{
    NSMutableDictionary *extra = mg[kMGCacheExtra];
    if (productType.length && ![productType isEqualToString:mg_original_product_type()])
        extra[kMGProductTypeKey] = productType;
    else
        mg_restore_key(extra, kMGProductTypeKey);
}

NSNumber *mg_original_artwork_subtype(void)
{
    id v = mg_original_extra()[kMGArtworkKey][kMGArtworkSubtype];
    return [v isKindOfClass:NSNumber.class] ? v : nil;
}

NSString *mg_original_device_name(void)
{
    id v = mg_original_extra()[kMGArtworkKey][kMGArtworkName];
    return [v isKindOfClass:NSString.class] ? v : nil;
}

NSString *mg_original_product_type(void)
{
    id v = mg_original_extra()[kMGProductTypeKey];
    return [v isKindOfClass:NSString.class] && [v length] ? v : mg_machine_name();
}

#pragma mark - Writing

static bool mg_mode_is(const char *path, mode_t mode)
{
    struct stat st = {0};
    return stat(path, &st) == 0 && (st.st_mode & 07777) == (mode & 07777);
}

static bool mg_restore_dir_mode(const char *dir, mode_t mode)
{
    (void)vnode_apfs_chmod(dir, mode);
    if (!mg_mode_is(dir, mode)) {
        printf("[MG] restoring folder mode %o failed; retried next time\n", mode & 07777);
        return false;
    }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kMGDirRestoreDefaultsKey];
    return true;
}

static bool mg_pwrite_all(int fd, NSData *data)
{
    const uint8_t *bytes = data.bytes;
    NSUInteger total = 0;
    while (total < data.length) {
        ssize_t n = pwrite(fd, bytes + total, data.length - total, (off_t)total);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) errno = EIO;
        if (n <= 0) return false;
        total += (NSUInteger)n;
    }
    return true;
}

static bool mg_sync_fd(int fd)
{
#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) == 0) return true;
#endif
    return fsync(fd) == 0;
}

static bool mg_readback_matches(int fd, NSData *expected)
{
    const uint8_t *bytes = expected.bytes;
    uint8_t buffer[4096];
    NSUInteger total = 0;
    while (total < expected.length) {
        size_t want = (size_t)MIN((NSUInteger)sizeof(buffer), expected.length - total);
        ssize_t n = pread(fd, buffer, want, (off_t)total);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || memcmp(buffer, bytes + total, (size_t)n) != 0) return false;
        total += (NSUInteger)n;
    }

    // Confirm the descriptor ends exactly where the expected payload ends,
    // without trusting stat metadata that may be synthetic under the exploit.
    uint8_t extra = 0;
    for (;;) {
        ssize_t n = pread(fd, &extra, 1, (off_t)expected.length);
        if (n < 0 && errno == EINTR) continue;
        return n == 0;
    }
}

static bool mg_restore_fd(int fd, NSData *original)
{
    bool ok = true;

    if (!mg_pwrite_all(fd, original)) {
        printf("[MG] rollback pwrite failed errno=%d\n", errno);
        ok = false;
    }

    // Always try to restore the original length, even if rewriting the bytes
    // failed part-way (for example after ENOSPC).
    if (ftruncate(fd, (off_t)original.length) != 0) {
        printf("[MG] rollback truncate failed errno=%d\n", errno);
        ok = false;
    }

    if (!mg_sync_fd(fd)) {
        printf("[MG] rollback sync failed errno=%d\n", errno);
        ok = false;
    }

    if (!mg_readback_matches(fd, original)) {
        printf("[MG] rollback readback verification failed\n");
        ok = false;
    }

    return ok;
}

// MobileGestalt must keep its original inode: replacing it with a temp file
// also replaces inode-bound metadata such as its Data Protection class. Write
// the already-validated bytes directly to the existing file instead. Do not
// pre-truncate; if the new plist is shorter, trim the old tail only after the
// full payload has been written. A failed write is rolled back on the same fd.
//
// Older Cyanide builds temporarily widened the parent directory for temp-file
// replacement. Heal a recorded interrupted write once, but new writes no longer
// need to modify the directory at all.
static bool mg_write_file_in_place_unchecked(NSData *data, NSData *original)
{
    NSString *path = MG_CACHE_PATH;
    NSString *dirPath = path.stringByDeletingLastPathComponent;
    const char *dir = dirPath.fileSystemRepresentation;

    NSNumber *pending = [NSUserDefaults.standardUserDefaults objectForKey:kMGDirRestoreDefaultsKey];
    if ([pending isKindOfClass:NSNumber.class]) {
        mode_t oldMode = (mode_t)(pending.unsignedIntValue & 07777);
        if (oldMode == 0) {
            // Some exploit-backed stat calls can report synthetic zero metadata.
            // Never replay that as a real directory mode.
            printf("[MG] discarding invalid legacy folder mode 0\n");
            [NSUserDefaults.standardUserDefaults removeObjectForKey:kMGDirRestoreDefaultsKey];
        } else if (!mg_restore_dir_mode(dir, oldMode)) {
            return false;
        }
    }

    if (data.length == 0 || original.length == 0) {
        printf("[MG] refusing empty in-place write\n");
        return false;
    }

    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        printf("[MG] open cache failed errno=%d\n", errno);
        return false;
    }

    struct stat opened = {0};
    struct stat pathBefore = {0};
    if (fstat(fd, &opened) != 0 || !S_ISREG(opened.st_mode)) {
        printf("[MG] fstat cache failed errno=%d\n", errno);
        close(fd);
        return false;
    }
    if (stat(path.fileSystemRepresentation, &pathBefore) != 0 ||
        pathBefore.st_dev != opened.st_dev || pathBefore.st_ino != opened.st_ino) {
        printf("[MG] cache path changed while opening; refusing write\n");
        close(fd);
        return false;
    }

    bool ok = false;
    bool touched = false;
    do {
        // The bytes backed up by the caller must still be the bytes on this
        // descriptor. Refuse to overwrite if another process changed the
        // cache between validation/backup and opening it here.
        if (!mg_readback_matches(fd, original)) {
            printf("[MG] cache changed before write; refusing stale overwrite\n");
            break;
        }

        touched = true;
        if (!mg_pwrite_all(fd, data)) {
            printf("[MG] pwrite failed errno=%d\n", errno);
            break;
        }

        if (data.length < original.length && ftruncate(fd, (off_t)data.length) != 0) {
            printf("[MG] tail truncate failed errno=%d\n", errno);
            break;
        }

        if (!mg_sync_fd(fd)) {
            printf("[MG] sync failed errno=%d\n", errno);
            break;
        }

        if (!mg_readback_matches(fd, data)) {
            printf("[MG] readback verification failed\n");
            break;
        }

        struct stat pathAfter = {0};
        if (stat(path.fileSystemRepresentation, &pathAfter) != 0 ||
            pathAfter.st_dev != opened.st_dev || pathAfter.st_ino != opened.st_ino) {
            printf("[MG] cache path changed during write; refusing success\n");
            break;
        }

        printf("[MG] wrote the cache in place (%lu bytes, inode=%llu)\n",
               (unsigned long)data.length, (unsigned long long)opened.st_ino);
        ok = true;
    } while (0);

    if (!ok && touched) {
        if (mg_restore_fd(fd, original))
            printf("[MG] restored the previous cache after write failure\n");
        else
            printf("[MG] WARNING: restoring the previous cache failed\n");
    }

    if (close(fd) != 0)
        printf("[MG] close cache warning errno=%d\n", errno);
    return ok;
}

// Puts back the cache file's own mode after a widened write. The same file
// (inode) is kept throughout, so only its mode bits change, never its
// protection class or owner.
static bool mg_restore_file_mode(const char *path, mode_t mode)
{
    if (!mg_mode_is(path, mode)) (void)vnode_apfs_chmod(path, mode);
    if (!mg_mode_is(path, mode)) {
        printf("[MG] restoring the cache's mode %o failed; retried next time\n", mode & 07777);
        return false;
    }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kMGFileRestoreDefaultsKey];
    return true;
}

// The in-place write needs the cache itself to be writable by this app. If it
// isn't, its mode is widened through the kernel for the write and narrowed
// again afterwards. The original mode is recorded first, so an interrupted
// write is undone on the next save.
static bool mg_write_file_in_place(NSData *data, NSData *original)
{
    const char *path = MG_CACHE_PATH.fileSystemRepresentation;

    NSNumber *pending = [NSUserDefaults.standardUserDefaults objectForKey:kMGFileRestoreDefaultsKey];
    if ([pending isKindOfClass:NSNumber.class]) {
        mode_t oldMode = (mode_t)(pending.unsignedIntValue & 07777);
        if (oldMode == 0) {
            printf("[MG] discarding invalid recorded cache mode 0\n");
            [NSUserDefaults.standardUserDefaults removeObjectForKey:kMGFileRestoreDefaultsKey];
        } else if (!mg_restore_file_mode(path, oldMode)) {
            return false;
        }
    }

    if (access(path, R_OK | W_OK) == 0)
        return mg_write_file_in_place_unchecked(data, original);
    if (errno != EACCES && errno != EPERM) {
        printf("[MG] cache not accessible errno=%d\n", errno);
        return false;
    }

    struct stat st = {0};
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) {
        printf("[MG] stat cache failed errno=%d\n", errno);
        return false;
    }
    mode_t mode = st.st_mode & 07777;
    if (mode == 0) {
        printf("[MG] cache reports mode 0; refusing to widen it\n");
        return false;
    }
    mode_t writable = mode | S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP | S_IROTH | S_IWOTH;
    printf("[MG] cache uid=%u gid=%u mode=%o is not writable; widening to %o for the write\n",
           st.st_uid, st.st_gid, mode, writable);

    [NSUserDefaults.standardUserDefaults setObject:@(mode) forKey:kMGFileRestoreDefaultsKey];
    (void)vnode_apfs_chmod(path, writable);
    if (!mg_mode_is(path, writable) || access(path, R_OK | W_OK) != 0) {
        printf("[MG] widening the cache's mode failed errno=%d\n", errno);
        (void)mg_restore_file_mode(path, mode);
        return false;
    }

    bool ok = mg_write_file_in_place_unchecked(data, original);
    if (!mg_restore_file_mode(path, mode)) ok = false;
    return ok;
}

// Serializes and checks `plist` the way lara does before overwriting: a
// readable dictionary with CacheExtra and the same CacheData size.
static NSData *mg_checked_data(NSDictionary *plist, NSData *current, NSString **error)
{
    if (![NSPropertyListSerialization propertyList:plist isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        if (error) *error = @"The edited cache isn't a valid property list.";
        return nil;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:nil];
    NSDictionary *back = mg_parse(data, NSPropertyListImmutable);
    NSDictionary *now = mg_parse(current, NSPropertyListImmutable);
    if (!back) {
        if (error) *error = @"The edited cache failed validation; nothing was written.";
        return nil;
    }
    if (now && [now[kMGCacheData] length] != [back[kMGCacheData] length]) {
        if (error) *error = @"The edited cache's CacheData has the wrong size; nothing was written.";
        return nil;
    }
    return data;
}

static BOOL mg_write_data_checked(NSDictionary *plist, NSString **error)
{
    if (!darksword_prepare_var_rw()) {
        if (error) *error = @"No access to /private/var (the sandbox could not be lifted).";
        return NO;
    }
    NSData *current = [NSData dataWithContentsOfFile:MG_CACHE_PATH];
    if (current.length == 0) {
        if (error) *error = @"The current cache is empty or unreadable; nothing was written.";
        return NO;
    }
    NSData *data = mg_checked_data(plist, current, error);
    if (!data) return NO;
    // Both backups must exist before the cache is touched. mg_load only logs
    // when keeping the original fails, so check here, where it matters: a
    // write without an original cannot be undone from the app.
    if (!mg_has_original_backup()) {
        if (error) *error = @"The original cache could not be backed up, so nothing was written. Check free space and try again.";
        return NO;
    }
    if (!mg_keep_backup(current)) {
        if (error) *error = @"The current cache could not be backed up, so nothing was written. Check free space and try again.";
        return NO;
    }
    if (!mg_write_file_in_place(data, current)) {
        if (error) *error = @"Writing the cache failed. See the [MG] lines in the log.";
        return NO;
    }
    return YES;
}

BOOL mg_write(NSDictionary *mg, NSString **error)
{
    return mg_write_data_checked(mg, error);
}

BOOL mg_restore_original(NSString **error)
{
    NSDictionary *original = mg_parse([NSData dataWithContentsOfFile:mg_original_backup_path()], NSPropertyListImmutable);
    if (!original) {
        if (error) *error = @"There is no original backup.";
        return NO;
    }
    return mg_write_data_checked(original, error);
}
