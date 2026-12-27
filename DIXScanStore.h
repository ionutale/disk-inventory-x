//
//  DIXScanStore.h
//  Disk Inventory X
//
//  Schema constants, node identifiers, view/search options, temporary scan
//  database lifecycle helpers, and the asynchronous query store for the
//  SQLite-backed model.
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

typedef NS_OPTIONS(NSUInteger, DIXSearchScope)
{
    DIXSearchScopeName = 1 << 0, // 1
    DIXSearchScopeKind = 1 << 1, // 2
    DIXSearchScopePath = 1 << 2, // 4
    DIXSearchScopeAll = 0xffff
};

typedef struct
{
    DIXViewOptions viewOptions;
    BOOL showFreeSpace;
    BOOL showOtherSpace;
} DIXTreeMapOptions;

static inline DIXTreeMapOptions DIXTreeMapOptionsMake(DIXViewOptions viewOptions, BOOL showFreeSpace, BOOL showOtherSpace)
{
    DIXTreeMapOptions options;
    options.viewOptions = viewOptions;
    options.showFreeSpace = showFreeSpace;
    options.showOtherSpace = showOtherSpace;
    return options;
}

extern NSString * const DIXScanStoreErrorDomain;

typedef NS_ENUM(NSInteger, DIXScanStoreErrorCode)
{
    DIXScanStoreErrorDatabaseUnavailable = 1,
    DIXScanStoreErrorSQL = 2,
    DIXScanStoreErrorCancelled = 3,
    DIXScanStoreErrorClosed = 4,
    DIXScanStoreErrorNotFound = 5
};

@class DIXNodeSnapshot;
@class FileKindStatistic;
@class DIXTreeMapSnapshot;
@class DIXScanErrorEntry;
@class DIXModelChange;

typedef void (^DIXStagingMergeCompletion)(DIXNodeSnapshot *newTargetSnapshot,
                                          DIXNodeSnapshot *newParentSnapshot,
                                          DIXNodeSnapshot *newRootSnapshot,
                                          DIXNodeID oldTargetID,
                                          DIXNodeID newTargetID,
                                          NSError *error);

// Detailed merge completion: delivers all snapshots required to atomically
// apply the committed refresh result (target/parent/root, remapped zoom stack
// with effective final zoomed package context, and remapped/nearest-ancestor
// selection). `committed` is YES only after the live transaction COMMIT
// succeeds; post-commit token/close cancellation never rewrites this result
// into a cancelled/nil result.
typedef void (^DIXStagingMergeDetailedCompletion)(DIXNodeSnapshot *newTargetSnapshot,
                                                  DIXNodeSnapshot *newParentSnapshot,
                                                  DIXNodeSnapshot *newRootSnapshot,
                                                  NSArray<DIXNodeSnapshot *> *remappedZoomStack,
                                                  DIXNodeSnapshot *selectionSnapshot,
                                                  DIXNodeID oldTargetID,
                                                  DIXNodeID newTargetID,
                                                  BOOL committed,
                                                  NSError *error);

typedef void (^DIXTrashMutationCompletion)(NSArray<DIXModelChange *> *changes,
                                           DIXNodeSnapshot *newRootSnapshot,
                                           NSError *error);

// Atomic cancelable query token. Store operations check it before starting,
// from their SQLite progress handler, and before delivering results. A
// cancelled operation completes with an empty result and a
// DIXScanStoreErrorCancelled error rather than partial/stale rows.
@interface DIXQueryToken : NSObject
{
    int32_t _cancelled;
    NSUInteger _generation;
}
- (void)cancel;
@property (nonatomic, readonly) BOOL isCancelled;
@property (nonatomic, assign) NSUInteger generation;
@end

// Immutable page of node snapshots returned by paged store queries.
@interface DIXNodePage : NSObject
{
    NSArray *_rows;
    NSUInteger _offset;
    BOOL _hasMore;
}
@property (nonatomic, readonly, copy) NSArray<DIXNodeSnapshot *> *rows;
@property (nonatomic, readonly) NSUInteger offset;
@property (nonatomic, readonly) BOOL hasMore;
- (instancetype)initWithRows: (NSArray<DIXNodeSnapshot *> *) rows
                      offset: (NSUInteger) offset
                     hasMore: (BOOL) hasMore;
+ (instancetype)pageWithRows: (NSArray<DIXNodeSnapshot *> *) rows
                      offset: (NSUInteger) offset
                     hasMore: (BOOL) hasMore;
@end

extern const NSInteger DIXScanSchemaVersion;
extern NSString * const DIXScanSchemaV1SQL;

// Root of the app's persistent scan data (Application Support by default,
// overridable with DIX_SCAN_DATA_DIR for tests and automation).
NSString *DIXScanDataRootPath(void);

// Directory holding one subdirectory per stored scan: <data root>/scans.
NSString *DIXScanStoreRootPath(void);

