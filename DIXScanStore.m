//
//  DIXScanStore.m
//  Disk Inventory X
//

#import "DIXScanStore.h"
#import "DIXNodeSnapshot.h"
#import "DIXTreeMapSnapshot.h"
#import "DIXModelChange.h"
#import "DIXSQLiteScanner.h"
#import "FileKindStatistic.h"
#import <sqlite3.h>
#import <dispatch/dispatch.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>
#import <sys/stat.h>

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

NSString *DIXScanDataRootPath(void)
{
    const char *override = getenv( "DIX_SCAN_DATA_DIR" );
    if ( override != NULL && override[0] != '\0' )
        return [[NSString stringWithUTF8String: override] stringByStandardizingPath];
    NSArray *paths = NSSearchPathForDirectoriesInDomains( NSApplicationSupportDirectory, NSUserDomainMask, YES );
    NSString *support = [paths firstObject];
    if ( [support length] == 0 )
        support = [NSHomeDirectory() stringByAppendingPathComponent: @"Library/Application Support"];
    return [[support stringByAppendingPathComponent: @"com.derlien.DiskInventoryX"] stringByStandardizingPath];
}

NSString *DIXScanStoreRootPath(void)
{
    return [DIXScanDataRootPath() stringByAppendingPathComponent: @"scans"];
}

NSString *DIXLegacyTempScanRootPath(void)
{
    const char *override = getenv( "DIX_LEGACY_TEMP_SCAN_ROOT" );
    if ( override != NULL && override[0] != '\0' )
        return [[NSString stringWithUTF8String: override] stringByStandardizingPath];
    NSString *tmp = NSTemporaryDirectory();
    if ( [tmp length] == 0 )
        tmp = @"/tmp";
    return [[tmp stringByAppendingPathComponent: @"com.derlien.DiskInventoryX"] stringByStandardizingPath];
}

NSString *DIXTempScanRootPath(void)
{
    return DIXLegacyTempScanRootPath();
}

NSURL *DIXLatestScanDatabaseURL(void)
{
    return [NSURL fileURLWithPath: [DIXScanDataRootPath() stringByAppendingPathComponent: @"latest.sqlite"]];
}

static NSString *DIXNewScanDirectoryName(void)
{
    static NSDateFormatter *formatter = nil;
    if ( formatter == nil )
    {
        formatter = [[NSDateFormatter alloc] init];
        [formatter setLocale: [[[NSLocale alloc] initWithLocaleIdentifier: @"en_US_POSIX"] autorelease]];
        [formatter setTimeZone: [NSTimeZone localTimeZone]];
        [formatter setDateFormat: @"yyyyMMdd-HHmmss"];
    }
    NSString *stamp = [formatter stringFromDate: [NSDate date]];
    NSString *uuid = [[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString: @"-" withString: @""];
    NSString *hex = [[uuid substringToIndex: 8] lowercaseString];
    return [NSString stringWithFormat: @"%@-%@", stamp, hex];
}

NSURL *DIXCreateScanDirectoryURL(NSError **error)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = DIXScanDataRootPath();
    NSString *scans = DIXScanStoreRootPath();
    if ( ![fm fileExistsAtPath: root] &&
         ![fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: error] )
        return nil;
    if ( ![fm fileExistsAtPath: scans] &&
         ![fm createDirectoryAtPath: scans withIntermediateDirectories: YES attributes: nil error: error] )
        return nil;
    NSString *directoryPath = [scans stringByAppendingPathComponent: DIXNewScanDirectoryName()];
    if ( [fm fileExistsAtPath: directoryPath] )
        directoryPath = [scans stringByAppendingPathComponent: DIXNewScanDirectoryName()];
    if ( ![fm createDirectoryAtPath: directoryPath withIntermediateDirectories: YES attributes: nil error: error] )
        return nil;
    return [NSURL fileURLWithPath: directoryPath isDirectory: YES];
}

void DIXUpdateLatestScanDatabaseLink(NSURL *databaseURL)
{
    if ( databaseURL == nil || ![databaseURL isFileURL] )
        return;
    NSString *scans = DIXScanStoreRootPath();
    NSString *dbPath = [[databaseURL path] stringByStandardizingPath];
    NSString *prefix = [scans stringByAppendingString: @"/"];
    if ( ![dbPath hasPrefix: prefix] )
        return;
    NSString *relative = [dbPath substringFromIndex: [prefix length]];
    NSArray *parts = [relative pathComponents];
    if ( [parts count] != 2 )
        return;
    NSString *target = [@"scans" stringByAppendingPathComponent: relative];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = DIXScanDataRootPath();
    if ( ![fm fileExistsAtPath: root] &&
         ![fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: NULL] )
        return;
    NSString *tempPath = [root stringByAppendingPathComponent:
                          [NSString stringWithFormat: @".latest.%@", [[NSUUID UUID] UUIDString]]];
    if ( symlink( [target fileSystemRepresentation], [tempPath fileSystemRepresentation] ) != 0 )
        return;
    NSString *linkPath = [DIXLatestScanDatabaseURL() path];
    if ( rename( [tempPath fileSystemRepresentation], [linkPath fileSystemRepresentation] ) != 0 )
        unlink( [tempPath fileSystemRepresentation] );
}

NSURL *DIXStagingDatabaseURLForScanDatabaseURL(NSURL *liveDatabaseURL)
{
    if ( liveDatabaseURL == nil || ![liveDatabaseURL isFileURL] )
        return nil;
    return [[liveDatabaseURL URLByDeletingLastPathComponent] URLByAppendingPathComponent: @"staging.sqlite"];
}

void DIXResetScratchDatabaseAtURL(NSURL *stagingURL)
{
    if ( stagingURL == nil || ![stagingURL isFileURL] )
        return;
    NSString *path = [[stagingURL path] stringByStandardizingPath];
    NSString *parent = [path stringByDeletingLastPathComponent];
    NSString *scans = DIXScanStoreRootPath();
    if ( ![[parent stringByDeletingLastPathComponent] isEqualToString: scans] )
        return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *candidates = @[ path, [path stringByAppendingString: @"-wal"],
                             [path stringByAppendingString: @"-shm"],
                             [path stringByAppendingString: @"-journal"] ];
    for ( NSString *candidate in candidates )
    {
        NSDictionary *attributes = [fm attributesOfItemAtPath: candidate error: NULL];
        if ( attributes != nil && ![[attributes fileType] isEqualToString: NSFileTypeDirectory] )
            [fm removeItemAtPath: candidate error: NULL];
    }
}

static void DIXAccumulateScanBytes(NSString *path, unsigned long long *bytesOut)
{
    struct stat st;
    if ( lstat( [path fileSystemRepresentation], &st ) != 0 )
        return;
    if ( S_ISREG( st.st_mode ) )
    {
        unsigned long long bytes = (unsigned long long)st.st_blocks * 512ULL;
        if ( bytes == 0 )
            bytes = (unsigned long long)st.st_size;
        *bytesOut += bytes;
        return;
    }
    if ( !S_ISDIR( st.st_mode ) )
        return;
    NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath: path error: NULL];
    for ( NSString *name in entries )
        DIXAccumulateScanBytes( [path stringByAppendingPathComponent: name], bytesOut );
}

DIXScanDataSummary DIXSummarizeScanData(void)
{
    DIXScanDataSummary summary = { 0, 0 };
    NSString *scans = DIXScanStoreRootPath();
    NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath: scans error: NULL];
    for ( NSString *name in entries )
    {
        NSString *path = [scans stringByAppendingPathComponent: name];
        struct stat st;
        if ( lstat( [path fileSystemRepresentation], &st ) == 0 && S_ISDIR( st.st_mode ) )
            summary.scanCount++;
    }
    DIXAccumulateScanBytes( scans, &summary.totalBytes );
    NSString *legacy = DIXLegacyTempScanRootPath();
    NSArray *legacyEntries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath: legacy error: NULL];
    for ( NSString *name in legacyEntries )
    {
        NSUUID *uuid = [[[NSUUID alloc] initWithUUIDString: name] autorelease];
        if ( uuid == nil )
            continue;
        DIXAccumulateScanBytes( [legacy stringByAppendingPathComponent: name], &summary.totalBytes );
    }
    return summary;
}

void DIXCleanScanDatabases(void)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *scans = DIXScanStoreRootPath();
    NSArray *entries = [fm contentsOfDirectoryAtPath: scans error: NULL];
    for ( NSString *name in entries )
        [fm removeItemAtPath: [scans stringByAppendingPathComponent: name] error: NULL];

    NSString *latest = [DIXLatestScanDatabaseURL() path];
    struct stat st;
    if ( lstat( [latest fileSystemRepresentation], &st ) == 0 )
        [fm removeItemAtPath: latest error: NULL];

    NSString *legacy = DIXLegacyTempScanRootPath();
    NSArray *legacyEntries = [fm contentsOfDirectoryAtPath: legacy error: NULL];
    for ( NSString *name in legacyEntries )
    {
        NSUUID *uuid = [[[NSUUID alloc] initWithUUIDString: name] autorelease];
        if ( uuid == nil )
            continue;
        [fm removeItemAtPath: [legacy stringByAppendingPathComponent: name] error: NULL];
    }
    if ( lstat( [legacy fileSystemRepresentation], &st ) == 0 && S_ISDIR( st.st_mode ) )
    {
        NSArray *remaining = [fm contentsOfDirectoryAtPath: legacy error: NULL];
        if ( [remaining count] == 0 )
            rmdir( [legacy fileSystemRepresentation] );
    }
}

BOOL DIXIsRunningUnderXCTest(void)
{
    return getenv( "XCTestConfigurationFilePath" ) != NULL || NSClassFromString( @"XCTestCase" ) != nil;
}

BOOL DIXHandleStartupCleanupPrompt(BOOL (^confirm)(DIXScanDataSummary summary, NSString *root), void (^clean)(void))
{
    DIXScanDataSummary summary = DIXSummarizeScanData();
    if ( summary.scanCount == 0 && summary.totalBytes == 0 )
        return NO;
    if ( confirm == nil )
        return NO;
    if ( !confirm( summary, DIXScanDataRootPath() ) )
        return YES;
    if ( clean != nil )
        clean();
    return YES;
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

#pragma mark -----------------mutation SQL helpers-----------------------

static NSError *DIXStoreMutationError(sqlite3 *db, NSString *context)
{
    NSString *message = context ?: @"Database mutation failed";
    if ( db != NULL )
    {
        const char *text = sqlite3_errmsg(db);
        if ( text != NULL )
        {
            NSString *sqlMessage = [NSString stringWithUTF8String: text];
            if ( [sqlMessage length] > 0 )
                message = [NSString stringWithFormat: @"%@: %@", context ?: @"Database mutation failed", sqlMessage];
        }
    }
    return DIXStoreMakeError(DIXScanStoreErrorSQL, message);
}

static BOOL DIXStoreExecSQL(sqlite3 *db, NSString *sql, NSError **error)
{
    char *message = NULL;
    int rc = sqlite3_exec(db, [sql UTF8String], NULL, NULL, &message);
    if ( rc != SQLITE_OK )
    {
        if ( error != NULL )
        {
            NSString *msg = message != NULL ? [NSString stringWithUTF8String: message] : @"SQL execution failed";
            *error = DIXStoreMakeError(DIXScanStoreErrorSQL, msg ?: @"SQL execution failed");
        }
        if ( message != NULL )
            sqlite3_free(message);
        return NO;
    }
    if ( message != NULL )
        sqlite3_free(message);
    return YES;
}

static BOOL DIXStorePrepareSQL(sqlite3 *db, NSString *sql, sqlite3_stmt **outStmt, NSError **error)
{
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, [sql UTF8String], -1, &stmt, NULL);
    if ( rc != SQLITE_OK )
    {
        if ( stmt != NULL )
            sqlite3_finalize(stmt);
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Preparing mutation statement");
        return NO;
    }
    *outStmt = stmt;
    return YES;
}

static BOOL DIXStoreBindVal(sqlite3_stmt *stmt, int index, id value)
{
    if ( value == nil || value == [NSNull null] )
        return sqlite3_bind_null(stmt, index) == SQLITE_OK;
    if ( [value isKindOfClass: [NSString class]] )
        return DIXStoreBindString(stmt, index, (NSString *)value);
    if ( [value isKindOfClass: [NSNumber class]] )
        return sqlite3_bind_int64(stmt, index, [(NSNumber *)value longLongValue]) == SQLITE_OK;
    return DIXStoreBindString(stmt, index, [value description]);
}

static BOOL DIXStoreStepDone(sqlite3_stmt *stmt, sqlite3 *db, NSString *context, NSError **error)
{
    int rc = sqlite3_step(stmt);
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    if ( rc != SQLITE_DONE )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, context);
        return NO;
    }
    return YES;
}

