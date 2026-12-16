//
//  DIXScanStore.m
//  Disk Inventory X
//

#import "DIXScanStore.h"
#import "DIXNodeSnapshot.h"
#import "DIXTreeMapSnapshot.h"
#import "FileKindStatistic.h"
#import <sqlite3.h>
#import <dispatch/dispatch.h>
#import <string.h>

NSString * const DIXScanStoreErrorDomain = @"DIXScanStoreErrorDomain";

const NSInteger DIXScanSchemaVersion = 1;

NSString * const DIXScanSchemaV1SQL =
    @"PRAGMA foreign_keys = ON;\n"
    @"\n"
    @"CREATE TABLE meta (\n"
    @"    key TEXT PRIMARY KEY,\n"
    @"    value TEXT NOT NULL\n"
    @");\n"
    @"-- keys: root_path, root_id (1), total_files, total_folders, total_bytes,\n"
    @"--       elapsed, scan_physical_size, scan_show_packages, schema_version, next_id\n"
    @"\n"
    @"CREATE TABLE kinds (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    name TEXT NOT NULL UNIQUE\n"
    @");\n"
    @"\n"
    @"CREATE TABLE nodes (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    parent_id INTEGER REFERENCES nodes(id) ON DELETE CASCADE,\n"
    @"    name TEXT NOT NULL,             -- raw filename (filesystem bytes converted UTF-8)\n"
    @"    path TEXT NOT NULL,             -- full absolute path, denormalized for display/search/selection\n"
    @"    kind_id INTEGER NOT NULL REFERENCES kinds(id),\n"
    @"    flags INTEGER NOT NULL,         -- folder/package/symlink-alias/inaccessible bits\n"
    @"    logical_size INTEGER NOT NULL,  -- file st_size for files; sum of children for folders/packages\n"
    @"    physical_size INTEGER NOT NULL, -- file st_blocks*512; sum of children for folders/packages\n"
    @"    child_count INTEGER NOT NULL DEFAULT 0, -- raw immediate child count\n"
    @"    package_ancestor_id INTEGER,    -- nearest ancestor package id (NULL if none)\n"
    @"    inside_package INTEGER NOT NULL DEFAULT 0 -- 1 if any ancestor is a package\n"
    @");\n"
    @"\n"
    @"CREATE UNIQUE INDEX idx_nodes_path ON nodes(path);\n"
    @"CREATE INDEX idx_nodes_parent ON nodes(parent_id);\n"
    @"CREATE INDEX idx_nodes_kind ON nodes(kind_id);\n"
    @"\n"
    @"CREATE TABLE kind_stats (\n"
    @"    kind_id INTEGER PRIMARY KEY REFERENCES kinds(id),\n"
    @"    -- Precomputed whole-root aggregates for both package-visibility and size modes.\n"
    @"    count_all INTEGER NOT NULL DEFAULT 0,\n"
    @"    logical_all INTEGER NOT NULL DEFAULT 0,\n"
    @"    physical_all INTEGER NOT NULL DEFAULT 0,\n"
    @"    count_no_pkg INTEGER NOT NULL DEFAULT 0,\n"
    @"    logical_no_pkg INTEGER NOT NULL DEFAULT 0,\n"
    @"    physical_no_pkg INTEGER NOT NULL DEFAULT 0\n"
    @");\n"
    @"\n"
    @"CREATE TABLE scan_errors (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    path TEXT NOT NULL,\n"
    @"    reason TEXT NOT NULL\n"
    @");\n"
    @"\n"
    @"CREATE TABLE skipped_paths (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    path TEXT NOT NULL\n"
    @");\n";

NSString *DIXTempScanRootPath(void)
{
    NSString *tmp = NSTemporaryDirectory();
    if ( [tmp length] == 0 )
        tmp = @"/tmp";
    return [[tmp stringByAppendingPathComponent: @"com.derlien.DiskInventoryX"] stringByStandardizingPath];
}

static BOOL DIXPathIsInsideTempScanRoot(NSString *path)
{
    if ( [path length] == 0 )
        return NO;
    NSString *root = DIXTempScanRootPath();
    NSString *standardized = [path stringByStandardizingPath];
    NSString *prefix = [root stringByAppendingString: @"/"];
    if ( [standardized length] <= [prefix length] )
        return NO;
    return [standardized hasPrefix: prefix];
}

// Dedicated scan temp directories are direct UUID children of the app temp
// scan root as created by DIXCreateTemporaryScanDirectoryURL. Nested or
// shared directories under the same root are never removed.
static BOOL DIXPathIsDedicatedTempScanDirectory(NSString *path)
{
    if ( [path length] == 0 )
        return NO;
    NSString *root = DIXTempScanRootPath();
    NSString *standardized = [path stringByStandardizingPath];
    NSString *parent = [standardized stringByDeletingLastPathComponent];
    if ( ![parent isEqualToString: root] )
        return NO;
    NSString *name = [standardized lastPathComponent];
    if ( [name length] == 0 )
        return NO;
    NSUUID *uuid = [[[NSUUID alloc] initWithUUIDString: name] autorelease];
    return uuid != nil;
}

NSURL *DIXCreateTemporaryScanDirectoryURL(NSError **error)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = DIXTempScanRootPath();
    if ( ![[NSFileManager defaultManager] fileExistsAtPath: root] )
    {
        if ( ![fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: error] )
            return nil;
    }
    NSString *directoryPath = [root stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
    if ( ![fm createDirectoryAtPath: directoryPath withIntermediateDirectories: YES attributes: nil error: error] )
        return nil;
    return [NSURL fileURLWithPath: directoryPath isDirectory: YES];
}

void DIXRemoveTempScanDirectory(NSURL *url)
{
    if ( url == nil || ![url isFileURL] )
        return;
    NSString *path = [[url path] stringByStandardizingPath];
    if ( !DIXPathIsDedicatedTempScanDirectory(path) )
        return;
    [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
}

// Removes only this database's file and SQLite sidecars when they live inside
// the application temp scan root, then removes the parent directory only if it
// is a dedicated per-scan UUID directory and is now empty. Shared parent
// directories, sibling files and non-temp paths are always left untouched.
static void DIXRemoveScanDatabaseFilesInTempRoot(NSURL *databaseURL)
{
    if ( databaseURL == nil || ![databaseURL isFileURL] )
        return;
    NSString *databasePath = [[databaseURL path] stringByStandardizingPath];
    if ( !DIXPathIsInsideTempScanRoot(databasePath) )
        return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if ( [fm fileExistsAtPath: databasePath isDirectory: &isDirectory] && !isDirectory )
        [fm removeItemAtPath: databasePath error: NULL];
    NSArray *sidecarSuffixes = @[ @"-wal", @"-shm", @"-journal" ];
    for ( NSString *suffix in sidecarSuffixes )
    {
        NSString *sidecarPath = [databasePath stringByAppendingString: suffix];
        if ( [fm fileExistsAtPath: sidecarPath isDirectory: &isDirectory] && !isDirectory )
            [fm removeItemAtPath: sidecarPath error: NULL];
    }
    NSURL *parentURL = [databaseURL URLByDeletingLastPathComponent];
    NSString *parentPath = [[parentURL path] stringByStandardizingPath];
    if ( !DIXPathIsDedicatedTempScanDirectory(parentPath) )
        return;
    NSArray *remaining = [fm contentsOfDirectoryAtPath: parentPath error: NULL];
    if ( remaining != nil && [remaining count] == 0 )
        DIXRemoveTempScanDirectory(parentURL);
}

NSUInteger DIXCleanupStaleTempScanDirectories(NSTimeInterval maximumAge)
{
    if ( maximumAge <= 0.0 )
        return 0;
    NSString *root = DIXTempScanRootPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath: root error: NULL];
    NSUInteger removed = 0;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow: -maximumAge];
    for ( NSString *name in names )
    {
        NSString *path = [root stringByAppendingPathComponent: name];
        NSDictionary *attributes = [fm attributesOfItemAtPath: path error: NULL];
        if ( ![[attributes fileType] isEqualToString: NSFileTypeDirectory] )
            continue;
        NSDate *modificationDate = [attributes fileModificationDate];
        if ( modificationDate != nil && [modificationDate compare: cutoff] == NSOrderedAscending )
        {
            NSURL *url = [NSURL fileURLWithPath: path isDirectory: YES];
            DIXRemoveTempScanDirectory(url);
            if ( ![fm fileExistsAtPath: path] )
                removed++;
        }
    }
    return removed;
}

#pragma mark -----------------query token/page-----------------------

@implementation DIXQueryToken

- (void) cancel
{
    __atomic_store_n(&_cancelled, 1, __ATOMIC_RELEASE);
}

- (BOOL) isCancelled
{
    return __atomic_load_n(&_cancelled, __ATOMIC_ACQUIRE) != 0;
}

- (NSUInteger) generation
{
    return __atomic_load_n(&_generation, __ATOMIC_RELAXED);
}

- (void) setGeneration: (NSUInteger) generation
{
    __atomic_store_n(&_generation, generation, __ATOMIC_RELAXED);
}

@end

@implementation DIXNodePage

@synthesize rows = _rows;
@synthesize offset = _offset;
@synthesize hasMore = _hasMore;

- (instancetype) initWithRows: (NSArray<DIXNodeSnapshot *> *) rows
                      offset: (NSUInteger) offset
                     hasMore: (BOOL) hasMore
{
    self = [super init];
    if ( self != nil )
    {
        _rows = rows != nil ? [rows copy] : [[NSArray alloc] init];
        _offset = offset;
        _hasMore = hasMore;
    }
    return self;
}

+ (instancetype) pageWithRows: (NSArray<DIXNodeSnapshot *> *) rows
                      offset: (NSUInteger) offset
                     hasMore: (BOOL) hasMore
{
    return [[[self alloc] initWithRows: rows offset: offset hasMore: hasMore] autorelease];
}