// Legacy temp scan root used by older builds (NSTemporaryDirectory()/
// com.derlien.DiskInventoryX, overridable with DIX_LEGACY_TEMP_SCAN_ROOT).
NSString *DIXLegacyTempScanRootPath(void);

// Fixed path of the relative symlink pointing at the newest completed scan DB.
NSURL *DIXLatestScanDatabaseURL(void);

// Creates <scans root>/<yyyyMMdd-HHmmss>-<8 hex>/ and returns its file URL.
NSURL *DIXCreateScanDirectoryURL(NSError **error);

// Atomically points latest.sqlite at databaseURL (which must live under the
// scans root). The link target is relative: scans/<id>/<file>.
void DIXUpdateLatestScanDatabaseLink(NSURL *databaseURL);

// Refresh scratch next to the live scan database: <live scan dir>/staging.sqlite.
NSURL *DIXStagingDatabaseURLForScanDatabaseURL(NSURL *liveDatabaseURL);

// Removes staging.sqlite and its -wal/-shm/-journal sidecars inside a stored
// scan directory. Never touches scan.sqlite or anything outside the scans root.
void DIXResetScratchDatabaseAtURL(NSURL *stagingURL);

// Summary shown by the startup Clean/Keep prompt: scanCount is the number of
// immediate directories under the scans root; totalBytes is the on-disk
// allocated size of regular files under the scans root plus the legacy temp
// scan root (symlinks are not followed or counted).
typedef struct
{
    NSUInteger scanCount;
    unsigned long long totalBytes;
} DIXScanDataSummary;

DIXScanDataSummary DIXSummarizeScanData(void);

// Removes all stored scan data and the latest.sqlite link, plus legacy UUID
// temp scan directories. Call only after the user confirms the startup prompt.
void DIXCleanScanDatabases(void);

// True when running inside an XCTest process.
BOOL DIXIsRunningUnderXCTest(void);

// Shows the decision flow behind the startup prompt: returns NO without
// calling confirm when there is nothing to clean; otherwise asks confirm and
// calls clean only when confirm returns YES.
BOOL DIXHandleStartupCleanupPrompt(BOOL (^confirm)(DIXScanDataSummary summary, NSString *root),
                                   void (^clean)(void));

// Creates NSTemporaryDirectory()/com.derlien.DiskInventoryX/<UUID>/ and returns
// its file URL. The directory is only removed by DIXRemoveTempScanDirectory()
// or the stale-directory cleanup helper, never by the general temp cleaner.
NSURL *DIXCreateTemporaryScanDirectoryURL(NSError **error);

// Safely removes a scan temp directory created by
// DIXCreateTemporaryScanDirectoryURL. Ignores nil/missing paths and refuses
// paths that are not dedicated per-scan UUID directories directly under the
// application's temp scan root.
void DIXRemoveTempScanDirectory(NSURL *url);

// Removes scan temp directories under the application's temp scan root whose
// modification date is older than maximumAge seconds. Returns the removed
// count. A non-positive maximumAge is treated as a no-op for safety.
NSUInteger DIXCleanupStaleTempScanDirectories(NSTimeInterval maximumAge);

// Convenience constant building the application temp scan root path.
NSString *DIXTempScanRootPath(void);

// All operations run on a private serial queue; the SQLite connection is
// opened lazily on the first operation. Completions are always delivered on
// the main queue. Methods tolerate nil/cancelled tokens and closed stores by
// completing with an empty result and/or NSError (domain DIXScanStoreErrorDomain).
@interface DIXScanStore : NSObject

@property (nonatomic, readonly, copy) NSURL *databaseURL;

// Returns a retained (+1) query token; the caller owns and must release it.
- (DIXQueryToken *)newQueryToken;
- (instancetype)initWithDatabaseURL: (NSURL *) url;

// Fetches a node snapshot using the document root (id 1) as the package
// visibility context. Use the zoomedNodeID variant below to fetch a snapshot
// whose effective package childCount follows a specific zoomed root (e.g. a
// package being zoomed into while showPackageContents is off).
- (void)fetchNodeWithID: (DIXNodeID) nodeID
                options: (DIXViewOptions) options
                  token: (DIXQueryToken *) token
             completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion;

- (void)fetchNodeWithID: (DIXNodeID) nodeID
                options: (DIXViewOptions) options
           zoomedNodeID: (DIXNodeID) zoomedID
                  token: (DIXQueryToken *) token
             completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion;

- (void)fetchChildrenOfNodeID: (DIXNodeID) parentID
                 zoomedNodeID: (DIXNodeID) zoomedID
                       offset: (NSUInteger) offset
                        limit: (NSUInteger) limit
                      options: (DIXViewOptions) options
                        token: (DIXQueryToken *) token
                   completion: (void (^)(DIXNodePage *page, NSError *error)) completion;

- (void)fetchPathNodeIDForPath: (NSString *) path
                nearestAncestor: (BOOL) nearestAncestor
                          token: (DIXQueryToken *) token
                     completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion;