// Computes per-kind contributions matching the scanner's whole-root kind_stats
// semantics for the subtree rooted at path (inclusive of path itself).
static NSDictionary *DIXStoreKindContributionsForSubtree(sqlite3 *db, NSString *path, NSError **error)
{
    NSString *lower = [path isEqualToString: @"/"] ? @"/" : [path stringByAppendingString: @"/"];
    NSString *upper = [path isEqualToString: @"/"] ? @"0" : [path stringByAppendingString: @"0"];
    NSString *sql =
        @"SELECT n.kind_id, "
         "SUM(CASE WHEN (n.flags & 1)=0 THEN 1 ELSE 0 END), "
         "SUM(CASE WHEN (n.flags & 1)=0 THEN n.logical_size ELSE 0 END), "
         "SUM(CASE WHEN (n.flags & 1)=0 THEN n.physical_size ELSE 0 END), "
         "SUM(CASE WHEN ((n.flags & 1)=0 OR (n.flags & 2)!=0) AND NOT (n.inside_package=1 AND n.package_ancestor_id IS NOT NULL AND n.package_ancestor_id != 1) THEN 1 ELSE 0 END), "
         "SUM(CASE WHEN ((n.flags & 1)=0 OR (n.flags & 2)!=0) AND NOT (n.inside_package=1 AND n.package_ancestor_id IS NOT NULL AND n.package_ancestor_id != 1) THEN n.logical_size ELSE 0 END), "
         "SUM(CASE WHEN ((n.flags & 1)=0 OR (n.flags & 2)!=0) AND NOT (n.inside_package=1 AND n.package_ancestor_id IS NOT NULL AND n.package_ancestor_id != 1) THEN n.physical_size ELSE 0 END) "
         "FROM nodes n WHERE (n.path = ?1 OR (n.path >= ?2 AND n.path < ?3)) GROUP BY n.kind_id;";
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db, sql, &stmt, error) )
        return nil;
    if ( !DIXStoreBindString(stmt, 1, path) ||
         !DIXStoreBindString(stmt, 2, lower) ||
         !DIXStoreBindString(stmt, 3, upper) )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Binding kind contributions");
        sqlite3_finalize(stmt);
        return nil;
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    while ( true )
    {
        int rc = sqlite3_step(stmt);
        if ( rc == SQLITE_ROW )
        {
            int64_t kindID = sqlite3_column_int64(stmt, 0);
            unsigned long long countAll = (unsigned long long)sqlite3_column_int64(stmt, 1);
            unsigned long long logicalAll = (unsigned long long)sqlite3_column_int64(stmt, 2);
            unsigned long long physicalAll = (unsigned long long)sqlite3_column_int64(stmt, 3);
            unsigned long long countNoPkg = (unsigned long long)sqlite3_column_int64(stmt, 4);
            unsigned long long logicalNoPkg = (unsigned long long)sqlite3_column_int64(stmt, 5);
            unsigned long long physicalNoPkg = (unsigned long long)sqlite3_column_int64(stmt, 6);
            if ( countAll == 0 && countNoPkg == 0 )
                continue;
            NSArray *values = [NSArray arrayWithObjects:
                [NSNumber numberWithUnsignedLongLong: countAll],
                [NSNumber numberWithUnsignedLongLong: logicalAll],
                [NSNumber numberWithUnsignedLongLong: physicalAll],
                [NSNumber numberWithUnsignedLongLong: countNoPkg],
                [NSNumber numberWithUnsignedLongLong: logicalNoPkg],
                [NSNumber numberWithUnsignedLongLong: physicalNoPkg], nil];
            [result setObject: values forKey: [NSNumber numberWithLongLong: kindID]];
        }
        else if ( rc == SQLITE_DONE )
            break;
        else
        {
            if ( error != NULL )
                *error = DIXStoreMutationError(db, @"Reading kind contributions");
            sqlite3_finalize(stmt);
            return nil;
        }
    }
    sqlite3_finalize(stmt);
    return result;
}

static BOOL DIXStoreAdjustKindStats(sqlite3 *db, NSDictionary *contributions, BOOL add, NSError **error)
{
    if ( [contributions count] == 0 )
        return YES;
    sqlite3_stmt *insertStmt = NULL;
    sqlite3_stmt *updateStmt = NULL;
    NSString *updateSQL = add
        ? @"UPDATE kind_stats SET count_all=count_all+?2, logical_all=logical_all+?3, physical_all=physical_all+?4, "
           "count_no_pkg=count_no_pkg+?5, logical_no_pkg=logical_no_pkg+?6, physical_no_pkg=physical_no_pkg+?7 WHERE kind_id=?1;"
        : @"UPDATE kind_stats SET count_all=MAX(0,count_all-?2), logical_all=MAX(0,logical_all-?3), physical_all=MAX(0,physical_all-?4), "
           "count_no_pkg=MAX(0,count_no_pkg-?5), logical_no_pkg=MAX(0,logical_no_pkg-?6), physical_no_pkg=MAX(0,physical_no_pkg-?7) WHERE kind_id=?1;";
    if ( add && !DIXStorePrepareSQL(db, @"INSERT OR IGNORE INTO kind_stats (kind_id) VALUES (?1);", &insertStmt, error) )
        return NO;
    if ( !DIXStorePrepareSQL(db, updateSQL, &updateStmt, error) )
    {
        if ( insertStmt != NULL )
            sqlite3_finalize(insertStmt);
        return NO;
    }
    BOOL ok = YES;
    for ( NSNumber *kindKey in contributions )
    {
        NSArray *values = [contributions objectForKey: kindKey];
        if ( add )
        {
            sqlite3_reset(insertStmt);
            sqlite3_clear_bindings(insertStmt);
            sqlite3_bind_int64(insertStmt, 1, [kindKey longLongValue]);
            if ( !DIXStoreStepDone(insertStmt, db, @"Inserting kind stats placeholder", error) )
            {
                ok = NO;
                break;
            }
        }
        sqlite3_reset(updateStmt);
        sqlite3_clear_bindings(updateStmt);
        BOOL bound = sqlite3_bind_int64(updateStmt, 1, [kindKey longLongValue]) == SQLITE_OK;
        for ( NSUInteger i = 0; i < 6 && bound; i++ )
            bound = sqlite3_bind_int64(updateStmt, (int)i + 2, [[values objectAtIndex: i] longLongValue]) == SQLITE_OK;
        if ( !bound || !DIXStoreStepDone(updateStmt, db, @"Updating kind stats", error) )
        {
            if ( bound && error != NULL && *error == nil )
                *error = DIXStoreMutationError(db, @"Updating kind stats");
            ok = NO;
            break;
        }
    }
    if ( insertStmt != NULL )
        sqlite3_finalize(insertStmt);
    if ( updateStmt != NULL )
        sqlite3_finalize(updateStmt);
    if ( !ok )
        return NO;
    if ( !add && !DIXStoreExecSQL(db, @"DELETE FROM kind_stats WHERE count_all <= 0 AND count_no_pkg <= 0;", error) )
        return NO;
    return YES;
}

static BOOL DIXStoreRebuildKindStats(sqlite3 *db, NSError **error)
{
    NSString *sql =
        @"DELETE FROM kind_stats;"
         "INSERT INTO kind_stats (kind_id, count_all, logical_all, physical_all, count_no_pkg, logical_no_pkg, physical_no_pkg) "
         "SELECT n.kind_id, "
         "SUM(CASE WHEN (n.flags & 1)=0 THEN 1 ELSE 0 END), "
         "SUM(CASE WHEN (n.flags & 1)=0 THEN n.logical_size ELSE 0 END), "
         "SUM(CASE WHEN (n.flags & 1)=0 THEN n.physical_size ELSE 0 END), "
         "SUM(CASE WHEN ((n.flags & 1)=0 OR (n.flags & 2)!=0) AND NOT (n.inside_package=1 AND n.package_ancestor_id IS NOT NULL AND n.package_ancestor_id != 1) THEN 1 ELSE 0 END), "
         "SUM(CASE WHEN ((n.flags & 1)=0 OR (n.flags & 2)!=0) AND NOT (n.inside_package=1 AND n.package_ancestor_id IS NOT NULL AND n.package_ancestor_id != 1) THEN n.logical_size ELSE 0 END), "
         "SUM(CASE WHEN ((n.flags & 1)=0 OR (n.flags & 2)!=0) AND NOT (n.inside_package=1 AND n.package_ancestor_id IS NOT NULL AND n.package_ancestor_id != 1) THEN n.physical_size ELSE 0 END) "
         "FROM nodes n WHERE n.id != 1 GROUP BY n.kind_id;"
         "DELETE FROM kind_stats WHERE count_all <= 0 AND count_no_pkg <= 0;";
    return DIXStoreExecSQL(db, sql, error);
}

static BOOL DIXStoreSetMetaValue(sqlite3 *db, NSString *key, NSString *value, NSError **error)
{
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db, @"INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2);", &stmt, error) )
        return NO;
    BOOL ok = DIXStoreBindString(stmt, 1, key) && DIXStoreBindString(stmt, 2, value ?: @"");
    if ( !ok )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Binding meta value");
        sqlite3_finalize(stmt);
        return NO;
    }
    ok = DIXStoreStepDone(stmt, db, @"Updating meta value", error);
    sqlite3_finalize(stmt);
    return ok;
}

static NSString *DIXStoreReadMetaValue(sqlite3 *db, NSString *key)
{
    sqlite3_stmt *stmt = NULL;
    if ( sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?1 LIMIT 1;", -1, &stmt, NULL) != SQLITE_OK )
        return nil;
    NSString *value = nil;
    if ( DIXStoreBindString(stmt, 1, key) && sqlite3_step(stmt) == SQLITE_ROW )
        value = [[DIXStoreStringFromColumn(stmt, 0) copy] autorelease];
    sqlite3_finalize(stmt);
    return value;
}

static NSString *DIXStoreReadStagingMeta(sqlite3 *db, NSString *key)
{
    sqlite3_stmt *stmt = NULL;
    if ( sqlite3_prepare_v2(db, "SELECT value FROM staging.meta WHERE key = ?1 LIMIT 1;", -1, &stmt, NULL) != SQLITE_OK )
        return nil;
    NSString *value = nil;
    if ( DIXStoreBindString(stmt, 1, key) && sqlite3_step(stmt) == SQLITE_ROW )
        value = [[DIXStoreStringFromColumn(stmt, 0) copy] autorelease];
    sqlite3_finalize(stmt);
    return value;
}

static BOOL DIXStoreAdjustChildCount(sqlite3 *db, DIXNodeID nodeID, long long delta, NSError **error)
{
    if ( nodeID <= 0 )
        return YES;
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db, @"UPDATE nodes SET child_count=MAX(0, child_count+?2) WHERE id=?1;", &stmt, error) )
        return NO;
    BOOL ok = sqlite3_bind_int64(stmt, 1, nodeID) == SQLITE_OK &&
              sqlite3_bind_int64(stmt, 2, delta) == SQLITE_OK &&
              DIXStoreStepDone(stmt, db, @"Updating child count", error);
    sqlite3_finalize(stmt);
    return ok;
}

static BOOL DIXStoreAdjustAncestorTotals(sqlite3 *db, DIXNodeID startNodeID,
                                          long long deltaLogical, long long deltaPhysical,
                                          NSError **error)
{
    if ( startNodeID <= 0 )
        return YES;
    sqlite3_stmt *updateStmt = NULL;
    sqlite3_stmt *parentStmt = NULL;
    if ( !DIXStorePrepareSQL(db,
            @"UPDATE nodes SET logical_size=MAX(0, logical_size+?2), physical_size=MAX(0, physical_size+?3) WHERE id=?1;",
            &updateStmt, error) )
        return NO;
    if ( !DIXStorePrepareSQL(db, @"SELECT parent_id FROM nodes WHERE id=?1 LIMIT 1;", &parentStmt, error) )
    {
        sqlite3_finalize(updateStmt);
        return NO;
    }
    BOOL ok = YES;
    DIXNodeID current = startNodeID;
    NSUInteger guard = 0;
    while ( current > 0 && guard++ < 1000000 )
    {
        sqlite3_reset(updateStmt);
        sqlite3_clear_bindings(updateStmt);
        sqlite3_bind_int64(updateStmt, 1, current);
        sqlite3_bind_int64(updateStmt, 2, deltaLogical);
        sqlite3_bind_int64(updateStmt, 3, deltaPhysical);
        if ( !DIXStoreStepDone(updateStmt, db, @"Updating ancestor totals", error) )
        {
            ok = NO;
            break;
        }
        sqlite3_reset(parentStmt);
        sqlite3_clear_bindings(parentStmt);
        sqlite3_bind_int64(parentStmt, 1, current);
        int rc = sqlite3_step(parentStmt);
        DIXNodeID parentID = 0;
        if ( rc == SQLITE_ROW )
        {
            if ( sqlite3_column_type(parentStmt, 0) != SQLITE_NULL )
                parentID = (DIXNodeID)sqlite3_column_int64(parentStmt, 0);
        }
        else if ( rc != SQLITE_DONE )
        {
            if ( error != NULL )
                *error = DIXStoreMutationError(db, @"Reading ancestor parent");
            ok = NO;
        }
        sqlite3_reset(parentStmt);
        sqlite3_clear_bindings(parentStmt);
        if ( !ok )
            break;
        current = parentID;
    }
    sqlite3_finalize(updateStmt);
    sqlite3_finalize(parentStmt);
    return ok;
}