- (void) dealloc
{
    [_rows release];
    [super dealloc];
}

@end

#pragma mark -----------------store helpers-----------------------

static NSError *DIXStoreMakeError(DIXScanStoreErrorCode code, NSString *message)
{
    NSDictionary *userInfo = nil;
    if ( [message length] > 0 )
        userInfo = [NSDictionary dictionaryWithObject: message forKey: NSLocalizedDescriptionKey];
    return [NSError errorWithDomain: DIXScanStoreErrorDomain code: code userInfo: userInfo];
}

static NSString *DIXStoreStringFromColumn(sqlite3_stmt *stmt, int column)
{
    const unsigned char *bytes = sqlite3_column_text(stmt, column);
    int length = sqlite3_column_bytes(stmt, column);
    if ( bytes == NULL || length <= 0 )
        return @"";
    NSString *string = [[NSString alloc] initWithBytes: bytes length: (NSUInteger)length encoding: NSUTF8StringEncoding];
    if ( string == nil )
        string = [[NSString alloc] initWithBytes: bytes length: (NSUInteger)length encoding: NSISOLatin1StringEncoding];
    return string != nil ? [string autorelease] : @"";
}

static BOOL DIXStoreBindString(sqlite3_stmt *stmt, int index, NSString *string)
{
    if ( string == nil )
        return sqlite3_bind_null(stmt, index) == SQLITE_OK;
    NSData *utf8 = [string dataUsingEncoding: NSUTF8StringEncoding];
    if ( utf8 != nil )
        return sqlite3_bind_text(stmt, index, (const char *)[utf8 bytes], (int)[utf8 length], SQLITE_TRANSIENT) == SQLITE_OK;
    const char *rep = [string fileSystemRepresentation];
    return sqlite3_bind_text(stmt, index, rep != NULL ? rep : "", -1, SQLITE_TRANSIENT) == SQLITE_OK;
}

static BOOL DIXStoreBindArguments(sqlite3_stmt *stmt, NSArray *arguments)
{
    for ( NSUInteger i = 0; i < [arguments count]; i++ )
    {
        id argument = [arguments objectAtIndex: i];
        int index = (int)i + 1;
        if ( argument == nil || argument == [NSNull null] )
        {
            if ( sqlite3_bind_null(stmt, index) != SQLITE_OK )
                return NO;
        }
        else if ( [argument isKindOfClass: [NSString class]] )
        {
            if ( !DIXStoreBindString(stmt, index, (NSString *)argument) )
                return NO;
        }
        else if ( [argument isKindOfClass: [NSNumber class]] )
        {
            if ( sqlite3_bind_int64(stmt, index, [(NSNumber *)argument longLongValue]) != SQLITE_OK )
                return NO;
        }
        else
        {
            if ( !DIXStoreBindString(stmt, index, [argument description]) )
                return NO;
        }
    }
    return YES;
}

static int DIXStoreFilesystemNameCollation(void *context,
                                           int lengthA, const void *bytesA,
                                           int lengthB, const void *bytesB)
{
    (void)context;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *a = [[[NSString alloc] initWithBytes: bytesA length: (NSUInteger)(lengthA > 0 ? lengthA : 0)
                                          encoding: NSUTF8StringEncoding] autorelease];
    if ( a == nil )
        a = [[[NSString alloc] initWithBytes: bytesA length: (NSUInteger)(lengthA > 0 ? lengthA : 0)
                                    encoding: NSISOLatin1StringEncoding] autorelease];
    NSString *b = [[[NSString alloc] initWithBytes: bytesB length: (NSUInteger)(lengthB > 0 ? lengthB : 0)
                                          encoding: NSUTF8StringEncoding] autorelease];
    if ( b == nil )
        b = [[[NSString alloc] initWithBytes: bytesB length: (NSUInteger)(lengthB > 0 ? lengthB : 0)
                                    encoding: NSISOLatin1StringEncoding] autorelease];
    if ( a == nil )
        a = @"";
    if ( b == nil )
        b = @"";
    NSComparisonResult result = [a compare: b options: (NSNumericSearch | NSCaseInsensitiveSearch)];
    [pool drain];
    if ( result == NSOrderedAscending )
        return -1;
    if ( result == NSOrderedDescending )
        return 1;
    return 0;
}

static void DIXStoreCasefoldFunction(sqlite3_context *context, int argumentCount, sqlite3_value **arguments)
{
    if ( argumentCount != 1 || sqlite3_value_type(arguments[0]) == SQLITE_NULL )
    {
        sqlite3_result_null(context);
        return;
    }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    const unsigned char *bytes = sqlite3_value_text(arguments[0]);
    int length = sqlite3_value_bytes(arguments[0]);
    NSString *string = nil;
    if ( bytes != NULL && length >= 0 )
    {
        string = [[[NSString alloc] initWithBytes: bytes length: (NSUInteger)length encoding: NSUTF8StringEncoding] autorelease];
        if ( string == nil )
            string = [[[NSString alloc] initWithBytes: bytes length: (NSUInteger)length encoding: NSISOLatin1StringEncoding] autorelease];
    }
    if ( string == nil )
        string = @"";
    NSString *folded = [[string lowercaseString] precomposedStringWithCanonicalMapping];
    if ( folded == nil )
        folded = @"";
    NSData *utf8 = [folded dataUsingEncoding: NSUTF8StringEncoding];
    if ( utf8 != nil )
        sqlite3_result_text(context, (const char *)[utf8 bytes], (int)[utf8 length], SQLITE_TRANSIENT);
    else
        sqlite3_result_text(context, "", 0, SQLITE_TRANSIENT);
    [pool drain];
}

static void DIXStoreSubtreeBounds(NSString *zoomedPath, NSString **outLower, NSString **outUpper)
{
    NSString *lower = nil;
    NSString *upper = nil;
    if ( [zoomedPath isEqualToString: @"/"] )
    {
        lower = @"/";
        upper = @"0";
    }
    else
    {
        lower = [zoomedPath stringByAppendingString: @"/"];
        upper = [zoomedPath stringByAppendingString: @"0"];
    }
    if ( outLower != NULL )
        *outLower = lower;
    if ( outUpper != NULL )
        *outUpper = upper;
}

static DIXNodeSnapshot *DIXStoreSnapshotFromRow(sqlite3_stmt *stmt,
                                                DIXViewOptions options,
                                                DIXNodeID zoomedID,
                                                NSString *rootPath)
{
    DIXNodeID nodeID = (DIXNodeID)sqlite3_column_int64(stmt, 0);
    DIXNodeID parentID = sqlite3_column_type(stmt, 1) == SQLITE_NULL
        ? DIXInvalidNodeID : (DIXNodeID)sqlite3_column_int64(stmt, 1);
    NSString *name = DIXStoreStringFromColumn(stmt, 2);
    NSString *path = DIXStoreStringFromColumn(stmt, 3);
    NSString *kindName = DIXStoreStringFromColumn(stmt, 4);
    DIXNodeFlags flags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(stmt, 5);
    unsigned long long logicalSize = (unsigned long long)sqlite3_column_int64(stmt, 6);
    unsigned long long physicalSize = (unsigned long long)sqlite3_column_int64(stmt, 7);
    int64_t rawChildCountValue = sqlite3_column_int64(stmt, 8);
    NSUInteger rawChildCount = rawChildCountValue > 0 ? (NSUInteger)rawChildCountValue : 0;
    DIXNodeID packageAncestorID = sqlite3_column_type(stmt, 9) == SQLITE_NULL
        ? DIXInvalidNodeID : (DIXNodeID)sqlite3_column_int64(stmt, 9);
    BOOL insidePackage = sqlite3_column_int(stmt, 10) != 0;

    NSUInteger effectiveChildCount = rawChildCount;
    if ( (flags & DIXNodeFlagDirectory) == 0 )
        effectiveChildCount = 0;
    else if ( (flags & DIXNodeFlagPackage) != 0 && !options.showPackageContents && nodeID != zoomedID )
        effectiveChildCount = 0;

    unsigned long long sizeValue = options.usePhysicalSize ? physicalSize : logicalSize;
    DIXNodeSnapshot *snapshot = [[DIXNodeSnapshot alloc] initWithNodeID: nodeID
                                                               parentID: parentID
                                                                   name: name
                                                                   path: path
                                                               kindName: kindName
                                                                  flags: flags
                                                            logicalSize: logicalSize
                                                           physicalSize: physicalSize
                                                              sizeValue: sizeValue
                                                             childCount: effectiveChildCount
                                                      packageAncestorID: packageAncestorID
                                                          insidePackage: insidePackage
                                                                   type: DIXNodeTypeFile
                                                               rootPath: rootPath];
    return [snapshot autorelease];
}

static NSString * const DIXStoreSelectNodeSQL =
    @"SELECT n.id, n.parent_id, n.name, n.path, k.name, n.flags, n.logical_size, n.physical_size, "
     "n.child_count, n.package_ancestor_id, n.inside_package "
     "FROM nodes n JOIN kinds k ON k.id = n.kind_id ";

static const NSUInteger DIXStoreStatementCacheLimit = 32;

@interface DIXTreeMapBuildItem : NSObject
{
@public
    DIXNodeSnapshot *snapshot;
    unsigned long long weight;
    NSMutableArray *childItems;
}
@end

@implementation DIXTreeMapBuildItem
- (void) dealloc
{
    [snapshot release];
    [childItems release];
    [super dealloc];
}
@end

static DIXTreeMapBuildItem *DIXTreeMapBuildItemCreate(DIXNodeSnapshot *snapshot, unsigned long long weight)
{
    DIXTreeMapBuildItem *item = [[DIXTreeMapBuildItem alloc] init];
    item->snapshot = [snapshot retain];
    item->weight = weight;
    item->childItems = [[NSMutableArray alloc] init];
    return [item autorelease];
}

