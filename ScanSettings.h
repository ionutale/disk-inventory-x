//
//  ScanSettings.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

extern NSString * const DIXExcludedScanPatternsDefaultsKey;

@interface ScanSettings : NSObject

// Exclusion patterns persisted in user defaults; returns safe defaults if unset.
+ (NSArray<NSString *> *) excludedPatterns;
+ (void) setExcludedPatterns: (NSArray<NSString *> *) patterns;
+ (NSArray<NSString *> *) defaultExcludedPatterns;

// Returns YES if path matches any of the supplied patterns.
// Absolute patterns (~ or /) match path prefixes on component boundaries;
// relative patterns match path components / last path component (wildcards allowed).
+ (BOOL) path: (NSString *) path matchesAnyPattern: (NSArray<NSString *> *) patterns;
+ (BOOL) path: (NSString *) path matchesPattern: (NSString *) pattern;

// Scan presets: Home, root disk, and mounted volumes.
+ (NSArray<NSDictionary *> *) scanPresets;

// Creates or updates the Scan Presets submenu in the main menu.
+ (void) installPresetsMenuInMainMenu: (NSMenu *) mainMenu target: (id) target action: (SEL) action;

@end