static DIXNodeID DIXStoreNextNodeID(sqlite3 *db)
{
    NSString *nextValue = DIXStoreReadMetaValue(db, @"next_id");
    long long metaNext = nextValue != nil ? [nextValue longLongValue] : 1;
    sqlite3_stmt *stmt = NULL;
    long long maxID = 0;
    if ( sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(id), 0) FROM nodes;", -1, &stmt, NULL) == SQLITE_OK )
    {
        if ( sqlite3_step(stmt) == SQLITE_ROW )
            maxID = sqlite3_column_int64(stmt, 0);
        sqlite3_finalize(stmt);
    }
    long long candidate = metaNext > maxID + 1 ? metaNext : maxID + 1;
    if ( candidate < 2 )
        candidate = 2;
    return (DIXNodeID)candidate;
}

static void DIXStoreDeleteScanErrorsAndSkippedUnderPath(sqlite3 *db, NSString *path)
{
    NSString *lower = [path isEqualToString: @"/"] ? @"/" : [path stringByAppendingString: @"/"];
    NSString *upper = [path isEqualToString: @"/"] ? @"0" : [path stringByAppendingString: @"0"];
    const char *tables[] = { "scan_errors", "skipped_paths" };
    for ( NSUInteger t = 0; t < 2; t++ )
    {
        NSString *sql = [NSString stringWithFormat: @"DELETE FROM %s WHERE path = ?1 OR (path >= ?2 AND path < ?3);", tables[t]];
        sqlite3_stmt *stmt = NULL;
        if ( sqlite3_prepare_v2(db, [sql UTF8String], -1, &stmt, NULL) == SQLITE_OK )
        {
            DIXStoreBindString(stmt, 1, path);
            DIXStoreBindString(stmt, 2, lower);
            DIXStoreBindString(stmt, 3, upper);
            sqlite3_step(stmt);
            sqlite3_finalize(stmt);
        }
    }
}

static BOOL DIXStoreCopyScanErrorsAndSkippedFromStaging(sqlite3 *db, NSString *oldPath, BOOL isRoot, NSError **error)
{
    if ( isRoot )
    {
        if ( !DIXStoreExecSQL(db, @"DELETE FROM scan_errors; DELETE FROM skipped_paths;", error) )
            return NO;
    }
    const char *tables[] = { "scan_errors", "skipped_paths" };
    for ( NSUInteger t = 0; t < 2; t++ )
    {
        NSString *columns = t == 0 ? @"path, reason" : @"path";
        NSString *selectSQL = [NSString stringWithFormat: @"SELECT %s FROM staging.%s ORDER BY id;", [columns UTF8String], tables[t]];
        NSString *insertSQL = [NSString stringWithFormat: @"INSERT INTO %s (%s) VALUES (?1%@);",
                               tables[t], [columns UTF8String], t == 0 ? @", ?2" : @""];
        sqlite3_stmt *selectStmt = NULL;
        sqlite3_stmt *insertStmt = NULL;
        if ( !DIXStorePrepareSQL(db, selectSQL, &selectStmt, error) )
            return NO;
        if ( !DIXStorePrepareSQL(db, insertSQL, &insertStmt, error) )
        {
            sqlite3_finalize(selectStmt);
            return NO;
        }
        BOOL ok = YES;
        while ( true )
        {
            int rc = sqlite3_step(selectStmt);
            if ( rc == SQLITE_ROW )
            {
                NSString *path = DIXStoreStringFromColumn(selectStmt, 0);
                NSString *reason = t == 0 ? DIXStoreStringFromColumn(selectStmt, 1) : nil;
                sqlite3_reset(insertStmt);
                sqlite3_clear_bindings(insertStmt);
                BOOL bound = DIXStoreBindString(insertStmt, 1, path);
                if ( t == 0 )
                    bound = bound && DIXStoreBindString(insertStmt, 2, reason);
                if ( !bound || !DIXStoreStepDone(insertStmt, db, @"Copying scan issues from staging", error) )
                {
                    ok = NO;
                    break;
                }
            }
            else if ( rc == SQLITE_DONE )
                break;
            else
            {
                if ( error != NULL )
                    *error = DIXStoreMutationError(db, @"Reading staging scan issues");
                ok = NO;
                break;
            }
        }
        sqlite3_finalize(selectStmt);
        sqlite3_finalize(insertStmt);
        if ( !ok )
            return NO;
    }
    return YES;
}

typedef struct
{
    BOOL found;
    DIXNodeID nodeID;
    DIXNodeID parentID;
    NSString *name;
    NSString *path;
    DIXNodeID kindID;
    DIXNodeFlags flags;
    long long logicalSize;
    long long physicalSize;
    long long childCount;
    DIXNodeID packageAncestorID;
    BOOL insidePackage;
} DIXStoreMutableNodeRow;

static BOOL DIXStoreReadMutableNodeRow(sqlite3_stmt *stmt, DIXStoreMutableNodeRow *row)
{
    memset(row, 0, sizeof(*row));
    if ( sqlite3_step(stmt) != SQLITE_ROW )
        return YES;
    row->found = YES;
    row->nodeID = (DIXNodeID)sqlite3_column_int64(stmt, 0);
    if ( sqlite3_column_type(stmt, 1) != SQLITE_NULL )
        row->parentID = (DIXNodeID)sqlite3_column_int64(stmt, 1);
    row->name = [[DIXStoreStringFromColumn(stmt, 2) copy] autorelease];
    row->path = [[DIXStoreStringFromColumn(stmt, 3) copy] autorelease];
    row->kindID = (DIXNodeID)sqlite3_column_int64(stmt, 4);
    row->flags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(stmt, 5);
    row->logicalSize = (long long)sqlite3_column_int64(stmt, 6);
    row->physicalSize = (long long)sqlite3_column_int64(stmt, 7);
    row->childCount = (long long)sqlite3_column_int64(stmt, 8);
    if ( sqlite3_column_type(stmt, 9) != SQLITE_NULL )
        row->packageAncestorID = (DIXNodeID)sqlite3_column_int64(stmt, 9);
    row->insidePackage = sqlite3_column_int(stmt, 10) != 0;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    return YES;
}

static BOOL DIXStoreLoadMutableNodeRowByID(sqlite3 *db, DIXNodeID nodeID, DIXStoreMutableNodeRow *row, NSError **error)
{
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db,
            @"SELECT id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count, package_ancestor_id, inside_package "
             "FROM nodes WHERE id = ?1 LIMIT 1;",
            &stmt, error) )
        return NO;
    if ( !DIXStoreBindVal(stmt, 1, [NSNumber numberWithLongLong: nodeID]) )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Binding node ID lookup");
        sqlite3_finalize(stmt);
        return NO;
    }
    DIXStoreReadMutableNodeRow(stmt, row);
    sqlite3_finalize(stmt);
    return YES;
}

static BOOL DIXStoreLoadMutableNodeRowByPath(sqlite3 *db, NSString *path, DIXStoreMutableNodeRow *row, NSError **error)
{
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db,
            @"SELECT id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count, package_ancestor_id, inside_package "
             "FROM nodes WHERE path = ?1 LIMIT 1;",
            &stmt, error) )
        return NO;
    if ( !DIXStoreBindString(stmt, 1, path) )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Binding node path lookup");
        sqlite3_finalize(stmt);
        return NO;
    }
    DIXStoreReadMutableNodeRow(stmt, row);
    sqlite3_finalize(stmt);
    return YES;
}

// Snapshot lookup used inside a store transaction before COMMIT; intentionally
// ignores query token / close-request cancellation so the merge result can be
// resolved while still holding the ability to roll back.
static DIXNodeSnapshot *DIXStoreSnapshotByIDUnchecked(sqlite3 *db, DIXNodeID nodeID,
                                                      DIXViewOptions options, DIXNodeID zoomedID,
                                                      NSString *rootPath, NSError **error)
{
    NSString *sql = [DIXStoreSelectNodeSQL stringByAppendingString: @"WHERE n.id = ?1 LIMIT 1;"];
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db, sql, &stmt, error) )
        return nil;
    if ( sqlite3_bind_int64(stmt, 1, nodeID) != SQLITE_OK )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Binding merge snapshot node ID");
        sqlite3_finalize(stmt);
        return nil;
    }
    DIXNodeSnapshot *snapshot = nil;
    int rc = sqlite3_step(stmt);
    if ( rc == SQLITE_ROW )
        snapshot = DIXStoreSnapshotFromRow(stmt, options, zoomedID, rootPath);
    else if ( rc != SQLITE_DONE && error != NULL )
        *error = DIXStoreMutationError(db, @"Reading merge snapshot node");
    sqlite3_finalize(stmt);
    return snapshot;
}

static DIXNodeSnapshot *DIXStoreSnapshotByPathUnchecked(sqlite3 *db, NSString *path,
                                                        DIXViewOptions options, DIXNodeID zoomedID,
                                                        NSString *rootPath, NSError **error)
{
    NSString *sql = [DIXStoreSelectNodeSQL stringByAppendingString: @"WHERE n.path = ?1 LIMIT 1;"];
    sqlite3_stmt *stmt = NULL;
    if ( !DIXStorePrepareSQL(db, sql, &stmt, error) )
        return nil;
    if ( !DIXStoreBindString(stmt, 1, path) )
    {
        if ( error != NULL )
            *error = DIXStoreMutationError(db, @"Binding merge snapshot path");
        sqlite3_finalize(stmt);
        return nil;
    }
    DIXNodeSnapshot *snapshot = nil;
    int rc = sqlite3_step(stmt);
    if ( rc == SQLITE_ROW )
        snapshot = DIXStoreSnapshotFromRow(stmt, options, zoomedID, rootPath);
    else if ( rc != SQLITE_DONE && error != NULL )
        *error = DIXStoreMutationError(db, @"Reading merge snapshot by path");
    sqlite3_finalize(stmt);
    return snapshot;
}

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
- (BOOL)performStagingMergeAtURL:(NSURL *)stagingURL
                   replacingPath:(NSString *)oldPath
                        targetID:(DIXNodeID)targetID
                        parentID:(DIXNodeID)parentID
                          isRoot:(BOOL)isRoot
                         options:(DIXViewOptions)options
                      zoomedNodeID:(DIXNodeID)zoomedID
                           token:(DIXQueryToken *)token
                 remapZoomPaths:(NSArray *)remapZoomPaths
                    selectedPath:(NSString *)selectedPath
                 outTargetSnapshot:(DIXNodeSnapshot **)outTargetSnapshot
                 outParentSnapshot:(DIXNodeSnapshot **)outParentSnapshot
                   outRootSnapshot:(DIXNodeSnapshot **)outRootSnapshot
                    outZoomStack:(NSArray **)outZoomStack
                     outSelection:(DIXNodeSnapshot **)outSelection
                    outNewTargetID:(DIXNodeID *)outNewTargetID
                    outNewParentID:(DIXNodeID *)outNewParentID
                      outCommitted:(BOOL *)outCommitted
                           error:(NSError **)error;
- (BOOL)performTrashOperationsWithItems:(NSArray *)items
                         resultingURLs:(NSArray *)newFileURLs
                                options:(DIXViewOptions)options
                           zoomedNodeID:(DIXNodeID)zoomedID
                                  token:(DIXQueryToken *)token
                                changes:(NSMutableArray *)changes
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