// Builder-only mutation implemented in DIXTreeMapSnapshot.m; nodes are not
// exposed to callers until the tree is complete.
@interface DIXTreeMapNode (DIXBuilderPrivate)
- (void)dix_setParent: (DIXTreeMapNode *) parent;
@end

@interface DIXScanStore () {
    NSURL *_databaseURL;
    dispatch_queue_t _queue;
    sqlite3 *_db;
    BOOL _closed;
    int32_t _closeRequested;
    DIXQueryToken *_progressToken; // assigned; valid only while a SQLite step runs on _queue
    NSLock *_stateLock;
    NSMutableSet *_activeTokens;
    NSString *_rootPath;
    BOOL _metaUsePhysicalSize;
    BOOL _metaShowPackageContents;
    NSMutableDictionary *_statementCache;
    NSMutableArray *_statementOrder;
}
- (void)closeAndDelete:(BOOL)deleteDatabase completion:(void (^)(void))completion;
- (void)requestCloseForPendingOperations;
- (void)registerActiveToken:(DIXQueryToken *)token;
- (void)unregisterActiveToken:(DIXQueryToken *)token;
- (BOOL)shouldInterruptProgress;
- (BOOL)isTokenOrCloseCancelled:(DIXQueryToken *)token;
- (BOOL)isClosedError:(NSError *)error;
- (NSError *)errorWithCode:(DIXScanStoreErrorCode)code message:(NSString *)message;
- (NSError *)cancelledError;
- (NSError *)closedError;
- (NSError *)sqlErrorWithContext:(NSString *)context;
- (BOOL)openDatabaseIfNeeded:(NSError **)error;
- (NSString *)metaValueForKey:(NSString *)key;
- (sqlite3_stmt *)statementForSQL:(NSString *)sql error:(NSError **)error;
- (void)resetStatement:(sqlite3_stmt *)stmt;
- (void)finalizeCachedStatements;
- (void)beginProgressForToken:(DIXQueryToken *)token;
- (void)endProgress;
- (DIXNodeSnapshot *)snapshotForNodeID:(DIXNodeID)nodeID
                               options:(DIXViewOptions)options
                              zoomedID:(DIXNodeID)zoomedID
                                 token:(DIXQueryToken *)token
                                 error:(NSError **)error;
- (NSArray *)fetchTreeMapChildSnapshotsOfNode:(DIXNodeSnapshot *)node
                                      options:(DIXTreeMapOptions)options
                                     zoomedID:(DIXNodeID)zoomedID
                                        token:(DIXQueryToken *)token
                                        error:(NSError **)error;
- (DIXTreeMapSnapshot *)buildTreeMapSnapshotSyncForRootID:(DIXNodeID)rootID
                                               boundsSize:(NSSize)size
                                                  options:(DIXTreeMapOptions)options
                                                    token:(DIXQueryToken *)token
                                                    error:(NSError **)error;
@end

static int DIXStoreProgressCallback(void *context)
{
    DIXScanStore *store = (DIXScanStore *)context;
    if ( store == nil )
        return 0;
    return [store shouldInterruptProgress] ? 1 : 0;
}

@implementation DIXScanStore

- (instancetype) initWithDatabaseURL: (NSURL *) url
{
    self = [super init];
    if ( self != nil )
    {
        _databaseURL = [url copy];
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _queue = dispatch_queue_create("com.derlien.DiskInventoryX.scan-store", attr);
        _db = NULL;
        _closed = NO;
        _closeRequested = 0;
        _progressToken = nil;
        _metaUsePhysicalSize = NO;
        _metaShowPackageContents = NO;
        _statementCache = [[NSMutableDictionary alloc] init];
        _statementOrder = [[NSMutableArray alloc] init];
        _stateLock = [[NSLock alloc] init];
        _activeTokens = [[NSMutableSet alloc] init];
    }
    return self;
}

- (void) dealloc
{
    [self finalizeCachedStatements];
    if ( _db != NULL )
    {
        sqlite3_close_v2(_db);
        _db = NULL;
    }
    [_statementCache release];
    [_statementOrder release];
    [_stateLock release];
    [_activeTokens release];
    [_databaseURL release];
    [_rootPath release];
    if ( _queue != NULL )
    {
#if !OS_OBJECT_USE_OBJC
        dispatch_release(_queue);
#endif
        _queue = NULL;
    }
    [super dealloc];
}

- (DIXQueryToken *) newQueryToken
{
    return [[DIXQueryToken alloc] init];
}

- (void) registerActiveToken: (DIXQueryToken *) token
{
    if ( token == nil )
        return;
    [_stateLock lock];
    [_activeTokens addObject: token];
    [_stateLock unlock];
}

- (void) unregisterActiveToken: (DIXQueryToken *) token
{
    if ( token == nil )
        return;
    [_stateLock lock];
    [_activeTokens removeObject: token];
    [_stateLock unlock];
}

- (void) requestCloseForPendingOperations
{
    __atomic_store_n(&_closeRequested, 1, __ATOMIC_RELEASE);
    [_stateLock lock];
    NSArray *tokens = [[_activeTokens allObjects] retain];
    [_stateLock unlock];
    for ( DIXQueryToken *token in tokens )
        [token cancel];
    [tokens release];
}

- (BOOL) isTokenOrCloseCancelled: (DIXQueryToken *) token
{
    if ( token != nil && [token isCancelled] )
        return YES;
    return __atomic_load_n(&_closeRequested, __ATOMIC_ACQUIRE) != 0;
}

- (BOOL) isClosedError: (NSError *) error
{
    return error != nil && [error.domain isEqualToString: DIXScanStoreErrorDomain] &&
           error.code == DIXScanStoreErrorClosed;
}

- (BOOL) shouldInterruptProgress
{
    return [self isTokenOrCloseCancelled: _progressToken];
}

#pragma mark -----------------errors/connection-----------------------

- (NSError *) errorWithCode: (DIXScanStoreErrorCode) code message: (NSString *) message
{
    return DIXStoreMakeError(code, message);
}

- (NSError *) cancelledError
{
    return [self errorWithCode: DIXScanStoreErrorCancelled message: NSLocalizedString(@"Query cancelled", @"")];
}

- (NSError *) closedError
{
    return [self errorWithCode: DIXScanStoreErrorClosed message: NSLocalizedString(@"Scan store is closed", @"")];
}

- (NSError *) sqlErrorWithContext: (NSString *) context
{
    NSString *message = nil;
    if ( _db != NULL )
    {
        const char *errorText = sqlite3_errmsg(_db);
        NSString *sqlMessage = errorText != NULL ? [NSString stringWithUTF8String: errorText] : nil;
        if ( [sqlMessage length] > 0 )
            message = [NSString stringWithFormat: @"%@: %@", context, sqlMessage];
    }
    if ( [message length] == 0 )
        message = context;
    return [self errorWithCode: DIXScanStoreErrorSQL message: message];
}

- (NSString *) metaValueForKey: (NSString *) key
{
    if ( _db == NULL || key == nil )
        return nil;
    sqlite3_stmt *stmt = NULL;
    if ( sqlite3_prepare_v2(_db, "SELECT value FROM meta WHERE key = ?1 LIMIT 1;", -1, &stmt, NULL) != SQLITE_OK )
        return nil;
    NSString *value = nil;
    if ( DIXStoreBindString(stmt, 1, key) && sqlite3_step(stmt) == SQLITE_ROW )
        value = [[DIXStoreStringFromColumn(stmt, 0) copy] autorelease];
    sqlite3_finalize(stmt);
    return value;
}

- (BOOL) openDatabaseIfNeeded: (NSError **) error
{
    if ( _closed )
    {
        if ( error != NULL )
            *error = [self closedError];
        return NO;
    }
    if ( _db != NULL )
        return YES;
    if ( _databaseURL == nil || ![_databaseURL isFileURL] || [[_databaseURL path] length] == 0 )
    {
        if ( error != NULL )
            *error = [self errorWithCode: DIXScanStoreErrorDatabaseUnavailable message: NSLocalizedString(@"Scan database is unavailable", @"")];
        return NO;
    }
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2([[_databaseURL path] fileSystemRepresentation], &db, SQLITE_OPEN_READWRITE, NULL);
    if ( rc != SQLITE_OK || db == NULL )
    {
        NSString *message = db != NULL && sqlite3_errmsg(db) != NULL
            ? [NSString stringWithUTF8String: sqlite3_errmsg(db)]
            : NSLocalizedString(@"Unable to open scan database", @"");
        if ( db != NULL )
            sqlite3_close_v2(db);
        if ( error != NULL )
            *error = [self errorWithCode: DIXScanStoreErrorDatabaseUnavailable message: message];
        return NO;
    }
    _db = db;
    sqlite3_busy_timeout(_db, 5000);

    const char *pragmas[] = { "PRAGMA cache_size=-8192;", "PRAGMA foreign_keys=ON;", "PRAGMA temp_store=FILE;" };
    for ( NSUInteger i = 0; i < sizeof(pragmas) / sizeof(pragmas[0]); i++ )
    {
        char *errorMessage = NULL;
        int pragmaRC = sqlite3_exec(_db, pragmas[i], NULL, NULL, &errorMessage);
        if ( pragmaRC != SQLITE_OK )
        {
            NSString *message = errorMessage != NULL ? [NSString stringWithUTF8String: errorMessage] : @"pragma failed";
            if ( errorMessage != NULL )
                sqlite3_free(errorMessage);
            sqlite3_close_v2(_db);
            _db = NULL;
            if ( error != NULL )
                *error = [self errorWithCode: DIXScanStoreErrorSQL message: message];
            return NO;
        }
    }

    if ( sqlite3_create_collation_v2(_db, "DIXFilesystemName", SQLITE_UTF8, NULL,
                                     DIXStoreFilesystemNameCollation, NULL) != SQLITE_OK ||
         sqlite3_create_function_v2(_db, "dix_casefold", 1, SQLITE_UTF8, NULL,
                                    DIXStoreCasefoldFunction, NULL, NULL, NULL) != SQLITE_OK )
    {
        NSString *message = [NSString stringWithUTF8String: sqlite3_errmsg(_db)];
        sqlite3_close_v2(_db);
        _db = NULL;
        if ( error != NULL )
            *error = [self errorWithCode: DIXScanStoreErrorSQL message: message ?: @"Unable to register SQLite helpers"];
        return NO;
    }

    NSString *metaPhysical = [self metaValueForKey: @"scan_physical_size"];
    NSString *metaPackages = [self metaValueForKey: @"scan_show_packages"];
    _metaUsePhysicalSize = [metaPhysical isEqualToString: @"1"];
    _metaShowPackageContents = [metaPackages isEqualToString: @"1"];
    NSString *rootPath = [self metaValueForKey: @"root_path"];
    [_rootPath release];
    _rootPath = [rootPath copy];
    return YES;
}

