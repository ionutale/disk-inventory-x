//
//  RecentLocations.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

extern NSString * const DIXRecentLocationsDefaultsKey;
extern NSString * const DIXRecentLocationsChangedNotification;

@interface RecentLocations : NSObject

+ (NSArray<NSString *> *) recentLocations;
+ (void) addLocation: (NSString *) path;
+ (void) clearRecentLocations;

// Adds/updates a "Recent Locations" submenu in the File menu.
+ (void) installMenuInMainMenu: (NSMenu *) mainMenu target: (id) target openAction: (SEL) openAction clearAction: (SEL) clearAction;

@end
