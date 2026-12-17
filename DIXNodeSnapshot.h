//
//  DIXNodeSnapshot.h
//  Disk Inventory X
//
//  Immutable value object representing one scanned row (or a synthetic
//  free/other-space/placeholder/aggregate entry). No parent/child object graph
//  is retained; rows are materialized only for visible/used UI pages.
//

#import <Foundation/Foundation.h>
#import "DIXScanStore.h"

@class NSImage;
@class NSPasteboard;

typedef NS_ENUM(NSInteger, DIXNodeType)
{
    DIXNodeTypeFile = 0,      // regular file or folder
    DIXNodeTypeFreeSpace,
    DIXNodeTypeOtherSpace,
    DIXNodeTypePlaceholder,
    DIXNodeTypeAggregate
};

extern NSString * const DIXNodeSnapshotIconCacheDidUpdateNotification;

@interface NSString (DIXFilesystemNameComparison)
// Filename comparison used for kind popup sorting (numeric, case-insensitive).
- (NSComparisonResult) compareAsFilesystemName: (NSString *) other;
@end

@interface DIXNodeSnapshot : NSObject <NSCopying>
{
    DIXNodeID _nodeID;
    DIXNodeID _parentID;
    NSString *_name;
    NSString *_path;
    NSString *_kindName;
    DIXNodeFlags _flags;
    unsigned long long _logicalSize;
    unsigned long long _physicalSize;
    unsigned long long _sizeValue;
    NSUInteger _childCount;
    DIXNodeID _packageAncestorID;
    BOOL _insidePackage;
    DIXNodeType _type;
    NSString *_rootPath;
    NSString *_displayName;
    NSImage *_customIcon;
    BOOL _customIconCheckStarted;
}

@property (nonatomic, readonly) DIXNodeID nodeID;
@property (nonatomic, readonly) DIXNodeID parentID;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly, copy) NSString *kindName;
@property (nonatomic, readonly) DIXNodeFlags flags;
@property (nonatomic, readonly) unsigned long long logicalSize;
@property (nonatomic, readonly) unsigned long long physicalSize;
@property (nonatomic, readonly) unsigned long long sizeValue;
@property (nonatomic, readonly) NSUInteger childCount;
@property (nonatomic, readonly) DIXNodeID packageAncestorID;
@property (nonatomic, readonly) BOOL insidePackage;
@property (nonatomic, readonly) DIXNodeType type;
// Optional scan root path used to render displayFolderName/displayPath relative
// to the scanned document root; snapshots built without it fall back to the
// full parent display path.
@property (nonatomic, readonly, copy) NSString *rootPath;

- (instancetype)initWithNodeID: (DIXNodeID) nodeID
                      parentID: (DIXNodeID) parentID
                          name: (NSString *) name
                          path: (NSString *) path
                      kindName: (NSString *) kindName
                         flags: (DIXNodeFlags) flags
                   logicalSize: (unsigned long long) logicalSize
                  physicalSize: (unsigned long long) physicalSize
                     sizeValue: (unsigned long long) sizeValue
                    childCount: (NSUInteger) childCount
             packageAncestorID: (DIXNodeID) packageAncestorID
                 insidePackage: (BOOL) insidePackage
                          type: (DIXNodeType) type;

- (instancetype)initWithNodeID: (DIXNodeID) nodeID
                      parentID: (DIXNodeID) parentID
                          name: (NSString *) name
                          path: (NSString *) path
                      kindName: (NSString *) kindName
                         flags: (DIXNodeFlags) flags
                   logicalSize: (unsigned long long) logicalSize
                  physicalSize: (unsigned long long) physicalSize
                     sizeValue: (unsigned long long) sizeValue
                    childCount: (NSUInteger) childCount
             packageAncestorID: (DIXNodeID) packageAncestorID
                 insidePackage: (BOOL) insidePackage
                          type: (DIXNodeType) type
                      rootPath: (NSString *) rootPath;

+ (instancetype)specialItemWithType: (DIXNodeType) type
                            parentID: (DIXNodeID) parentID
                                size: (unsigned long long) size;
+ (instancetype)freeSpaceItemForParentID: (DIXNodeID) parentID
                                    size: (unsigned long long) size;
+ (instancetype)otherSpaceItemForParentID: (DIXNodeID) parentID
                                     size: (unsigned long long) size;
+ (instancetype)placeholderWithNodeID: (DIXNodeID) nodeID
                              parentID: (DIXNodeID) parentID
                                  name: (NSString *) name;
+ (instancetype)aggregateWithNodeID: (DIXNodeID) nodeID
                            parentID: (DIXNodeID) parentID
                                name: (NSString *) name
                                size: (unsigned long long) size
                          childCount: (NSUInteger) childCount;

- (BOOL)isFolder;
- (BOOL)isPackage;
- (BOOL)isAlias;
- (BOOL)isSpecialItem;
- (BOOL)isInaccessible;
- (BOOL)isPlaceholder;

// Strict path-based ancestry.
// Returns NO for a nil ancestor, the same snapshot, or equal paths.
- (BOOL)isDescendantOfSnapshot: (DIXNodeSnapshot *) ancestor;
- (BOOL)isDescendantOfPath: (NSString *) ancestorPath;

- (NSString *)displayName;
- (NSString *)displayPath;
- (NSString *)displayFolderName;
- (NSURL *)fileURL;
- (NSNumber *)size;
- (NSImage *)iconWithSize: (unsigned) iconSize;

- (NSArray<NSPasteboardType> *)supportedPasteboardTypes;
- (BOOL)supportsPasteboardType: (NSString *) type;
- (void)writeToPasteboard: (NSPasteboard *) pasteboard;
- (void)writeToPasteboard: (NSPasteboard *) pasteboard withTypes: (NSArray *) types;

@end
