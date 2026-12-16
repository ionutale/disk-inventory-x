//
//  DIXScanStore.h
//  Disk Inventory X
//
//  Schema constants, node identifiers, view options, and temporary scan
//  database lifecycle helpers for the SQLite-backed async model.
//

#import <Foundation/Foundation.h>
#include <stdint.h>

typedef int64_t DIXNodeID;

enum
{
    DIXInvalidNodeID = 0,
    DIXRootNodeID = 1,
    DIXFreeSpaceNodeID = -1,
    DIXOtherSpaceNodeID = -2
};

typedef NS_OPTIONS(NSUInteger, DIXNodeFlags)
{
    DIXNodeFlagDirectory = 1 << 0,
    DIXNodeFlagPackage = 1 << 1,
    DIXNodeFlagAlias = 1 << 2,
    DIXNodeFlagInaccessible = 1 << 3
};

typedef struct
{
    BOOL usePhysicalSize;
    BOOL showPackageContents;
} DIXViewOptions;

static inline DIXViewOptions DIXViewOptionsMake(BOOL usePhysicalSize, BOOL showPackageContents)
{
    DIXViewOptions options;
    options.usePhysicalSize = usePhysicalSize;
    options.showPackageContents = showPackageContents;
    return options;
}

extern const NSInteger DIXScanSchemaVersion;
extern NSString * const DIXScanSchemaV1SQL;

// Creates NSTemporaryDirectory()/com.derlien.DiskInventoryX/<UUID>/ and returns
// its file URL. The directory is only removed by DIXRemoveTempScanDirectory()
// or the stale-directory cleanup helper, never by the general temp cleaner.
NSURL *DIXCreateTemporaryScanDirectoryURL(NSError **error);

// Safely removes a scan temp directory created by
// DIXCreateTemporaryScanDirectoryURL. Ignores nil/missing paths and refuses to
// delete paths outside the application's temp scan root.
void DIXRemoveTempScanDirectory(NSURL *url);

// Removes scan temp directories under the application's temp scan root whose
// modification date is older than maximumAge seconds. Returns the removed
// count. A non-positive maximumAge is treated as a no-op for safety.
NSUInteger DIXCleanupStaleTempScanDirectories(NSTimeInterval maximumAge);

// Convenience constant building the application temp scan root path.
NSString *DIXTempScanRootPath(void);