- (sqlite3_stmt *) statementForSQL: (NSString *) sql error: (NSError **) error
{
    if ( _db == NULL )
    {
        if ( error != NULL )
            *error = _closed ? [self closedError] : [self errorWithCode: DIXScanStoreErrorDatabaseUnavailable message: @"Database not open"];
        return NULL;
    }
    NSValue *cached = [_statementCache objectForKey: sql];
    if ( cached != nil )
    {
        sqlite3_stmt *stmt = (sqlite3_stmt *)[cached pointerValue];
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        [[sql retain] autorelease];
        [_statementOrder removeObject: sql];
        [_statementOrder addObject: sql];
        return stmt;
    }
    while ( [_statementCache count] >= DIXStoreStatementCacheLimit && [_statementOrder count] > 0 )
    {
        NSString *evictedKey = [[[_statementOrder objectAtIndex: 0] retain] autorelease];
        NSValue *evictedValue = [[[_statementCache objectForKey: evictedKey] retain] autorelease];
        if ( evictedValue != nil )
            sqlite3_finalize((sqlite3_stmt *)[evictedValue pointerValue]);
        [_statementCache removeObjectForKey: evictedKey];
        [_statementOrder removeObjectAtIndex: 0];
    }
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(_db, [sql UTF8String], -1, &stmt, NULL);
    if ( rc != SQLITE_OK )
    {
        if ( stmt != NULL )
            sqlite3_finalize(stmt);
        if ( error != NULL )
            *error = [self sqlErrorWithContext: @"Preparing query"];
        return NULL;
    }
    [_statementCache setObject: [NSValue valueWithPointer: stmt] forKey: sql];
    [_statementOrder addObject: sql];
    return stmt;
}

- (void) resetStatement: (sqlite3_stmt *) stmt
{
    if ( stmt != NULL )
    {
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
    }
}

- (void) finalizeCachedStatements
{
    for ( NSValue *value in [_statementCache allValues] )
        sqlite3_finalize((sqlite3_stmt *)[value pointerValue]);
    [_statementCache removeAllObjects];
    [_statementOrder removeAllObjects];
}

- (void) beginProgressForToken: (DIXQueryToken *) token
{
    _progressToken = token;
    if ( _db != NULL )
        sqlite3_progress_handler(_db, 1000, DIXStoreProgressCallback, self);
}

- (void) endProgress
{
    if ( _db != NULL )
        sqlite3_progress_handler(_db, 0, NULL, NULL);
    _progressToken = nil;
}

- (DIXNodeSnapshot *) snapshotForNodeID: (DIXNodeID) nodeID
                               options: (DIXViewOptions) options
                              zoomedID: (DIXNodeID) zoomedID
                                 token: (DIXQueryToken *) token
                                 error: (NSError **) error
{
    if ( _closed )
    {
        if ( error != NULL )
            *error = [self closedError];
        return nil;
    }
    if ( [self isTokenOrCloseCancelled: token] )
    {
        if ( error != NULL )
            *error = [self cancelledError];
        return nil;
    }
    if ( ![self openDatabaseIfNeeded: error] )
        return nil;
    NSString *sql = [DIXStoreSelectNodeSQL stringByAppendingString: @"WHERE n.id = ?1 LIMIT 1;"];
    sqlite3_stmt *stmt = [self statementForSQL: sql error: error];
    if ( stmt == NULL )
        return nil;
    DIXNodeSnapshot *snapshot = nil;
    if ( sqlite3_bind_int64(stmt, 1, nodeID) != SQLITE_OK )
    {
        if ( error != NULL )
            *error = [self sqlErrorWithContext: @"Binding node ID"];
        [self resetStatement: stmt];
        return nil;
    }
    [self beginProgressForToken: token];
    int rc = sqlite3_step(stmt);
    if ( rc == SQLITE_ROW )
        snapshot = DIXStoreSnapshotFromRow(stmt, options, zoomedID, _rootPath);
    else if ( rc != SQLITE_DONE )
    {
        if ( [self isTokenOrCloseCancelled: token] )
        {
            if ( error != NULL )
                *error = [self cancelledError];
        }
        else if ( error != NULL )
            *error = [self sqlErrorWithContext: @"Fetching node"];
    }
    [self endProgress];
    [self resetStatement: stmt];
    if ( [self isTokenOrCloseCancelled: token] )
    {
        snapshot = nil;
        if ( error != NULL && *error == nil )
            *error = [self cancelledError];
    }
    return snapshot;
}

#pragma mark -----------------async queries-----------------------

- (void) fetchNodeWithID: (DIXNodeID) nodeID
                options: (DIXViewOptions) options
                  token: (DIXQueryToken *) token
             completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion
{
    [self fetchNodeWithID: nodeID options: options zoomedNodeID: DIXRootNodeID token: token completion: completion];
}

- (void) fetchNodeWithID: (DIXNodeID) nodeID
                options: (DIXViewOptions) options
           zoomedNodeID: (DIXNodeID) zoomedID
                  token: (DIXQueryToken *) token
             completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        DIXNodeSnapshot *snapshot = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else
            snapshot = [self snapshotForNodeID: nodeID options: options zoomedID: zoomedID token: token error: &error];
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            snapshot = nil;
            error = [self cancelledError];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
            {
                if ( [self isClosedError: error] )
                    completion(nil, error);
                else if ( [self isTokenOrCloseCancelled: token] )
                    completion(nil, [self cancelledError]);
                else
                    completion(snapshot, error);
            }
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

- (void) fetchChildrenOfNodeID: (DIXNodeID) parentID
                 zoomedNodeID: (DIXNodeID) zoomedID
                       offset: (NSUInteger) offset
                        limit: (NSUInteger) limit
                      options: (DIXViewOptions) options
                        token: (DIXQueryToken *) token
                   completion: (void (^)(DIXNodePage *page, NSError *error)) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        DIXNodePage *page = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else if ( ![self openDatabaseIfNeeded: &error] )
        {
        }
        else if ( limit == 0 )
        {
            page = [DIXNodePage pageWithRows: nil offset: offset hasMore: NO];
        }
        else
        {
            BOOL parentFound = NO;
            BOOL parentIsVisibleNode = NO;
            sqlite3_stmt *parentStmt = [self statementForSQL: @"SELECT flags, child_count FROM nodes WHERE id = ?1 LIMIT 1;" error: &error];
            if ( parentStmt != NULL )
            {
                if ( sqlite3_bind_int64(parentStmt, 1, parentID) != SQLITE_OK )
                    error = [self sqlErrorWithContext: @"Binding parent ID"];
                else
                {
                    [self beginProgressForToken: token];
                    int rc = sqlite3_step(parentStmt);
                    if ( rc == SQLITE_ROW )
                    {
                        parentFound = YES;
                        DIXNodeFlags flags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(parentStmt, 0);
                        parentIsVisibleNode = (flags & DIXNodeFlagDirectory) != 0
                            && ( (flags & DIXNodeFlagPackage) == 0 || options.showPackageContents || parentID == zoomedID );
                    }
                    else if ( rc != SQLITE_DONE )
                    {
                        if ( [self isTokenOrCloseCancelled: token] )
                            error = [self cancelledError];
                        else
                            error = [self sqlErrorWithContext: @"Checking parent node"];
                    }
                    [self endProgress];
                }
                [self resetStatement: parentStmt];
            }
            if ( [self isTokenOrCloseCancelled: token] )
            {
                error = [self cancelledError];
                parentIsVisibleNode = NO;
            }
            if ( error == nil && parentFound && parentIsVisibleNode )
            {
                NSString *sizeColumn = options.usePhysicalSize ? @"n.physical_size" : @"n.logical_size";
                NSString *sql = [NSString stringWithFormat:
                    @"%@WHERE n.parent_id = ?1 ORDER BY %@ DESC, n.name COLLATE DIXFilesystemName ASC, n.path ASC LIMIT ?2 OFFSET ?3;",
                    DIXStoreSelectNodeSQL, sizeColumn];
                sqlite3_stmt *stmt = [self statementForSQL: sql error: &error];
                if ( stmt != NULL )
                {
                    unsigned long long fetchLimit = (limit >= (NSUInteger)INT64_MAX - 1) ? (unsigned long long)INT64_MAX : (unsigned long long)limit + 1ULL;
                    unsigned long long bindOffset = offset >= (NSUInteger)INT64_MAX ? (unsigned long long)INT64_MAX : (unsigned long long)offset;
                    if ( sqlite3_bind_int64(stmt, 1, parentID) != SQLITE_OK ||
                         sqlite3_bind_int64(stmt, 2, (int64_t)fetchLimit) != SQLITE_OK ||
                         sqlite3_bind_int64(stmt, 3, (int64_t)bindOffset) != SQLITE_OK )
                    {
                        error = [self sqlErrorWithContext: @"Binding children query"];
                    }
                    else
                    {
                        NSMutableArray *rows = [NSMutableArray array];
                        BOOL hasMore = NO;
                        [self beginProgressForToken: token];
                        while ( true )
                        {
                            int rc = sqlite3_step(stmt);
                            if ( rc == SQLITE_ROW )
                            {
                                if ( [rows count] >= limit )
                                {
                                    hasMore = YES;
                                    break;
                                }
                                DIXNodeSnapshot *snapshot = DIXStoreSnapshotFromRow(stmt, options, zoomedID, _rootPath);
                                if ( snapshot != nil )
                                    [rows addObject: snapshot];
                            }
                            else if ( rc == SQLITE_DONE )
                                break;
                            else
                            {
                                if ( [self isTokenOrCloseCancelled: token] )
                                    error = [self cancelledError];
                                else
                                    error = [self sqlErrorWithContext: @"Fetching children"];
                                break;
                            }
                        }
                        [self endProgress];
                        [self resetStatement: stmt];
                        if ( [self isTokenOrCloseCancelled: token] )
                        {
                            error = [self cancelledError];
                            page = nil;
                        }
                        else if ( error == nil )
                            page = [DIXNodePage pageWithRows: rows offset: offset hasMore: hasMore];
                    }
                    if ( error != nil && page == nil )
                        page = nil;
                }
            }
        }
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            error = [self cancelledError];
            page = nil;
        }
        if ( page == nil )
            page = [DIXNodePage pageWithRows: nil offset: offset hasMore: NO];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
            {
                if ( [self isClosedError: error] )
                    completion([DIXNodePage pageWithRows: nil offset: offset hasMore: NO], error);
                else if ( [self isTokenOrCloseCancelled: token] )
                    completion([DIXNodePage pageWithRows: nil offset: offset hasMore: NO], [self cancelledError]);
                else
                    completion(page, error);
            }
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