- (NSURL *) databaseURL
{
    return _databaseURL;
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

- (void) fetchPathNodeIDForPath: (NSString *) path
                nearestAncestor: (BOOL) nearestAncestor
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
        else if ( ![self openDatabaseIfNeeded: &error] )
        {
        }
        else
        {
            NSString *candidate = [[path copy] autorelease];
            NSString *sql = [DIXStoreSelectNodeSQL stringByAppendingString: @"WHERE n.path = ?1 LIMIT 1;"];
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
                    snapshot = DIXStoreSnapshotFromRow(stmt, options, zoomedID, _rootPath);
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

#pragma mark -----------------staging merge / trash mutations-----------------------

- (BOOL) performStagingMergeAtURL: (NSURL *) stagingURL
                    replacingPath: (NSString *) oldPath
                         targetID: (DIXNodeID) targetID
                         parentID: (DIXNodeID) parentID
                           isRoot: (BOOL) isRoot
                          options: (DIXViewOptions) options
                      zoomedNodeID: (DIXNodeID) zoomedID
                            token: (DIXQueryToken *) token
                  remapZoomPaths: (NSArray *) remapZoomPaths
                     selectedPath: (NSString *) selectedPath
                  outTargetSnapshot: (DIXNodeSnapshot **) outTargetSnapshot
                  outParentSnapshot: (DIXNodeSnapshot **) outParentSnapshot
                  outRootSnapshot: (DIXNodeSnapshot **) outRootSnapshot
                     outZoomStack: (NSArray **) outZoomStack
                      outSelection: (DIXNodeSnapshot **) outSelection
                   outNewTargetID: (DIXNodeID *) outNewTargetID
                   outNewParentID: (DIXNodeID *) outNewParentID
                     outCommitted: (BOOL *) outCommitted
                            error: (NSError **) error
{
    if ( outCommitted != NULL )
        *outCommitted = NO;
    if ( outTargetSnapshot != NULL ) *outTargetSnapshot = nil;
    if ( outParentSnapshot != NULL ) *outParentSnapshot = nil;
    if ( outRootSnapshot != NULL ) *outRootSnapshot = nil;
    if ( outZoomStack != NULL ) *outZoomStack = nil;
    if ( outSelection != NULL ) *outSelection = nil;
    if ( _closed )
    {
        if ( error != NULL )
            *error = [self closedError];
        return NO;
    }
    if ( [self isTokenOrCloseCancelled: token] )
    {
        if ( error != NULL )
            *error = [self cancelledError];
        return NO;
    }
    if ( ![self openDatabaseIfNeeded: error] )
        return NO;
    if ( stagingURL == nil || ![[NSFileManager defaultManager] fileExistsAtPath: [stagingURL path]] )
    {
        if ( error != NULL )
            *error = DIXStoreMakeError(DIXScanStoreErrorDatabaseUnavailable, @"Staging scan database is unavailable");
        return NO;
    }

    NSError *localError = nil;
    BOOL ok = YES;
    BOOL attached = NO;
    BOOL inTransaction = NO;
    BOOL tempTablesCreated = NO;
    sqlite3_stmt *attachStmt = NULL;
    sqlite3_stmt *kindSelectStmt = NULL;
    sqlite3_stmt *kindInsertStmt = NULL;
    sqlite3_stmt *stagingKindsStmt = NULL;
    sqlite3_stmt *kindMapInsertStmt = NULL;
    sqlite3_stmt *stagedRootStmt = NULL;
    sqlite3_stmt *deleteStmt = NULL;
    sqlite3_stmt *rootUpdateStmt = NULL;
    sqlite3_stmt *targetRowStmt = NULL;
    sqlite3_stmt *parentRowStmt = NULL;
    sqlite3_stmt *countsStmt = NULL;

    if ( !DIXStorePrepareSQL(_db, @"ATTACH DATABASE ?1 AS staging;", &attachStmt, &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    if ( !DIXStoreBindString(attachStmt, 1, [stagingURL path]) ||
         !DIXStoreStepDone(attachStmt, _db, @"Attaching staging database", &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    sqlite3_finalize(attachStmt);
    attachStmt = NULL;
    attached = YES;

    if ( !DIXStoreExecSQL(_db, @"BEGIN IMMEDIATE;", &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    inTransaction = YES;

    // Temp mapping tables keep ID remapping SQL-side (temp_store=FILE) rather
    // than accumulating per-node Objective-C objects in memory.
    if ( !DIXStoreExecSQL(_db,
            @"CREATE TEMP TABLE IF NOT EXISTS dix_staging_kind_map ("
             "staged_kind_id INTEGER PRIMARY KEY, live_kind_id INTEGER NOT NULL);"
             "CREATE TEMP TABLE IF NOT EXISTS dix_staging_node_map ("
             "staged_id INTEGER PRIMARY KEY, live_id INTEGER NOT NULL UNIQUE);"
             "DELETE FROM temp.dix_staging_kind_map;"
             "DELETE FROM temp.dix_staging_node_map;", &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    tempTablesCreated = YES;

    // Map staging kinds onto live kind IDs (inserting new kind names).
    NSMutableDictionary *liveKindIDByName = [NSMutableDictionary dictionary];
    if ( !DIXStorePrepareSQL(_db, @"SELECT id, name FROM main.kinds;", &kindSelectStmt, &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    while ( true )
    {
        int rc = sqlite3_step(kindSelectStmt);
        if ( rc == SQLITE_ROW )
        {
            NSString *name = DIXStoreStringFromColumn(kindSelectStmt, 1);
            NSNumber *kindID = [NSNumber numberWithLongLong: sqlite3_column_int64(kindSelectStmt, 0)];
            [liveKindIDByName setObject: kindID forKey: name];
        }
        else if ( rc == SQLITE_DONE )
            break;
        else
        {
            localError = DIXStoreMutationError(_db, @"Reading live kinds");
            ok = NO;
            break;
        }
    }
    sqlite3_finalize(kindSelectStmt);
    kindSelectStmt = NULL;
    if ( !ok )
        goto cleanup;

    if ( !DIXStorePrepareSQL(_db, @"INSERT INTO main.kinds (name) VALUES (?1);", &kindInsertStmt, &localError) ||
         !DIXStorePrepareSQL(_db, @"SELECT id, name FROM staging.kinds ORDER BY id;", &stagingKindsStmt, &localError) ||
         !DIXStorePrepareSQL(_db,
                @"INSERT OR REPLACE INTO temp.dix_staging_kind_map (staged_kind_id, live_kind_id) VALUES (?1, ?2);",
                &kindMapInsertStmt, &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    NSMutableDictionary *stagedKindIDMap = [NSMutableDictionary dictionary]; // bounded by number of kinds
    while ( true )
    {
        int rc = sqlite3_step(stagingKindsStmt);
        if ( rc == SQLITE_ROW )
        {
            int64_t stagedKindID = sqlite3_column_int64(stagingKindsStmt, 0);
            NSString *name = DIXStoreStringFromColumn(stagingKindsStmt, 1);
            NSNumber *liveKindID = [liveKindIDByName objectForKey: name];
            if ( liveKindID == nil )
            {
                sqlite3_reset(kindInsertStmt);
                sqlite3_clear_bindings(kindInsertStmt);
                if ( !DIXStoreBindString(kindInsertStmt, 1, name) ||
                     !DIXStoreStepDone(kindInsertStmt, _db, @"Inserting live kind", &localError) )
                {
                    ok = NO;
                    break;
                }
                liveKindID = [NSNumber numberWithLongLong: sqlite3_last_insert_rowid(_db)];
                [liveKindIDByName setObject: liveKindID forKey: name];
            }
            sqlite3_reset(kindMapInsertStmt);
            sqlite3_clear_bindings(kindMapInsertStmt);
            sqlite3_bind_int64(kindMapInsertStmt, 1, stagedKindID);
            sqlite3_bind_int64(kindMapInsertStmt, 2, [liveKindID longLongValue]);
            if ( !DIXStoreStepDone(kindMapInsertStmt, _db, @"Mapping staging kind ID", &localError) )
            {
                ok = NO;
                break;
            }
            [stagedKindIDMap setObject: liveKindID forKey: [NSNumber numberWithLongLong: stagedKindID]];
        }
        else if ( rc == SQLITE_DONE )
            break;
        else
        {
            localError = DIXStoreMutationError(_db, @"Reading staging kinds");
            ok = NO;
            break;
        }
    }
    sqlite3_finalize(stagingKindsStmt);
    stagingKindsStmt = NULL;
    sqlite3_finalize(kindInsertStmt);
    kindInsertStmt = NULL;
    sqlite3_finalize(kindMapInsertStmt);
    kindMapInsertStmt = NULL;
    if ( !ok )
        goto cleanup;

    // Read the live target row (and parent context for subfolder replacement).
    DIXNodeID liveTargetID = isRoot ? DIXRootNodeID : targetID;
    DIXNodeID liveParentID = 0;
    NSString *oldTargetPath = nil;
    DIXNodeID oldTargetRowParentID = 0;
    DIXNodeFlags liveParentFlags = 0;
    BOOL liveParentInside = NO;
    DIXNodeID liveParentPkgAncestor = 0;
    long long oldTargetLogical = 0;
    long long oldTargetPhysical = 0;

    if ( !DIXStorePrepareSQL(_db,
            @"SELECT parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count FROM main.nodes WHERE id = ?1 LIMIT 1;",
            &targetRowStmt, &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    sqlite3_bind_int64(targetRowStmt, 1, liveTargetID);
    int targetRC = sqlite3_step(targetRowStmt);
    if ( targetRC == SQLITE_ROW )
    {
        if ( sqlite3_column_type(targetRowStmt, 0) != SQLITE_NULL )
            oldTargetRowParentID = (DIXNodeID)sqlite3_column_int64(targetRowStmt, 0);
        oldTargetPath = [[DIXStoreStringFromColumn(targetRowStmt, 2) copy] autorelease];
        oldTargetLogical = (long long)sqlite3_column_int64(targetRowStmt, 5);
        oldTargetPhysical = (long long)sqlite3_column_int64(targetRowStmt, 6);
    }
    else if ( targetRC == SQLITE_DONE )
    {
        localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refresh target row was not found");
        ok = NO;
    }
    else
    {
        localError = DIXStoreMutationError(_db, @"Reading refresh target row");
        ok = NO;
    }
    sqlite3_finalize(targetRowStmt);
    targetRowStmt = NULL;
    if ( !ok )
        goto cleanup;
    if ( [oldTargetPath length] == 0 )
    {
        localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refresh target path is unavailable");
        ok = NO;
        goto cleanup;
    }
    if ( oldPath != nil && ![oldPath isEqualToString: oldTargetPath] )
        oldPath = oldTargetPath;
    (void)oldPath;

    if ( !isRoot )
    {
        liveParentID = parentID > 0 ? parentID : oldTargetRowParentID;
        if ( liveParentID <= 0 )
        {
            localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refresh target has no parent");
            ok = NO;
            goto cleanup;
        }
        if ( !DIXStorePrepareSQL(_db,
                @"SELECT flags, inside_package, package_ancestor_id FROM main.nodes WHERE id = ?1 LIMIT 1;",
                &parentRowStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_bind_int64(parentRowStmt, 1, liveParentID);
        int parentRC = sqlite3_step(parentRowStmt);
        if ( parentRC == SQLITE_ROW )
        {
            liveParentFlags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(parentRowStmt, 0);
            liveParentInside = sqlite3_column_int(parentRowStmt, 1) != 0;
            if ( sqlite3_column_type(parentRowStmt, 2) != SQLITE_NULL )
                liveParentPkgAncestor = (DIXNodeID)sqlite3_column_int64(parentRowStmt, 2);
            if ( (liveParentFlags & DIXNodeFlagDirectory) == 0 )
            {
                localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refresh target parent is not a directory");
                ok = NO;
            }
        }
        else if ( parentRC == SQLITE_DONE )
        {
            localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refresh target parent was not found");
            ok = NO;
        }
        else
        {
            localError = DIXStoreMutationError(_db, @"Reading refresh parent row");
            ok = NO;
        }
        sqlite3_finalize(parentRowStmt);
        parentRowStmt = NULL;
        if ( !ok )
            goto cleanup;
    }

    // Capture old subtree contributions/counts before deletion.
    NSDictionary *oldContributions = nil;
    long long oldSubtreeFiles = 0;
    long long oldSubtreeFolders = 0;
    if ( !isRoot )
    {
        oldContributions = DIXStoreKindContributionsForSubtree(_db, oldTargetPath, &localError);
        if ( oldContributions == nil )
        {
            ok = NO;
            goto cleanup;
        }
        NSString *lower = [oldTargetPath isEqualToString: @"/"] ? @"/" : [oldTargetPath stringByAppendingString: @"/"];
        NSString *upper = [oldTargetPath isEqualToString: @"/"] ? @"0" : [oldTargetPath stringByAppendingString: @"0"];
        if ( !DIXStorePrepareSQL(_db,
                @"SELECT COALESCE(SUM(CASE WHEN (flags & 1)=0 THEN 1 ELSE 0 END), 0), "
                 "COALESCE(SUM(CASE WHEN (flags & 1)!=0 THEN 1 ELSE 0 END), 0) FROM main.nodes "
                 "WHERE (path = ?1 OR (path >= ?2 AND path < ?3));",
                &countsStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        DIXStoreBindString(countsStmt, 1, oldTargetPath);
        DIXStoreBindString(countsStmt, 2, lower);
        DIXStoreBindString(countsStmt, 3, upper);
        if ( sqlite3_step(countsStmt) == SQLITE_ROW )
        {
            oldSubtreeFiles = sqlite3_column_int64(countsStmt, 0);
            oldSubtreeFolders = sqlite3_column_int64(countsStmt, 1);
        }
        else
        {
            localError = DIXStoreMutationError(_db, @"Counting old refresh subtree");
            ok = NO;
        }
        sqlite3_finalize(countsStmt);
        countsStmt = NULL;
        if ( !ok )
            goto cleanup;
    }

    // Read the staging root row (always ID 1 in the staging database).
    if ( !DIXStorePrepareSQL(_db,
            @"SELECT name, path, kind_id, flags, logical_size, physical_size, child_count "
             "FROM staging.nodes WHERE id = 1 LIMIT 1;",
            &stagedRootStmt, &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    int stagedRootRC = sqlite3_step(stagedRootStmt);
    if ( stagedRootRC != SQLITE_ROW )
    {
        localError = stagedRootRC == SQLITE_DONE
            ? DIXStoreMakeError(DIXScanStoreErrorDatabaseUnavailable, @"Staging database has no root row")
            : DIXStoreMutationError(_db, @"Reading staging root row");
        sqlite3_finalize(stagedRootStmt);
        stagedRootStmt = NULL;
        ok = NO;
        goto cleanup;
    }
    NSString *stagedRootName = [[DIXStoreStringFromColumn(stagedRootStmt, 0) copy] autorelease];
    NSString *stagedRootPath = [[DIXStoreStringFromColumn(stagedRootStmt, 1) copy] autorelease];
    DIXNodeID stagedRootKindID = (DIXNodeID)sqlite3_column_int64(stagedRootStmt, 2);
    DIXNodeFlags stagedRootFlags = (DIXNodeFlags)(uint64_t)sqlite3_column_int64(stagedRootStmt, 3);
    long long stagedRootLogical = (long long)sqlite3_column_int64(stagedRootStmt, 4);
    long long stagedRootPhysical = (long long)sqlite3_column_int64(stagedRootStmt, 5);
    long long stagedRootChildCount = (long long)sqlite3_column_int64(stagedRootStmt, 6);
    sqlite3_finalize(stagedRootStmt);
    stagedRootStmt = NULL;

    NSNumber *stagedRootKindLiveNumber = [stagedKindIDMap objectForKey: [NSNumber numberWithLongLong: stagedRootKindID]];
    if ( stagedRootKindLiveNumber == nil )
    {
        localError = DIXStoreMakeError(DIXScanStoreErrorDatabaseUnavailable, @"Staging root kind is missing");
        ok = NO;
        goto cleanup;
    }

    // Count staging rows and staged file/folder counts using SQL only.
    long long stagedNodeCount = 0;
    if ( !DIXStorePrepareSQL(_db, @"SELECT COUNT(*) FROM staging.nodes;", &countsStmt, &localError) )
    {
        ok = NO;
        goto cleanup;
    }
    if ( sqlite3_step(countsStmt) != SQLITE_ROW )
    {
        localError = DIXStoreMutationError(_db, @"Counting staging nodes");
        sqlite3_finalize(countsStmt);
        countsStmt = NULL;
        ok = NO;
        goto cleanup;
    }
    stagedNodeCount = sqlite3_column_int64(countsStmt, 0);
    sqlite3_finalize(countsStmt);
    countsStmt = NULL;
    if ( stagedNodeCount < 1 )
    {
        localError = DIXStoreMakeError(DIXScanStoreErrorDatabaseUnavailable, @"Staging database is empty");
        ok = NO;
        goto cleanup;
    }

    long long newSubtreeFiles = 0;
    long long newSubtreeFolders = 0;
    if ( !isRoot )
    {
        if ( !DIXStorePrepareSQL(_db,
                @"SELECT COALESCE(SUM(CASE WHEN (flags & 1)=0 THEN 1 ELSE 0 END), 0), "
                 "COALESCE(SUM(CASE WHEN (flags & 1)!=0 THEN 1 ELSE 0 END), 0) FROM staging.nodes;",
                &countsStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        if ( sqlite3_step(countsStmt) == SQLITE_ROW )
        {
            newSubtreeFiles = sqlite3_column_int64(countsStmt, 0);
            newSubtreeFolders = sqlite3_column_int64(countsStmt, 1);
        }
        else
        {
            localError = DIXStoreMutationError(_db, @"Counting staging subtree");
            sqlite3_finalize(countsStmt);
            countsStmt = NULL;
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(countsStmt);
        countsStmt = NULL;
    }

    DIXNodeID nextID = DIXStoreNextNodeID(_db);
    DIXNodeID newTargetID = 0;
    DIXNodeID newParentIDOut = isRoot ? 0 : liveParentID;
    long long newRootLogical = stagedRootLogical;
    long long newRootPhysical = stagedRootPhysical;
    NSString *newTargetPath = stagedRootPath;

    if ( isRoot )
    {
        if ( !DIXStorePrepareSQL(_db,
                @"UPDATE main.nodes SET parent_id = NULL, name = ?1, path = ?2, kind_id = ?3, flags = ?4, "
                 "logical_size = ?5, physical_size = ?6, child_count = ?7, package_ancestor_id = NULL, inside_package = 0 WHERE id = 1;",
                &rootUpdateStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        BOOL bound = DIXStoreBindString(rootUpdateStmt, 1, stagedRootName) &&
                     DIXStoreBindString(rootUpdateStmt, 2, stagedRootPath) &&
                     sqlite3_bind_int64(rootUpdateStmt, 3, [stagedRootKindLiveNumber longLongValue]) == SQLITE_OK &&
                     sqlite3_bind_int64(rootUpdateStmt, 4, (int64_t)stagedRootFlags) == SQLITE_OK &&
                     sqlite3_bind_int64(rootUpdateStmt, 5, (int64_t)stagedRootLogical) == SQLITE_OK &&
                     sqlite3_bind_int64(rootUpdateStmt, 6, (int64_t)stagedRootPhysical) == SQLITE_OK &&
                     sqlite3_bind_int64(rootUpdateStmt, 7, (int64_t)stagedRootChildCount) == SQLITE_OK;
        if ( !bound || !DIXStoreStepDone(rootUpdateStmt, _db, @"Updating live root row", &localError) )
        {
            if ( bound && localError == nil )
                localError = DIXStoreMutationError(_db, @"Updating live root row");
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(rootUpdateStmt);
        rootUpdateStmt = NULL;

        if ( !DIXStorePrepareSQL(_db, @"DELETE FROM main.nodes WHERE id != 1;", &deleteStmt, &localError) ||
             !DIXStoreStepDone(deleteStmt, _db, @"Deleting old descendants", &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(deleteStmt);
        deleteStmt = NULL;

        newTargetID = DIXRootNodeID;
        newParentIDOut = 0;
        newRootLogical = stagedRootLogical;
        newRootPhysical = stagedRootPhysical;
        newTargetPath = stagedRootPath;

        // Map staging nodes to fresh live IDs (root -> 1, descendants -> nextID...).
        if ( !DIXStoreExecSQL(_db,
                @"INSERT INTO temp.dix_staging_node_map (staged_id, live_id) VALUES (1, 1);", &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_stmt *mapNodesStmt = NULL;
        if ( !DIXStorePrepareSQL(_db,
                @"INSERT INTO temp.dix_staging_node_map (staged_id, live_id) "
                 "SELECT id, ?1 + ROW_NUMBER() OVER (ORDER BY id) - 1 FROM staging.nodes WHERE id != 1;",
                &mapNodesStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_bind_int64(mapNodesStmt, 1, nextID);
        if ( !DIXStoreStepDone(mapNodesStmt, _db, @"Mapping staging descendant IDs", &localError) )
        {
            sqlite3_finalize(mapNodesStmt);
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(mapNodesStmt);

        NSString *insertSQL =
            @"INSERT INTO main.nodes (id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count, package_ancestor_id, inside_package) "
             "SELECT nm.live_id, "
             "CASE WHEN s.parent_id IS NULL THEN NULL ELSE pm.live_id END, "
             "s.name, s.path, km.live_kind_id, s.flags, s.logical_size, s.physical_size, s.child_count, "
             "CASE WHEN s.package_ancestor_id IS NULL THEN NULL ELSE pkm.live_id END, "
             "s.inside_package "
             "FROM staging.nodes s "
             "JOIN temp.dix_staging_node_map nm ON nm.staged_id = s.id "
             "LEFT JOIN temp.dix_staging_node_map pm ON pm.staged_id = s.parent_id "
             "LEFT JOIN temp.dix_staging_node_map pkm ON pkm.staged_id = s.package_ancestor_id "
             "JOIN temp.dix_staging_kind_map km ON km.staged_kind_id = s.kind_id "
             "WHERE s.id != 1 ORDER BY s.id;";
        if ( !DIXStoreExecSQL(_db, insertSQL, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        nextID += stagedNodeCount - 1;
    }
    else
    {
        if ( !DIXStorePrepareSQL(_db, @"DELETE FROM main.nodes WHERE id = ?1;", &deleteStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_bind_int64(deleteStmt, 1, liveTargetID);
        if ( !DIXStoreStepDone(deleteStmt, _db, @"Deleting old refresh subtree", &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(deleteStmt);
        deleteStmt = NULL;

        newTargetID = nextID;
        newRootLogical = stagedRootLogical;
        newRootPhysical = stagedRootPhysical;
        newTargetPath = stagedRootPath;

        // Map all staging nodes (including root) to fresh contiguous live IDs.
        sqlite3_stmt *mapNodesStmt = NULL;
        if ( !DIXStorePrepareSQL(_db,
                @"INSERT INTO temp.dix_staging_node_map (staged_id, live_id) "
                 "SELECT id, ?1 + ROW_NUMBER() OVER (ORDER BY id) - 1 FROM staging.nodes;",
                &mapNodesStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        sqlite3_bind_int64(mapNodesStmt, 1, newTargetID);
        if ( !DIXStoreStepDone(mapNodesStmt, _db, @"Mapping staging node IDs", &localError) )
        {
            sqlite3_finalize(mapNodesStmt);
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(mapNodesStmt);

        BOOL parentIsPackage = (liveParentFlags & DIXNodeFlagPackage) != 0;
        sqlite3_stmt *insertStmt = NULL;
        if ( !DIXStorePrepareSQL(_db,
                @"INSERT INTO main.nodes (id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count, package_ancestor_id, inside_package) "
                 "SELECT nm.live_id, "
                 "CASE WHEN s.parent_id IS NULL THEN ?2 ELSE pm.live_id END, "
                 "s.name, s.path, km.live_kind_id, s.flags, s.logical_size, s.physical_size, s.child_count, "
                 "CASE WHEN s.package_ancestor_id IS NOT NULL THEN pkm.live_id "
                 "     WHEN ?3 != 0 THEN ?2 ELSE ?4 END, "
                 "CASE WHEN s.inside_package != 0 OR ?5 != 0 OR ?3 != 0 THEN 1 ELSE 0 END "
                 "FROM staging.nodes s "
                 "JOIN temp.dix_staging_node_map nm ON nm.staged_id = s.id "
                 "LEFT JOIN temp.dix_staging_node_map pm ON pm.staged_id = s.parent_id "
                 "LEFT JOIN temp.dix_staging_node_map pkm ON pkm.staged_id = s.package_ancestor_id "
                 "JOIN temp.dix_staging_kind_map km ON km.staged_kind_id = s.kind_id "
                 "ORDER BY s.id;",
                &insertStmt, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        BOOL bound = sqlite3_bind_int64(insertStmt, 1, newTargetID) == SQLITE_OK &&
                     sqlite3_bind_int64(insertStmt, 2, liveParentID) == SQLITE_OK &&
                     sqlite3_bind_int64(insertStmt, 3, parentIsPackage ? 1 : 0) == SQLITE_OK &&
                     DIXStoreBindVal(insertStmt, 4, liveParentPkgAncestor > 0 ? [NSNumber numberWithLongLong: liveParentPkgAncestor] : nil) &&
                     sqlite3_bind_int64(insertStmt, 5, liveParentInside ? 1 : 0) == SQLITE_OK;
        if ( !bound || !DIXStoreStepDone(insertStmt, _db, @"Inserting refreshed subtree", &localError) )
        {
            if ( bound && localError == nil )
                localError = DIXStoreMutationError(_db, @"Inserting refreshed subtree");
            sqlite3_finalize(insertStmt);
            ok = NO;
            goto cleanup;
        }
        sqlite3_finalize(insertStmt);
        nextID = newTargetID + stagedNodeCount;
    }

    if ( newTargetID <= 0 )
    {
        localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refreshed target ID is invalid");
        ok = NO;
        goto cleanup;
    }

    if ( isRoot )
    {
        if ( !DIXStoreRebuildKindStats(_db, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        NSString *stagingFiles = DIXStoreReadStagingMeta(_db, @"total_files");
        NSString *stagingFolders = DIXStoreReadStagingMeta(_db, @"total_folders");
        NSString *stagingBytes = DIXStoreReadStagingMeta(_db, @"total_bytes");
        NSString *stagingElapsed = DIXStoreReadStagingMeta(_db, @"elapsed");
        if ( !DIXStoreSetMetaValue(_db, @"total_files", stagingFiles ?: @"0", &localError) ||
             !DIXStoreSetMetaValue(_db, @"total_folders", stagingFolders ?: @"0", &localError) ||
             !DIXStoreSetMetaValue(_db, @"total_bytes", stagingBytes ?: @"0", &localError) ||
             !DIXStoreSetMetaValue(_db, @"next_id", [NSString stringWithFormat: @"%lld", (long long)nextID], &localError) ||
             !DIXStoreSetMetaValue(_db, @"scan_physical_size", options.usePhysicalSize ? @"1" : @"0", &localError) ||
             !DIXStoreSetMetaValue(_db, @"scan_show_packages", options.showPackageContents ? @"1" : @"0", &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        if ( stagingElapsed != nil &&
             !DIXStoreSetMetaValue(_db, @"elapsed", stagingElapsed, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        if ( !DIXStoreCopyScanErrorsAndSkippedFromStaging(_db, oldTargetPath, YES, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
    }
    else
    {
        if ( !DIXStoreAdjustKindStats(_db, oldContributions, NO, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
        NSDictionary *newContributions = DIXStoreKindContributionsForSubtree(_db, oldTargetPath, &localError);
        if ( newContributions == nil )
        {
            ok = NO;
            goto cleanup;
        }
        if ( !DIXStoreAdjustKindStats(_db, newContributions, YES, &localError) )
        {
            ok = NO;
            goto cleanup;
        }

        long long deltaLogical = newRootLogical - oldTargetLogical;
        long long deltaPhysical = newRootPhysical - oldTargetPhysical;
        if ( !DIXStoreAdjustAncestorTotals(_db, liveParentID, deltaLogical, deltaPhysical, &localError) )
        {
            ok = NO;
            goto cleanup;
        }

        NSString *liveFilesString = DIXStoreReadMetaValue(_db, @"total_files");
        NSString *liveFoldersString = DIXStoreReadMetaValue(_db, @"total_folders");
        NSString *liveBytesString = DIXStoreReadMetaValue(_db, @"total_bytes");
        long long liveFiles = liveFilesString != nil ? [liveFilesString longLongValue] : 0;
        long long liveFolders = liveFoldersString != nil ? [liveFoldersString longLongValue] : 0;
        long long liveBytes = liveBytesString != nil ? [liveBytesString longLongValue] : 0;
        long long oldSelected = options.usePhysicalSize ? oldTargetPhysical : oldTargetLogical;
        long long newSelected = options.usePhysicalSize ? newRootPhysical : newRootLogical;
        liveFiles += newSubtreeFiles - oldSubtreeFiles;
        liveFolders += newSubtreeFolders - oldSubtreeFolders;
        liveBytes += newSelected - oldSelected;
        if ( liveFiles < 0 ) liveFiles = 0;
        if ( liveFolders < 0 ) liveFolders = 0;
        if ( liveBytes < 0 ) liveBytes = 0;
        if ( !DIXStoreSetMetaValue(_db, @"total_files", [NSString stringWithFormat: @"%lld", liveFiles], &localError) ||
             !DIXStoreSetMetaValue(_db, @"total_folders", [NSString stringWithFormat: @"%lld", liveFolders], &localError) ||
             !DIXStoreSetMetaValue(_db, @"total_bytes", [NSString stringWithFormat: @"%lld", liveBytes], &localError) ||
             !DIXStoreSetMetaValue(_db, @"next_id", [NSString stringWithFormat: @"%lld", (long long)nextID], &localError) ||
             !DIXStoreSetMetaValue(_db, @"scan_physical_size", options.usePhysicalSize ? @"1" : @"0", &localError) ||
             !DIXStoreSetMetaValue(_db, @"scan_show_packages", options.showPackageContents ? @"1" : @"0", &localError) )
        {
            ok = NO;
            goto cleanup;
        }

        DIXStoreDeleteScanErrorsAndSkippedUnderPath(_db, oldTargetPath);
        if ( !DIXStoreCopyScanErrorsAndSkippedFromStaging(_db, oldTargetPath, NO, &localError) )
        {
            ok = NO;
            goto cleanup;
        }
    }

    // Resolve all snapshots needed to apply the refresh on main while still
    // inside the transaction: any failure/cancellation rolls the live rows
    // back instead of committing a merge without a matching document state.
    DIXNodeSnapshot *mergedTargetSnapshot = nil;
    DIXNodeSnapshot *mergedParentSnapshot = nil;
    DIXNodeSnapshot *mergedRootSnapshot = nil;
    NSMutableArray *mergedZoomStack = [NSMutableArray array];
    DIXNodeSnapshot *mergedSelectionSnapshot = nil;
    if ( ok )
    {
        DIXNodeID oldLiveTargetID = isRoot ? DIXRootNodeID : targetID;
        DIXNodeID effectiveZoomedID = (zoomedID == oldLiveTargetID) ? newTargetID : zoomedID;
        mergedTargetSnapshot = DIXStoreSnapshotByIDUnchecked(_db, newTargetID, options, effectiveZoomedID, _rootPath, &localError);
        if ( mergedTargetSnapshot == nil )
        {
            if ( localError == nil )
                localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refreshed target snapshot is unavailable");
            ok = NO;
            goto cleanup;
        }
        if ( !isRoot && newParentIDOut > 0 )
        {
            mergedParentSnapshot = DIXStoreSnapshotByIDUnchecked(_db, newParentIDOut, options, effectiveZoomedID, _rootPath, &localError);
            if ( mergedParentSnapshot == nil )
            {
                if ( localError == nil )
                    localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refreshed parent snapshot is unavailable");
                ok = NO;
                goto cleanup;
            }
        }
        if ( newTargetID == DIXRootNodeID )
            mergedRootSnapshot = mergedTargetSnapshot;
        else
            mergedRootSnapshot = DIXStoreSnapshotByIDUnchecked(_db, DIXRootNodeID, options, effectiveZoomedID, _rootPath, &localError);
        if ( mergedRootSnapshot == nil )
        {
            if ( localError == nil )
                localError = DIXStoreMakeError(DIXScanStoreErrorNotFound, @"Refreshed root snapshot is unavailable");
            ok = NO;
            goto cleanup;
        }

        for ( NSString *zoomPath in remapZoomPaths )
        {
            if ( [zoomPath length] == 0 )
                break;
            DIXNodeSnapshot *zoomSnapshot = DIXStoreSnapshotByPathUnchecked(_db, zoomPath, options, DIXRootNodeID, _rootPath, &localError);
            if ( localError != nil )
            {
                ok = NO;
                goto cleanup;
            }
            if ( zoomSnapshot == nil || zoomSnapshot.nodeID == DIXRootNodeID )
                break;
            [mergedZoomStack addObject: zoomSnapshot];
        }
        if ( [mergedZoomStack count] > 0 )
        {
            NSUInteger lastIndex = [mergedZoomStack count] - 1;
            if ( lastIndex < [remapZoomPaths count] )
            {
                NSString *lastPath = [remapZoomPaths objectAtIndex: lastIndex];
                DIXNodeSnapshot *lastSnapshot = [mergedZoomStack objectAtIndex: lastIndex];
                DIXNodeSnapshot *finalSnapshot = DIXStoreSnapshotByPathUnchecked(_db, lastPath, options, lastSnapshot.nodeID, _rootPath, &localError);
                if ( localError != nil )
                {
                    ok = NO;
                    goto cleanup;
                }
                if ( finalSnapshot != nil && finalSnapshot.nodeID != DIXRootNodeID )
                    [mergedZoomStack replaceObjectAtIndex: lastIndex withObject: finalSnapshot];
            }
        }

        DIXNodeSnapshot *effectiveZoomedSnapshot = [mergedZoomStack count] > 0 ? [mergedZoomStack lastObject] : mergedRootSnapshot;
        DIXNodeID effectiveZoomedSnapshotID = effectiveZoomedSnapshot != nil ? effectiveZoomedSnapshot.nodeID : DIXRootNodeID;
        if ( [selectedPath length] > 0 )
        {
            NSString *candidate = [[selectedPath copy] autorelease];
            while ( [candidate length] > 0 )
            {
                DIXNodeSnapshot *candidateSnapshot = DIXStoreSnapshotByPathUnchecked(_db, candidate, options, effectiveZoomedSnapshotID, _rootPath, &localError);
                if ( localError != nil )
                {
                    ok = NO;
                    goto cleanup;
                }
                if ( candidateSnapshot != nil )
                {
                    mergedSelectionSnapshot = candidateSnapshot;
                    break;
                }
                if ( [candidate isEqualToString: @"/"] )
                    break;
                NSString *parentPath = [candidate stringByDeletingLastPathComponent];
                if ( [parentPath length] == 0 || [parentPath isEqualToString: candidate] )
                    break;
                candidate = parentPath;
            }
        }
    }

    if ( ok && [self isTokenOrCloseCancelled: token] )
    {
        localError = [self cancelledError];
        ok = NO;
    }
    if ( ok )
    {
        if ( !DIXStoreExecSQL(_db, @"COMMIT;", &localError) )
            ok = NO;
    }
    if ( ok )
    {
        inTransaction = NO;
        if ( outCommitted != NULL )
            *outCommitted = YES;
        if ( outNewTargetID != NULL )
            *outNewTargetID = newTargetID;
        if ( outNewParentID != NULL )
            *outNewParentID = newParentIDOut;
        if ( outTargetSnapshot != NULL )
            *outTargetSnapshot = mergedTargetSnapshot;
        if ( outParentSnapshot != NULL )
            *outParentSnapshot = mergedParentSnapshot;
        if ( outRootSnapshot != NULL )
            *outRootSnapshot = mergedRootSnapshot;
        if ( outZoomStack != NULL )
            *outZoomStack = [NSArray arrayWithArray: mergedZoomStack];
        if ( outSelection != NULL )
            *outSelection = mergedSelectionSnapshot;
    }

cleanup:
    if ( !ok && inTransaction )
    {
        sqlite3_exec(_db, "ROLLBACK;", NULL, NULL, NULL);
        inTransaction = NO;
    }
    if ( attachStmt != NULL ) sqlite3_finalize(attachStmt);
    if ( kindSelectStmt != NULL ) sqlite3_finalize(kindSelectStmt);
    if ( kindInsertStmt != NULL ) sqlite3_finalize(kindInsertStmt);
    if ( stagingKindsStmt != NULL ) sqlite3_finalize(stagingKindsStmt);
    if ( kindMapInsertStmt != NULL ) sqlite3_finalize(kindMapInsertStmt);
    if ( stagedRootStmt != NULL ) sqlite3_finalize(stagedRootStmt);
    if ( deleteStmt != NULL ) sqlite3_finalize(deleteStmt);
    if ( rootUpdateStmt != NULL ) sqlite3_finalize(rootUpdateStmt);
    if ( targetRowStmt != NULL ) sqlite3_finalize(targetRowStmt);
    if ( parentRowStmt != NULL ) sqlite3_finalize(parentRowStmt);
    if ( countsStmt != NULL ) sqlite3_finalize(countsStmt);
    if ( tempTablesCreated )
        sqlite3_exec(_db, "DROP TABLE IF EXISTS temp.dix_staging_node_map; DROP TABLE IF EXISTS temp.dix_staging_kind_map;", NULL, NULL, NULL);
    if ( attached )
        sqlite3_exec(_db, "DETACH DATABASE staging;", NULL, NULL, NULL);
    if ( !ok && error != NULL )
        *error = localError;
    return ok;
}


- (BOOL) performTrashOperationsWithItems: (NSArray *) items
                         resultingURLs: (NSArray *) newFileURLs
                                options: (DIXViewOptions) options
                           zoomedNodeID: (DIXNodeID) zoomedID
                                  token: (DIXQueryToken *) token
                                changes: (NSMutableArray *) changes
                                  error: (NSError **) error
{
    if ( _closed )
    {
        if ( error != NULL )
            *error = [self closedError];
        return NO;
    }
    if ( [self isTokenOrCloseCancelled: token] )
    {
        if ( error != NULL )
            *error = [self cancelledError];
        return NO;
    }
    if ( ![self openDatabaseIfNeeded: error] )
        return NO;

    NSError *localError = nil;
    BOOL ok = TRUE;
    BOOL inTransaction = NO;
    if ( !DIXStoreExecSQL(_db, @"BEGIN IMMEDIATE;", &localError) )
    {
        if ( error != NULL )
            *error = localError;
        return NO;
    }
    inTransaction = YES;

    for ( NSUInteger i = 0; i < [items count]; i++ )
    {
        id itemObject = [items objectAtIndex: i];
        if ( ![itemObject isKindOfClass: [DIXNodeSnapshot class]] )
            continue;
        DIXNodeSnapshot *itemSnapshot = (DIXNodeSnapshot *)itemObject;
        if ( itemSnapshot.isSpecialItem || itemSnapshot.nodeID <= 0 || itemSnapshot.nodeID == DIXRootNodeID )
            continue;

        DIXStoreMutableNodeRow row;
        if ( !DIXStoreLoadMutableNodeRowByID(_db, itemSnapshot.nodeID, &row, &localError) )
        {
            ok = NO;
            break;
        }
        if ( !row.found )
            continue;

        NSURL *newURL = nil;
        if ( i < [newFileURLs count] )
        {
            id urlObject = [newFileURLs objectAtIndex: i];
            if ( [urlObject isKindOfClass: [NSURL class]] )
                newURL = (NSURL *)urlObject;
        }

        NSError *snapshotError = nil;
        DIXNodeSnapshot *oldSnapshot = [self snapshotForNodeID: row.nodeID
                                                       options: options
                                                      zoomedID: zoomedID
                                                         token: token
                                                         error: &snapshotError];
        if ( oldSnapshot == nil )
        {
            localError = [self isTokenOrCloseCancelled: token] ? [self cancelledError]
                                                               : (snapshotError ?: DIXStoreMutationError(_db, @"Reading trash item snapshot"));
            ok = NO;
            break;
        }

        BOOL canMove = NO;
        DIXStoreMutableNodeRow destinationParent;
        memset(&destinationParent, 0, sizeof(destinationParent));
        if ( newURL != nil && [newURL isFileURL] && [[newURL path] length] > 0 )
        {
            NSString *newPath = [newURL path];
            NSString *destinationParentPath = [newPath stringByDeletingLastPathComponent];
            NSString *itemPrefix = [row.path stringByAppendingString: @"/"];
            BOOL destinationInsideItem = [destinationParentPath length] == 0 ||
                                          [destinationParentPath isEqualToString: row.path] ||
                                          [destinationParentPath hasPrefix: itemPrefix];
            if ( !destinationInsideItem && [newPath length] > [destinationParentPath length] )
            {
                DIXStoreMutableNodeRow candidate;
                if ( !DIXStoreLoadMutableNodeRowByPath(_db, destinationParentPath, &candidate, &localError) )
                {
                    ok = NO;
                    break;
                }
                if ( candidate.found && (candidate.flags & DIXNodeFlagDirectory) != 0 &&
                     candidate.nodeID != row.nodeID &&
                     ![candidate.path isEqualToString: row.path] &&
                     ![candidate.path hasPrefix: itemPrefix] )
                {
                    destinationParent = candidate;
                    canMove = YES;
                }
            }
        }

        if ( canMove )
        {
            NSString *newPath = [newURL path];
            NSString *newName = [newPath lastPathComponent];
            DIXNodeID oldParentID = row.parentID;
            DIXNodeID newParentID = destinationParent.nodeID;
            BOOL parentIsPackage = (destinationParent.flags & DIXNodeFlagPackage) != 0;
            BOOL rootInside = destinationParent.insidePackage || parentIsPackage;
            DIXNodeID rootPkgAncestor = parentIsPackage ? newParentID : destinationParent.packageAncestorID;

            sqlite3_stmt *updateStmt = NULL;
            if ( !DIXStorePrepareSQL(_db,
                    @"UPDATE nodes SET parent_id = ?1, name = ?2, path = ?3, inside_package = ?4, package_ancestor_id = ?5 WHERE id = ?6;",
                    &updateStmt, &localError) )
            {
                ok = NO;
                break;
            }
            BOOL bound = DIXStoreBindVal(updateStmt, 1, [NSNumber numberWithLongLong: newParentID]) &&
                         DIXStoreBindString(updateStmt, 2, newName) &&
                         DIXStoreBindString(updateStmt, 3, newPath) &&
                         DIXStoreBindVal(updateStmt, 4, [NSNumber numberWithLongLong: rootInside ? 1 : 0]) &&
                         DIXStoreBindVal(updateStmt, 5, rootPkgAncestor > 0 ? [NSNumber numberWithLongLong: rootPkgAncestor] : nil) &&
                         DIXStoreBindVal(updateStmt, 6, [NSNumber numberWithLongLong: row.nodeID]);
            if ( !bound || !DIXStoreStepDone(updateStmt, _db, @"Moving trash node", &localError) )
            {
                if ( bound && localError == nil )
                    localError = DIXStoreMutationError(_db, @"Moving trash node");
                sqlite3_finalize(updateStmt);
                ok = NO;
                break;
            }
            sqlite3_finalize(updateStmt);

            // Rewrite descendant paths under the new prefix.
            NSString *oldPrefix = [row.path stringByAppendingString: @"/"];
            NSString *oldUpper = [row.path stringByAppendingString: @"0"];
            NSString *newPrefix = [newPath stringByAppendingString: @"/"];
            NSString *newUpper = [newPath stringByAppendingString: @"0"];
            if ( !DIXStorePrepareSQL(_db,
                    @"UPDATE nodes SET path = ?1 || substr(path, length(?2) + 1) WHERE path >= ?2 AND path < ?3;",
                    &updateStmt, &localError) )
            {
                ok = NO;
                break;
            }
            bound = DIXStoreBindString(updateStmt, 1, newPrefix) &&
                    DIXStoreBindString(updateStmt, 2, oldPrefix) &&
                    DIXStoreBindString(updateStmt, 3, oldUpper);
            if ( !bound || !DIXStoreStepDone(updateStmt, _db, @"Rewriting moved subtree paths", &localError) )
            {
                if ( bound && localError == nil )
                    localError = DIXStoreMutationError(_db, @"Rewriting moved subtree paths");
                sqlite3_finalize(updateStmt);
                ok = NO;
                break;
            }
            sqlite3_finalize(updateStmt);

            // Recompute package ancestry for all descendants relative to the new
            // parent context in one SQL statement (bounded memory for huge moves).
            // A package ancestor inside the moved subtree keeps its node ID;
            // otherwise the moved root's inherited context applies.
            sqlite3_stmt *contextUpdateStmt = NULL;
            if ( !DIXStorePrepareSQL(_db,
                    @"UPDATE main.nodes AS n SET "
                     "inside_package = CASE WHEN EXISTS ( "
                     "  SELECT 1 FROM main.nodes p WHERE p.id = n.package_ancestor_id AND "
                     "  (p.id = ?1 OR (p.path >= ?2 AND p.path < ?3)) ) THEN 1 ELSE ?4 END, "
                     "package_ancestor_id = CASE WHEN EXISTS ( "
                     "  SELECT 1 FROM main.nodes p WHERE p.id = n.package_ancestor_id AND "
                     "  (p.id = ?1 OR (p.path >= ?2 AND p.path < ?3)) ) THEN n.package_ancestor_id "
                     "  WHEN ?4 != 0 THEN ?5 ELSE NULL END "
                     "WHERE n.path >= ?2 AND n.path < ?3;",
                    &contextUpdateStmt, &localError) )
            {
                ok = NO;
                break;
            }
            BOOL contextBound = sqlite3_bind_int64(contextUpdateStmt, 1, row.nodeID) == SQLITE_OK &&
                                DIXStoreBindString(contextUpdateStmt, 2, newPrefix) &&
                                DIXStoreBindString(contextUpdateStmt, 3, newUpper) &&
                                sqlite3_bind_int64(contextUpdateStmt, 4, rootInside ? 1 : 0) == SQLITE_OK &&
                                DIXStoreBindVal(contextUpdateStmt, 5, rootPkgAncestor > 0 ? [NSNumber numberWithLongLong: rootPkgAncestor] : nil);
            if ( !contextBound || !DIXStoreStepDone(contextUpdateStmt, _db, @"Updating moved package ancestry", &localError) )
            {
                if ( contextBound && localError == nil )
                    localError = DIXStoreMutationError(_db, @"Updating moved package ancestry");
                sqlite3_finalize(contextUpdateStmt);
                ok = NO;
                break;
            }
            sqlite3_finalize(contextUpdateStmt);

            if ( oldParentID != newParentID && oldParentID > 0 )
            {
                if ( !DIXStoreAdjustChildCount(_db, oldParentID, -1, &localError) ||
                     !DIXStoreAdjustChildCount(_db, newParentID, 1, &localError) ||
                     !DIXStoreAdjustAncestorTotals(_db, oldParentID, -row.logicalSize, -row.physicalSize, &localError) ||
                     !DIXStoreAdjustAncestorTotals(_db, newParentID, row.logicalSize, row.physicalSize, &localError) )
                {
                    ok = NO;
                    break;
                }
            }

            DIXNodeSnapshot *newSnapshot = [self snapshotForNodeID: row.nodeID
                                                           options: options
                                                          zoomedID: zoomedID
                                                             token: token
                                                             error: &snapshotError];
            if ( newSnapshot == nil )
            {
                localError = [self isTokenOrCloseCancelled: token] ? [self cancelledError]
                                                                   : (snapshotError ?: DIXStoreMutationError(_db, @"Reading moved item snapshot"));
                ok = NO;
                break;
            }
            DIXNodeSnapshot *newParentSnapshot = [self snapshotForNodeID: newParentID
                                                                  options: options
                                                                 zoomedID: zoomedID
                                                                    token: token
                                                                    error: &snapshotError];
            DIXNodeSnapshot *oldParentSnapshot = nil;
            if ( oldParentID == newParentID )
                oldParentSnapshot = newParentSnapshot;
            else
                oldParentSnapshot = [self snapshotForNodeID: oldParentID
                                                    options: options
                                                   zoomedID: zoomedID
                                                      token: token
                                                      error: &snapshotError];
            if ( newParentSnapshot == nil || oldParentSnapshot == nil )
            {
                localError = [self isTokenOrCloseCancelled: token] ? [self cancelledError]
                                                                   : (snapshotError ?: DIXStoreMutationError(_db, @"Reading moved parent snapshot"));
                ok = NO;
                break;
            }
            DIXModelChange *change = [DIXModelChange moveChangeForItem: newSnapshot
                                                            fromParent: oldParentSnapshot
                                                                 index: 0
                                                              toParent: newParentSnapshot
                                                              newIndex: 0];
            change.oldItem = oldSnapshot;
            change.oldItemID = oldSnapshot.nodeID;
            change.newItem = newSnapshot;
            change.newItemID = newSnapshot.nodeID;
            change.itemID = newSnapshot.nodeID;
            change.parent = newParentSnapshot;
            change.parentID = newParentSnapshot.nodeID;
            change.oldParentID = oldParentID;
            change.newParentID = newParentID;
            [changes addObject: change];
        }
        else
        {
            DIXNodeID oldParentID = row.parentID;
            if ( oldParentID <= 0 )
                continue;

            NSDictionary *oldContributions = DIXStoreKindContributionsForSubtree(_db, row.path, &localError);
            if ( oldContributions == nil )
            {
                ok = NO;
                break;
            }
            NSString *lower = [row.path isEqualToString: @"/"] ? @"/" : [row.path stringByAppendingString: @"/"];
            NSString *upper = [row.path isEqualToString: @"/"] ? @"0" : [row.path stringByAppendingString: @"0"];
            long long oldSubtreeFiles = 0;
            long long oldSubtreeFolders = 0;
            sqlite3_stmt *countStmt = NULL;
            if ( !DIXStorePrepareSQL(_db,
                    @"SELECT COALESCE(SUM(CASE WHEN (flags & 1)=0 THEN 1 ELSE 0 END), 0), "
                     "COALESCE(SUM(CASE WHEN (flags & 1)!=0 THEN 1 ELSE 0 END), 0) FROM nodes "
                     "WHERE (path = ?1 OR (path >= ?2 AND path < ?3));",
                    &countStmt, &localError) )
            {
                ok = NO;
                break;
            }
            DIXStoreBindString(countStmt, 1, row.path);
            DIXStoreBindString(countStmt, 2, lower);
            DIXStoreBindString(countStmt, 3, upper);
            if ( sqlite3_step(countStmt) == SQLITE_ROW )
            {
                oldSubtreeFiles = sqlite3_column_int64(countStmt, 0);
                oldSubtreeFolders = sqlite3_column_int64(countStmt, 1);
            }
            else
            {
                localError = DIXStoreMutationError(_db, @"Counting removed subtree");
                sqlite3_finalize(countStmt);
                ok = NO;
                break;
            }
            sqlite3_finalize(countStmt);

            sqlite3_stmt *deleteStmt = NULL;
            if ( !DIXStorePrepareSQL(_db, @"DELETE FROM nodes WHERE id = ?1;", &deleteStmt, &localError) )
            {
                ok = NO;
                break;
            }
            sqlite3_bind_int64(deleteStmt, 1, row.nodeID);
            if ( !DIXStoreStepDone(deleteStmt, _db, @"Removing trash subtree", &localError) )
            {
                sqlite3_finalize(deleteStmt);
                ok = NO;
                break;
            }
            sqlite3_finalize(deleteStmt);

            if ( !DIXStoreAdjustKindStats(_db, oldContributions, NO, &localError) ||
                 !DIXStoreAdjustChildCount(_db, oldParentID, -1, &localError) ||
                 !DIXStoreAdjustAncestorTotals(_db, oldParentID, -row.logicalSize, -row.physicalSize, &localError) )
            {
                if ( localError == nil )
                    localError = DIXStoreMutationError(_db, @"Updating removal totals");
                ok = NO;
                break;
            }

            NSString *liveFilesString = DIXStoreReadMetaValue(_db, @"total_files");
            NSString *liveFoldersString = DIXStoreReadMetaValue(_db, @"total_folders");
            NSString *liveBytesString = DIXStoreReadMetaValue(_db, @"total_bytes");
            long long liveFiles = liveFilesString != nil ? [liveFilesString longLongValue] : 0;
            long long liveFolders = liveFoldersString != nil ? [liveFoldersString longLongValue] : 0;
            long long liveBytes = liveBytesString != nil ? [liveBytesString longLongValue] : 0;
            liveFiles -= oldSubtreeFiles;
            liveFolders -= oldSubtreeFolders;
            liveBytes -= options.usePhysicalSize ? row.physicalSize : row.logicalSize;
            if ( liveFiles < 0 ) liveFiles = 0;
            if ( liveFolders < 0 ) liveFolders = 0;
            if ( liveBytes < 0 ) liveBytes = 0;
            if ( !DIXStoreSetMetaValue(_db, @"total_files", [NSString stringWithFormat: @"%lld", liveFiles], &localError) ||
                 !DIXStoreSetMetaValue(_db, @"total_folders", [NSString stringWithFormat: @"%lld", liveFolders], &localError) ||
                 !DIXStoreSetMetaValue(_db, @"total_bytes", [NSString stringWithFormat: @"%lld", liveBytes], &localError) )
            {
                ok = NO;
                break;
            }
            DIXStoreDeleteScanErrorsAndSkippedUnderPath(_db, row.path);

            NSError *parentSnapshotError = nil;
            DIXNodeSnapshot *parentSnapshot = [self snapshotForNodeID: oldParentID
                                                              options: options
                                                             zoomedID: zoomedID
                                                                token: token
                                                                error: &parentSnapshotError];
            if ( parentSnapshot == nil )
            {
                localError = [self isTokenOrCloseCancelled: token] ? [self cancelledError]
                                                                   : (parentSnapshotError ?: DIXStoreMutationError(_db, @"Reading removal parent snapshot"));
                ok = NO;
                break;
            }
            DIXModelChange *change = [DIXModelChange removeChangeForItem: oldSnapshot
                                                                  parent: parentSnapshot
                                                                   index: 0];
            change.oldItem = oldSnapshot;
            change.oldItemID = oldSnapshot.nodeID;
            change.itemID = oldSnapshot.nodeID;
            change.parentID = oldParentID;
            [changes addObject: change];
        }
    }

    if ( ok && [self isTokenOrCloseCancelled: token] )
    {
        localError = [self cancelledError];
        ok = NO;
    }
    if ( ok )
    {
        if ( !DIXStoreExecSQL(_db, @"COMMIT;", &localError) )
            ok = NO;
        else
            inTransaction = NO;
    }
    if ( !ok && inTransaction )
    {
        sqlite3_exec(_db, "ROLLBACK;", NULL, NULL, NULL);
        [changes removeAllObjects];
    }
    if ( !ok && error != NULL )
        *error = localError;
    return ok;
}

- (void) mergeStagingDatabaseAtURL: (NSURL *) stagingURL
                    replacingPath: (NSString *) oldPath
                         targetID: (DIXNodeID) targetID
                         parentID: (DIXNodeID) parentID
                           isRoot: (BOOL) isRoot
                          options: (DIXViewOptions) options
                     zoomedNodeID: (DIXNodeID) zoomedID
                            token: (DIXQueryToken *) token
                       completion: (DIXStagingMergeCompletion) completion
{
    [self mergeStagingDatabaseAtURL: stagingURL
                      replacingPath: oldPath
                           targetID: targetID
                           parentID: parentID
                             isRoot: isRoot
                            options: options
                       zoomedNodeID: zoomedID
                   remapZoomPaths: @[]
                       selectedPath: nil
                              token: token
                         completion: ^(DIXNodeSnapshot *nt, DIXNodeSnapshot *np, DIXNodeSnapshot *nr,
                                       NSArray *zoom, DIXNodeSnapshot *sel, DIXNodeID oldID, DIXNodeID newID,
                                       BOOL committed, NSError *error) {
        (void)zoom;
        (void)sel;
        (void)committed;
        if ( completion != nil )
            completion(nt, np, nr, oldID, newID, error);
    }];
}

- (void) mergeStagingDatabaseAtURL: (NSURL *) stagingURL
                    replacingPath: (NSString *) oldPath
                         targetID: (DIXNodeID) targetID
                         parentID: (DIXNodeID) parentID
                           isRoot: (BOOL) isRoot
                          options: (DIXViewOptions) options
                     zoomedNodeID: (DIXNodeID) zoomedID
                 remapZoomPaths: (NSArray<NSString *> *) remapZoomPaths
                     selectedPath: (NSString *) selectedPath
                            token: (DIXQueryToken *) token
                       completion: (DIXStagingMergeDetailedCompletion) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        DIXNodeID newTargetID = isRoot ? DIXRootNodeID : targetID;
        DIXNodeID newParentID = parentID;
        DIXNodeSnapshot *newTargetSnapshot = nil;
        DIXNodeSnapshot *newParentSnapshot = nil;
        DIXNodeSnapshot *newRootSnapshot = nil;
        NSArray *remappedZoomStack = nil;
        DIXNodeSnapshot *selectionSnapshot = nil;
        BOOL committed = NO;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else
        {
            BOOL merged = [self performStagingMergeAtURL: stagingURL
                                           replacingPath: oldPath
                                                targetID: targetID
                                                parentID: parentID
                                                  isRoot: isRoot
                                                 options: options
                                            zoomedNodeID: zoomedID
                                                   token: token
                                         remapZoomPaths: remapZoomPaths
                                            selectedPath: selectedPath
                                        outTargetSnapshot: &newTargetSnapshot
                                        outParentSnapshot: &newParentSnapshot
                                          outRootSnapshot: &newRootSnapshot
                                             outZoomStack: &remappedZoomStack
                                              outSelection: &selectionSnapshot
                                           outNewTargetID: &newTargetID
                                           outNewParentID: &newParentID
                                             outCommitted: &committed
                                                   error: &error];
            if ( !merged )
                committed = NO;
        }
        if ( stagingURL != nil )
            DIXRemoveScanDatabaseFilesInTempRoot(stagingURL);
        // Never rewrite a committed result into cancelled/nil after COMMIT.
        if ( !committed && ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            newTargetSnapshot = nil;
            newParentSnapshot = nil;
            newRootSnapshot = nil;
            remappedZoomStack = nil;
            selectionSnapshot = nil;
            error = [self cancelledError];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
                completion(newTargetSnapshot, newParentSnapshot, newRootSnapshot,
                           remappedZoomStack, selectionSnapshot,
                           isRoot ? DIXRootNodeID : targetID, newTargetID,
                           committed, error);
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

- (void) applyTrashOperationsWithItems: (NSArray<DIXNodeSnapshot *> *) items
                       resultingURLs: (NSArray *) newFileURLs
                              options: (DIXViewOptions) options
                         zoomedNodeID: (DIXNodeID) zoomedID
                                token: (DIXQueryToken *) token
                           completion: (DIXTrashMutationCompletion) completion
{
    [self registerActiveToken: token];
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        NSMutableArray *changes = [NSMutableArray array];
        DIXNodeSnapshot *newRootSnapshot = nil;
        if ( _closed )
            error = [self closedError];
        else if ( [self isTokenOrCloseCancelled: token] )
            error = [self cancelledError];
        else
        {
            BOOL ok = [self performTrashOperationsWithItems: items
                                            resultingURLs: newFileURLs
                                                   options: options
                                              zoomedNodeID: zoomedID
                                                     token: token
                                                   changes: changes
                                                     error: &error];
            if ( ok && !_closed && ![self isTokenOrCloseCancelled: token] )
            {
                newRootSnapshot = [self snapshotForNodeID: DIXRootNodeID
                                                  options: options
                                                 zoomedID: zoomedID
                                                    token: token
                                                    error: NULL];
            }
            else if ( !ok )
            {
                [changes removeAllObjects];
            }
        }
        if ( ![self isClosedError: error] && [self isTokenOrCloseCancelled: token] )
        {
            [changes removeAllObjects];
            newRootSnapshot = nil;
            error = [self cancelledError];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
                completion(changes, newRootSnapshot, error);
            [self unregisterActiveToken: token];
        });
        [pool drain];
    });
}

- (void) fetchScanErrorsWithCompletion: (void (^)(NSArray<DIXScanErrorEntry *> *errors, NSError *error)) completion
{
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        NSMutableArray *errors = [NSMutableArray array];
        if ( _closed )
            error = [self closedError];
        else if ( [self openDatabaseIfNeeded: &error] )
        {
            sqlite3_stmt *stmt = NULL;
            if ( !DIXStorePrepareSQL(_db, @"SELECT path, reason FROM scan_errors ORDER BY id;", &stmt, &error) )
            {
            }
            else
            {
                while ( true )
                {
                    int rc = sqlite3_step(stmt);
                    if ( rc == SQLITE_ROW )
                    {
                        NSString *path = DIXStoreStringFromColumn(stmt, 0);
                        NSString *reason = DIXStoreStringFromColumn(stmt, 1);
                        [errors addObject: [DIXScanErrorEntry entryWithPath: path reason: reason]];
                    }
                    else if ( rc == SQLITE_DONE )
                        break;
                    else
                    {
                        error = DIXStoreMutationError(_db, @"Fetching scan errors");
                        break;
                    }
                }
                sqlite3_finalize(stmt);
                if ( error != nil )
                    [errors removeAllObjects];
            }
        }
        NSArray *result = [NSArray arrayWithArray: errors];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
                completion(result, error);
        });
        [pool drain];
    });
}

- (void) fetchSkippedPathsWithCompletion: (void (^)(NSArray<NSString *> *paths, NSError *error)) completion
{
    dispatch_async(_queue, ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSError *error = nil;
        NSMutableArray *paths = [NSMutableArray array];
        if ( _closed )
            error = [self closedError];
        else if ( [self openDatabaseIfNeeded: &error] )
        {
            sqlite3_stmt *stmt = NULL;
            if ( !DIXStorePrepareSQL(_db, @"SELECT path FROM skipped_paths ORDER BY id;", &stmt, &error) )
            {
            }
            else
            {
                while ( true )
                {
                    int rc = sqlite3_step(stmt);
                    if ( rc == SQLITE_ROW )
                        [paths addObject: DIXStoreStringFromColumn(stmt, 0)];
                    else if ( rc == SQLITE_DONE )
                        break;
                    else
                    {
                        error = DIXStoreMutationError(_db, @"Fetching skipped paths");
                        break;
                    }
                }
                sqlite3_finalize(stmt);
                if ( error != nil )
                    [paths removeAllObjects];
            }
        }
        NSArray *result = [NSArray arrayWithArray: paths];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ( completion != nil )
                completion(result, error);
        });
        [pool drain];
    });
}

- (void) closeWithCompletion: (void (^)(void)) completion
{
    [self closeAndDelete: NO completion: completion];
}

- (void) closeAndDeleteDatabaseWithCompletion: (void (^)(void)) completion
{
    [self closeAndDelete: YES completion: completion];
}

- (void) closeAndDeleteDatabaseSynchronously
{
    [self requestCloseForPendingOperations];
    NSURL *databaseURL = [_databaseURL retain];
    dispatch_sync(_queue, ^{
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
        if ( databaseURL != nil )
            DIXRemoveScanDatabaseFilesInTempRoot(databaseURL);
        [databaseURL release];
        [pool drain];
    });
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