// Variant using explicit view options and zoomed package-visibility context.
- (void)fetchPathNodeIDForPath: (NSString *) path
                nearestAncestor: (BOOL) nearestAncestor
                        options: (DIXViewOptions) options
                   zoomedNodeID: (DIXNodeID) zoomedID
                          token: (DIXQueryToken *) token
                     completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion;

- (void)fetchKindStatisticsForZoomedNodeID: (DIXNodeID) zoomedID
                                   options: (DIXViewOptions) options
                                     token: (DIXQueryToken *) token
                                completion: (void (^)(NSArray<FileKindStatistic *> *stats, NSError *error)) completion;

- (void)fetchSelectionPageForKindName: (NSString *) kindName
                         zoomedNodeID: (DIXNodeID) zoomedID
                           searchText: (NSString *) searchText
                               scopes: (DIXSearchScope) scopes
                      sortDescriptors: (NSArray *) sortDescriptors
                               offset: (NSUInteger) offset
                                limit: (NSUInteger) limit
                              options: (DIXViewOptions) options
                                token: (DIXQueryToken *) token
                           completion: (void (^)(DIXNodePage *page, NSError *error)) completion;

- (void)buildTreeMapSnapshotForRootID: (DIXNodeID) rootID
                            boundsSize: (NSSize) size
                               options: (DIXTreeMapOptions) options
                                 token: (DIXQueryToken *) token
                            completion: (void (^)(DIXTreeMapSnapshot *snapshot, NSError *error)) completion;

// Scan error/skipped path details (bounded tables written by the scanner).
- (void)fetchScanErrorsWithCompletion: (void (^)(NSArray<DIXScanErrorEntry *> *errors, NSError *error)) completion;
- (void)fetchSkippedPathsWithCompletion: (void (^)(NSArray<NSString *> *paths, NSError *error)) completion;

// Synchronously cancels pending operations, closes the connection on the
// store queue, and deletes the temp database files/directory. Used by document
// close so cleanup completes before app termination exits the process.
- (void)closeAndDeleteDatabaseSynchronously;

// Atomically merges a staging scan database (fresh scan of a refreshed
// target) into the live database. Subfolder replacement deletes the old
// subtree and inserts staging rows under newly allocated live node IDs under
// the existing parent; root replacement preserves root ID 1 while replacing
// descendants. Updates ancestor totals, kind_stats, meta totals, scan
// errors/skipped rows and next_id in a single transaction. On failure the live
// rows are untouched (rollback). The staging database artifacts are removed at
// the end of the operation.
- (void)mergeStagingDatabaseAtURL: (NSURL *) stagingURL
                    replacingPath: (NSString *) oldPath
                         targetID: (DIXNodeID) targetID
                         parentID: (DIXNodeID) parentID
                           isRoot: (BOOL) isRoot
                          options: (DIXViewOptions) options
                     zoomedNodeID: (DIXNodeID) zoomedID
                            token: (DIXQueryToken *) token
                       completion: (DIXStagingMergeCompletion) completion;

// Detailed variant used by FileSystemDoc: resolves the post-merge target,
// parent, root, remapped zoom stack and selection snapshots inside the same
// store transaction before COMMIT (so cancellation/failure rolls back the
// live rows) and delivers the complete committed result atomically on main.
- (void)mergeStagingDatabaseAtURL: (NSURL *) stagingURL
                    replacingPath: (NSString *) oldPath
                         targetID: (DIXNodeID) targetID
                         parentID: (DIXNodeID) parentID
                           isRoot: (BOOL) isRoot
                          options: (DIXViewOptions) options
                     zoomedNodeID: (DIXNodeID) zoomedID
                 remapZoomPaths: (NSArray<NSString *> *) remapZoomPaths
                     selectedPath: (NSString *) selectedPath
                            token: (DIXQueryToken *) token
                       completion: (DIXStagingMergeDetailedCompletion) completion;

// Atomically applies successful trash/delete operations as a batch. Each item
// either moves when the resulting URL's destination parent directory exists
// in the scanned tree (and is not the item or inside its subtree), rewriting
// parent/path/package ancestry and ancestor totals, or removes the subtree
// (updating ancestor totals/counts and kind_stats). Changes are returned in
// input order; overlapping/missing items are skipped.
- (void)applyTrashOperationsWithItems: (NSArray<DIXNodeSnapshot *> *) items
                       resultingURLs: (NSArray *) newFileURLs
                              options: (DIXViewOptions) options
                         zoomedNodeID: (DIXNodeID) zoomedID
                                token: (DIXQueryToken *) token
                           completion: (DIXTrashMutationCompletion) completion;

// Cancels queued/in-flight operations, drains the serial queue and closes the
// connection. Close-and-delete only removes this database's files (and its
// dedicated UUID temp directory when empty) under the app temp scan root;
// paths outside that root and shared/non-dedicated parent directories are
// never removed.
- (void)closeWithCompletion: (void (^)(void)) completion;
- (void)closeAndDeleteDatabaseWithCompletion: (void (^)(void)) completion;

@end