- (void) fetchPathNodeIDForPath: (NSString *) path
                nearestAncestor: (BOOL) nearestAncestor
                          token: (DIXQueryToken *) token
                     completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        DIXNodeSnapshot *snapshot = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else if ( ![self openDatabaseIfNeeded: &error] )
        {
        }
        else
        {
            NSString *candidate = [[path copy] autorelease];
            NSString *sql = [DIXStoreSelectNodeSQL stringByAppendingString: @"WHERE n.path = ?1 LIMIT 1;"];
            DIXViewOptions lookupOptions = DIXViewOptionsMake(_metaUsePhysicalSize, _metaShowPackageContents);
            while ( [candidate length] > 0 )
            {
                if ( [self isTokenOrCloseCancelled: token] )
                {
                    error = [self cancelledError];
                    snapshot = nil;
                    break;
                }
                sqlite3_stmt *stmt = [self statementForSQL: sql error: &error];
                if ( stmt == NULL )
                    break;
                if ( !DIXStoreBindString(stmt, 1, candidate) )
                {
                    error = [self sqlErrorWithContext: @"Binding path lookup"];
                    [self resetStatement: stmt];
                    break;
                }
                [self beginProgressForToken: token];
                int rc = sqlite3_step(stmt);
                if ( rc == SQLITE_ROW )
                {
                    snapshot = DIXStoreSnapshotFromRow(stmt, lookupOptions, DIXRootNodeID, _rootPath);
                    [self endProgress];
                    [self resetStatement: stmt];
                    break;
                }
                [self endProgress];
                [self resetStatement: stmt];
                if ( rc != SQLITE_DONE )
                {
                    if ( [self isTokenOrCloseCancelled: token] )
                        error = [self cancelledError];
                    else
                        error = [self sqlErrorWithContext: @"Looking up path"];
                    break;
                }
                if ( !nearestAncestor )
                    break;
                if ( [candidate isEqualToString: @"/"] )
                    break;
                NSString *parent = [candidate stringByDeletingLastPathComponent];
                if ( [parent length] == 0 || [parent isEqualToString: candidate] )
                    break;
                candidate = parent;
            }
        }
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            snapshot = nil;
            error = [self cancelledError];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
            {
                if ( [self isClosedError: error] )
                    completion(nil, error);
                else if ( [self isTokenOrCloseCancelled: token] )
                    completion(nil, [self cancelledError]);
                else
                    completion(snapshot, error);
            }
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

- (void) fetchKindStatisticsForZoomedNodeID: (DIXNodeID) zoomedID
                                   options: (DIXViewOptions) options
                                     token: (DIXQueryToken *) token
                                completion: (void (^)(NSArray<FileKindStatistic *> *stats, NSError *error)) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        NSArray *stats = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else if ( ![self openDatabaseIfNeeded: &error] )
        {
        }
        else
        {
            NSString *zoomedPath = nil;
            DIXNodeFlags zoomedFlags = 0;
            BOOL found = NO;
            sqlite3_stmt *zoomedStmt = [self statementForSQL: @"SELECT path, flags FROM nodes WHERE id = ?1 LIMIT 1;" error: &error];
            if ( zoomedStmt != NULL )
            {
                if ( sqlite3_bind_int64(zoomedStmt, 1, zoomedID) != SQLITE_OK )
                    error = [self sqlErrorWithContext: @"Binding zoomed node ID"];
                else
                {
                    [self beginProgressForToken: token];
                    int rc = sqlite3_step(zoomedStmt);
                    if ( rc == SQLITE_ROW )
                    {
                        found = YES;
                        zoomedPath = [[DIXStoreStringFromColumn(zoomedStmt, 0) copy] autorelease];
                        zoomedFlags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(zoomedStmt, 1);
                    }
                    else if ( rc != SQLITE_DONE )
                    {
                        if ( [self isTokenOrCloseCancelled: token] )
                            error = [self cancelledError];
                        else
                            error = [self sqlErrorWithContext: @"Fetching zoomed node"];
                    }
                    [self endProgress];
                }
                [self resetStatement: zoomedStmt];
            }
            if ( [self isTokenOrCloseCancelled: token] )
            {
                error = [self cancelledError];
                stats = [NSArray array];
            }
            else if ( error == nil && found && (zoomedFlags & DIXNodeFlagDirectory) != 0 )
            {
                NSMutableArray *result = [NSMutableArray array];
                NSInteger usePhysical = options.usePhysicalSize ? 1 : 0;
                if ( zoomedID == DIXRootNodeID )
                {
                    NSString *sql =
                        @"SELECT k.name, "
                         "CASE WHEN ?1 THEN ks.count_all ELSE ks.count_no_pkg END AS selected_count, "
                         "CASE WHEN ?1 THEN (CASE WHEN ?2 THEN ks.physical_all ELSE ks.logical_all END) "
                         "ELSE (CASE WHEN ?2 THEN ks.physical_no_pkg ELSE ks.logical_no_pkg END) END AS selected_size "
                         "FROM kind_stats ks JOIN kinds k ON k.id = ks.kind_id "
                         "WHERE selected_count > 0 "
                         "ORDER BY selected_size DESC, k.name COLLATE DIXFilesystemName ASC;";
                    sqlite3_stmt *stmt = [self statementForSQL: sql error: &error];
                    if ( stmt != NULL )
                    {
                        if ( sqlite3_bind_int64(stmt, 1, options.showPackageContents ? 1 : 0) != SQLITE_OK ||
                             sqlite3_bind_int64(stmt, 2, usePhysical) != SQLITE_OK )
                            error = [self sqlErrorWithContext: @"Binding root kind statistics"];
                        else
                        {
                            [self beginProgressForToken: token];
                            while ( true )
                            {
                                int rc = sqlite3_step(stmt);
                                if ( rc == SQLITE_ROW )
                                {
                                    NSString *kindName = DIXStoreStringFromColumn(stmt, 0);
                                    unsigned long long count = (unsigned long long)sqlite3_column_int64(stmt, 1);
                                    unsigned long long size = (unsigned long long)sqlite3_column_int64(stmt, 2);
                                    if ( count > 0 )
                                    {
                                        FileKindStatistic *stat = [[FileKindStatistic alloc] initWithKindName: kindName
                                                                                                    fileCount: (NSUInteger)count
                                                                                                         size: size];
                                        [result addObject: stat];
                                        [stat release];
                                    }
                                }
                                else if ( rc == SQLITE_DONE )
                                    break;
                                else
                                {
                                    if ( [self isTokenOrCloseCancelled: token] )
                                        error = [self cancelledError];
                                    else
                                        error = [self sqlErrorWithContext: @"Fetching root kind statistics"];
                                    break;
                                }
                            }
                            [self endProgress];
                        }
                        [self resetStatement: stmt];
                    }
                }
                else
                {
                    NSString *lower = nil;
                    NSString *upper = nil;
                    DIXStoreSubtreeBounds(zoomedPath, &lower, &upper);
                    NSString *sql = nil;
                    if ( options.showPackageContents )
                    {
                        sql = @"SELECT k.name, COUNT(*) AS item_count, "
                               "SUM(CASE WHEN ?1 THEN n.physical_size ELSE n.logical_size END) AS total_size "
                               "FROM nodes n JOIN kinds k ON k.id = n.kind_id "
                               "WHERE n.path >= ?2 AND n.path < ?3 AND n.path <> ?4 AND (n.flags & 1) = 0 "
                               "GROUP BY n.kind_id "
                               "ORDER BY total_size DESC, k.name COLLATE DIXFilesystemName ASC;";
                    }
                    else
                    {
                        sql = @"SELECT k.name, COUNT(*) AS item_count, "
                               "SUM(CASE WHEN ?1 THEN n.physical_size ELSE n.logical_size END) AS total_size "
                               "FROM nodes n JOIN kinds k ON k.id = n.kind_id "
                               "WHERE n.path >= ?2 AND n.path < ?3 AND n.path <> ?4 "
                               "AND ( ((n.flags & 1) = 0) OR ((n.flags & 2) != 0) ) "
                               "AND NOT ( n.package_ancestor_id IS NOT NULL AND EXISTS ( "
                               "    SELECT 1 FROM nodes p WHERE p.id = n.package_ancestor_id "
                               "    AND p.path >= ?5 AND p.path < ?6 AND p.path <> ?7 ) ) "
                               "GROUP BY n.kind_id "
                               "ORDER BY total_size DESC, k.name COLLATE DIXFilesystemName ASC;";
                    }
                    sqlite3_stmt *stmt = [self statementForSQL: sql error: &error];
                    if ( stmt != NULL )
                    {
                        BOOL bound = sqlite3_bind_int64(stmt, 1, usePhysical) == SQLITE_OK &&
                                     DIXStoreBindString(stmt, 2, lower) &&
                                     DIXStoreBindString(stmt, 3, upper) &&
                                     DIXStoreBindString(stmt, 4, zoomedPath);
                        if ( bound && !options.showPackageContents )
                        {
                            bound = DIXStoreBindString(stmt, 5, lower) &&
                                    DIXStoreBindString(stmt, 6, upper) &&
                                    DIXStoreBindString(stmt, 7, zoomedPath);
                        }
                        if ( !bound )
                            error = [self sqlErrorWithContext: @"Binding subtree kind statistics"];
                        else
                        {
                            [self beginProgressForToken: token];
                            while ( true )
                            {
                                int rc = sqlite3_step(stmt);
                                if ( rc == SQLITE_ROW )
                                {
                                    NSString *kindName = DIXStoreStringFromColumn(stmt, 0);
                                    unsigned long long count = (unsigned long long)sqlite3_column_int64(stmt, 1);
                                    unsigned long long size = (unsigned long long)sqlite3_column_int64(stmt, 2);
                                    if ( count > 0 )
                                    {
                                        FileKindStatistic *stat = [[FileKindStatistic alloc] initWithKindName: kindName
                                                                                                    fileCount: (NSUInteger)count
                                                                                                         size: size];
                                        [result addObject: stat];
                                        [stat release];
                                    }
                                }
                                else if ( rc == SQLITE_DONE )
                                    break;
                                else
                                {
                                    if ( [self isTokenOrCloseCancelled: token] )
                                        error = [self cancelledError];
                                    else
                                        error = [self sqlErrorWithContext: @"Fetching subtree kind statistics"];
                                    break;
                                }
                            }
                            [self endProgress];
                        }
                        [self resetStatement: stmt];
                    }
                }
                if ( error == nil && !([self isTokenOrCloseCancelled: token]) )
                    stats = [NSArray arrayWithArray: result];
            }
        }
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            error = [self cancelledError];
            stats = [NSArray array];
        }
        if ( stats == nil )
            stats = [NSArray array];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
            {
                if ( [self isClosedError: error] )
                    completion([NSArray array], error);
                else if ( [self isTokenOrCloseCancelled: token] )
                    completion([NSArray array], [self cancelledError]);
                else
                    completion(stats, error);
            }
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

