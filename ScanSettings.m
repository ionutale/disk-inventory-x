//
//  ScanSettings.m
//  Disk Inventory X
//

#import "ScanSettings.h"
#import <fnmatch.h>

NSString * const DIXExcludedScanPatternsDefaultsKey = @"ExcludedScanPatterns";

@implementation ScanSettings

+ (NSArray<NSString *> *) defaultExcludedPatterns
{
    return @[ @"/System/Volumes/VM",
              @"/private/var/vm",
              @".MobileBackups",
              @"Backups.backupdb" ];
}

+ (NSArray<NSString *> *) excludedPatterns
{
    NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey: DIXExcludedScanPatternsDefaultsKey];
    if ( stored == nil )
        return [self defaultExcludedPatterns];
    return stored;
}

+ (void) setExcludedPatterns: (NSArray<NSString *> *) patterns
{
    NSMutableArray *cleaned = [NSMutableArray array];
    for ( NSString *pattern in patterns )
    {
        NSString *trimmed = [pattern stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ( [trimmed length] > 0 )
            [cleaned addObject: trimmed];
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject: cleaned forKey: DIXExcludedScanPatternsDefaultsKey];
}

+ (NSString *) normalizedPattern: (NSString *) pattern
{
    if ( pattern == nil )
        return nil;
    static NSMutableDictionary *cache = nil;
    NSString *cached = nil;
    @synchronized( [ScanSettings class] )
    {
        cached = [[[cache objectForKey: pattern] retain] autorelease];
    }
    if ( cached != nil )
        return cached;
    NSString *trimmed = [pattern stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ( [trimmed hasPrefix: @"~"] )
        trimmed = [trimmed stringByExpandingTildeInPath];
    while ( [trimmed length] > 1 && [trimmed hasSuffix: @"/"] )
        trimmed = [trimmed substringToIndex: [trimmed length] - 1];
    NSString *normalized = [trimmed stringByStandardizingPath];
    @synchronized( [ScanSettings class] )
    {
        if ( cache == nil )
            cache = [[NSMutableDictionary alloc] init];
        if ( pattern != nil && normalized != nil )
            [cache setObject: normalized forKey: pattern];
    }
    return normalized;
}

+ (BOOL) path: (NSString *) path matchesPattern: (NSString *) pattern
{
    if ( [path length] == 0 || [pattern length] == 0 )
        return NO;
    return [self path: path matchesPattern: pattern normalizedPath: [path stringByStandardizingPath]];
}

+ (BOOL) path: (NSString *) path matchesPattern: (NSString *) pattern normalizedPath: (NSString *) normalizedPath
{
    if ( [path length] == 0 || [pattern length] == 0 || normalizedPath == nil )
        return NO;

    NSString *rawPattern = [pattern stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ( [rawPattern length] == 0 )
        return NO;

    BOOL absolutePattern = [rawPattern hasPrefix: @"/"] || [rawPattern hasPrefix: @"~"];
    if ( [rawPattern hasPrefix: @"~"] )
    {
        rawPattern = [rawPattern stringByExpandingTildeInPath];
        absolutePattern = YES;
    }

    if ( absolutePattern )
    {
        NSString *normalizedPattern = [self normalizedPattern: rawPattern];
        if ( [normalizedPath isEqualToString: normalizedPattern] )
            return YES;
        NSString *prefix = [normalizedPattern isEqualToString: @"/"] ? @"/" : [normalizedPattern stringByAppendingString: @"/"];
        if ( [normalizedPath hasPrefix: prefix] )
            return YES;
        // Allow wildcarded absolute patterns (e.g. /Volumes/*/Backups.backupdb)
        if ( [rawPattern rangeOfString: @"*" ].location != NSNotFound
            && fnmatch([rawPattern fileSystemRepresentation], [normalizedPath fileSystemRepresentation], 0) == 0 )
            return YES;
        return NO;
    }

    // Relative patterns match any path component (name) or a suffix of components.
    NSArray<NSString *> *components = [normalizedPath pathComponents];
    if ( [rawPattern rangeOfString: @"/"].location == NSNotFound )
    {
        for ( NSString *component in components )
        {
            if ( [component length] == 0 || [component isEqualToString: @"/"] )
                continue;
            if ( fnmatch([rawPattern fileSystemRepresentation], [component fileSystemRepresentation], 0) == 0 )
                return YES;
        }
        return NO;
    }

    NSString *relative = [rawPattern stringByStandardizingPath];
    while ( [relative hasPrefix: @"/"] )
        relative = [relative substringFromIndex: 1];
    NSString *suffix = [@"/" stringByAppendingString: relative];
    if ( [normalizedPath hasSuffix: suffix] )
        return YES;
    NSString *contains = [suffix stringByAppendingString: @"/"];
    if ( [normalizedPath rangeOfString: contains].location != NSNotFound )
        return YES;
    return NO;
}

+ (BOOL) path: (NSString *) path matchesAnyPattern: (NSArray<NSString *> *) patterns;
{
    if ( [path length] == 0 || [patterns count] == 0 )
        return NO;
    NSString *normalizedPath = [path stringByStandardizingPath];
    for ( NSString *pattern in patterns )
    {
        if ( [self path: path matchesPattern: pattern normalizedPath: normalizedPath] )
            return YES;
    }
    return NO;
}

+ (NSArray<NSDictionary *> *) scanPresets
{
    NSMutableArray *presets = [NSMutableArray array];
    [presets addObject: @{ @"title": NSLocalizedString(@"Home Folder", @""), @"path": NSHomeDirectory() }];
    [presets addObject: @{ @"title": NSLocalizedString(@"Root Disk", @""), @"path": @"/" }];

    NSArray<NSURL *> *volumes = [[NSFileManager defaultManager] mountedVolumeURLsIncludingResourceValuesForKeys: @[ NSURLLocalizedNameKey, NSURLVolumeIsLocalKey ]
                                                                                                      options: NSVolumeEnumerationSkipHiddenVolumes];
    NSMutableArray *volumePresets = [NSMutableArray array];
    for ( NSURL *volumeURL in volumes )
    {
        NSString *name = nil;
        [volumeURL getResourceValue: &name forKey: NSURLLocalizedNameKey error: NULL];
        NSString *path = [volumeURL path];
        if ( [path length] == 0 )
            continue;
        if ( [path isEqualToString: @"/"] )
            continue;
        [volumePresets addObject: @{ @"title": name ?: [path lastPathComponent], @"path": path }];
    }
    [volumePresets sortUsingComparator: ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[a objectForKey: @"title"] localizedCaseInsensitiveCompare: [b objectForKey: @"title"]];
    }];
    [presets addObjectsFromArray: volumePresets];
    return presets;
}

+ (void) installPresetsMenuInMainMenu: (NSMenu *) mainMenu target: (id) target action: (SEL) action
{
    if ( mainMenu == nil )
        return;
    // Find the File menu by locating the submenu that contains the Open action.
    NSMenu *fileMenu = nil;
    for ( NSMenuItem *item in [mainMenu itemArray] )
    {
        NSMenu *submenu = [item submenu];
        for ( NSMenuItem *candidate in [submenu itemArray] )
        {
            if ( [candidate action] == @selector(openDocument:) )
            {
                fileMenu = submenu;
                break;
            }
        }
        if ( fileMenu != nil )
            break;
    }
    if ( fileMenu == nil )
        return;

    NSMenuItem *existing = [fileMenu itemWithTitle: NSLocalizedString(@"Scan Presets", @"")];
    if ( existing != nil )
        [fileMenu removeItem: existing];

    NSMenuItem *presetsItem = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Scan Presets", @"")
                                                         action: nil
                                                  keyEquivalent: @""];
    NSMenu *presetsMenu = [[NSMenu alloc] initWithTitle: NSLocalizedString(@"Scan Presets", @"")];
    for ( NSDictionary *preset in [self scanPresets] )
    {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle: [preset objectForKey: @"title"]
                                                      action: action
                                               keyEquivalent: @""];
        [item setTarget: target];
        [item setRepresentedObject: [preset objectForKey: @"path"]];
        [presetsMenu addItem: item];
        [item release];
    }
    [presetsMenu addItem: [NSMenuItem separatorItem]];
    NSMenuItem *exclusionsItem = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Edit Exclusions...", @"")
                                                             action: @selector(editScanExclusions:)
                                                      keyEquivalent: @""];
    [exclusionsItem setTarget: target];
    [presetsMenu addItem: exclusionsItem];
    [exclusionsItem release];

    [presetsItem setSubmenu: presetsMenu];
    [presetsMenu release];
    [fileMenu addItem: presetsItem];
    [presetsItem release];
}

@end
