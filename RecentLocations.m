//
//  RecentLocations.m
//  Disk Inventory X
//

#import "RecentLocations.h"

NSString * const DIXRecentLocationsDefaultsKey = @"RecentScanLocations";
NSString * const DIXRecentLocationsChangedNotification = @"RecentLocationsChanged";

static const NSUInteger kMaxRecentLocations = 10;

@implementation RecentLocations

+ (NSArray<NSString *> *) recentLocations
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *stored = [defaults arrayForKey: DIXRecentLocationsDefaultsKey];
    if ( stored == nil )
        return @[];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *valid = [NSMutableArray array];
    BOOL pruned = NO;
    for ( id entry in stored )
    {
        if ( ![entry isKindOfClass: [NSString class]] )
        {
            pruned = YES;
            continue;
        }
        BOOL isDirectory = NO;
        if ( ![fm fileExistsAtPath: entry isDirectory: &isDirectory] || !isDirectory )
        {
            pruned = YES;
            continue;
        }
        if ( ![valid containsObject: entry] )
            [valid addObject: entry];
        if ( [valid count] >= kMaxRecentLocations )
            break;
    }
    if ( pruned )
        [defaults setObject: valid forKey: DIXRecentLocationsDefaultsKey];
    return valid;
}

+ (void) addLocation: (NSString *) path
{
    if ( [path length] == 0 )
        return;
    BOOL isDirectory = NO;
    if ( ![[NSFileManager defaultManager] fileExistsAtPath: path isDirectory: &isDirectory] || !isDirectory )
        return;
    NSString *standardized = [path stringByStandardizingPath];
    NSMutableArray *locations = [[self recentLocations] mutableCopy];
    [locations removeObject: standardized];
    [locations insertObject: standardized atIndex: 0];
    while ( [locations count] > kMaxRecentLocations )
        [locations removeLastObject];
    [[NSUserDefaults standardUserDefaults] setObject: locations forKey: DIXRecentLocationsDefaultsKey];
    [locations release];
    [[NSNotificationCenter defaultCenter] postNotificationName: DIXRecentLocationsChangedNotification object: nil];
}

+ (void) clearRecentLocations
{
    [[NSUserDefaults standardUserDefaults] removeObjectForKey: DIXRecentLocationsDefaultsKey];
    [[NSNotificationCenter defaultCenter] postNotificationName: DIXRecentLocationsChangedNotification object: nil];
}

+ (NSMenu *) fileMenuInMainMenu: (NSMenu *) mainMenu
{
    for ( NSMenuItem *item in [mainMenu itemArray] )
    {
        NSMenu *submenu = [item submenu];
        for ( NSMenuItem *candidate in [submenu itemArray] )
        {
            if ( [candidate action] == @selector(openDocument:) )
                return submenu;
        }
    }
    return nil;
}

+ (void) installMenuInMainMenu: (NSMenu *) mainMenu target: (id) target openAction: (SEL) openAction clearAction: (SEL) clearAction
{
    if ( mainMenu == nil )
        return;
    NSMenu *fileMenu = [self fileMenuInMainMenu: mainMenu];
    if ( fileMenu == nil )
        return;

    NSMenuItem *existing = [fileMenu itemWithTitle: NSLocalizedString(@"Recent Locations", @"")];
    if ( existing != nil )
        [fileMenu removeItem: existing];

    NSMenuItem *recentItem = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Recent Locations", @"")
                                                        action: nil
                                                 keyEquivalent: @""];
    NSMenu *recentMenu = [[NSMenu alloc] initWithTitle: NSLocalizedString(@"Recent Locations", @"")];
    NSArray *locations = [self recentLocations];
    for ( NSString *path in locations )
    {
        NSString *title = [path stringByAbbreviatingWithTildeInPath];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle: title action: openAction keyEquivalent: @""];
        [item setTarget: target];
        [item setRepresentedObject: path];
        [item setToolTip: path];
        [recentMenu addItem: item];
        [item release];
    }
    if ( [locations count] > 0 )
        [recentMenu addItem: [NSMenuItem separatorItem]];
    NSMenuItem *clearItem = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Clear Recent Locations", @"")
                                                       action: clearAction
                                                keyEquivalent: @""];
    [clearItem setTarget: target];
    [clearItem setEnabled: [locations count] > 0];
    [recentMenu addItem: clearItem];
    [clearItem release];

    [recentItem setSubmenu: recentMenu];
    [recentMenu release];
    // place after Scan Presets if present, otherwise append
    NSInteger insertIndex = [fileMenu numberOfItems];
    NSMenuItem *presets = [fileMenu itemWithTitle: NSLocalizedString(@"Scan Presets", @"")];
    if ( presets != nil )
        insertIndex = [fileMenu indexOfItem: presets] + 1;
    [fileMenu insertItem: recentItem atIndex: insertIndex];
    [recentItem release];
}

@end