- (void) fetchSelectionPageForKindName: (NSString *) kindName
                         zoomedNodeID: (DIXNodeID) zoomedID
                           searchText: (NSString *) searchText
                               scopes: (DIXSearchScope) scopes
                      sortDescriptors: (NSArray *) sortDescriptors
                               offset: (NSUInteger) offset
                                limit: (NSUInteger) limit
                              options: (DIXViewOptions) options
                                token: (DIXQueryToken *) token
                           completion: (void (^)(DIXNodePage *page, NSError *error)) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        DIXNodePage *page = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else if ( ![self openDatabaseIfNeeded: &error] )
        {
        }
        else if ( limit == 0 )
        {
            page = [DIXNodePage pageWithRows: nil offset: offset hasMore: NO];
        }
        else
        {
            NSString *zoomedPath = nil;
            DIXNodeFlags zoomedFlags = 0;
            BOOL found = NO;
            sqlite3_stmt *zoomedStmt = [self statementForSQL: @"SELECT path, flags FROM nodes WHERE id = ?1 LIMIT 1;" error: &error];
            if ( zoomedStmt != NULL )
            {
                if ( sqlite3_bind_int64(zoomedStmt, 1, zoomedID) != SQLITE_OK )
                    error = [self sqlErrorWithContext: @"Binding zoomed node ID"];
                else
                {
                    [self beginProgressForToken: token];
                    int rc = sqlite3_step(zoomedStmt);
                    if ( rc == SQLITE_ROW )
                    {
                        found = YES;
                        zoomedPath = [[DIXStoreStringFromColumn(zoomedStmt, 0) copy] autorelease];
                        zoomedFlags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(zoomedStmt, 1);
                    }
                    else if ( rc != SQLITE_DONE )
                    {
                        if ( [self isTokenOrCloseCancelled: token] )
                            error = [self cancelledError];
                        else
                            error = [self sqlErrorWithContext: @"Fetching zoomed node"];
                    }
                    [self endProgress];
                }
                [self resetStatement: zoomedStmt];
            }
            if ( [self isTokenOrCloseCancelled: token] )
                error = [self cancelledError];
            if ( error == nil && found && (zoomedFlags & DIXNodeFlagDirectory) != 0 )
            {
                NSString *lower = nil;
                NSString *upper = nil;
                DIXStoreSubtreeBounds(zoomedPath, &lower, &upper);
                NSMutableString *sql = [NSMutableString stringWithFormat:
                    @"%@WHERE n.path >= ? AND n.path < ? AND n.path <> ?", DIXStoreSelectNodeSQL];
                NSMutableArray *arguments = [NSMutableArray arrayWithObjects: lower, upper, zoomedPath, nil];
                if ( options.showPackageContents )
                    [sql appendString: @" AND (n.flags & 1) = 0"];
                else
                {
                    [sql appendString: @" AND ( ((n.flags & 1) = 0) OR ((n.flags & 2) != 0) )"];
                    [sql appendString: @" AND NOT ( n.package_ancestor_id IS NOT NULL AND EXISTS ( "
                                       @"SELECT 1 FROM nodes p WHERE p.id = n.package_ancestor_id "
                                       @"AND p.path >= ? AND p.path < ? AND p.path <> ? ) )"];
                    [arguments addObjectsFromArray: @[ lower, upper, zoomedPath ]];
                }
                if ( [kindName length] > 0 )
                {
                    [sql appendString: @" AND k.name = ?"];
                    [arguments addObject: kindName];
                }
                if ( [searchText length] > 0 )
                {
                    NSMutableArray *terms = [NSMutableArray array];
                    if ( (scopes & DIXSearchScopeName) != 0 )
                    {
                        [terms addObject: @"instr(dix_casefold(n.name), dix_casefold(?)) > 0"];
                        [arguments addObject: searchText];
                    }
                    if ( (scopes & DIXSearchScopeKind) != 0 )
                    {
                        [terms addObject: @"instr(dix_casefold(k.name), dix_casefold(?)) > 0"];
                        [arguments addObject: searchText];
                    }
                    if ( (scopes & DIXSearchScopePath) != 0 )
                    {
                        [terms addObject: @"instr(dix_casefold(n.path), dix_casefold(?)) > 0"];
                        [arguments addObject: searchText];
                    }
                    if ( [terms count] == 0 )
                        [sql appendString: @" AND 0"];
                    else
                        [sql appendFormat: @" AND (%@)", [terms componentsJoinedByString: @" OR "]];
                }
                NSString *sizeColumn = options.usePhysicalSize ? @"n.physical_size" : @"n.logical_size";
                NSMutableArray *orderTerms = [NSMutableArray array];
                for ( id descriptorObject in sortDescriptors )
                {
                    if ( ![descriptorObject isKindOfClass: [NSSortDescriptor class]] )
                        continue;
                    NSSortDescriptor *descriptor = (NSSortDescriptor *)descriptorObject;
                    NSString *key = [descriptor key];
                    NSString *term = nil;
                    if ( [key isEqualToString: @"size"] || [key isEqualToString: @"sizeValue"] )
                        term = sizeColumn;
                    else if ( [key isEqualToString: @"displayName"] || [key isEqualToString: @"name"] || [key isEqualToString: @"searchDisplayName"] )
                        term = @"n.name COLLATE DIXFilesystemName";
                    else if ( [key isEqualToString: @"kindName"] || [key isEqualToString: @"kind"] || [key isEqualToString: @"displayKindName"] )
                        term = @"k.name COLLATE DIXFilesystemName";
                    else if ( [key isEqualToString: @"displayPath"] || [key isEqualToString: @"path"] ||
                              [key isEqualToString: @"displayFolderName"] || [key isEqualToString: @"folderName"] )
                        term = @"n.path COLLATE DIXFilesystemName";
                    if ( term != nil )
                    {
                        [orderTerms addObject: [NSString stringWithFormat: @"%@ %@", term, [descriptor ascending] ? @"ASC" : @"DESC"]];
                    }
                }
                if ( [orderTerms count] == 0 )
                {
                    [orderTerms addObject: [NSString stringWithFormat: @"%@ DESC", sizeColumn]];
                    [orderTerms addObject: @"n.name COLLATE DIXFilesystemName ASC"];
                }
                [orderTerms addObject: @"n.name COLLATE DIXFilesystemName ASC"];
                [orderTerms addObject: @"n.path COLLATE DIXFilesystemName ASC"];
                [orderTerms addObject: @"n.id ASC"];
                [sql appendFormat: @" ORDER BY %@ LIMIT ? OFFSET ?", [orderTerms componentsJoinedByString: @", "]];

                unsigned long long fetchLimit = (limit >= (NSUInteger)INT64_MAX - 1) ? (unsigned long long)INT64_MAX : (unsigned long long)limit + 1ULL;
                unsigned long long bindOffset = offset >= (NSUInteger)INT64_MAX ? (unsigned long long)INT64_MAX : (unsigned long long)offset;
                [arguments addObject: [NSNumber numberWithLongLong: (long long)fetchLimit]];
                [arguments addObject: [NSNumber numberWithLongLong: (long long)bindOffset]];

                sqlite3_stmt *stmt = [self statementForSQL: sql error: &error];
                if ( stmt != NULL )
                {
                    if ( !DIXStoreBindArguments(stmt, arguments) )
                    {
                        error = [self sqlErrorWithContext: @"Binding selection query"];
                        [self resetStatement: stmt];
                    }
                    else
                    {
                        NSMutableArray *rows = [NSMutableArray array];
                        BOOL hasMore = NO;
                        [self beginProgressForToken: token];
                        while ( true )
                        {
                            int rc = sqlite3_step(stmt);
                            if ( rc == SQLITE_ROW )
                            {
                                if ( [rows count] >= limit )
                                {
                                    hasMore = YES;
                                    break;
                                }
                                DIXNodeSnapshot *snapshot = DIXStoreSnapshotFromRow(stmt, options, zoomedID, _rootPath);
                                if ( snapshot != nil )
                                    [rows addObject: snapshot];
                            }
                            else if ( rc == SQLITE_DONE )
                                break;
                            else
                            {
                                if ( [self isTokenOrCloseCancelled: token] )
                                    error = [self cancelledError];
                                else
                                    error = [self sqlErrorWithContext: @"Fetching selection page"];
                                break;
                            }
                        }
                        [self endProgress];
                        [self resetStatement: stmt];
                        if ( [self isTokenOrCloseCancelled: token] )
                        {
                            error = [self cancelledError];
                            page = nil;
                        }
                        else if ( error == nil )
                            page = [DIXNodePage pageWithRows: rows offset: offset hasMore: hasMore];
                    }
                }
            }
        }
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            error = [self cancelledError];
            page = nil;
        }
        if ( page == nil )
            page = [DIXNodePage pageWithRows: nil offset: offset hasMore: NO];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
            {
                if ( [self isClosedError: error] )
                    completion([DIXNodePage pageWithRows: nil offset: offset hasMore: NO], error);
                else if ( [self isTokenOrCloseCancelled: token] )
                    completion([DIXNodePage pageWithRows: nil offset: offset hasMore: NO], [self cancelledError]);
                else
                    completion(page, error);
            }
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

#pragma mark -----------------tree-map snapshot-----------------------

- (NSArray *) fetchTreeMapChildSnapshotsOfNode: (DIXNodeSnapshot *) node
                                      options: (DIXTreeMapOptions) options
                                     zoomedID: (DIXNodeID) zoomedID
                                        token: (DIXQueryToken *) token
                                        error: (NSError **) error
{
    if ( [self isTokenOrCloseCancelled: token] )
    {
        if ( error != NULL )
            *error = [self cancelledError];
        return nil;
    }
    NSString *sizeColumn = options.viewOptions.usePhysicalSize ? @"n.physical_size" : @"n.logical_size";
    NSString *sql = [NSString stringWithFormat:
        @"%@WHERE n.parent_id = ?1 ORDER BY %@ DESC, n.name COLLATE DIXFilesystemName ASC, n.path ASC LIMIT ?2;",
        DIXStoreSelectNodeSQL, sizeColumn];
    sqlite3_stmt *stmt = [self statementForSQL: sql error: error];
    if ( stmt == NULL )
        return nil;
    NSMutableArray *rows = [NSMutableArray array];
    if ( sqlite3_bind_int64(stmt, 1, node.nodeID) != SQLITE_OK ||
         sqlite3_bind_int64(stmt, 2, (int64_t)DIXTreeMapChildLimit) != SQLITE_OK )
    {
        if ( error != NULL )
            *error = [self sqlErrorWithContext: @"Binding tree-map children query"];
        [self resetStatement: stmt];
        return nil;
    }
    BOOL cancelled = NO;
    NSError *localError = nil;
    [self beginProgressForToken: token];
    while ( true )
    {
        if ( [self isTokenOrCloseCancelled: token] )
        {
            cancelled = YES;
            break;
        }
        int rc = sqlite3_step(stmt);
        if ( rc == SQLITE_ROW )
        {
            if ( [rows count] >= DIXTreeMapChildLimit )
                break;
            DIXNodeSnapshot *snapshot = DIXStoreSnapshotFromRow(stmt, options.viewOptions, zoomedID, _rootPath);
            if ( snapshot != nil )
                [rows addObject: snapshot];
        }
        else if ( rc == SQLITE_DONE )
            break;
        else
        {
            if ( [self isTokenOrCloseCancelled: token] )
                cancelled = YES;
            else
                localError = [self sqlErrorWithContext: @"Fetching tree-map children"];
            break;
        }
    }
    [self endProgress];
    [self resetStatement: stmt];
    if ( [self isTokenOrCloseCancelled: token] )
        cancelled = YES;
    if ( cancelled )
    {
        if ( error != NULL )
            *error = [self cancelledError];
        return nil;
    }
    if ( localError != nil )
    {
        if ( error != NULL )
            *error = localError;
        return nil;
    }
    return [NSArray arrayWithArray: rows];
}

- (DIXTreeMapSnapshot *) buildTreeMapSnapshotSyncForRootID: (DIXNodeID) rootID
                                                 boundsSize: (NSSize) size
                                                    options: (DIXTreeMapOptions) options
                                                      token: (DIXQueryToken *) token
                                                      error: (NSError **) error
{
    DIXNodeSnapshot *rootSnapshot = [self snapshotForNodeID: rootID
                                                    options: options.viewOptions
                                                   zoomedID: rootID
                                                      token: token
                                                      error: error];
    if ( rootSnapshot == nil )
        return nil;

    BOOL invalidBounds = !isfinite((double)size.width) || !isfinite((double)size.height) ||
                         size.width <= 0.0 || size.height <= 0.0;
    BOOL showFree = !invalidBounds && options.showFreeSpace;
    BOOL showOther = !invalidBounds && options.showOtherSpace;
    unsigned long long freeSize = 0;
    unsigned long long otherSize = 0;
    if ( showFree || showOther )
    {
        // Legacy behavior computes other space against the document root's
        // total size, even when the treemap is zoomed into a subfolder.
        unsigned long long documentRootSize = rootSnapshot.sizeValue;
        if ( showOther && rootID != DIXRootNodeID )
        {
            NSError *rootError = nil;
            DIXNodeSnapshot *documentRootSnapshot = [self snapshotForNodeID: DIXRootNodeID
                                                                    options: options.viewOptions
                                                                   zoomedID: DIXRootNodeID
                                                                      token: token
                                                                      error: &rootError];
            if ( documentRootSnapshot == nil )
            {
                if ( error != NULL )
                    *error = rootError != nil ? rootError : [self cancelledError];
                return nil;
            }
            documentRootSize = documentRootSnapshot.sizeValue;
        }
        NSString *rootPath = _rootPath != nil ? _rootPath : rootSnapshot.path;
        NSURL *rootURL = [NSURL fileURLWithPath: rootPath != nil ? rootPath : @""];
        NSNumber *totalCapacity = nil;
        NSNumber *availableCapacity = nil;
        if ( [rootURL getResourceValue: &totalCapacity forKey: NSURLVolumeTotalCapacityKey error: NULL] &&
             [totalCapacity isKindOfClass: [NSNumber class]] &&
             [rootURL getResourceValue: &availableCapacity forKey: NSURLVolumeAvailableCapacityKey error: NULL] &&
             [availableCapacity isKindOfClass: [NSNumber class]] )
        {
            unsigned long long totalValue = [totalCapacity unsignedLongLongValue];
            unsigned long long availableValue = [availableCapacity unsignedLongLongValue];
            unsigned long long availableAboveRoot = (totalValue > documentRootSize && (totalValue - documentRootSize) > availableValue)
                ? totalValue - documentRootSize - availableValue : 0;
            freeSize = showFree ? availableValue : 0;
            otherSize = showOther ? availableAboveRoot : 0;
        }
    }

    unsigned long long rootWeight = rootSnapshot.sizeValue + (showFree ? freeSize : 0) + (showOther ? otherSize : 0);
    DIXTreeMapBuildItem *rootItem = DIXTreeMapBuildItemCreate(rootSnapshot, rootWeight);
    NSMutableArray *allItems = [NSMutableArray arrayWithObject: rootItem];
    NSUInteger nodeCount = 1;

    if ( !invalidBounds )
    {
        typedef struct
        {
            DIXTreeMapBuildItem *item;
            double area;
        } DIXTreeMapWork;
        DIXTreeMapWork *stack = NULL;
        NSUInteger stackCount = 0;
        NSUInteger stackCapacity = 0;
        double rootArea = (double)size.width * (double)size.height;
        stackCapacity = 64;
        stack = malloc(sizeof(DIXTreeMapWork) * stackCapacity);
        if ( stack == NULL )
        {
            if ( error != NULL )
                *error = [self errorWithCode: DIXScanStoreErrorSQL message: @"Out of memory building tree map"];
            return nil;
        }
        stack[stackCount].item = rootItem;
        stack[stackCount].area = rootArea;
        stackCount++;

        BOOL aborted = NO;
        while ( stackCount > 0 )
        {
            if ( [self isTokenOrCloseCancelled: token] )
            {
                if ( error != NULL )
                    *error = [self cancelledError];
                aborted = YES;
                break;
            }
            if ( nodeCount >= DIXTreeMapMaxNodeCount )
                break;
            DIXTreeMapWork work = stack[--stackCount];
            DIXTreeMapBuildItem *item = work.item;
            DIXNodeSnapshot *nodeSnapshot = item->snapshot;
            if ( nodeSnapshot.type != DIXNodeTypeFile || !nodeSnapshot.isFolder )
                continue;
            BOOL isRoot = (item == rootItem);
            if ( !isRoot )
            {
                if ( nodeSnapshot.childCount == 0 || work.area < DIXTreeMapMinimumNodeArea )
                    continue;
            }
            else if ( nodeSnapshot.childCount == 0 && !(showFree || showOther) )
            {
                continue;
            }

            NSArray *childSnapshots = [NSArray array];
            if ( nodeSnapshot.childCount > 0 )
            {
                NSError *queryError = nil;
                childSnapshots = [self fetchTreeMapChildSnapshotsOfNode: nodeSnapshot
                                                                options: options
                                                               zoomedID: rootID
                                                                  token: token
                                                                  error: &queryError];
                if ( childSnapshots == nil )
                {
                    if ( error != NULL )
                        *error = queryError != nil ? queryError : [self cancelledError];
                    aborted = YES;
                    break;
                }
            }
            if ( [self isTokenOrCloseCancelled: token] )
            {
                if ( error != NULL )
                    *error = [self cancelledError];
                aborted = YES;
                break;
            }

            NSUInteger fetchedCount = [childSnapshots count];
            unsigned long long sumFetchedWeights = 0;
            for ( DIXNodeSnapshot *childSnapshot in childSnapshots )
                sumFetchedWeights += childSnapshot.sizeValue;

            NSMutableArray *addedRealItems = [NSMutableArray array];
            BOOL stoppedEarly = NO;
            for ( DIXNodeSnapshot *childSnapshot in childSnapshots )
            {
                if ( nodeCount >= DIXTreeMapMaxNodeCount )
                {
                    stoppedEarly = YES;
                    break;
                }
                DIXTreeMapBuildItem *childItem = DIXTreeMapBuildItemCreate(childSnapshot, childSnapshot.sizeValue);
                [item->childItems addObject: childItem];
                [allItems addObject: childItem];
                [addedRealItems addObject: childItem];
                nodeCount++;
            }

            if ( !stoppedEarly && nodeSnapshot.childCount > fetchedCount && nodeCount < DIXTreeMapMaxNodeCount )
            {
                NSUInteger omittedCount = nodeSnapshot.childCount - fetchedCount;
                unsigned long long omittedWeight = nodeSnapshot.sizeValue > sumFetchedWeights
                    ? nodeSnapshot.sizeValue - sumFetchedWeights : 0;
                NSString *aggregateName = [NSString stringWithFormat: NSLocalizedString(@"%lu smaller items", @""),
                                                                     (unsigned long)omittedCount];
                DIXNodeID aggregateID = -(DIXNodeID)(1000000 + nodeSnapshot.nodeID);
                DIXNodeSnapshot *aggregateSnapshot = [DIXNodeSnapshot aggregateWithNodeID: aggregateID
                                                                                  parentID: nodeSnapshot.nodeID
                                                                                      name: aggregateName
                                                                                      size: omittedWeight
                                                                                childCount: omittedCount];
                DIXTreeMapBuildItem *aggregateItem = DIXTreeMapBuildItemCreate(aggregateSnapshot, omittedWeight);
                [item->childItems addObject: aggregateItem];
                [allItems addObject: aggregateItem];
                nodeCount++;
            }

            if ( isRoot )
            {
                if ( showOther && nodeCount < DIXTreeMapMaxNodeCount )
                {
                    DIXNodeSnapshot *otherSnapshot = [DIXNodeSnapshot otherSpaceItemForParentID: rootID size: otherSize];
                    DIXTreeMapBuildItem *otherItem = DIXTreeMapBuildItemCreate(otherSnapshot, otherSize);
                    [item->childItems addObject: otherItem];
                    [allItems addObject: otherItem];
                    nodeCount++;
                }
                if ( showFree && nodeCount < DIXTreeMapMaxNodeCount )
                {
                    DIXNodeSnapshot *freeSnapshot = [DIXNodeSnapshot freeSpaceItemForParentID: rootID size: freeSize];
                    DIXTreeMapBuildItem *freeItem = DIXTreeMapBuildItemCreate(freeSnapshot, freeSize);
                    [item->childItems addObject: freeItem];
                    [allItems addObject: freeItem];
                    nodeCount++;
                }
            }

            double parentArea = work.area;
            unsigned long long parentWeight = item->weight;
            for ( NSInteger i = (NSInteger)[addedRealItems count] - 1; i >= 0; i-- )
            {
                DIXTreeMapBuildItem *childItem = [addedRealItems objectAtIndex: (NSUInteger)i];
                if ( childItem->snapshot.type != DIXNodeTypeFile || !childItem->snapshot.isFolder ||
                     childItem->snapshot.childCount == 0 )
                    continue;
                double childArea = parentWeight > 0
                    ? parentArea * ((double)childItem->weight / (double)parentWeight) : 0.0;
                if ( childArea < DIXTreeMapMinimumNodeArea )
                    continue;
                if ( stackCount == stackCapacity )
                {
                    NSUInteger newCapacity = stackCapacity * 2;
                    DIXTreeMapWork *grown = realloc(stack, sizeof(DIXTreeMapWork) * newCapacity);
                    if ( grown == NULL )
                    {
                        if ( error != NULL )
                            *error = [self errorWithCode: DIXScanStoreErrorSQL message: @"Out of memory building tree map"];
                        aborted = YES;
                        break;
                    }
                    stack = grown;
                    stackCapacity = newCapacity;
                }
                stack[stackCount].item = childItem;
                stack[stackCount].area = childArea;
                stackCount++;
            }
            if ( aborted )
                break;
        }
        free(stack);
        if ( aborted )
            return nil;
    }

    if ( [self isTokenOrCloseCancelled: token] )
    {
        if ( error != NULL )
            *error = [self cancelledError];
        return nil;
    }

    NSMutableDictionary *nodeByItem = [NSMutableDictionary dictionary];
    NSMutableDictionary *nodesByID = [NSMutableDictionary dictionary];
    for ( NSInteger i = (NSInteger)[allItems count] - 1; i >= 0; i-- )
    {
        DIXTreeMapBuildItem *item = [allItems objectAtIndex: (NSUInteger)i];
        NSMutableArray *children = [NSMutableArray arrayWithCapacity: [item->childItems count]];
        for ( DIXTreeMapBuildItem *childItem in item->childItems )
        {
            DIXTreeMapNode *childNode = [nodeByItem objectForKey: [NSValue valueWithPointer: childItem]];
            if ( childNode != nil )
                [children addObject: childNode];
        }
        DIXTreeMapNode *node = [[DIXTreeMapNode alloc] initWithSnapshot: item->snapshot
                                                                 weight: item->weight
                                                               children: children
                                                                 rootID: rootID];
        [nodeByItem setObject: node forKey: [NSValue valueWithPointer: item]];
        DIXNodeType type = item->snapshot.type;
        if ( type != DIXNodeTypeAggregate && type != DIXNodeTypePlaceholder )
            [nodesByID setObject: node forKey: [NSNumber numberWithLongLong: item->snapshot.nodeID]];
        [node release];
    }
    for ( DIXTreeMapBuildItem *item in allItems )
    {
        DIXTreeMapNode *parentNode = [nodeByItem objectForKey: [NSValue valueWithPointer: item]];
        for ( DIXTreeMapBuildItem *childItem in item->childItems )
        {
            DIXTreeMapNode *childNode = [nodeByItem objectForKey: [NSValue valueWithPointer: childItem]];
            [childNode dix_setParent: parentNode];
        }
    }
    DIXTreeMapNode *rootNode = [nodeByItem objectForKey: [NSValue valueWithPointer: rootItem]];
    return [[[DIXTreeMapSnapshot alloc] initWithRootNode: rootNode
                                                  rootID: rootID
                                              boundsSize: size
                                              nodesByID: nodesByID] autorelease];
}

- (void) buildTreeMapSnapshotForRootID: (DIXNodeID) rootID
                            boundsSize: (NSSize) size
                               options: (DIXTreeMapOptions) options
                                 token: (DIXQueryToken *) token
                            completion: (void (^)(DIXTreeMapSnapshot *snapshot, NSError *error)) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        DIXTreeMapSnapshot *snapshot = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else if ( ![self openDatabaseIfNeeded: &error] )
        {
        }
        else
        {
            snapshot = [self buildTreeMapSnapshotSyncForRootID: rootID
                                                    boundsSize: size
                                                       options: options
                                                         token: token
                                                         error: &error];
        }
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            snapshot = nil;
            error = [self cancelledError];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
            {
                if ( [self isClosedError: error] )
                    completion(nil, error);
                else if ( [self isTokenOrCloseCancelled: token] )
                    completion(nil, [self cancelledError]);
                else
                    completion(snapshot, error);
            }
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

#pragma mark -----------------close-----------------------

- (void) closeWithCompletion: (void (^)(void)) completion
{
    [self closeAndDelete: NO completion: completion];
}

- (void) closeAndDeleteDatabaseWithCompletion: (void (^)(void)) completion
{
    [self closeAndDelete: YES completion: completion];
}

- (void) closeAndDelete: (BOOL) deleteDatabase completion: (void (^)(void)) completion
{
    [self requestCloseForPendingOperations];
    NSURL *databaseURL = [_databaseURL retain];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        if ( !_closed )
        {
            if ( _db != NULL )
                sqlite3_progress_handler(_db, 0, NULL, NULL);
            [self finalizeCachedStatements];
            if ( _db != NULL )
            {
                sqlite3_close_v2(_db);
                _db = NULL;
            }
            _closed = YES;
        }
        if ( deleteDatabase && databaseURL != nil )
            DIXRemoveScanDatabaseFilesInTempRoot(databaseURL);
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
                completion();
        });
        [databaseURL release];
        [pool drain];
    });
}

@end
