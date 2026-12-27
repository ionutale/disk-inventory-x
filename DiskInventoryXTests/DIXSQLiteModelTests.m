//
//  DIXSQLiteModelTests.m
//  Disk Inventory X
//
//  Scanner/schema/snapshot tests for the SQLite async model foundation.
//

#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>
#include <limits.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#import "DIXNodeSnapshot.h"
#import "DIXScanStore.h"
#import "DIXSQLiteScanner.h"
#import "DIXTreeMapSnapshot.h"
#import "FileKindStatistic.h"
#import "ScanSettings.h"
#import "NSURL-Extensions.h"

static uint64_t DIXTestPhysicalFootprint(void)
{
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if ( task_info( mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count ) == KERN_SUCCESS )
        return info.phys_footprint;
    return 0;
}

static BOOL DIXTestBindArguments(sqlite3_stmt *stmt, NSArray *args)
{
    for ( NSUInteger i = 0; i < [args count]; i++ )
    {
        int index = (int)i + 1;
        id arg = [args objectAtIndex: i];
        int rc = SQLITE_OK;
        if ( arg == nil || arg == [NSNull null] )
            rc = sqlite3_bind_null(stmt, index);
        else if ( [arg isKindOfClass: [NSString class]] )
        {
            const char *utf8 = [(NSString *)arg UTF8String];
            rc = sqlite3_bind_text(stmt, index, utf8 != NULL ? utf8 : "", -1, SQLITE_TRANSIENT);
        }
        else if ( [arg isKindOfClass: [NSNumber class]] )
        {
            const char *type = [(NSNumber *)arg objCType];
            if ( type != NULL && strcmp(type, "d") == 0 )
                rc = sqlite3_bind_double(stmt, index, [(NSNumber *)arg doubleValue]);
            else
                rc = sqlite3_bind_int64(stmt, index, [(NSNumber *)arg longLongValue]);
        }
        else if ( [arg isKindOfClass: [NSData class]] )
        {
            NSData *data = (NSData *)arg;
            rc = sqlite3_bind_blob(stmt, index, [data bytes], (int)[data length], SQLITE_TRANSIENT);
        }
        else
        {
            NSString *string = [arg description];
            rc = sqlite3_bind_text(stmt, index, [string UTF8String], -1, SQLITE_TRANSIENT);
        }
        if ( rc != SQLITE_OK )
            return NO;
    }
    return YES;
}

static NSArray<NSDictionary *> *DIXTestFetchRows(NSString *databasePath, NSString *sql, NSArray *args)
{
    sqlite3 *db = NULL;
    if ( databasePath == nil || sqlite3_open_v2([databasePath fileSystemRepresentation], &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK )
    {
        if ( db != NULL )
            sqlite3_close(db);
        return @[];
    }
    sqlite3_busy_timeout(db, 5000);

    sqlite3_stmt *stmt = NULL;
    if ( sqlite3_prepare_v2(db, [sql UTF8String], -1, &stmt, NULL) != SQLITE_OK )
    {
        NSLog(@"SQL prepare failed (%@): %s", sql, sqlite3_errmsg(db));
        sqlite3_close(db);
        return @[];
    }
    if ( !DIXTestBindArguments(stmt, args) )
    {
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return @[];
    }

    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    int columnCount = sqlite3_column_count(stmt);
    int rc = SQLITE_ROW;
    while ( (rc = sqlite3_step(stmt)) == SQLITE_ROW )
    {
        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithCapacity: (NSUInteger)columnCount];
        for ( int c = 0; c < columnCount; c++ )
        {
            const char *columnName = sqlite3_column_name(stmt, c);
            NSString *key = columnName != NULL ? [NSString stringWithUTF8String: columnName] : [NSString stringWithFormat: @"col%d", c];
            id value = [NSNull null];
            switch ( sqlite3_column_type(stmt, c) )
            {
                case SQLITE_INTEGER:
                    value = [NSNumber numberWithLongLong: sqlite3_column_int64(stmt, c)];
                    break;
                case SQLITE_FLOAT:
                    value = [NSNumber numberWithDouble: sqlite3_column_double(stmt, c)];
                    break;
                case SQLITE_TEXT:
                {
                    const unsigned char *text = sqlite3_column_text(stmt, c);
                    int length = sqlite3_column_bytes(stmt, c);
                    if ( text != NULL )
                    {
                        NSString *string = [[NSString alloc] initWithBytes: text length: (NSUInteger)length encoding: NSUTF8StringEncoding];
                        if ( string == nil )
                            string = [[NSString alloc] initWithBytes: text length: (NSUInteger)length encoding: NSISOLatin1StringEncoding];
                        value = [string autorelease];
                    }
                    else
                        value = @"";
                    break;
                }
                case SQLITE_BLOB:
                {
                    const void *bytes = sqlite3_column_blob(stmt, c);
                    int length = sqlite3_column_bytes(stmt, c);
                    value = bytes != NULL ? [NSData dataWithBytes: bytes length: (NSUInteger)length] : [NSData data];
                    break;
                }
                case SQLITE_NULL:
                default:
                    value = [NSNull null];
                    break;
            }
            [row setObject: value forKey: key];
        }
        [rows addObject: row];
    }
    if ( rc != SQLITE_DONE )
        NSLog(@"SQL step failed (%@): %s", sql, sqlite3_errmsg(db));
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    return rows;
}

static NSDictionary *DIXTestFindRow(NSArray<NSDictionary *> *rows, NSString *key, id expected)
{
    for ( NSDictionary *row in rows )
    {
        id value = [row objectForKey: key];
        if ( value != nil && [value isEqual: expected] )
            return row;
    }
    return nil;
}

static long long DIXTestCount(NSString *databasePath, NSString *sql, NSArray *args)
{
    NSArray *rows = DIXTestFetchRows(databasePath, sql, args);
    if ( [rows count] == 0 )
        return 0;
    NSDictionary *row = [rows objectAtIndex: 0];
    NSNumber *value = [[row objectEnumerator] nextObject];
    return [value longLongValue];
}

static unsigned long long DIXTestNodeID(NSDictionary *row)
{
    return [[row objectForKey: @"id"] unsignedLongLongValue];
}

static BOOL DIXTestWriteFile(NSString *path, NSData *data)
{
    int fd = open([path UTF8String], O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if ( fd < 0 )
        return NO;
    const uint8_t *bytes = [data bytes];
    NSUInteger remaining = [data length];
    NSUInteger offset = 0;
    BOOL ok = YES;
    while ( remaining > 0 )
    {
        ssize_t written = write(fd, bytes + offset, remaining);
        if ( written <= 0 )
        {
            ok = NO;
            break;
        }
        offset += (NSUInteger)written;
        remaining -= (NSUInteger)written;
    }
    close(fd);
    return ok;
}

static const char * const DIXTestFixtureFileContents[] = { "hello", "world!", "top", "secret", "plist", "{\"x\":1}", "unicode", "plain", "a", "b" };

static DIXNodeSnapshot *DIXTestFileSnapshot(DIXNodeID nodeID,
                                            DIXNodeID parentID,
                                            NSString *name,
                                            NSString *path,
                                            NSString *kindName,
                                            DIXNodeFlags flags,
                                            unsigned long long logicalSize,
                                            unsigned long long physicalSize,
                                            unsigned long long sizeValue,
                                            NSUInteger childCount,
                                            DIXNodeID packageAncestorID,
                                            BOOL insidePackage,
                                            NSString *rootPath)
{
    return [[[DIXNodeSnapshot alloc] initWithNodeID: nodeID
                                           parentID: parentID
                                               name: name
                                               path: path
                                           kindName: kindName
                                              flags: flags
                                        logicalSize: logicalSize
                                       physicalSize: physicalSize
                                          sizeValue: sizeValue
                                         childCount: childCount
                                  packageAncestorID: packageAncestorID
                                      insidePackage: insidePackage
                                               type: DIXNodeTypeFile
                                           rootPath: rootPath] autorelease];
}

static BOOL DIXTestExecSQL(sqlite3 *db, NSString *sql)
{
    char *errorMessage = NULL;
    int rc = sqlite3_exec(db, [sql UTF8String], NULL, NULL, &errorMessage);
    if ( rc != SQLITE_OK )
        NSLog(@"DIXTestExecSQL failed: %s (%@)", errorMessage != NULL ? errorMessage : "", sql);
    if ( errorMessage != NULL )
        sqlite3_free(errorMessage);
    return rc == SQLITE_OK;
}

@interface DIXTestCancelAfterToken : DIXQueryToken
{
    int32_t _checks;
    int32_t _cancelAfterChecks;
}
- (instancetype)initWithCancelAfterChecks:(int32_t)checks;
- (int32_t)checkCount;
@end

@implementation DIXTestCancelAfterToken

- (instancetype)initWithCancelAfterChecks:(int32_t)checks
{
    self = [super init];
    if ( self != nil )
        _cancelAfterChecks = checks;
    return self;
}

- (BOOL)isCancelled
{
    int32_t value = __atomic_add_fetch(&_checks, 1, __ATOMIC_RELAXED);
    if ( value >= _cancelAfterChecks )
        [self cancel];
    return [super isCancelled];
}

- (int32_t)checkCount
{
    return __atomic_load_n(&_checks, __ATOMIC_RELAXED);
}

@end

@interface DIXTestCloseAfterToken : DIXQueryToken
{
    DIXScanStore *_store; // assign; callers keep store alive until close completes
    int32_t _checks;
    int32_t _closeAfterChecks;
    int32_t _closeRequested;
    void (^_closeCompletion)(void);
}
- (instancetype)initWithStore:(DIXScanStore *)store
             closeAfterChecks:(int32_t)checks
                   completion:(void (^)(void))completion;
- (int32_t)checkCount;
@end

@implementation DIXTestCloseAfterToken

- (instancetype)initWithStore:(DIXScanStore *)store
             closeAfterChecks:(int32_t)checks
                   completion:(void (^)(void))completion
{
    self = [super init];
    if ( self != nil )
    {
        _store = store;
        _closeAfterChecks = checks;
        _closeCompletion = [completion copy];
    }
    return self;
}

- (void)dealloc
{
    [_closeCompletion release];
    [super dealloc];
}

- (BOOL)isCancelled
{
    int32_t value = __atomic_add_fetch(&_checks, 1, __ATOMIC_RELAXED);
    if ( value >= _closeAfterChecks && __atomic_exchange_n(&_closeRequested, 1, __ATOMIC_RELAXED) == 0 )
    {
        DIXScanStore *store = _store;
        _store = nil;
        if ( store != nil )
            [store closeAndDeleteDatabaseWithCompletion: _closeCompletion];
    }
    return [super isCancelled];
}

- (int32_t)checkCount
{
    return __atomic_load_n(&_checks, __ATOMIC_RELAXED);
}

@end

@interface DIXSQLiteModelTests : XCTestCase
{
    NSString *_fixtureRoot;
    NSString *_sandboxRoot;
    NSString *_sandboxSupportPath;
    NSString *_sandboxLegacyPath;
    NSMutableArray<NSURL *> *_tempScanDirs;
    NSError *_lastAsyncError;
    BOOL _lastAsyncOnMain;
}
@end

@implementation DIXSQLiteModelTests

- (void) setUp
{
    [super setUp];
    _sandboxRoot = [[NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat: @"dix-sqlite-sandbox-%@", [[NSUUID UUID] UUIDString]]] retain];
    _sandboxSupportPath = [[_sandboxRoot stringByAppendingPathComponent: @"support"] retain];
    _sandboxLegacyPath = [[_sandboxRoot stringByAppendingPathComponent: @"legacy"] retain];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: _sandboxSupportPath withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: _sandboxLegacyPath withIntermediateDirectories: YES attributes: nil error: NULL];
    setenv( "DIX_SCAN_DATA_DIR", [_sandboxSupportPath fileSystemRepresentation], 1 );
    setenv( "DIX_LEGACY_TEMP_SCAN_ROOT", [_sandboxLegacyPath fileSystemRepresentation], 1 );

    _tempScanDirs = [[NSMutableArray alloc] init];
    _fixtureRoot = [[NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat: @"dix-sqlite-tests-%@", [[NSUUID UUID] UUIDString]]] retain];
    [fm createDirectoryAtPath: _fixtureRoot withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @"sub"]
      withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @".hidden"]
      withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @"My.app/Contents"]
      withIntermediateDirectories: YES attributes: nil error: NULL];

    NSArray *paths = @[ @"sub/a.txt", @"sub/b.txt", @"top.txt", @".hidden/secret",
                        @"My.app/Contents/info.plist", @"My.app/Contents/extra.json", @"café.txt", @"plainfile",
                        @"a.zzzzunknown", @"b.zzzzunknown" ];
    for ( NSUInteger i = 0; i < [paths count]; i++ )
    {
        NSData *data = [NSData dataWithBytes: DIXTestFixtureFileContents[i]
                                      length: strlen(DIXTestFixtureFileContents[i])];
        NSString *path = [_fixtureRoot stringByAppendingPathComponent: [paths objectAtIndex: i]];
        XCTAssertTrue(DIXTestWriteFile(path, data));
    }
    [fm createSymbolicLinkAtPath: [_fixtureRoot stringByAppendingPathComponent: @"link.txt"]
             withDestinationPath: @"top.txt" error: NULL];
}

- (void) tearDown
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *lockedPath = [_fixtureRoot stringByAppendingPathComponent: @"locked"];
    chmod([lockedPath fileSystemRepresentation], 0755);
    chmod([[lockedPath stringByAppendingPathComponent: @"deep"] fileSystemRepresentation], 0755);
    for ( NSURL *dir in _tempScanDirs )
        DIXRemoveTempScanDirectory(dir);
    [_tempScanDirs release];
    _tempScanDirs = nil;
    [_lastAsyncError release];
    _lastAsyncError = nil;
    if ( _fixtureRoot != nil )
        [fm removeItemAtPath: _fixtureRoot error: NULL];
    [_fixtureRoot release];
    _fixtureRoot = nil;
    unsetenv( "DIX_SCAN_DATA_DIR" );
    unsetenv( "DIX_LEGACY_TEMP_SCAN_ROOT" );
    if ( _sandboxRoot != nil )
        [fm removeItemAtPath: _sandboxRoot error: NULL];
    [_sandboxRoot release];
    _sandboxRoot = nil;
    [_sandboxSupportPath release];
    _sandboxSupportPath = nil;
    [_sandboxLegacyPath release];
    _sandboxLegacyPath = nil;
    [super tearDown];
}

- (NSURL *) newDatabaseURL
{
    NSError *error = nil;
    NSURL *directoryURL = DIXCreateTemporaryScanDirectoryURL(&error);
    XCTAssertNotNil(directoryURL);
    XCTAssertNil(error);
    if ( directoryURL == nil )
        return nil;
    [_tempScanDirs addObject: directoryURL];
    return [directoryURL URLByAppendingPathComponent: @"scan.sqlite"];
}

- (DIXSQLiteScanner *) scannerWithDatabaseURL: (NSURL *) databaseURL
                              usePhysicalSize: (BOOL) usePhysicalSize
                           showPackageContents: (BOOL) showPackageContents
{
    return [[[DIXSQLiteScanner alloc] initWithRootURL: [NSURL fileURLWithPath: _fixtureRoot]
                                      usePhysicalSize: usePhysicalSize
                                   showPackageContents: showPackageContents
                                          databaseURL: databaseURL] autorelease];
}

- (DIXScanStore *) scannedStoreWithDatabaseURL: (NSURL *) databaseURL
                               usePhysicalSize: (BOOL) usePhysicalSize
                            showPackageContents: (BOOL) showPackageContents
{
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL
                                             usePhysicalSize: usePhysicalSize
                                          showPackageContents: showPackageContents];
    DIXScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(result.rootSnapshot);
    XCTAssertFalse(result.failed);
    XCTAssertFalse(result.cancelled);
    return [[[DIXScanStore alloc] initWithDatabaseURL: result.databaseURL] autorelease];
}

- (id) waitForAsync: (void (^)(void (^callback)(id result, NSError *error))) start
{
    __block id blockResult = nil;
    __block NSError *blockError = nil;
    __block BOOL onMain = NO;
    XCTestExpectation *expectation = [self expectationWithDescription: @"async store query"];
    start(^(id result, NSError *error) {
        onMain = [NSThread isMainThread];
        blockResult = [result retain];
        blockError = [error retain];
        [expectation fulfill];
    });
    [self waitForExpectationsWithTimeout: 15.0 handler: nil];
    [_lastAsyncError release];
    _lastAsyncError = blockError;
    _lastAsyncOnMain = onMain;
    return [blockResult autorelease];
}

- (void) waitForVoidAsync: (void (^)(void (^done)(void))) start
{
    __block BOOL onMain = NO;
    XCTestExpectation *expectation = [self expectationWithDescription: @"async store close"];
    start(^{
        onMain = [NSThread isMainThread];
        [expectation fulfill];
    });
    [self waitForExpectationsWithTimeout: 15.0 handler: nil];
    _lastAsyncOnMain = onMain;
}

- (void) closeStore: (DIXScanStore *) store deleteDatabase: (BOOL) deleteDatabase
{
    if ( store == nil )
        return;
    [self waitForVoidAsync:^(void (^done)(void)) {
        if ( deleteDatabase )
            [store closeAndDeleteDatabaseWithCompletion: done];
        else
            [store closeWithCompletion: done];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
}

- (NSURL *) newSyntheticDatabaseWithFolderCount: (NSUInteger) folderCount
                                 filesPerFolder: (NSUInteger) filesPerFolder
                                      fileSize: (unsigned long long) fileSize
{
    static NSString * const rootPath = @"/dix-synthetic-root";
    NSURL *databaseURL = [self newDatabaseURL];
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open_v2([[databaseURL path] fileSystemRepresentation], &db,
                                   SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL), SQLITE_OK);
    if ( db == NULL )
        return databaseURL;
    XCTAssertTrue(DIXTestExecSQL(db, DIXScanSchemaV1SQL));
    XCTAssertTrue(DIXTestExecSQL(db, @"BEGIN;"));

    sqlite3_stmt *kindStmt = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO kinds (id, name) VALUES (?1, ?2);", -1, &kindStmt, NULL), SQLITE_OK);
    sqlite3_bind_int64(kindStmt, 1, 1);
    sqlite3_bind_text(kindStmt, 2, "Folder", -1, SQLITE_TRANSIENT);
    XCTAssertEqual(sqlite3_step(kindStmt), SQLITE_DONE);
    sqlite3_reset(kindStmt);
    sqlite3_bind_int64(kindStmt, 1, 2);
    sqlite3_bind_text(kindStmt, 2, "Data", -1, SQLITE_TRANSIENT);
    XCTAssertEqual(sqlite3_step(kindStmt), SQLITE_DONE);
    sqlite3_finalize(kindStmt);

    sqlite3_stmt *nodeStmt = NULL;
    const char *insertNodeSQL =
        "INSERT INTO nodes (id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count, package_ancestor_id, inside_package) "
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, NULL, 0);";
    XCTAssertEqual(sqlite3_prepare_v2(db, insertNodeSQL, -1, &nodeStmt, NULL), SQLITE_OK);

    const char *rootRep = [rootPath fileSystemRepresentation];
    unsigned long long folderSize = fileSize * (unsigned long long)filesPerFolder;
    unsigned long long rootSize = folderSize * (unsigned long long)folderCount;
    DIXNodeID nextID = 2;
    char name[64];
    char path[PATH_MAX];

    sqlite3_bind_int64(nodeStmt, 1, 1);
    sqlite3_bind_null(nodeStmt, 2);
    sqlite3_bind_text(nodeStmt, 3, "dix-synthetic-root", -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(nodeStmt, 4, rootRep, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(nodeStmt, 5, 1);
    sqlite3_bind_int64(nodeStmt, 6, DIXNodeFlagDirectory);
    sqlite3_bind_int64(nodeStmt, 7, (int64_t)rootSize);
    sqlite3_bind_int64(nodeStmt, 8, (int64_t)rootSize);
    sqlite3_bind_int64(nodeStmt, 9, (int64_t)folderCount);
    XCTAssertEqual(sqlite3_step(nodeStmt), SQLITE_DONE);
    sqlite3_reset(nodeStmt);

    for ( NSUInteger f = 0; f < folderCount; f++ )
    {
        DIXNodeID folderID = nextID++;
        snprintf(name, sizeof(name), "d%05lu", (unsigned long)f);
        snprintf(path, sizeof(path), "%s/%s", rootRep, name);
        sqlite3_bind_int64(nodeStmt, 1, folderID);
        sqlite3_bind_int64(nodeStmt, 2, 1);
        sqlite3_bind_text(nodeStmt, 3, name, -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(nodeStmt, 4, path, -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(nodeStmt, 5, 1);
        sqlite3_bind_int64(nodeStmt, 6, DIXNodeFlagDirectory);
        sqlite3_bind_int64(nodeStmt, 7, (int64_t)folderSize);
        sqlite3_bind_int64(nodeStmt, 8, (int64_t)folderSize);
        sqlite3_bind_int64(nodeStmt, 9, (int64_t)filesPerFolder);
        XCTAssertEqual(sqlite3_step(nodeStmt), SQLITE_DONE);
        sqlite3_reset(nodeStmt);
        for ( NSUInteger c = 0; c < filesPerFolder; c++ )
        {
            DIXNodeID fileID = nextID++;
            char fileName[64];
            snprintf(fileName, sizeof(fileName), "f%05lu", (unsigned long)c);
            snprintf(path, sizeof(path), "%s/%s/%s", rootRep, name, fileName);
            sqlite3_bind_int64(nodeStmt, 1, fileID);
            sqlite3_bind_int64(nodeStmt, 2, folderID);
            sqlite3_bind_text(nodeStmt, 3, fileName, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(nodeStmt, 4, path, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(nodeStmt, 5, 2);
            sqlite3_bind_int64(nodeStmt, 6, 0);
            sqlite3_bind_int64(nodeStmt, 7, (int64_t)fileSize);
            sqlite3_bind_int64(nodeStmt, 8, (int64_t)fileSize);
            sqlite3_bind_int64(nodeStmt, 9, 0);
            XCTAssertEqual(sqlite3_step(nodeStmt), SQLITE_DONE);
            sqlite3_reset(nodeStmt);
        }
    }
    sqlite3_finalize(nodeStmt);

    sqlite3_stmt *metaStmt = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO meta (key, value) VALUES (?1, ?2);", -1, &metaStmt, NULL), SQLITE_OK);
    NSArray *metaKeys = @[ @"root_path", @"root_id", @"schema_version", @"scan_physical_size", @"scan_show_packages" ];
    NSArray *metaValues = @[ rootPath, @"1", @"1", @"0", @"0" ];
    for ( NSUInteger i = 0; i < [metaKeys count]; i++ )
    {
        sqlite3_reset(metaStmt);
        sqlite3_bind_text(metaStmt, 1, [[metaKeys objectAtIndex: i] UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(metaStmt, 2, [[metaValues objectAtIndex: i] UTF8String], -1, SQLITE_TRANSIENT);
        XCTAssertEqual(sqlite3_step(metaStmt), SQLITE_DONE);
    }
    sqlite3_finalize(metaStmt);
    XCTAssertTrue(DIXTestExecSQL(db, @"COMMIT;"));
    sqlite3_close(db);
    return databaseURL;
}

- (NSArray *) sortedChildRowsForParentID: (DIXNodeID) parentID
                             databasePath: (NSString *) databasePath
                                  physical: (BOOL) physical
{
    NSArray *rows = DIXTestFetchRows(databasePath,
        @"SELECT id, name, path, logical_size, physical_size FROM nodes WHERE parent_id = ?;",
        @[ [NSNumber numberWithLongLong: parentID] ]);
    return [rows sortedArrayUsingComparator: ^NSComparisonResult(id obj1, id obj2) {
        NSDictionary *a = (NSDictionary *)obj1;
        NSDictionary *b = (NSDictionary *)obj2;
        NSString *sizeKey = physical ? @"physical_size" : @"logical_size";
        unsigned long long sizeA = [[a objectForKey: sizeKey] unsignedLongLongValue];
        unsigned long long sizeB = [[b objectForKey: sizeKey] unsignedLongLongValue];
        if ( sizeA > sizeB )
            return NSOrderedAscending;
        if ( sizeA < sizeB )
            return NSOrderedDescending;
        NSComparisonResult nameResult = [[a objectForKey: @"name"] compare: [b objectForKey: @"name"]
                                                                 options: (NSNumericSearch | NSCaseInsensitiveSearch)];
        if ( nameResult != NSOrderedSame )
            return nameResult;
        return [[a objectForKey: @"path"] compare: [b objectForKey: @"path"]];
    }];
}

- (NSArray *) fetchAllSelectionRowsForStore: (DIXScanStore *) store
                                   kindName: (NSString *) kindName
                              zoomedNodeID: (DIXNodeID) zoomedID
                                 searchText: (NSString *) searchText
                                     scopes: (DIXSearchScope) scopes
                            sortDescriptors: (NSArray *) sortDescriptors
                                    options: (DIXViewOptions) options
{
    NSMutableArray *allRows = [NSMutableArray array];
    NSUInteger offset = 0;
    const NSUInteger limit = 2;
    NSUInteger guard = 0;
    while ( guard++ < 10000 )
    {
        DIXQueryToken *token = [store newQueryToken];
        DIXNodePage *page = [self waitForAsync:^(void (^callback)(id, NSError *)) {
            [store fetchSelectionPageForKindName: kindName
                                    zoomedNodeID: zoomedID
                                      searchText: searchText
                                          scopes: scopes
                                 sortDescriptors: sortDescriptors
                                          offset: offset
                                           limit: limit
                                         options: options
                                           token: token
                                      completion: ^(DIXNodePage *p, NSError *error) { callback(p, error); }];
        }];
        [token release];
        XCTAssertTrue(_lastAsyncOnMain);
        XCTAssertNil(_lastAsyncError);
        XCTAssertNotNil(page);
        if ( page == nil )
            break;
        XCTAssertEqual(page.offset, offset);
        if ( [page.rows count] > limit )
            XCTFail(@"page returned more than limit rows");
        if ( page.hasMore )
            XCTAssertEqual([page.rows count], limit);
        [allRows addObjectsFromArray: page.rows];
        if ( !page.hasMore )
            break;
        offset += [page.rows count];
    }
    XCTAssertLessThan(guard, 10000u, @"paging did not terminate");
    return allRows;
}

- (NSArray *) sortedSnapshots: (NSArray *) snapshots byKey: (NSString *) key ascending: (BOOL) ascending
{
    return [snapshots sortedArrayUsingComparator: ^NSComparisonResult(id obj1, id obj2) {
        DIXNodeSnapshot *a = (DIXNodeSnapshot *)obj1;
        DIXNodeSnapshot *b = (DIXNodeSnapshot *)obj2;
        NSComparisonResult result = NSOrderedSame;
        if ( [key isEqualToString: @"size"] )
        {
            if ( a.sizeValue < b.sizeValue )
                result = NSOrderedAscending;
            else if ( a.sizeValue > b.sizeValue )
                result = NSOrderedDescending;
        }
        else if ( [key isEqualToString: @"kindName"] )
            result = [a.kindName compare: b.kindName options: (NSNumericSearch | NSCaseInsensitiveSearch)];
        else if ( [key isEqualToString: @"path"] || [key isEqualToString: @"displayPath"] )
            result = [a.path compare: b.path options: (NSNumericSearch | NSCaseInsensitiveSearch)];
        else
            result = [a.name compare: b.name options: (NSNumericSearch | NSCaseInsensitiveSearch)];
        if ( result != NSOrderedSame )
        {
            if ( !ascending )
            {
                if ( result == NSOrderedAscending )
                    return NSOrderedDescending;
                if ( result == NSOrderedDescending )
                    return NSOrderedAscending;
            }
            return result;
        }
        result = [a.name compare: b.name options: (NSNumericSearch | NSCaseInsensitiveSearch)];
        if ( result != NSOrderedSame )
            return result;
        result = [a.path compare: b.path options: (NSNumericSearch | NSCaseInsensitiveSearch)];
        if ( result != NSOrderedSame )
            return result;
        if ( a.nodeID < b.nodeID )
            return NSOrderedAscending;
        if ( a.nodeID > b.nodeID )
            return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

- (void) assertSelectionRows: (NSArray *) rows matchExpectedOrder: (NSArray *) expected
{
    XCTAssertEqual([rows count], [expected count]);
    NSUInteger count = MIN([rows count], [expected count]);
    for ( NSUInteger i = 0; i < count; i++ )
    {
        DIXNodeSnapshot *actual = [rows objectAtIndex: i];
        DIXNodeSnapshot *wanted = [expected objectAtIndex: i];
        XCTAssertEqual(actual.nodeID, wanted.nodeID, @"row %lu order mismatch: %@ vs %@", (unsigned long)i, actual.name, wanted.name);
    }
}

- (void) testScannerMetadataRowsAndTotals
{
    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    __block NSUInteger progressEvents = 0;
    DIXScanResult *result = [scanner scanWithProgressHandler: ^(DIXScanProgress *progress) {
        progressEvents++;
    }];
    XCTAssertNotNil(result);
    XCTAssertFalse(result.cancelled);
    XCTAssertFalse(result.failed);
    XCTAssertNil(result.failureReason);
    XCTAssertNotNil(result.rootSnapshot);
    XCTAssertEqualObjects([result.databaseURL path], [databaseURL path]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: [databaseURL path]]);
    XCTAssertGreaterThan(progressEvents, 0u);
    XCTAssertEqual(result.files, 11ULL);
    XCTAssertEqual(result.folders, 4ULL);
    XCTAssertEqual(result.skippedCount, 0ULL);
    XCTAssertEqual(result.errorCount, 0ULL);
    XCTAssertGreaterThanOrEqual(result.elapsed, 0.0);

    NSString *dbPath = [databaseURL path];
    XCTAssertEqual(DIXTestCount(dbPath, @"PRAGMA user_version;", nil), 1);

    NSArray<NSDictionary *> *rows = DIXTestFetchRows(dbPath,
        @"SELECT n.id, n.parent_id, n.name, n.path, n.kind_id, k.name AS kind_name, n.flags, "
         "n.logical_size, n.physical_size, n.child_count, n.package_ancestor_id, n.inside_package "
         "FROM nodes n JOIN kinds k ON k.id = n.kind_id ORDER BY n.id;", nil);
    XCTAssertEqual([rows count], 16u); // root + 4 folders + 11 files

    NSString *rootPath = _fixtureRoot;
    NSDictionary *root = DIXTestFindRow(rows, @"path", rootPath);
    XCTAssertNotNil(root);
    XCTAssertEqual(DIXTestNodeID(root), 1ULL);
    XCTAssertEqualObjects([root objectForKey: @"parent_id"], [NSNull null]);
    XCTAssertEqualObjects([root objectForKey: @"name"], [rootPath lastPathComponent]);
    XCTAssertTrue(([[root objectForKey: @"flags"] unsignedLongLongValue] & DIXNodeFlagDirectory) != 0);
    XCTAssertTrue([[(NSString *)[root objectForKey: @"kind_name"] description] length] > 0);
    XCTAssertEqualObjects([root objectForKey: @"package_ancestor_id"], [NSNull null]);
    XCTAssertEqual([[root objectForKey: @"inside_package"] intValue], 0);

    NSArray *fileRelativePaths = @[ @"sub/a.txt", @"sub/b.txt", @"top.txt", @".hidden/secret",
                                    @"My.app/Contents/info.plist", @"My.app/Contents/extra.json",
                                    @"café.txt", @"plainfile",
                                    @"a.zzzzunknown", @"b.zzzzunknown", @"link.txt" ];
    unsigned long long fileLogicalSum = 0;
    unsigned long long filePhysicalSum = 0;
    unsigned long long outsidePackageLogicalSum = 0;
    unsigned long long outsidePackagePhysicalSum = 0;
    for ( NSString *relative in fileRelativePaths )
    {
        NSString *fullPath = [rootPath stringByAppendingPathComponent: relative];
        NSDictionary *row = DIXTestFindRow(rows, @"path", fullPath);
        XCTAssertNotNil(row, @"missing row for %@", relative);
        XCTAssertEqualObjects([row objectForKey: @"name"], [relative lastPathComponent]);
        unsigned long long flags = [[row objectForKey: @"flags"] unsignedLongLongValue];
        XCTAssertEqual((flags & DIXNodeFlagDirectory), 0ULL, @"%@ should not be a folder", relative);
        XCTAssertEqual((flags & DIXNodeFlagPackage), 0ULL, @"%@ should not be a package", relative);
        if ( [relative isEqualToString: @"link.txt"] )
            XCTAssertNotEqual((flags & DIXNodeFlagAlias), 0ULL, @"symlink should have alias flag");
        else
            XCTAssertEqual((flags & DIXNodeFlagAlias), 0ULL);
        XCTAssertEqual([[row objectForKey: @"child_count"] unsignedLongLongValue], 0ULL);
        XCTAssertTrue([[(NSString *)[row objectForKey: @"kind_name"] description] length] > 0);

        struct stat st;
        XCTAssertEqual(lstat([fullPath fileSystemRepresentation], &st), 0);
        unsigned long long expectedLogical = st.st_size > 0 ? (unsigned long long)st.st_size : 0ULL;
        unsigned long long expectedPhysical = st.st_blocks > 0 ? (unsigned long long)st.st_blocks * 512ULL : 0ULL;
        XCTAssertEqual([[row objectForKey: @"logical_size"] unsignedLongLongValue], expectedLogical, @"%@ logical", relative);
        XCTAssertEqual([[row objectForKey: @"physical_size"] unsignedLongLongValue], expectedPhysical, @"%@ physical", relative);
        fileLogicalSum += expectedLogical;
        filePhysicalSum += expectedPhysical;
        if ( ![relative hasPrefix: @"My.app/Contents/"] )
        {
            outsidePackageLogicalSum += expectedLogical;
            outsidePackagePhysicalSum += expectedPhysical;
        }
    }

    NSDictionary *sub = DIXTestFindRow(rows, @"path", [rootPath stringByAppendingPathComponent: @"sub"]);
    NSDictionary *hidden = DIXTestFindRow(rows, @"path", [rootPath stringByAppendingPathComponent: @".hidden"]);
    NSDictionary *app = DIXTestFindRow(rows, @"path", [rootPath stringByAppendingPathComponent: @"My.app"]);
    NSDictionary *contents = DIXTestFindRow(rows, @"path", [rootPath stringByAppendingPathComponent: @"My.app/Contents"]);
    XCTAssertNotNil(sub);
    XCTAssertNotNil(hidden);
    XCTAssertNotNil(app);
    XCTAssertNotNil(contents);
    XCTAssertEqual(([[sub objectForKey: @"flags"] unsignedLongLongValue] & DIXNodeFlagDirectory), (unsigned long long)DIXNodeFlagDirectory);
    XCTAssertEqual(([[app objectForKey: @"flags"] unsignedLongLongValue] & (unsigned long long)DIXNodeFlagDirectory), (unsigned long long)DIXNodeFlagDirectory);
    XCTAssertNotEqual(([[app objectForKey: @"flags"] unsignedLongLongValue] & DIXNodeFlagPackage), 0ULL);
    XCTAssertEqual(([[sub objectForKey: @"flags"] unsignedLongLongValue] & DIXNodeFlagPackage), 0ULL);

    NSDictionary *plist = DIXTestFindRow(rows, @"path", [rootPath stringByAppendingPathComponent: @"My.app/Contents/info.plist"]);
    NSDictionary *extra = DIXTestFindRow(rows, @"path", [rootPath stringByAppendingPathComponent: @"My.app/Contents/extra.json"]);
    XCTAssertNotNil(plist);
    XCTAssertNotNil(extra);
    unsigned long long appID = DIXTestNodeID(app);
    XCTAssertEqual([[app objectForKey: @"inside_package"] intValue], 0);
    XCTAssertEqualObjects([app objectForKey: @"package_ancestor_id"], [NSNull null]);
    XCTAssertEqual([[contents objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[contents objectForKey: @"package_ancestor_id"] unsignedLongLongValue], appID);
    XCTAssertEqual([[plist objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[plist objectForKey: @"package_ancestor_id"] unsignedLongLongValue], appID);
    XCTAssertEqual([[extra objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[extra objectForKey: @"package_ancestor_id"] unsignedLongLongValue], appID);
    XCTAssertEqual([[sub objectForKey: @"inside_package"] intValue], 0);
    XCTAssertEqualObjects([sub objectForKey: @"package_ancestor_id"], [NSNull null]);

    // Folder totals equal sums of their direct children and child counts are raw immediate counts.
    NSMutableDictionary<NSNumber *, NSMutableArray<NSDictionary *> *> *childrenByParent = [NSMutableDictionary dictionary];
    for ( NSDictionary *row in rows )
    {
        id parent = [row objectForKey: @"parent_id"];
        if ( parent == nil || parent == [NSNull null] )
            continue;
        NSNumber *parentKey = [NSNumber numberWithLongLong: [parent longLongValue]];
        NSMutableArray *children = [childrenByParent objectForKey: parentKey];
        if ( children == nil )
        {
            children = [NSMutableArray array];
            [childrenByParent setObject: children forKey: parentKey];
        }
        [children addObject: row];
    }
    for ( NSDictionary *row in rows )
    {
        unsigned long long flags = [[row objectForKey: @"flags"] unsignedLongLongValue];
        if ( (flags & DIXNodeFlagDirectory) == 0 )
            continue;
        NSNumber *key = [NSNumber numberWithUnsignedLongLong: DIXTestNodeID(row)];
        NSArray *children = [childrenByParent objectForKey: key];
        XCTAssertEqual([[row objectForKey: @"child_count"] unsignedLongLongValue], (unsigned long long)[children count]);
        unsigned long long logical = 0;
        unsigned long long physical = 0;
        for ( NSDictionary *child in children )
        {
            logical += [[child objectForKey: @"logical_size"] unsignedLongLongValue];
            physical += [[child objectForKey: @"physical_size"] unsignedLongLongValue];
        }
        XCTAssertEqual([[row objectForKey: @"logical_size"] unsignedLongLongValue], logical, @"logical total for %@", [row objectForKey: @"path"]);
        XCTAssertEqual([[row objectForKey: @"physical_size"] unsignedLongLongValue], physical, @"physical total for %@", [row objectForKey: @"path"]);
    }
    XCTAssertEqual([[root objectForKey: @"logical_size"] unsignedLongLongValue], fileLogicalSum);
    XCTAssertEqual([[root objectForKey: @"physical_size"] unsignedLongLongValue], filePhysicalSum);
    XCTAssertEqual([[root objectForKey: @"child_count"] unsignedLongLongValue], (unsigned long long)[[childrenByParent objectForKey: [NSNumber numberWithUnsignedLongLong: 1]] count]);

    // Meta rows match result/root totals and next_id is above max node id.
    NSArray<NSDictionary *> *metaRows = DIXTestFetchRows(dbPath, @"SELECT key, value FROM meta;", nil);
    NSMutableDictionary<NSString *, NSString *> *meta = [NSMutableDictionary dictionary];
    for ( NSDictionary *metaRow in metaRows )
        [meta setObject: [metaRow objectForKey: @"value"] forKey: [metaRow objectForKey: @"key"]];
    XCTAssertEqualObjects([meta objectForKey: @"root_path"], rootPath);
    XCTAssertEqualObjects([meta objectForKey: @"root_id"], @"1");
    NSString *expectedTotalFiles = [NSString stringWithFormat: @"%llu", result.files];
    NSString *expectedTotalFolders = [NSString stringWithFormat: @"%llu", result.folders];
    NSString *expectedTotalBytes = [NSString stringWithFormat: @"%llu", result.bytes];
    XCTAssertEqualObjects([meta objectForKey: @"total_files"], expectedTotalFiles);
    XCTAssertEqualObjects([meta objectForKey: @"total_folders"], expectedTotalFolders);
    XCTAssertEqualObjects([meta objectForKey: @"total_bytes"], expectedTotalBytes);
    XCTAssertEqualObjects([meta objectForKey: @"scan_physical_size"], @"0");
    XCTAssertEqualObjects([meta objectForKey: @"scan_show_packages"], @"0");
    XCTAssertEqualObjects([meta objectForKey: @"schema_version"], @"1");
    XCTAssertNotNil([meta objectForKey: @"elapsed"]);
    XCTAssertNotEqual([[meta objectForKey: @"elapsed"] length], 0u);
    unsigned long long maxID = 0;
    for ( NSDictionary *row in rows )
        maxID = MAX(maxID, DIXTestNodeID(row));
    unsigned long long nextID = (unsigned long long)[[meta objectForKey: @"next_id"] longLongValue];
    XCTAssertGreaterThan(nextID, maxID);
    XCTAssertEqual(nextID, maxID + 1);

    // Root snapshot mirrors the root row and selected size mode.
    DIXNodeSnapshot *rootSnapshot = result.rootSnapshot;
    XCTAssertEqual(rootSnapshot.nodeID, 1);
    XCTAssertEqual(rootSnapshot.parentID, DIXInvalidNodeID);
    XCTAssertEqualObjects(rootSnapshot.name, [rootPath lastPathComponent]);
    XCTAssertEqualObjects(rootSnapshot.path, rootPath);
    XCTAssertEqualObjects(rootSnapshot.kindName, [root objectForKey: @"kind_name"]);
    XCTAssertTrue(rootSnapshot.isFolder);
    XCTAssertFalse(rootSnapshot.isPackage);
    XCTAssertFalse(rootSnapshot.isSpecialItem);
    XCTAssertEqual(rootSnapshot.flags, [[root objectForKey: @"flags"] unsignedLongLongValue]);
    XCTAssertEqual(rootSnapshot.logicalSize, [[root objectForKey: @"logical_size"] unsignedLongLongValue]);
    XCTAssertEqual(rootSnapshot.physicalSize, [[root objectForKey: @"physical_size"] unsignedLongLongValue]);
    XCTAssertEqual(rootSnapshot.sizeValue, rootSnapshot.logicalSize);
    XCTAssertEqual(rootSnapshot.childCount, [[root objectForKey: @"child_count"] unsignedLongLongValue]);
    XCTAssertEqual(rootSnapshot.packageAncestorID, DIXInvalidNodeID);
    XCTAssertFalse(rootSnapshot.insidePackage);
    XCTAssertEqual(rootSnapshot.type, DIXNodeTypeFile);
    XCTAssertEqualObjects([rootSnapshot size], [NSNumber numberWithUnsignedLongLong: rootSnapshot.sizeValue]);
    XCTAssertEqual(result.bytes, rootSnapshot.sizeValue);

    // Whole-root kind stats cover all-files and hidden-package modes.
    NSArray<NSDictionary *> *kindStats = DIXTestFetchRows(dbPath,
        @"SELECT kind_id, count_all, logical_all, physical_all, count_no_pkg, logical_no_pkg, physical_no_pkg FROM kind_stats;", nil);
    XCTAssertGreaterThan([kindStats count], 0u);
    NSMutableDictionary<NSNumber *, NSDictionary *> *statByKindID = [NSMutableDictionary dictionary];
    unsigned long long countAll = 0, logicalAll = 0, physicalAll = 0;
    unsigned long long countNoPkg = 0, logicalNoPkg = 0, physicalNoPkg = 0;
    for ( NSDictionary *stat in kindStats )
    {
        NSNumber *kindID = [NSNumber numberWithLongLong: [[stat objectForKey: @"kind_id"] longLongValue]];
        [statByKindID setObject: stat forKey: kindID];
        countAll += [[stat objectForKey: @"count_all"] unsignedLongLongValue];
        logicalAll += [[stat objectForKey: @"logical_all"] unsignedLongLongValue];
        physicalAll += [[stat objectForKey: @"physical_all"] unsignedLongLongValue];
        countNoPkg += [[stat objectForKey: @"count_no_pkg"] unsignedLongLongValue];
        logicalNoPkg += [[stat objectForKey: @"logical_no_pkg"] unsignedLongLongValue];
        physicalNoPkg += [[stat objectForKey: @"physical_no_pkg"] unsignedLongLongValue];
    }
    // My.app contains two files, so hidden-package mode has 9 outside files + package row = 10.
    XCTAssertEqual(countAll, 11ULL);
    XCTAssertEqual(logicalAll, fileLogicalSum);
    XCTAssertEqual(physicalAll, filePhysicalSum);
    XCTAssertEqual(countNoPkg, 10ULL);
    XCTAssertLessThan(countNoPkg, countAll);
    unsigned long long appLogical = [[app objectForKey: @"logical_size"] unsignedLongLongValue];
    unsigned long long appPhysical = [[app objectForKey: @"physical_size"] unsignedLongLongValue];
    unsigned long long plistLogical = [[plist objectForKey: @"logical_size"] unsignedLongLongValue];
    unsigned long long plistPhysical = [[plist objectForKey: @"physical_size"] unsignedLongLongValue];
    unsigned long long extraLogical = [[extra objectForKey: @"logical_size"] unsignedLongLongValue];
    unsigned long long extraPhysical = [[extra objectForKey: @"physical_size"] unsignedLongLongValue];
    XCTAssertGreaterThan(appLogical, plistLogical);
    XCTAssertEqual(appLogical, plistLogical + extraLogical);
    XCTAssertEqual(appPhysical, plistPhysical + extraPhysical);
    XCTAssertEqual(logicalNoPkg, outsidePackageLogicalSum + appLogical);
    XCTAssertEqual(physicalNoPkg, outsidePackagePhysicalSum + appPhysical);

    NSNumber *appKindID = [NSNumber numberWithLongLong: [[app objectForKey: @"kind_id"] longLongValue]];
    NSDictionary *appStat = [statByKindID objectForKey: appKindID];
    XCTAssertNotNil(appStat);
    XCTAssertEqual([[appStat objectForKey: @"count_all"] unsignedLongLongValue], 0ULL);
    XCTAssertEqual([[appStat objectForKey: @"count_no_pkg"] unsignedLongLongValue], 1ULL);
    XCTAssertEqual([[appStat objectForKey: @"logical_no_pkg"] unsignedLongLongValue], appLogical);
    XCTAssertEqual([[appStat objectForKey: @"physical_no_pkg"] unsignedLongLongValue], appPhysical);

    NSNumber *plistKindID = [NSNumber numberWithLongLong: [[plist objectForKey: @"kind_id"] longLongValue]];
    NSDictionary *plistStat = [statByKindID objectForKey: plistKindID];
    XCTAssertNotNil(plistStat);
    XCTAssertEqual([[plistStat objectForKey: @"count_no_pkg"] unsignedLongLongValue], 0ULL);
    XCTAssertGreaterThanOrEqual([[plistStat objectForKey: @"count_all"] unsignedLongLongValue], 1ULL);
    XCTAssertGreaterThanOrEqual([[plistStat objectForKey: @"logical_all"] unsignedLongLongValue], plistLogical);
    XCTAssertGreaterThanOrEqual([[plistStat objectForKey: @"physical_all"] unsignedLongLongValue], plistPhysical);

    NSNumber *extraKindID = [NSNumber numberWithLongLong: [[extra objectForKey: @"kind_id"] longLongValue]];
    NSDictionary *extraStat = [statByKindID objectForKey: extraKindID];
    XCTAssertNotNil(extraStat);
    XCTAssertEqual([[extraStat objectForKey: @"count_no_pkg"] unsignedLongLongValue], 0ULL);
    XCTAssertGreaterThanOrEqual([[extraStat objectForKey: @"count_all"] unsignedLongLongValue], 1ULL);
    XCTAssertGreaterThanOrEqual([[extraStat objectForKey: @"logical_all"] unsignedLongLongValue], extraLogical);
    XCTAssertGreaterThanOrEqual([[extraStat objectForKey: @"physical_all"] unsignedLongLongValue], extraPhysical);
}

- (void) testScannerUnknownUTIKindNameSharedAndRowParity
{
    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(result.rootSnapshot);

    NSString *dbPath = [databaseURL path];
    NSArray<NSDictionary *> *rows = DIXTestFetchRows(dbPath,
        @"SELECT n.id, n.path, n.kind_id, k.name AS kind_name FROM nodes n JOIN kinds k ON k.id = n.kind_id WHERE n.name LIKE '%.zzzzunknown' ORDER BY n.name;", nil);
    XCTAssertEqual([rows count], 2u);
    NSDictionary *first = [rows objectAtIndex: 0];
    NSDictionary *second = [rows objectAtIndex: 1];
    XCTAssertEqualObjects([first objectForKey: @"kind_id"], [second objectForKey: @"kind_id"]);
    NSString *kindName = [first objectForKey: @"kind_name"];
    XCTAssertTrue([kindName isKindOfClass: [NSString class]]);
    XCTAssertGreaterThan([kindName length], 0u);
    XCTAssertEqualObjects([second objectForKey: @"kind_name"], kindName);

    // The scanner keeps UTI/kind caches, not per-item URL/name caches.
    Ivar kindCacheIvar = class_getInstanceVariable([DIXSQLiteScanner class], "_kindIDByUTI");
    Ivar utiCacheIvar = class_getInstanceVariable([DIXSQLiteScanner class], "_utiCache");
    XCTAssertNotNil(kindCacheIvar);
    XCTAssertNotNil(utiCacheIvar);
    NSDictionary *kindCache = object_getIvar(scanner, kindCacheIvar);
    NSDictionary *utiCache = object_getIvar(scanner, utiCacheIvar);
    XCTAssertTrue([kindCache isKindOfClass: [NSDictionary class]]);
    XCTAssertTrue([utiCache isKindOfClass: [NSDictionary class]]);
    unsigned long long kindCount = (unsigned long long)DIXTestCount(dbPath, @"SELECT COUNT(*) FROM kinds;", nil);
    XCTAssertLessThanOrEqual([kindCache count], (NSUInteger)kindCount);
    XCTAssertLessThanOrEqual([utiCache count], (NSUInteger)kindCount);
}

- (void) testScannerExclusionsErrorsAndSkipCounts
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *skipDir = [_fixtureRoot stringByAppendingPathComponent: @"skipme"];
    [fm createDirectoryAtPath: [skipDir stringByAppendingPathComponent: @"nested"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [[@"skip" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [skipDir stringByAppendingPathComponent: @"nested/skip.txt"] atomically: NO];

    NSString *lockedPath = [_fixtureRoot stringByAppendingPathComponent: @"locked"];
    [fm createDirectoryAtPath: [lockedPath stringByAppendingPathComponent: @"deep"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [[@"locked" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [lockedPath stringByAppendingPathComponent: @"deep/file.txt"] atomically: NO];
    XCTAssertEqual(chmod([lockedPath fileSystemRepresentation], 0000), 0);

    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    scanner.excludedPatterns = @[ @"skipme" ];
    __block DIXScanProgress *lastProgress = nil;
    DIXScanResult *result = [scanner scanWithProgressHandler: ^(DIXScanProgress *progress) {
        [lastProgress release];
        lastProgress = [progress copy];
    }];
    XCTAssertNotNil(result);
    XCTAssertNotNil(result.rootSnapshot);
    XCTAssertFalse(result.failed);
    XCTAssertEqual(result.skippedCount, 1ULL);
    XCTAssertGreaterThanOrEqual(result.errorCount, 1ULL);
    XCTAssertEqual([lastProgress skippedCount], 1ULL);
    XCTAssertGreaterThanOrEqual([lastProgress errorCount], 1ULL);

    NSString *dbPath = [databaseURL path];
    NSArray<NSDictionary *> *nodeRows = DIXTestFetchRows(dbPath, @"SELECT id, parent_id, name, path, flags FROM nodes;", nil);
    for ( NSDictionary *row in nodeRows )
    {
        NSString *path = [row objectForKey: @"path"];
        XCTAssertFalse([path hasPrefix: skipDir], @"excluded subtree row inserted: %@", path);
    }
    NSArray<NSDictionary *> *skippedRows = DIXTestFetchRows(dbPath, @"SELECT path FROM skipped_paths;", nil);
    XCTAssertEqual([skippedRows count], 1u);
    XCTAssertEqualObjects([[skippedRows objectAtIndex: 0] objectForKey: @"path"], skipDir);

    NSArray<NSDictionary *> *errorRows = DIXTestFetchRows(dbPath, @"SELECT path, reason FROM scan_errors;", nil);
    NSDictionary *lockedError = DIXTestFindRow(errorRows, @"path", lockedPath);
    XCTAssertNotNil(lockedError);
    XCTAssertGreaterThan([[(NSString *)[lockedError objectForKey: @"reason"] description] length], 0u);

    NSDictionary *lockedRow = DIXTestFindRow(nodeRows, @"path", lockedPath);
    XCTAssertNotNil(lockedRow);
    unsigned long long lockedFlags = [[lockedRow objectForKey: @"flags"] unsignedLongLongValue];
    XCTAssertNotEqual((lockedFlags & DIXNodeFlagInaccessible), 0ULL);
    XCTAssertNotEqual((lockedFlags & DIXNodeFlagDirectory), 0ULL);

    XCTAssertNotNil(DIXTestFindRow(nodeRows, @"path", [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"]));
    XCTAssertNotNil(DIXTestFindRow(nodeRows, @"path", [_fixtureRoot stringByAppendingPathComponent: @"top.txt"]));

    chmod([lockedPath fileSystemRepresentation], 0755);
    [lastProgress release];
}

- (void) testScannerProgressPhasesAndCancellation
{
    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    NSMutableArray<DIXScanProgress *> *events = [NSMutableArray array];
    DIXScanResult *result = [scanner scanWithProgressHandler: ^(DIXScanProgress *progress) {
        [events addObject: [[progress copy] autorelease]];
    }];
    XCTAssertNotNil(result);
    XCTAssertFalse(result.cancelled);
    XCTAssertGreaterThanOrEqual([events count], 2u);
    DIXScanProgress *first = [events firstObject];
    DIXScanProgress *last = [events lastObject];
    XCTAssertEqual(first.phase, DIXScanPhasePreparing);
    XCTAssertEqualObjects(first.path, _fixtureRoot);
    XCTAssertEqual(last.phase, DIXScanPhaseFinished);
    XCTAssertEqual(last.files, result.files);
    XCTAssertEqual(last.folders, result.folders);
    XCTAssertEqual(last.skippedCount, result.skippedCount);
    XCTAssertEqual(last.errorCount, result.errorCount);
    XCTAssertNotNil(last.path);
    XCTAssertGreaterThanOrEqual(last.elapsed, 0.0);
    XCTAssertEqualObjects([[scanner latestProgress] path], [last path]);

    DIXScanPhase previousPhase = DIXScanPhasePreparing;
    unsigned long long previousFiles = 0, previousFolders = 0, previousBytes = 0;
    BOOL sawEnumerating = NO, sawClassifying = NO;
    for ( DIXScanProgress *event in events )
    {
        XCTAssertGreaterThanOrEqual(event.phase, previousPhase);
        XCTAssertGreaterThanOrEqual(event.files, previousFiles);
        XCTAssertGreaterThanOrEqual(event.folders, previousFolders);
        XCTAssertGreaterThanOrEqual(event.bytes, previousBytes);
        XCTAssertGreaterThanOrEqual(event.elapsed, 0.0);
        if ( event.phase == DIXScanPhaseEnumerating ) sawEnumerating = YES;
        if ( event.phase == DIXScanPhaseClassifying ) sawClassifying = YES;
        previousPhase = event.phase;
        previousFiles = event.files;
        previousFolders = event.folders;
        previousBytes = event.bytes;
    }
    XCTAssertTrue(sawEnumerating);
    XCTAssertTrue(sawClassifying);

    // Pre-cancelled scan cleans up its temp DB directory and returns no root snapshot.
    NSURL *preCancelDB = [self newDatabaseURL];
    NSURL *preCancelDir = [preCancelDB URLByDeletingLastPathComponent];
    DIXSQLiteScanner *preCancelled = [self scannerWithDatabaseURL: preCancelDB usePhysicalSize: NO showPackageContents: NO];
    NSMutableArray<DIXScanProgress *> *preEvents = [NSMutableArray array];
    [preCancelled requestCancel];
    XCTAssertTrue([preCancelled isCancelled]);
    DIXScanResult *preResult = [preCancelled scanWithProgressHandler: ^(DIXScanProgress *progress) {
        [preEvents addObject: [[progress copy] autorelease]];
    }];
    XCTAssertTrue(preResult.cancelled);
    XCTAssertNil(preResult.rootSnapshot);
    XCTAssertNil(preResult.databaseURL);
    XCTAssertEqual([[preEvents lastObject] phase], DIXScanPhaseCancelled);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: [preCancelDir path]]);

    // Mid-scan cancellation requested from an Enumerating progress callback.
    NSURL *midCancelDB = [self newDatabaseURL];
    NSURL *midCancelDir = [midCancelDB URLByDeletingLastPathComponent];
    DIXSQLiteScanner *midScanner = [self scannerWithDatabaseURL: midCancelDB usePhysicalSize: NO showPackageContents: NO];
    __block BOOL requested = NO;
    NSMutableArray<DIXScanProgress *> *midEvents = [NSMutableArray array];
    DIXScanResult *midResult = [midScanner scanWithProgressHandler: ^(DIXScanProgress *progress) {
        [midEvents addObject: [[progress copy] autorelease]];
        if ( !requested && progress.phase == DIXScanPhaseEnumerating && (progress.files + progress.folders) >= 1 )
        {
            requested = YES;
            [midScanner requestCancel];
        }
    }];
    XCTAssertTrue(requested);
    XCTAssertTrue(midResult.cancelled);
    XCTAssertNil(midResult.rootSnapshot);
    XCTAssertNil(midResult.databaseURL);
    XCTAssertEqual([[midEvents lastObject] phase], DIXScanPhaseCancelled);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: [midCancelDir path]]);
}

- (void) testScannerSQLSpecialCharactersAndUnicode
{
    NSArray<NSString *> *names = @[ @"quote's.txt", @"percent%_under.txt", @"double\"quote.txt",
                                    @"line\nbreak.txt", @"semi;drop--.txt",
                                    @"cafe\u0301-nfd.txt", @"caf\u00e9-nfc.txt" ];
    for ( NSString *name in names )
    {
        NSData *data = [name dataUsingEncoding: NSUTF8StringEncoding];
        NSString *path = [_fixtureRoot stringByAppendingPathComponent: name];
        XCTAssertTrue(DIXTestWriteFile(path, data), @"write %@", name);
    }

    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(result.rootSnapshot);
    XCTAssertFalse(result.failed);

    NSString *dbPath = [databaseURL path];
    NSArray<NSDictionary *> *rows = DIXTestFetchRows(dbPath, @"SELECT name, path, logical_size FROM nodes;", nil);
    for ( NSString *name in names )
    {
        NSString *fullPath = [_fixtureRoot stringByAppendingPathComponent: name];
        NSDictionary *row = DIXTestFindRow(rows, @"path", fullPath);
        XCTAssertNotNil(row, @"missing special row %@", name);
        XCTAssertEqualObjects([row objectForKey: @"name"], name);
        XCTAssertEqualObjects([row objectForKey: @"path"], fullPath);

        NSArray *boundRows = DIXTestFetchRows(dbPath, @"SELECT id FROM nodes WHERE path = ?;", @[ fullPath ]);
        XCTAssertEqual([boundRows count], 1u, @"bound path lookup for %@", name);

        struct stat st;
        XCTAssertEqual(lstat([fullPath fileSystemRepresentation], &st), 0);
        XCTAssertEqual([[row objectForKey: @"logical_size"] unsignedLongLongValue], (unsigned long long)st.st_size);
    }

    XCTAssertEqual(DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil),
                   DIXTestCount(dbPath, @"SELECT COUNT(DISTINCT path) FROM nodes;", nil));
    // Unique index must reject a duplicate path insert.
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open_v2([dbPath fileSystemRepresentation], &db, SQLITE_OPEN_READWRITE, NULL), SQLITE_OK);
    sqlite3_stmt *stmt = NULL;
    XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO nodes (parent_id,name,path,kind_id,flags,logical_size,physical_size) VALUES (1,'dup',?,1,0,0,0);", -1, &stmt, NULL), SQLITE_OK);
    XCTAssertTrue(DIXTestBindArguments(stmt, @[ [_fixtureRoot stringByAppendingPathComponent: [names objectAtIndex: 0]] ]));
    XCTAssertNotEqual(sqlite3_step(stmt), SQLITE_DONE);
    sqlite3_finalize(stmt);
    sqlite3_close(db);
}

- (void) testScannerDatabaseCleanupOnCancelAndFailure
{
    // Temp directory helpers are safe and idempotent.
    NSError *error = nil;
    NSURL *dir = DIXCreateTemporaryScanDirectoryURL(&error);
    XCTAssertNotNil(dir);
    XCTAssertNil(error);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: [dir path]]);
    DIXRemoveTempScanDirectory(dir);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: [dir path]]);
    DIXRemoveTempScanDirectory(dir);
    DIXRemoveTempScanDirectory(nil);
    DIXRemoveTempScanDirectory([NSURL fileURLWithPath: @"/nonexistent-dix-temp-dir"]);

    // Cancelled scan.
    NSURL *cancelDB = [self newDatabaseURL];
    NSURL *cancelDir = [cancelDB URLByDeletingLastPathComponent];
    DIXSQLiteScanner *cancelScanner = [self scannerWithDatabaseURL: cancelDB usePhysicalSize: NO showPackageContents: NO];
    [cancelScanner requestCancel];
    DIXScanResult *cancelResult = [cancelScanner scanWithProgressHandler: nil];
    XCTAssertTrue(cancelResult.cancelled);
    XCTAssertNil(cancelResult.rootSnapshot);
    XCTAssertNil(cancelResult.databaseURL);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: [cancelDir path]]);

    // Failure: database URL points at a directory, so SQLite cannot open it.
    NSURL *failDir = nil;
    {
        NSError *createError = nil;
        failDir = DIXCreateTemporaryScanDirectoryURL(&createError);
        XCTAssertNotNil(failDir);
        if ( failDir != nil )
            [_tempScanDirs addObject: failDir];
    }
    NSURL *blockedDB = [failDir URLByAppendingPathComponent: @"blocked.sqlite"];
    XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath: [blockedDB path]
                                             withIntermediateDirectories: YES attributes: nil error: NULL]);
    DIXSQLiteScanner *failScanner = [self scannerWithDatabaseURL: blockedDB usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *failResult = [failScanner scanWithProgressHandler: nil];
    XCTAssertTrue(failResult.failed);
    XCTAssertFalse(failResult.cancelled);
    XCTAssertNil(failResult.rootSnapshot);
    XCTAssertNil(failResult.databaseURL);
    XCTAssertGreaterThan([[(NSString *)[failResult failureReason] description] length], 0u);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: [failDir path]]);
}

- (void) testScannerMemoryBudget
{
    // Gated benchmark: run locally and in CI by setting DIX_RUN_MEMORY_BENCHMARK=1
    // (optionally DIX_BENCHMARK_FILES to override the default 50,000 files).
    if ( getenv( "DIX_RUN_MEMORY_BENCHMARK" ) == NULL )
        return;

    NSUInteger totalFiles = 50000;
    const char *envFiles = getenv( "DIX_BENCHMARK_FILES" );
    if ( envFiles != NULL && strtoul( envFiles, NULL, 10 ) > 0 )
        totalFiles = strtoul( envFiles, NULL, 10 );
    NSUInteger dirs = MIN( (NSUInteger)50, totalFiles );
    NSUInteger perDir = totalFiles / dirs;
    NSUInteger actualFiles = dirs * perDir;
    NSString *benchPath = [_fixtureRoot stringByAppendingPathComponent: @"membench"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: benchPath withIntermediateDirectories: YES attributes: nil error: NULL];
    const char *exts[] = { "txt", "d", "zzzzunknown", "o", "json" };

    NSAutoreleasePool *generationPool = [[NSAutoreleasePool alloc] init];
    for ( NSUInteger d = 0; d < dirs; d++ )
    {
        NSString *dirPath = [benchPath stringByAppendingPathComponent: [NSString stringWithFormat: @"d%02lu", (unsigned long)d]];
        [fm createDirectoryAtPath: dirPath withIntermediateDirectories: YES attributes: nil error: NULL];
        const char *dirRep = [dirPath fileSystemRepresentation];
        for ( NSUInteger i = 0; i < perDir; i++ )
        {
            char filePath[PATH_MAX];
            snprintf( filePath, sizeof(filePath), "%s/f%05lu.%s", dirRep, (unsigned long)i, exts[i % 5] );
            int fd = open( filePath, O_CREAT | O_WRONLY | O_TRUNC, 0644 );
            if ( fd >= 0 )
            {
                write( fd, "x", 1 );
                close( fd );
            }
        }
    }
    [generationPool drain];

    // Warm up one-time UTI/LaunchServices caches on the small fixture before measuring.
    NSURL *warmDB = [self newDatabaseURL];
    DIXSQLiteScanner *warmScanner = [self scannerWithDatabaseURL: warmDB usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *warmResult = [warmScanner scanWithProgressHandler: nil];
    XCTAssertNotNil(warmResult.rootSnapshot);
    DIXRemoveTempScanDirectory([warmDB URLByDeletingLastPathComponent]);

    NSURL *databaseURL = [self newDatabaseURL];
    NSUInteger totalItems = actualFiles + dirs; // root + dirs + files (progress folders excludes root)
    uint64_t footprintBefore = DIXTestPhysicalFootprint();
    malloc_statistics_t mallocBefore = {0};
    malloc_zone_statistics(malloc_default_zone(), &mallocBefore);

    NSAutoreleasePool *scanPool = [[NSAutoreleasePool alloc] init];
    DIXSQLiteScanner *scanner = [[DIXSQLiteScanner alloc] initWithRootURL: [NSURL fileURLWithPath: benchPath]
                                                          usePhysicalSize: NO
                                                       showPackageContents: NO
                                                              databaseURL: databaseURL];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    DIXScanResult *result = [[scanner scanWithProgressHandler: nil] retain];
    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - start;
    XCTAssertNotNil(result.rootSnapshot);
    XCTAssertFalse(result.failed);
    XCTAssertFalse(result.cancelled);
    XCTAssertEqual((NSUInteger)result.files, actualFiles);
    XCTAssertEqual((NSUInteger)result.folders, dirs);

    uint64_t footprintAfter = DIXTestPhysicalFootprint();
    malloc_statistics_t mallocAfter = {0};
    malloc_zone_statistics(malloc_default_zone(), &mallocAfter);
    uint64_t footprintDelta = footprintAfter > footprintBefore ? footprintAfter - footprintBefore : 0;
    uint64_t mallocDelta = mallocAfter.size_in_use > mallocBefore.size_in_use
                         ? mallocAfter.size_in_use - mallocBefore.size_in_use : 0;
    double bytesPerItem = (double)mallocDelta / (double)totalItems;
    NSLog(@"DIXSQLiteScannerMemory items=%lu live=%.1fMB (%.1f B/item) footprint_delta=%.1fMB (%.1f B/item) elapsed=%.3fs",
          (unsigned long)totalItems, mallocDelta / (1024.0 * 1024.0), bytesPerItem,
          footprintDelta / (1024.0 * 1024.0), (double)footprintDelta / (double)totalItems, elapsed);
    // Measured on APFS: ~1.2 B/item at 50k files and ~0.3 B/item at 100k files.
    // The legacy FSItem tree retained ~121 B/item, so a 16 B/item bound leaves
    // ample allocator/system headroom while catching a regression back to a
    // per-item object graph that scales linearly with the scan.
    XCTAssertLessThan( bytesPerItem, 16.0,
                       @"SQLite scanner live memory regressed (%.1f B/item; budget 16 B/item)",
                       bytesPerItem );

    [result release];
    [scanner release];
    [scanPool drain];
    DIXRemoveTempScanDirectory([databaseURL URLByDeletingLastPathComponent]);
}

- (void) testNodeSnapshotEqualityHashAndCopy
{
    DIXNodeSnapshot *original = DIXTestFileSnapshot(42, 1, @"a.txt", @"/tmp/a.txt", @"Text", DIXNodeFlagDirectory,
                                                    10, 4096, 4096, 2, 0, NO, @"/tmp");
    DIXNodeSnapshot *sameIdentity = DIXTestFileSnapshot(42, 1, @"renamed.txt", @"/tmp/renamed.txt", @"Other", 0,
                                                        99, 8192, 99, 0, 7, YES, nil);
    DIXNodeSnapshot *otherIdentity = DIXTestFileSnapshot(43, 1, @"b.txt", @"/tmp/b.txt", @"Text", 0,
                                                         10, 4096, 4096, 0, 0, NO, nil);
    XCTAssertEqualObjects(original, sameIdentity);
    XCTAssertEqual([original hash], [sameIdentity hash]);
    XCTAssertNotEqualObjects(original, otherIdentity);
    XCTAssertNotEqualObjects(original, @"not a snapshot");

    DIXNodeSnapshot *copy = [[original copy] autorelease];
    XCTAssertTrue(copy == original, @"immutable snapshots copy by retaining self");
    XCTAssertEqualObjects(copy, original);
    XCTAssertEqual([copy hash], [original hash]);

    // Special free/other-space identity uses fixed node IDs, so it remains
    // equal regardless of parent/size. Placeholder/aggregate rows use unique
    // negative node IDs and are equal only for the same type + node ID.
    DIXNodeSnapshot *free1 = [DIXNodeSnapshot freeSpaceItemForParentID: 1 size: 100];
    DIXNodeSnapshot *free2 = [DIXNodeSnapshot specialItemWithType: DIXNodeTypeFreeSpace parentID: 9 size: 999];
    DIXNodeSnapshot *other1 = [DIXNodeSnapshot otherSpaceItemForParentID: 1 size: 100];
    DIXNodeSnapshot *other2 = [DIXNodeSnapshot specialItemWithType: DIXNodeTypeOtherSpace parentID: 9 size: 999];
    XCTAssertEqualObjects(free1, free2);
    XCTAssertEqual([free1 hash], [free2 hash]);
    XCTAssertEqualObjects(other1, other2);
    XCTAssertEqual([other1 hash], [other2 hash]);
    XCTAssertNotEqualObjects(free1, other1);
    XCTAssertNotEqualObjects(free1, original);

    DIXNodeSnapshot *placeholder1 = [DIXNodeSnapshot placeholderWithNodeID: -1001 parentID: 1 name: @"Loading 1..."];
    DIXNodeSnapshot *placeholder1SameID = [DIXNodeSnapshot placeholderWithNodeID: -1001 parentID: 2 name: @"Loading 2..."];
    DIXNodeSnapshot *placeholder2 = [DIXNodeSnapshot placeholderWithNodeID: -1002 parentID: 2 name: @"Loading 2..."];
    XCTAssertEqualObjects(placeholder1, placeholder1SameID);
    XCTAssertEqual([placeholder1 hash], [placeholder1SameID hash]);
    XCTAssertNotEqualObjects(placeholder1, placeholder2);
    XCTAssertNotEqualObjects(placeholder1, free1);
    XCTAssertNotEqualObjects(placeholder1, original);

    DIXNodeSnapshot *aggregate1 = [DIXNodeSnapshot aggregateWithNodeID: -2001 parentID: 1 name: @"10 smaller items" size: 500 childCount: 10];
    DIXNodeSnapshot *aggregate1SameID = [DIXNodeSnapshot aggregateWithNodeID: -2001 parentID: 2 name: @"5 smaller items" size: 50 childCount: 5];
    DIXNodeSnapshot *aggregate2 = [DIXNodeSnapshot aggregateWithNodeID: -2002 parentID: 2 name: @"5 smaller items" size: 50 childCount: 5];
    XCTAssertEqualObjects(aggregate1, aggregate1SameID);
    XCTAssertEqual([aggregate1 hash], [aggregate1SameID hash]);
    XCTAssertNotEqualObjects(aggregate1, aggregate2);
    XCTAssertNotEqualObjects(aggregate1, placeholder1);
    XCTAssertNotEqualObjects(aggregate1, free1);

    // Same node ID but different type is not equal.
    DIXNodeSnapshot *sameIDPlaceholder = [DIXNodeSnapshot placeholderWithNodeID: -2001 parentID: 1 name: @"placeholder"];
    XCTAssertNotEqualObjects(sameIDPlaceholder, aggregate1);
}

- (void) testNodeSnapshotPathAncestryHelpers
{
    DIXNodeSnapshot *root = DIXTestFileSnapshot(1, DIXInvalidNodeID, @"/", @"/", @"Folder", DIXNodeFlagDirectory,
                                                 0, 0, 0, 1, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *foo = DIXTestFileSnapshot(2, 1, @"foo", @"/tmp/foo", @"Folder", DIXNodeFlagDirectory,
                                               0, 0, 0, 2, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *bar = DIXTestFileSnapshot(3, 2, @"bar", @"/tmp/foo/bar", @"Folder", DIXNodeFlagDirectory,
                                               0, 0, 0, 1, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *baz = DIXTestFileSnapshot(4, 3, @"baz", @"/tmp/foo/bar/baz", @"Data", 0,
                                               0, 0, 0, 0, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *prefixSibling = DIXTestFileSnapshot(5, 1, @"foobar", @"/tmp/foobar", @"Folder", DIXNodeFlagDirectory,
                                                         0, 0, 0, 0, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *fooSamePath = DIXTestFileSnapshot(6, 1, @"foo", @"/tmp/foo", @"Folder", DIXNodeFlagDirectory,
                                                       0, 0, 0, 0, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *emptyPath = DIXTestFileSnapshot(7, 1, @"", @"", @"Folder", DIXNodeFlagDirectory,
                                                     0, 0, 0, 0, DIXInvalidNodeID, NO, nil);
    DIXNodeSnapshot *trailingBar = DIXTestFileSnapshot(8, 2, @"bar", @"/tmp/foo/bar/", @"Folder", DIXNodeFlagDirectory,
                                                       0, 0, 0, 0, DIXInvalidNodeID, NO, nil);

    XCTAssertFalse([foo isDescendantOfSnapshot: nil]);
    XCTAssertFalse([foo isDescendantOfSnapshot: foo]);
    XCTAssertFalse([foo isDescendantOfSnapshot: fooSamePath]);
    XCTAssertTrue([bar isDescendantOfSnapshot: foo]);
    XCTAssertTrue([baz isDescendantOfSnapshot: foo]);
    XCTAssertTrue([baz isDescendantOfSnapshot: bar]);
    XCTAssertFalse([foo isDescendantOfSnapshot: bar]);
    XCTAssertFalse([prefixSibling isDescendantOfSnapshot: foo]);
    XCTAssertFalse([foo isDescendantOfSnapshot: prefixSibling]);
    XCTAssertTrue([foo isDescendantOfSnapshot: root]);
    XCTAssertTrue([baz isDescendantOfSnapshot: root]);
    XCTAssertFalse([root isDescendantOfSnapshot: root]);
    XCTAssertFalse([emptyPath isDescendantOfSnapshot: root]);
    XCTAssertTrue([trailingBar isDescendantOfSnapshot: foo]);

    XCTAssertFalse([foo isDescendantOfPath: nil]);
    XCTAssertFalse([foo isDescendantOfPath: @""]);
    XCTAssertFalse([foo isDescendantOfPath: @"/tmp/foo"]);
    XCTAssertFalse([foo isDescendantOfPath: @"/tmp/foo/"]);
    XCTAssertTrue([bar isDescendantOfPath: @"/tmp/foo"]);
    XCTAssertTrue([bar isDescendantOfPath: @"/tmp/foo/"]);
    XCTAssertTrue([baz isDescendantOfPath: @"/tmp/foo"]);
    XCTAssertTrue([baz isDescendantOfPath: @"/tmp/foo/bar"]);
    XCTAssertFalse([prefixSibling isDescendantOfPath: @"/tmp/foo"]);
    XCTAssertTrue([foo isDescendantOfPath: @"/"]);
    XCTAssertTrue([baz isDescendantOfPath: @"/"]);
    XCTAssertFalse([root isDescendantOfPath: @"/"]);
    XCTAssertTrue([foo isDescendantOfPath: @"///"]);
    XCTAssertFalse([emptyPath isDescendantOfPath: @"/"]);
}

- (void) testNodeSnapshotSpecialPlaceholderAndAggregateFactories
{
    DIXNodeSnapshot *free = [DIXNodeSnapshot freeSpaceItemForParentID: 7 size: 12345];
    XCTAssertEqual(free.nodeID, DIXFreeSpaceNodeID);
    XCTAssertEqual(free.parentID, 7);
    XCTAssertEqual(free.type, DIXNodeTypeFreeSpace);
    XCTAssertTrue(free.isSpecialItem);
    XCTAssertFalse(free.isPlaceholder);
    XCTAssertFalse(free.isFolder);
    XCTAssertFalse(free.isPackage);
    XCTAssertFalse(free.isAlias);
    XCTAssertFalse(free.isInaccessible);
    XCTAssertEqual(free.sizeValue, 12345ULL);
    XCTAssertEqual(free.logicalSize, 12345ULL);
    XCTAssertEqual(free.physicalSize, 12345ULL);
    XCTAssertEqualObjects([free size], [NSNumber numberWithUnsignedLongLong: 12345ULL]);
    XCTAssertEqual(free.childCount, 0u);
    XCTAssertEqual(free.flags, 0);
    XCTAssertEqual(free.packageAncestorID, DIXInvalidNodeID);
    XCTAssertFalse(free.insidePackage);
    XCTAssertGreaterThan([[free displayName] length], 0u);
    XCTAssertEqualObjects([free displayPath], [free displayName]);
    XCTAssertEqualObjects([free displayFolderName], @"");
    XCTAssertNil([free fileURL]);
    XCTAssertNil([free iconWithSize: 16]);

    DIXNodeSnapshot *other = [DIXNodeSnapshot otherSpaceItemForParentID: 8 size: 54321];
    XCTAssertEqual(other.nodeID, DIXOtherSpaceNodeID);
    XCTAssertEqual(other.parentID, 8);
    XCTAssertEqual(other.type, DIXNodeTypeOtherSpace);
    XCTAssertTrue(other.isSpecialItem);
    XCTAssertGreaterThan([[other displayName] length], 0u);
    XCTAssertNotEqualObjects([other displayName], [free displayName]);
    XCTAssertEqual(other.sizeValue, 54321ULL);
    XCTAssertNil([other fileURL]);

    DIXNodeSnapshot *placeholder = [DIXNodeSnapshot placeholderWithNodeID: -1001 parentID: 7 name: @"Loading..."];
    XCTAssertEqual(placeholder.nodeID, -1001);
    XCTAssertEqual(placeholder.parentID, 7);
    XCTAssertEqual(placeholder.type, DIXNodeTypePlaceholder);
    XCTAssertTrue(placeholder.isPlaceholder);
    XCTAssertTrue(placeholder.isSpecialItem);
    XCTAssertFalse(placeholder.isFolder);
    XCTAssertFalse(placeholder.isPackage);
    XCTAssertFalse(placeholder.isAlias);
    XCTAssertFalse(placeholder.isInaccessible);
    XCTAssertEqualObjects(placeholder.name, @"Loading...");
    XCTAssertEqualObjects([placeholder displayName], @"Loading...");
    XCTAssertEqualObjects([placeholder displayPath], @"Loading...");
    XCTAssertEqualObjects([placeholder displayFolderName], @"");
    XCTAssertEqual(placeholder.sizeValue, 0ULL);
    XCTAssertEqualObjects([placeholder size], [NSNumber numberWithUnsignedLongLong: 0ULL]);
    XCTAssertEqual(placeholder.childCount, 0u);
    XCTAssertNil([placeholder fileURL]);

    DIXNodeSnapshot *aggregate = [DIXNodeSnapshot aggregateWithNodeID: -2001 parentID: 7 name: @"12 smaller items" size: 999 childCount: 12];
    XCTAssertEqual(aggregate.nodeID, -2001);
    XCTAssertEqual(aggregate.parentID, 7);
    XCTAssertEqual(aggregate.type, DIXNodeTypeAggregate);
    XCTAssertTrue(aggregate.isSpecialItem);
    XCTAssertFalse(aggregate.isPlaceholder);
    XCTAssertFalse(aggregate.isFolder);
    XCTAssertEqualObjects([aggregate displayName], @"12 smaller items");
    XCTAssertEqualObjects([aggregate displayPath], @"12 smaller items");
    XCTAssertEqualObjects([aggregate displayFolderName], @"");
    XCTAssertEqual(aggregate.sizeValue, 999ULL);
    XCTAssertEqual(aggregate.logicalSize, 999ULL);
    XCTAssertEqual(aggregate.physicalSize, 999ULL);
    XCTAssertEqualObjects([aggregate size], [NSNumber numberWithUnsignedLongLong: 999ULL]);
    XCTAssertEqual(aggregate.childCount, 12u);
    XCTAssertNil([aggregate fileURL]);
}

- (void) testNodeSnapshotFlagsSizeFileURLAndIcons
{
    NSString *aPath = [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"];
    NSString *bPath = [_fixtureRoot stringByAppendingPathComponent: @"top.txt"];
    DIXNodeFlags allFlags = DIXNodeFlagDirectory | DIXNodeFlagPackage | DIXNodeFlagAlias | DIXNodeFlagInaccessible;
    DIXNodeSnapshot *item = DIXTestFileSnapshot(10, 1, @"a.txt", aPath, @"Text", allFlags,
                                                5, 4096, 8192, 3, 9, YES, _fixtureRoot);
    XCTAssertEqual(item.nodeID, 10);
    XCTAssertEqual(item.parentID, 1);
    XCTAssertEqualObjects(item.name, @"a.txt");
    XCTAssertEqualObjects(item.path, aPath);
    XCTAssertEqualObjects(item.kindName, @"Text");
    XCTAssertEqual(item.flags, allFlags);
    XCTAssertTrue(item.isFolder);
    XCTAssertTrue(item.isPackage);
    XCTAssertTrue(item.isAlias);
    XCTAssertTrue(item.isInaccessible);
    XCTAssertFalse(item.isSpecialItem);
    XCTAssertFalse(item.isPlaceholder);
    XCTAssertEqual(item.logicalSize, 5ULL);
    XCTAssertEqual(item.physicalSize, 4096ULL);
    XCTAssertEqual(item.sizeValue, 8192ULL);
    XCTAssertEqualObjects([item size], [NSNumber numberWithUnsignedLongLong: 8192ULL]);
    XCTAssertEqual(item.childCount, 3u);
    XCTAssertEqual(item.packageAncestorID, 9);
    XCTAssertTrue(item.insidePackage);
    XCTAssertEqualObjects(item.rootPath, _fixtureRoot);
    XCTAssertEqual(item.type, DIXNodeTypeFile);

    NSURL *url = [item fileURL];
    XCTAssertNotNil(url);
    XCTAssertTrue([url isFileURL]);
    XCTAssertEqualObjects([url path], aPath);
    XCTAssertGreaterThan([[item displayName] length], 0u);

    DIXNodeSnapshot *plain = DIXTestFileSnapshot(11, 1, @"top.txt", bPath, @"Text", 0,
                                                 0, 0, 0, 0, 0, NO, nil);
    XCTAssertFalse(plain.isFolder);
    XCTAssertFalse(plain.isPackage);
    XCTAssertFalse(plain.isAlias);
    XCTAssertFalse(plain.isInaccessible);
    XCTAssertEqualObjects([plain fileURL], [NSURL fileURLWithPath: bPath]);
    XCTAssertNil(plain.rootPath);

    // Shared standard icon cache keyed by kind + size.
    DIXNodeSnapshot *aSnapshot = DIXTestFileSnapshot(20, 1, @"a.txt", aPath, @"Text", 0, 5, 4096, 8192, 0, 0, NO, _fixtureRoot);
    DIXNodeSnapshot *bSnapshot = DIXTestFileSnapshot(21, 1, @"top.txt", bPath, @"Text", 0, 3, 4096, 4096, 0, 0, NO, _fixtureRoot);
    NSImage *iconA16 = [aSnapshot iconWithSize: 16];
    NSImage *iconB16 = [bSnapshot iconWithSize: 16];
    XCTAssertNotNil(iconA16);
    XCTAssertNotNil(iconB16);
    XCTAssertEqual(iconA16, iconB16);
    XCTAssertNotEqual(iconA16, [aSnapshot iconWithSize: 32]);
}

- (BOOL) renameKindOfRelativePath: (NSString *) relativePath
                       toKindName: (NSString *) newKindName
                     databasePath: (NSString *) databasePath
{
    sqlite3 *db = NULL;
    if ( sqlite3_open_v2([databasePath fileSystemRepresentation], &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK )
        return NO;
    BOOL ok = NO;
    NSString *fullPath = [_fixtureRoot stringByAppendingPathComponent: relativePath];
    sqlite3_stmt *selectStmt = NULL;
    if ( sqlite3_prepare_v2(db, "SELECT kind_id FROM nodes WHERE path = ?;", -1, &selectStmt, NULL) == SQLITE_OK )
    {
        DIXTestBindArguments(selectStmt, @[ fullPath ]);
        if ( sqlite3_step(selectStmt) == SQLITE_ROW )
        {
            int64_t kindID = sqlite3_column_int64(selectStmt, 0);
            sqlite3_stmt *updateStmt = NULL;
            if ( sqlite3_prepare_v2(db, "UPDATE kinds SET name = ? WHERE id = ?;", -1, &updateStmt, NULL) == SQLITE_OK )
            {
                DIXTestBindArguments(updateStmt, @[ newKindName, [NSNumber numberWithLongLong: kindID] ]);
                ok = sqlite3_step(updateStmt) == SQLITE_DONE;
                sqlite3_finalize(updateStmt);
            }
        }
        sqlite3_finalize(selectStmt);
    }
    sqlite3_close(db);
    return ok;
}

- (void) testStoreFetchNodeAndChildrenPaging
{
    NSURL *databaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dbPath = [databaseURL path];
    DIXQueryToken *token = [store newQueryToken];
    DIXViewOptions logicalHidden = DIXViewOptionsMake(NO, NO);
    DIXViewOptions physicalHidden = DIXViewOptionsMake(YES, NO);
    DIXViewOptions logicalShown = DIXViewOptionsMake(NO, YES);

    NSArray *rows = DIXTestFetchRows(dbPath,
        @"SELECT id, parent_id, path, logical_size, physical_size, flags, child_count FROM nodes;", nil);
    NSDictionary *rootRow = DIXTestFindRow(rows, @"path", _fixtureRoot);
    NSDictionary *topRow = DIXTestFindRow(rows, @"path", [_fixtureRoot stringByAppendingPathComponent: @"top.txt"]);
    NSDictionary *appRow = DIXTestFindRow(rows, @"path", [_fixtureRoot stringByAppendingPathComponent: @"My.app"]);
    NSDictionary *subRow = DIXTestFindRow(rows, @"path", [_fixtureRoot stringByAppendingPathComponent: @"sub"]);
    XCTAssertNotNil(rootRow);
    XCTAssertNotNil(topRow);
    XCTAssertNotNil(appRow);
    XCTAssertNotNil(subRow);

    DIXNodeSnapshot *root = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: DIXRootNodeID options: logicalHidden token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(root);
    XCTAssertEqual(root.nodeID, DIXRootNodeID);
    XCTAssertEqual(root.parentID, DIXInvalidNodeID);
    XCTAssertEqualObjects(root.path, _fixtureRoot);
    XCTAssertEqualObjects(root.rootPath, _fixtureRoot);
    XCTAssertTrue(root.isFolder);
    XCTAssertFalse(root.isPackage);
    XCTAssertEqual(root.childCount, [[rootRow objectForKey: @"child_count"] unsignedLongLongValue]);
    XCTAssertEqual(root.sizeValue, [[rootRow objectForKey: @"logical_size"] unsignedLongLongValue]);
    XCTAssertEqualObjects([root displayFolderName], @"");

    DIXNodeID topID = (DIXNodeID)[[topRow objectForKey: @"id"] longLongValue];
    DIXNodeSnapshot *topLogical = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: topID options: logicalHidden token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(topLogical);
    XCTAssertEqual(topLogical.sizeValue, [[topRow objectForKey: @"logical_size"] unsignedLongLongValue]);
    XCTAssertEqual(topLogical.logicalSize, topLogical.sizeValue);
    XCTAssertEqualObjects(topLogical.rootPath, _fixtureRoot);
    XCTAssertEqual(topLogical.parentID, DIXRootNodeID);

    DIXNodeSnapshot *topPhysical = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: topID options: physicalHidden token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(topPhysical);
    XCTAssertEqual(topPhysical.sizeValue, [[topRow objectForKey: @"physical_size"] unsignedLongLongValue]);
    XCTAssertEqual(topPhysical.physicalSize, topPhysical.sizeValue);
    XCTAssertNotEqual(topLogical.sizeValue, topPhysical.sizeValue);

    NSArray *expectedRootChildren = [self sortedChildRowsForParentID: DIXRootNodeID databasePath: dbPath physical: NO];
    DIXNodePage *rootPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: DIXRootNodeID zoomedNodeID: DIXRootNodeID offset: 0 limit: 2
                             options: logicalHidden token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(rootPage);
    XCTAssertEqual(rootPage.offset, 0u);
    XCTAssertEqual([rootPage.rows count], 2u);
    XCTAssertTrue(rootPage.hasMore);
    for ( NSUInteger i = 0; i < [rootPage.rows count]; i++ )
        XCTAssertEqual([[rootPage.rows objectAtIndex: i] nodeID], [[[expectedRootChildren objectAtIndex: i] objectForKey: @"id"] longLongValue]);
    DIXNodeSnapshot *firstRootChild = [rootPage.rows objectAtIndex: 0];
    XCTAssertEqualObjects(firstRootChild.rootPath, _fixtureRoot);
    NSString *subPath = [_fixtureRoot stringByAppendingPathComponent: @"sub"];
    DIXNodeSnapshot *subDirectFile = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: [subPath stringByAppendingPathComponent: @"a.txt"] nearestAncestor: NO token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(subDirectFile);
    NSString *expectedFolder = [NSString pathWithComponents: @[ [_fixtureRoot lastPathComponent], @"sub" ]];
    XCTAssertEqualObjects([subDirectFile displayFolderName], expectedFolder);
    XCTAssertEqualObjects([subDirectFile displayPath], [expectedFolder stringByAppendingPathComponent: [subDirectFile displayName]]);

    NSMutableArray *chunkedRootRows = [NSMutableArray array];
    NSUInteger offset = 0;
    BOOL sawMore = NO;
    NSUInteger guard = 0;
    while ( guard++ < 100 )
    {
        DIXNodePage *page = [self waitForAsync:^(void (^callback)(id, NSError *)) {
            [store fetchChildrenOfNodeID: DIXRootNodeID zoomedNodeID: DIXRootNodeID offset: offset limit: 2
                                 options: logicalHidden token: token
                              completion: ^(DIXNodePage *p, NSError *error) { callback(p, error); }];
        }];
        XCTAssertTrue(_lastAsyncOnMain);
        XCTAssertNil(_lastAsyncError);
        XCTAssertNotNil(page);
        XCTAssertEqual(page.offset, offset);
        XCTAssertLessThanOrEqual([page.rows count], 2u);
        [chunkedRootRows addObjectsFromArray: page.rows];
        if ( !page.hasMore )
            break;
        sawMore = YES;
        XCTAssertEqual([page.rows count], 2u);
        offset += [page.rows count];
    }
    XCTAssertTrue(sawMore);
    XCTAssertEqual([chunkedRootRows count], [expectedRootChildren count]);
    NSMutableSet *seenIDs = [NSMutableSet set];
    for ( NSUInteger i = 0; i < [chunkedRootRows count]; i++ )
    {
        DIXNodeSnapshot *snapshot = [chunkedRootRows objectAtIndex: i];
        XCTAssertFalse([seenIDs containsObject: [NSNumber numberWithLongLong: snapshot.nodeID]]);
        [seenIDs addObject: [NSNumber numberWithLongLong: snapshot.nodeID]];
        XCTAssertEqual(snapshot.nodeID, [[[expectedRootChildren objectAtIndex: i] objectForKey: @"id"] longLongValue]);
    }

    DIXNodeID subID = (DIXNodeID)[[subRow objectForKey: @"id"] longLongValue];
    NSArray *expectedSubChildren = [self sortedChildRowsForParentID: subID databasePath: dbPath physical: NO];
    NSMutableArray *subRows = [NSMutableArray array];
    offset = 0;
    while ( guard++ < 100 )
    {
        DIXNodePage *page = [self waitForAsync:^(void (^callback)(id, NSError *)) {
            [store fetchChildrenOfNodeID: subID zoomedNodeID: DIXRootNodeID offset: offset limit: 1
                                 options: logicalHidden token: token
                              completion: ^(DIXNodePage *p, NSError *error) { callback(p, error); }];
        }];
        XCTAssertNil(_lastAsyncError);
        XCTAssertEqual(page.offset, offset);
        [subRows addObjectsFromArray: page.rows];
        if ( !page.hasMore )
            break;
        XCTAssertEqual([page.rows count], 1u);
        offset += [page.rows count];
    }
    XCTAssertEqual([subRows count], 2u);
    XCTAssertEqual([[subRows objectAtIndex: 0] nodeID], [[[expectedSubChildren objectAtIndex: 0] objectForKey: @"id"] longLongValue]);
    XCTAssertEqual([[subRows objectAtIndex: 1] nodeID], [[[expectedSubChildren objectAtIndex: 1] objectForKey: @"id"] longLongValue]);
    XCTAssertEqualObjects([[subRows objectAtIndex: 0] name], @"b.txt");
    XCTAssertEqualObjects([[subRows objectAtIndex: 1] name], @"a.txt");

    DIXNodeID appID = (DIXNodeID)[[appRow objectForKey: @"id"] longLongValue];
    DIXNodeSnapshot *appHidden = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: appID options: logicalHidden token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertTrue(appHidden.isPackage);
    XCTAssertEqual(appHidden.childCount, 0u, @"hidden package has no effective children");
    DIXNodeSnapshot *appShown = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: appID options: logicalShown token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual(appShown.childCount, 1u);
    DIXNodeSnapshot *appZoomed = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: appID options: logicalHidden zoomedNodeID: appID token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(appZoomed);
    XCTAssertTrue(appZoomed.isPackage);
    XCTAssertEqual(appZoomed.childCount, 1u, @"zoomed package reports its effective child count");

    DIXNodePage *hiddenPackageChildren = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: appID zoomedNodeID: DIXRootNodeID offset: 0 limit: 10
                             options: logicalHidden token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(hiddenPackageChildren);
    XCTAssertEqual([hiddenPackageChildren.rows count], 0u);
    XCTAssertFalse(hiddenPackageChildren.hasMore);

    DIXNodePage *zoomedPackageChildren = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: appID zoomedNodeID: appID offset: 0 limit: 10
                             options: logicalHidden token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual([zoomedPackageChildren.rows count], 1u);
    XCTAssertEqualObjects([[[zoomedPackageChildren.rows objectAtIndex: 0] name] description], @"Contents");
    XCTAssertTrue([[zoomedPackageChildren.rows objectAtIndex: 0] insidePackage]);
    XCTAssertEqual([[zoomedPackageChildren.rows objectAtIndex: 0] packageAncestorID], appID);

    DIXNodePage *shownPackageChildren = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: appID zoomedNodeID: DIXRootNodeID offset: 0 limit: 10
                             options: logicalShown token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual([shownPackageChildren.rows count], 1u);

    DIXNodePage *emptyPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: subID zoomedNodeID: DIXRootNodeID offset: 99 limit: 2
                             options: logicalHidden token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual(emptyPage.offset, 99u);
    XCTAssertEqual([emptyPage.rows count], 0u);
    XCTAssertFalse(emptyPage.hasMore);

    [self closeStore: store deleteDatabase: NO];
    DIXNodePage *closedPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: DIXRootNodeID zoomedNodeID: DIXRootNodeID offset: 0 limit: 2
                             options: logicalHidden token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNotNil(closedPage);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual([closedPage.rows count], 0u);
    XCTAssertFalse(closedPage.hasMore);
    DIXNodeSnapshot *closedSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: DIXRootNodeID options: logicalHidden token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(closedSnapshot);
    XCTAssertNotNil(_lastAsyncError);
    [token release];
}

- (void) testStorePathLookupAndNearestAncestor
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *weirdDir = [_fixtureRoot stringByAppendingPathComponent: @"weird's [dir]"];
    XCTAssertTrue([fm createDirectoryAtPath: weirdDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    NSArray *names = @[ @"quote's.txt", @"percent%_under.txt", @"cafe\u0301.txt" ];
    for ( NSString *name in names )
    {
        XCTAssertTrue(DIXTestWriteFile([weirdDir stringByAppendingPathComponent: name],
                                       [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    }

    NSURL *databaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    DIXQueryToken *token = [store newQueryToken];

    NSArray *rows = DIXTestFetchRows([databaseURL path], @"SELECT id, path, name FROM nodes;", nil);
    NSDictionary *subRow = DIXTestFindRow(rows, @"path", [_fixtureRoot stringByAppendingPathComponent: @"sub"]);
    NSDictionary *bRow = DIXTestFindRow(rows, @"path", [[_fixtureRoot stringByAppendingPathComponent: @"sub"] stringByAppendingPathComponent: @"b.txt"]);
    XCTAssertNotNil(subRow);
    XCTAssertNotNil(bRow);

    DIXNodeSnapshot *root = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: _fixtureRoot nearestAncestor: NO token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual(root.nodeID, DIXRootNodeID);
    XCTAssertEqualObjects(root.path, _fixtureRoot);
    XCTAssertEqualObjects(root.rootPath, _fixtureRoot);

    DIXNodeSnapshot *subB = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/b.txt"] nearestAncestor: NO token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(subB);
    XCTAssertEqual(subB.nodeID, [[bRow objectForKey: @"id"] longLongValue]);
    XCTAssertEqualObjects(subB.name, @"b.txt");

    for ( NSString *name in names )
    {
        NSString *fullPath = [weirdDir stringByAppendingPathComponent: name];
        DIXNodeSnapshot *special = [self waitForAsync:^(void (^callback)(id, NSError *)) {
            [store fetchPathNodeIDForPath: fullPath nearestAncestor: NO token: token
                               completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
        }];
        XCTAssertNil(_lastAsyncError);
        XCTAssertNotNil(special, @"missing bound exact lookup for %@", name);
        XCTAssertEqualObjects(special.path, fullPath);
        XCTAssertEqualObjects(special.name, name);
    }

    DIXNodeSnapshot *missingStrict = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/missing.txt"] nearestAncestor: NO token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNil(missingStrict);

    DIXNodeSnapshot *missingNearest = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/missing/deeper.txt"] nearestAncestor: YES token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(missingNearest);
    XCTAssertEqual(missingNearest.nodeID, [[subRow objectForKey: @"id"] longLongValue]);
    XCTAssertEqualObjects(missingNearest.path, [_fixtureRoot stringByAppendingPathComponent: @"sub"]);

    DIXNodeSnapshot *missingUnderNewBranch = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: [_fixtureRoot stringByAppendingPathComponent: @"no/such/file"] nearestAncestor: YES token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(missingUnderNewBranch);
    XCTAssertEqual(missingUnderNewBranch.nodeID, DIXRootNodeID);

    DIXNodeSnapshot *outside = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchPathNodeIDForPath: @"/dix-nonexistent-root/child" nearestAncestor: YES token: token
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNil(outside);

    [self closeStore: store deleteDatabase: NO];
    [token release];
}

- (NSDictionary *) kindStatsDictionaryForZoomedID: (DIXNodeID) zoomedID
                                           store: (DIXScanStore *) store
                                         options: (DIXViewOptions) options
{
    DIXQueryToken *token = [store newQueryToken];
    NSArray *stats = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchKindStatisticsForZoomedNodeID: zoomedID options: options token: token
                                       completion: ^(NSArray *result, NSError *error) { callback(result, error); }];
    }];
    [token release];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(stats);
    NSMutableDictionary *dictionary = [NSMutableDictionary dictionary];
    for ( FileKindStatistic *stat in stats )
    {
        XCTAssertNil([dictionary objectForKey: stat.kindName]);
        [dictionary setObject: stat forKey: stat.kindName];
    }
    return dictionary;
}

- (NSDictionary *) expectedRootKindStatsFromDatabase: (NSString *) databasePath
                                      showPackages: (BOOL) showPackages
                                       physical: (BOOL) physical
{
    NSArray *rows = DIXTestFetchRows(databasePath,
        @"SELECT k.name, ks.count_all, ks.logical_all, ks.physical_all, ks.count_no_pkg, ks.logical_no_pkg, ks.physical_no_pkg "
         "FROM kind_stats ks JOIN kinds k ON k.id = ks.kind_id;", nil);
    NSMutableDictionary *expected = [NSMutableDictionary dictionary];
    for ( NSDictionary *row in rows )
    {
        unsigned long long count = showPackages
            ? [[row objectForKey: @"count_all"] unsignedLongLongValue]
            : [[row objectForKey: @"count_no_pkg"] unsignedLongLongValue];
        if ( count == 0 )
            continue;
        unsigned long long size = 0;
        if ( showPackages )
            size = physical ? [[row objectForKey: @"physical_all"] unsignedLongLongValue]
                            : [[row objectForKey: @"logical_all"] unsignedLongLongValue];
        else
            size = physical ? [[row objectForKey: @"physical_no_pkg"] unsignedLongLongValue]
                            : [[row objectForKey: @"logical_no_pkg"] unsignedLongLongValue];
        [expected setObject: [NSArray arrayWithObjects: [NSNumber numberWithUnsignedLongLong: count],
                                                       [NSNumber numberWithUnsignedLongLong: size], nil]
                     forKey: [row objectForKey: @"name"]];
    }
    return expected;
}

- (void) assertKindStats: (NSDictionary *)stats
                matchExpected: (NSDictionary *)expected
{
    XCTAssertEqual([stats count], [expected count]);
    for ( NSString *kindName in expected )
    {
        FileKindStatistic *stat = [stats objectForKey: kindName];
        XCTAssertNotNil(stat, @"missing kind stat %@", kindName);
        if ( stat == nil )
            continue;
        NSArray *values = [expected objectForKey: kindName];
        XCTAssertEqual((unsigned long long)[stat fileCount], [[values objectAtIndex: 0] unsignedLongLongValue], @"count %@", kindName);
        XCTAssertEqual([stat size], [[values objectAtIndex: 1] unsignedLongLongValue], @"size %@", kindName);
    }
}

- (void) testStoreKindStatisticsScopedAndOptions
{
    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *scanResult = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(scanResult.rootSnapshot);
    NSString *dbPath = [databaseURL path];
    NSString *specialKindName = @"JSON's 100%_Kind";
    XCTAssertTrue([self renameKindOfRelativePath: @"My.app/Contents/extra.json" toKindName: specialKindName databasePath: dbPath]);
    DIXScanStore *store = [[[DIXScanStore alloc] initWithDatabaseURL: databaseURL] autorelease];

    NSDictionary *allLogical = [self kindStatsDictionaryForZoomedID: DIXRootNodeID store: store
                                                            options: DIXViewOptionsMake(NO, YES)];
    NSDictionary *hiddenLogical = [self kindStatsDictionaryForZoomedID: DIXRootNodeID store: store
                                                               options: DIXViewOptionsMake(NO, NO)];
    NSDictionary *allPhysical = [self kindStatsDictionaryForZoomedID: DIXRootNodeID store: store
                                                             options: DIXViewOptionsMake(YES, YES)];
    NSDictionary *hiddenPhysical = [self kindStatsDictionaryForZoomedID: DIXRootNodeID store: store
                                                                options: DIXViewOptionsMake(YES, NO)];
    [self assertKindStats: allLogical matchExpected: [self expectedRootKindStatsFromDatabase: dbPath showPackages: YES physical: NO]];
    [self assertKindStats: hiddenLogical matchExpected: [self expectedRootKindStatsFromDatabase: dbPath showPackages: NO physical: NO]];
    [self assertKindStats: allPhysical matchExpected: [self expectedRootKindStatsFromDatabase: dbPath showPackages: YES physical: YES]];
    [self assertKindStats: hiddenPhysical matchExpected: [self expectedRootKindStatsFromDatabase: dbPath showPackages: NO physical: YES]];

    unsigned long long allLogicalCount = 0, allLogicalSum = 0, hiddenLogicalCount = 0, hiddenLogicalSum = 0;
    unsigned long long allPhysicalSum = 0, hiddenPhysicalSum = 0;
    for ( FileKindStatistic *stat in [allLogical allValues] )
    {
        allLogicalCount += [stat fileCount];
        allLogicalSum += [stat size];
    }
    for ( FileKindStatistic *stat in [hiddenLogical allValues] )
    {
        hiddenLogicalCount += [stat fileCount];
        hiddenLogicalSum += [stat size];
    }
    for ( FileKindStatistic *stat in [allPhysical allValues] )
        allPhysicalSum += [stat size];
    for ( FileKindStatistic *stat in [hiddenPhysical allValues] )
        hiddenPhysicalSum += [stat size];
    XCTAssertEqual(allLogicalCount, 11ULL);
    XCTAssertEqual(hiddenLogicalCount, 10ULL);
    XCTAssertNotEqual(allLogicalSum, allPhysicalSum);
    XCTAssertNotEqual(hiddenLogicalSum, hiddenPhysicalSum);
    XCTAssertLessThan(hiddenLogicalCount, allLogicalCount);
    XCTAssertEqual(hiddenLogicalSum, allLogicalSum);
    XCTAssertEqual(hiddenPhysicalSum, allPhysicalSum);

    FileKindStatistic *specialAll = [allLogical objectForKey: specialKindName];
    XCTAssertNotNil(specialAll, @"special-char kind name lost");
    XCTAssertEqual((unsigned long long)[specialAll fileCount], 1ULL);
    XCTAssertEqual([specialAll size], 7ULL);
    XCTAssertNil([hiddenLogical objectForKey: specialKindName]);

    NSDictionary *appRow = DIXTestFindRow(DIXTestFetchRows(dbPath,
        @"SELECT n.id, n.path, k.name AS kind_name, n.logical_size, n.physical_size FROM nodes n JOIN kinds k ON k.id = n.kind_id WHERE n.path = ?;",
        @[ [_fixtureRoot stringByAppendingPathComponent: @"My.app"] ]), @"path",
        [_fixtureRoot stringByAppendingPathComponent: @"My.app"]);
    XCTAssertNotNil(appRow);
    FileKindStatistic *packageHiddenStat = [hiddenLogical objectForKey: [appRow objectForKey: @"kind_name"]];
    XCTAssertNotNil(packageHiddenStat);
    XCTAssertEqual((unsigned long long)[packageHiddenStat fileCount], 1ULL);
    XCTAssertEqual([packageHiddenStat size], [[appRow objectForKey: @"logical_size"] unsignedLongLongValue]);
    XCTAssertGreaterThanOrEqual([packageHiddenStat size], 12ULL);
    FileKindStatistic *packageAllStat = [allLogical objectForKey: [appRow objectForKey: @"kind_name"]];
    if ( packageAllStat != nil )
        XCTAssertNotEqual((unsigned long long)[packageAllStat fileCount], 1ULL);

    NSDictionary *subRow = DIXTestFindRow(DIXTestFetchRows(dbPath,
        @"SELECT id, path, logical_size, physical_size FROM nodes WHERE path = ?;",
        @[ [_fixtureRoot stringByAppendingPathComponent: @"sub"] ]), @"path",
        [_fixtureRoot stringByAppendingPathComponent: @"sub"]);
    XCTAssertNotNil(subRow);
    DIXNodeID subID = (DIXNodeID)[[subRow objectForKey: @"id"] longLongValue];
    NSDictionary *subStats = [self kindStatsDictionaryForZoomedID: subID store: store options: DIXViewOptionsMake(NO, NO)];
    unsigned long long subCount = 0, subSum = 0;
    for ( FileKindStatistic *stat in [subStats allValues] )
    {
        subCount += [stat fileCount];
        subSum += [stat size];
    }
    XCTAssertEqual(subCount, 2ULL);
    XCTAssertEqual(subSum, [[subRow objectForKey: @"logical_size"] unsignedLongLongValue]);
    XCTAssertNil([subStats objectForKey: specialKindName]);

    NSDictionary *app = DIXTestFindRow(DIXTestFetchRows(dbPath,
        @"SELECT id, path, logical_size, physical_size FROM nodes WHERE path = ?;",
        @[ [_fixtureRoot stringByAppendingPathComponent: @"My.app"] ]), @"path",
        [_fixtureRoot stringByAppendingPathComponent: @"My.app"]);
    XCTAssertNotNil(app);
    DIXNodeID appID = (DIXNodeID)[[app objectForKey: @"id"] longLongValue];
    NSDictionary *appHiddenStats = [self kindStatsDictionaryForZoomedID: appID store: store options: DIXViewOptionsMake(NO, NO)];
    unsigned long long appCount = 0, appSum = 0;
    for ( FileKindStatistic *stat in [appHiddenStats allValues] )
    {
        appCount += [stat fileCount];
        appSum += [stat size];
    }
    XCTAssertEqual(appCount, 2ULL);
    XCTAssertEqual(appSum, [[app objectForKey: @"logical_size"] unsignedLongLongValue]);
    FileKindStatistic *specialInZoomedPackage = [appHiddenStats objectForKey: specialKindName];
    XCTAssertNotNil(specialInZoomedPackage);
    XCTAssertEqual((unsigned long long)[specialInZoomedPackage fileCount], 1ULL);
    XCTAssertEqual([specialInZoomedPackage size], 7ULL);

    DIXQueryToken *token = [store newQueryToken];
    DIXNodePage *specialSelection = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchSelectionPageForKindName: specialKindName zoomedNodeID: DIXRootNodeID searchText: nil
                                      scopes: 0 sortDescriptors: nil offset: 0 limit: 10
                                     options: DIXViewOptionsMake(NO, YES) token: token
                                  completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual([specialSelection.rows count], 1u);
    XCTAssertEqualObjects([[[specialSelection.rows objectAtIndex: 0] path] description],
                          [_fixtureRoot stringByAppendingPathComponent: @"My.app/Contents/extra.json"]);

    [self closeStore: store deleteDatabase: NO];
    [token release];
}

- (void) testStoreSelectionSearchPagingScopesSortAndCancel
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *extraNames = @[ @"percent%_under.txt", @"quote's.txt" ];
    for ( NSString *name in extraNames )
    {
        XCTAssertTrue(DIXTestWriteFile([_fixtureRoot stringByAppendingPathComponent: name],
                                       [@"extra" dataUsingEncoding: NSUTF8StringEncoding]));
    }
    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [self scannerWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *scanResult = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(scanResult.rootSnapshot);
    NSString *dbPath = [databaseURL path];
    NSString *uniqueKind = @"ScopeKindToken";
    XCTAssertTrue([self renameKindOfRelativePath: @"plainfile" toKindName: uniqueKind databasePath: dbPath]);
    DIXScanStore *store = [[[DIXScanStore alloc] initWithDatabaseURL: databaseURL] autorelease];
    DIXViewOptions hidden = DIXViewOptionsMake(NO, NO);
    DIXViewOptions shown = DIXViewOptionsMake(NO, YES);

    NSDictionary *subRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil),
        @"path", [_fixtureRoot stringByAppendingPathComponent: @"sub"]);
    NSDictionary *appRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil),
        @"path", [_fixtureRoot stringByAppendingPathComponent: @"My.app"]);
    DIXNodeID subID = (DIXNodeID)[[subRow objectForKey: @"id"] longLongValue];
    DIXNodeID appID = (DIXNodeID)[[appRow objectForKey: @"id"] longLongValue];

    NSArray *hiddenRootRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                       searchText: nil scopes: 0 sortDescriptors: nil options: hidden];
    NSArray *shownRootRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                      searchText: nil scopes: 0 sortDescriptors: nil options: shown];
    XCTAssertEqual([hiddenRootRows count], 12u);
    XCTAssertEqual([shownRootRows count], 13u);
    NSMutableSet *hiddenPaths = [NSMutableSet set];
    for ( DIXNodeSnapshot *snapshot in hiddenRootRows )
        [hiddenPaths addObject: snapshot.path];
    XCTAssertTrue([hiddenPaths containsObject: [_fixtureRoot stringByAppendingPathComponent: @"My.app"]]);
    XCTAssertFalse([hiddenPaths containsObject: [_fixtureRoot stringByAppendingPathComponent: @"My.app/Contents/info.plist"]]);
    NSMutableSet *shownPaths = [NSMutableSet set];
    for ( DIXNodeSnapshot *snapshot in shownRootRows )
        [shownPaths addObject: snapshot.path];
    XCTAssertTrue([shownPaths containsObject: [_fixtureRoot stringByAppendingPathComponent: @"My.app/Contents/info.plist"]]);
    XCTAssertFalse([shownPaths containsObject: [_fixtureRoot stringByAppendingPathComponent: @"My.app"]]);
    XCTAssertEqual([shownPaths count], [shownRootRows count]);

    NSArray *sortedDefault = [self sortedSnapshots: hiddenRootRows byKey: @"size" ascending: NO];
    [self assertSelectionRows: hiddenRootRows matchExpectedOrder: sortedDefault];

    NSArray *subRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: subID
                                               searchText: nil scopes: 0 sortDescriptors: nil options: hidden];
    XCTAssertEqual([subRows count], 2u);
    NSMutableSet *subNames = [NSMutableSet set];
    for ( DIXNodeSnapshot *snapshot in subRows )
        [subNames addObject: snapshot.name];
    XCTAssertEqualObjects(subNames, ([NSSet setWithObjects: @"a.txt", @"b.txt", nil]));

    NSArray *zoomedPackageRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: appID
                                                         searchText: nil scopes: 0 sortDescriptors: nil options: hidden];
    XCTAssertEqual([zoomedPackageRows count], 2u);
    NSMutableSet *zoomedPackageNames = [NSMutableSet set];
    for ( DIXNodeSnapshot *snapshot in zoomedPackageRows )
        [zoomedPackageNames addObject: snapshot.name];
    XCTAssertEqualObjects(zoomedPackageNames, ([NSSet setWithObjects: @"info.plist", @"extra.json", nil]));

    NSArray *kindRows = [self fetchAllSelectionRowsForStore: store kindName: uniqueKind zoomedNodeID: DIXRootNodeID
                                                 searchText: nil scopes: 0 sortDescriptors: nil options: hidden];
    XCTAssertGreaterThan([kindRows count], 0u);
    BOOL foundPlainfile = NO;
    for ( DIXNodeSnapshot *snapshot in kindRows )
    {
        XCTAssertEqualObjects(snapshot.kindName, uniqueKind);
        if ( [snapshot.name isEqualToString: @"plainfile"] )
            foundPlainfile = YES;
    }
    XCTAssertTrue(foundPlainfile);
    NSArray *subKindRows = [self fetchAllSelectionRowsForStore: store kindName: uniqueKind zoomedNodeID: subID
                                                    searchText: nil scopes: 0 sortDescriptors: nil options: hidden];
    XCTAssertEqual([subKindRows count], 0u);

    NSArray *nameScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                   searchText: @"secret" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([nameScope count], 1u);
    XCTAssertEqualObjects([[nameScope objectAtIndex: 0] name], @"secret");
    NSArray *pathScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                   searchText: @".hidden" scopes: DIXSearchScopePath sortDescriptors: nil options: hidden];
    XCTAssertEqual([pathScope count], 1u);
    XCTAssertEqualObjects([[pathScope objectAtIndex: 0] name], @"secret");
    NSArray *nameOnlyNoPath = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                        searchText: @".hidden" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([nameOnlyNoPath count], 0u);
    NSArray *kindScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                   searchText: uniqueKind scopes: DIXSearchScopeKind sortDescriptors: nil options: hidden];
    XCTAssertGreaterThan([kindScope count], 0u);
    for ( DIXNodeSnapshot *snapshot in kindScope )
        XCTAssertEqualObjects(snapshot.kindName, uniqueKind);
    NSArray *allScopeCount = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                       searchText: uniqueKind scopes: DIXSearchScopeAll sortDescriptors: nil options: hidden];
    XCTAssertEqual([allScopeCount count], [kindScope count]);
    NSArray *nameScopeUnique = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                        searchText: uniqueKind scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([nameScopeUnique count], 0u);

    NSArray *unicodeScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                     searchText: @"CAFÉ" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([unicodeScope count], 1u);
    XCTAssertEqualObjects([[unicodeScope objectAtIndex: 0] name], @"café.txt");
    NSArray *nfdScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                 searchText: @"cafe\u0301" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([nfdScope count], 1u);
    XCTAssertEqualObjects([[nfdScope objectAtIndex: 0] name], @"café.txt");
    NSArray *percentScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                     searchText: @"%" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([percentScope count], 1u);
    XCTAssertEqualObjects([[percentScope objectAtIndex: 0] name], @"percent%_under.txt");
    NSArray *underscoreScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                        searchText: @"_" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([underscoreScope count], 1u);
    XCTAssertEqualObjects([[underscoreScope objectAtIndex: 0] name], @"percent%_under.txt");
    NSArray *quoteScope = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                   searchText: @"quote's" scopes: DIXSearchScopeName sortDescriptors: nil options: hidden];
    XCTAssertEqual([quoteScope count], 1u);
    XCTAssertEqualObjects([[quoteScope objectAtIndex: 0] name], @"quote's.txt");

    NSSortDescriptor *nameAsc = [[[NSSortDescriptor alloc] initWithKey: @"displayName" ascending: YES] autorelease];
    NSArray *nameAscRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                    searchText: nil scopes: 0 sortDescriptors: @[ nameAsc ] options: hidden];
    [self assertSelectionRows: nameAscRows matchExpectedOrder: [self sortedSnapshots: hiddenRootRows byKey: @"name" ascending: YES]];
    NSSortDescriptor *sizeAsc = [[[NSSortDescriptor alloc] initWithKey: @"size" ascending: YES] autorelease];
    NSArray *sizeAscRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                    searchText: nil scopes: 0 sortDescriptors: @[ sizeAsc ] options: hidden];
    [self assertSelectionRows: sizeAscRows matchExpectedOrder: [self sortedSnapshots: hiddenRootRows byKey: @"size" ascending: YES]];
    NSSortDescriptor *pathAsc = [[[NSSortDescriptor alloc] initWithKey: @"displayPath" ascending: YES] autorelease];
    NSArray *pathAscRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                    searchText: nil scopes: 0 sortDescriptors: @[ pathAsc ] options: hidden];
    [self assertSelectionRows: pathAscRows matchExpectedOrder: [self sortedSnapshots: hiddenRootRows byKey: @"path" ascending: YES]];
    NSSortDescriptor *kindAsc = [[[NSSortDescriptor alloc] initWithKey: @"kindName" ascending: YES] autorelease];
    NSArray *kindAscRows = [self fetchAllSelectionRowsForStore: store kindName: nil zoomedNodeID: DIXRootNodeID
                                                    searchText: nil scopes: 0 sortDescriptors: @[ kindAsc ] options: hidden];
    [self assertSelectionRows: kindAscRows matchExpectedOrder: [self sortedSnapshots: hiddenRootRows byKey: @"kindName" ascending: YES]];

    DIXQueryToken *cancelled = [store newQueryToken];
    [cancelled cancel];
    DIXNodePage *cancelledPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchSelectionPageForKindName: nil zoomedNodeID: DIXRootNodeID searchText: nil scopes: 0
                             sortDescriptors: nil offset: 0 limit: 5 options: hidden token: cancelled
                                  completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNotNil(cancelledPage);
    XCTAssertEqual([cancelledPage.rows count], 0u);
    XCTAssertFalse(cancelledPage.hasMore);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqualObjects(_lastAsyncError.domain, DIXScanStoreErrorDomain);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);

    [self closeStore: store deleteDatabase: NO];
    [cancelled release];
}

- (NSUInteger) countTreeMapNodes: (DIXTreeMapNode *) root
{
    NSUInteger count = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject: root];
    while ( [stack count] > 0 )
    {
        DIXTreeMapNode *node = [stack lastObject];
        [stack removeLastObject];
        count++;
        [stack addObjectsFromArray: node.children];
    }
    return count;
}

- (void) testStoreTreeMapSnapshotTopKAggregateAndBounds
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *flatDir = [_fixtureRoot stringByAppendingPathComponent: @"flat"];
    NSString *bigDir = [_fixtureRoot stringByAppendingPathComponent: @"big"];
    NSString *tinyDir = [_fixtureRoot stringByAppendingPathComponent: @"tiny"];
    XCTAssertTrue([fm createDirectoryAtPath: flatDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue([fm createDirectoryAtPath: bigDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue([fm createDirectoryAtPath: tinyDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    NSData *tenBytes = [@"0123456789" dataUsingEncoding: NSUTF8StringEncoding];
    NSData *oneByte = [@"x" dataUsingEncoding: NSUTF8StringEncoding];
    NSAutoreleasePool *createPool = [[NSAutoreleasePool alloc] init];
    for ( NSUInteger i = 0; i < 4096; i++ )
    {
        NSString *name = [NSString stringWithFormat: @"f%05lu.dat", (unsigned long)i];
        XCTAssertTrue(DIXTestWriteFile([flatDir stringByAppendingPathComponent: name], tenBytes));
    }
    [createPool drain];
    XCTAssertTrue(DIXTestWriteFile([flatDir stringByAppendingPathComponent: @"small.dat"], oneByte));
    NSMutableData *bigData = [NSMutableData dataWithLength: 10000];
    XCTAssertTrue(DIXTestWriteFile([bigDir stringByAppendingPathComponent: @"data.bin"], bigData));
    XCTAssertTrue(DIXTestWriteFile([tinyDir stringByAppendingPathComponent: @"t.bin"], oneByte));

    NSURL *databaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dbPath = [databaseURL path];
    NSDictionary *flatRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil),
        @"path", flatDir);
    NSDictionary *bigRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil),
        @"path", bigDir);
    NSDictionary *tinyRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil),
        @"path", tinyDir);
    NSDictionary *appRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil),
        @"path", [_fixtureRoot stringByAppendingPathComponent: @"My.app"]);
    XCTAssertNotNil(flatRow);
    XCTAssertNotNil(bigRow);
    XCTAssertNotNil(tinyRow);
    XCTAssertNotNil(appRow);
    DIXNodeID flatID = (DIXNodeID)[[flatRow objectForKey: @"id"] longLongValue];
    DIXNodeID bigID = (DIXNodeID)[[bigRow objectForKey: @"id"] longLongValue];
    DIXNodeID tinyID = (DIXNodeID)[[tinyRow objectForKey: @"id"] longLongValue];
    DIXNodeID appID = (DIXNodeID)[[appRow objectForKey: @"id"] longLongValue];

    XCTAssertEqual(DIXTreeMapChildLimit, 4096u);
    XCTAssertEqual(DIXTreeMapMaxNodeCount, 50000u);
    XCTAssertEqual(DIXTreeMapMinimumNodeArea, 1.0);

    DIXTreeMapOptions noSpecials = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, NO), NO, NO);
    DIXQueryToken *token = [store newQueryToken];
    DIXTreeMapSnapshot *snapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(100, 100)
                                     options: noSpecials token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(snapshot);
    XCTAssertEqual(snapshot.rootID, DIXRootNodeID);
    XCTAssertEqual(snapshot.boundsSize.width, 100.0);
    XCTAssertEqual(snapshot.boundsSize.height, 100.0);
    XCTAssertNotNil(snapshot.rootNode);
    XCTAssertNil(snapshot.rootNode.parent);
    XCTAssertEqual(snapshot.rootNode.rootID, DIXRootNodeID);
    XCTAssertEqual(snapshot.rootNode.weight, snapshot.rootNode.snapshot.sizeValue);
    XCTAssertFalse(snapshot.rootNode.isAggregate);
    XCTAssertFalse(snapshot.rootNode.isSynthetic);
    NSArray<DIXTreeMapNode *> *rootPath = [snapshot.rootNode pathFromRoot];
    XCTAssertEqual([rootPath count], 1u);
    XCTAssertTrue([rootPath objectAtIndex: 0] == snapshot.rootNode);

    DIXTreeMapNode *flatNode = [snapshot nodeForNodeID: flatID];
    XCTAssertNotNil(flatNode);
    XCTAssertTrue(flatNode.parent == snapshot.rootNode);
    XCTAssertEqual(flatNode.rootID, DIXRootNodeID);
    XCTAssertEqual(flatNode.weight, 40961ULL);
    NSArray<DIXTreeMapNode *> *flatPath = [flatNode pathFromRoot];
    XCTAssertEqual([flatPath count], 2u);
    XCTAssertTrue([flatPath objectAtIndex: 0] == snapshot.rootNode);
    XCTAssertTrue([flatPath objectAtIndex: 1] == flatNode);
    XCTAssertEqual([flatNode.children count], 4097u);
    for ( NSUInteger i = 0; i < 4096; i++ )
    {
        DIXTreeMapNode *child = [flatNode.children objectAtIndex: i];
        XCTAssertFalse(child.isAggregate);
        XCTAssertEqual(child.weight, 10ULL);
        XCTAssertEqual(child.snapshot.sizeValue, 10ULL);
        XCTAssertTrue(child.parent == flatNode);
        if ( i == 0 )
        {
            NSArray<DIXTreeMapNode *> *childPath = [child pathFromRoot];
            XCTAssertEqual([childPath count], 3u);
            XCTAssertTrue([childPath objectAtIndex: 0] == snapshot.rootNode);
            XCTAssertTrue([childPath objectAtIndex: 1] == flatNode);
            XCTAssertTrue([childPath objectAtIndex: 2] == child);
        }
        NSString *expectedName = [NSString stringWithFormat: @"f%05lu.dat", (unsigned long)i];
        XCTAssertEqualObjects(child.snapshot.name, expectedName);
    }
    DIXTreeMapNode *aggregate = [flatNode.children lastObject];
    XCTAssertTrue(aggregate.isAggregate);
    XCTAssertTrue(aggregate.isSynthetic);
    XCTAssertEqual(aggregate.snapshot.type, DIXNodeTypeAggregate);
    XCTAssertEqual(aggregate.snapshot.parentID, flatID);
    XCTAssertEqual(aggregate.snapshot.childCount, 1u);
    XCTAssertEqual(aggregate.weight, 1ULL);
    XCTAssertEqual(aggregate.snapshot.sizeValue, 1ULL);
    XCTAssertEqual([aggregate.children count], 0u);
    XCTAssertTrue(aggregate.parent == flatNode);
    NSArray<DIXTreeMapNode *> *aggregatePath = [aggregate pathFromRoot];
    XCTAssertEqual([aggregatePath count], 3u);
    XCTAssertTrue([aggregatePath objectAtIndex: 0] == snapshot.rootNode);
    XCTAssertTrue([aggregatePath objectAtIndex: 1] == flatNode);
    XCTAssertTrue([aggregatePath objectAtIndex: 2] == aggregate);
    XCTAssertNil([snapshot nodeForNodeID: aggregate.snapshot.nodeID]);
    for ( DIXTreeMapNode *node in [snapshot.nodesByID allValues] )
        XCTAssertNotEqual(node.snapshot.type, DIXNodeTypeAggregate);
    XCTAssertGreaterThanOrEqual([snapshot.nodesByID count], 4098u);

    DIXTreeMapNode *bigNode = [snapshot nodeForNodeID: bigID];
    DIXTreeMapNode *tinyNode = [snapshot nodeForNodeID: tinyID];
    DIXTreeMapNode *appNode = [snapshot nodeForNodeID: appID];
    XCTAssertNotNil(bigNode);
    XCTAssertNotNil(tinyNode);
    XCTAssertNotNil(appNode);
    XCTAssertEqual(bigNode.snapshot.childCount, 1u);
    XCTAssertEqual([bigNode.children count], 1u);
    XCTAssertEqualObjects([[[bigNode.children objectAtIndex: 0] snapshot] name], @"data.bin");
    XCTAssertEqual(tinyNode.snapshot.childCount, 1u);
    XCTAssertEqual([tinyNode.children count], 0u, @"sub-1pt² folder must not load descendants");
    XCTAssertEqual(appNode.snapshot.childCount, 0u);
    XCTAssertEqual([appNode.children count], 0u, @"hidden package must be a leaf");

    DIXTreeMapOptions shownOptions = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, YES), NO, NO);
    DIXTreeMapSnapshot *shownSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(100, 100)
                                     options: shownOptions token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(shownSnapshot);
    DIXTreeMapNode *shownApp = [shownSnapshot nodeForNodeID: appID];
    XCTAssertNotNil(shownApp);
    XCTAssertEqual(shownApp.snapshot.childCount, 1u);
    XCTAssertEqual([shownApp.children count], 1u);
    DIXTreeMapNode *contentsNode = [shownApp.children objectAtIndex: 0];
    XCTAssertEqualObjects(contentsNode.snapshot.name, @"Contents");
    XCTAssertEqual(contentsNode.snapshot.childCount, 2u);
    XCTAssertEqual([contentsNode.children count], 2u);

    DIXTreeMapSnapshot *zoomedPackageSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: appID boundsSize: NSMakeSize(100, 100)
                                     options: noSpecials token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(zoomedPackageSnapshot);
    XCTAssertEqual(zoomedPackageSnapshot.rootID, appID);
    XCTAssertEqual(zoomedPackageSnapshot.rootNode.snapshot.nodeID, appID);
    XCTAssertEqual(zoomedPackageSnapshot.rootNode.snapshot.childCount, 1u);
    XCTAssertEqual([zoomedPackageSnapshot.rootNode.children count], 1u);
    DIXTreeMapNode *zoomedContents = [zoomedPackageSnapshot.rootNode.children objectAtIndex: 0];
    XCTAssertEqualObjects(zoomedContents.snapshot.name, @"Contents");
    XCTAssertTrue(zoomedContents.parent == zoomedPackageSnapshot.rootNode);
    XCTAssertEqual(zoomedContents.snapshot.childCount, 2u);
    XCTAssertEqual([zoomedContents.children count], 2u);
    NSMutableSet *zoomedPackageChildNames = [NSMutableSet set];
    for ( DIXTreeMapNode *child in zoomedContents.children )
        [zoomedPackageChildNames addObject: child.snapshot.name];
    XCTAssertEqualObjects(zoomedPackageChildNames,
                          ([NSSet setWithObjects: @"info.plist", @"extra.json", nil]));

    DIXTreeMapOptions bothSpecials = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, NO), YES, YES);
    DIXTreeMapSnapshot *specialSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(100, 100)
                                     options: bothSpecials token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(specialSnapshot);
    DIXTreeMapNode *specialRoot = specialSnapshot.rootNode;
    NSUInteger rootChildCount = [[DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, child_count FROM nodes WHERE id = 1;", nil), @"id", @1) objectForKey: @"child_count"] unsignedIntegerValue];
    XCTAssertEqual([specialRoot.children count], rootChildCount + 2);
    DIXTreeMapNode *otherNode = [specialRoot.children objectAtIndex: rootChildCount];
    DIXTreeMapNode *freeNode = [specialRoot.children objectAtIndex: rootChildCount + 1];
    XCTAssertEqual(otherNode.snapshot.nodeID, DIXOtherSpaceNodeID);
    XCTAssertEqual(otherNode.snapshot.type, DIXNodeTypeOtherSpace);
    XCTAssertEqual(otherNode.snapshot.parentID, DIXRootNodeID);
    XCTAssertTrue(otherNode.isSynthetic);
    XCTAssertFalse(otherNode.isAggregate);
    XCTAssertEqual(freeNode.snapshot.nodeID, DIXFreeSpaceNodeID);
    XCTAssertEqual(freeNode.snapshot.type, DIXNodeTypeFreeSpace);
    XCTAssertEqual(freeNode.snapshot.parentID, DIXRootNodeID);
    XCTAssertEqual(freeNode.weight, freeNode.snapshot.sizeValue);
    XCTAssertEqual(otherNode.weight, otherNode.snapshot.sizeValue);
    XCTAssertGreaterThan(freeNode.weight, 0ULL);
    XCTAssertEqual(specialRoot.weight, specialRoot.snapshot.sizeValue + otherNode.weight + freeNode.weight);
    NSNumber *totalCapacity = nil;
    NSURL *rootURL = [NSURL fileURLWithPath: _fixtureRoot];
    if ( [rootURL getResourceValue: &totalCapacity forKey: NSURLVolumeTotalCapacityKey error: NULL] && totalCapacity != nil )
        XCTAssertEqual(specialRoot.weight, [totalCapacity unsignedLongLongValue]);
    XCTAssertNotNil([specialSnapshot nodeForNodeID: DIXFreeSpaceNodeID]);
    XCTAssertNotNil([specialSnapshot nodeForNodeID: DIXOtherSpaceNodeID]);

    DIXTreeMapOptions freeOnly = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, NO), YES, NO);
    DIXTreeMapSnapshot *freeSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(100, 100)
                                     options: freeOnly token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual([freeSnapshot.rootNode.children count], rootChildCount + 1);
    XCTAssertEqual([[freeSnapshot.rootNode.children lastObject] snapshot].nodeID, DIXFreeSpaceNodeID);
    DIXTreeMapOptions otherOnly = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, NO), NO, YES);
    DIXTreeMapSnapshot *otherSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(100, 100)
                                     options: otherOnly token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertEqual([otherSnapshot.rootNode.children count], rootChildCount + 1);
    XCTAssertEqual([[otherSnapshot.rootNode.children lastObject] snapshot].nodeID, DIXOtherSpaceNodeID);

    for ( NSValue *boundsValue in @[ [NSValue valueWithSize: NSMakeSize(0, 0)], [NSValue valueWithSize: NSMakeSize(-10, -20)] ] )
    {
        DIXTreeMapSnapshot *emptyBounds = [self waitForAsync:^(void (^callback)(id, NSError *)) {
            [store buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: [boundsValue sizeValue]
                                         options: noSpecials token: token
                                      completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
        }];
        XCTAssertNil(_lastAsyncError);
        XCTAssertNotNil(emptyBounds);
        XCTAssertNotNil(emptyBounds.rootNode);
        XCTAssertEqual(emptyBounds.rootNode.snapshot.nodeID, DIXRootNodeID);
        XCTAssertEqual([emptyBounds.rootNode.children count], 0u);
        XCTAssertEqual([emptyBounds.nodesByID count], 1u);
        XCTAssertEqual(emptyBounds.rootNode.weight, emptyBounds.rootNode.snapshot.sizeValue);
    }
    [self closeStore: store deleteDatabase: NO];
    [token release];

    NSURL *syntheticURL = [self newSyntheticDatabaseWithFolderCount: 100 filesPerFolder: 600 fileSize: 10];
    DIXScanStore *syntheticStore = [[[DIXScanStore alloc] initWithDatabaseURL: syntheticURL] autorelease];
    DIXQueryToken *syntheticToken = [syntheticStore newQueryToken];
    DIXTreeMapSnapshot *largeSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [syntheticStore buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(5000, 5000)
                                              options: noSpecials token: syntheticToken
                                           completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    [syntheticToken release];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(largeSnapshot);
    NSUInteger totalRendered = [self countTreeMapNodes: largeSnapshot.rootNode];
    XCTAssertLessThanOrEqual(totalRendered, DIXTreeMapMaxNodeCount);
    XCTAssertEqual(totalRendered, DIXTreeMapMaxNodeCount);
    XCTAssertLessThanOrEqual([largeSnapshot.nodesByID count], DIXTreeMapMaxNodeCount);
    [self closeStore: syntheticStore deleteDatabase: YES];
}

- (void) testStoreTempCleanupAndInterruptedQuery
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *databaseURL = [self newDatabaseURL];
    NSURL *databaseDir = [databaseURL URLByDeletingLastPathComponent];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    DIXQueryToken *token = [store newQueryToken];
    DIXNodeSnapshot *root = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchNodeWithID: DIXRootNodeID options: DIXViewOptionsMake(NO, NO) token: token
                    completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(root);
    DIXQueryToken *classToken = [store newQueryToken];
    XCTAssertEqual([classToken class], [DIXQueryToken class]);
    [classToken release];
    [self closeStore: store deleteDatabase: YES];
    XCTAssertFalse([fm fileExistsAtPath: [databaseURL path]]);
    XCTAssertFalse([fm fileExistsAtPath: [databaseDir path]]);
    DIXNodePage *postDeletePage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store fetchChildrenOfNodeID: DIXRootNodeID zoomedNodeID: DIXRootNodeID offset: 0 limit: 5
                             options: DIXViewOptionsMake(NO, NO) token: token
                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertNotNil(postDeletePage);
    XCTAssertEqual([postDeletePage.rows count], 0u);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorClosed);

    NSURL *preserveURL = [self newDatabaseURL];
    NSURL *preserveDir = [preserveURL URLByDeletingLastPathComponent];
    DIXScanStore *preserveStore = [self scannedStoreWithDatabaseURL: preserveURL usePhysicalSize: NO showPackageContents: NO];
    DIXNodeSnapshot *preserveRoot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [preserveStore fetchNodeWithID: DIXRootNodeID options: DIXViewOptionsMake(NO, NO) token: token
                            completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(preserveRoot);
    XCTAssertTrue([fm fileExistsAtPath: [preserveURL path]]);
    NSString *safeCopyPath = [_fixtureRoot stringByAppendingPathComponent: @"safe-store.sqlite"];
    XCTAssertTrue([fm copyItemAtPath: [preserveURL path] toPath: safeCopyPath error: NULL]);
    [self closeStore: preserveStore deleteDatabase: NO];
    XCTAssertTrue([fm fileExistsAtPath: [preserveURL path]]);
    XCTAssertTrue([fm fileExistsAtPath: [preserveDir path]]);
    DIXRemoveTempScanDirectory(preserveDir);
    XCTAssertFalse([fm fileExistsAtPath: [preserveDir path]]);

    DIXScanStore *outsideStore = [[[DIXScanStore alloc] initWithDatabaseURL: [NSURL fileURLWithPath: safeCopyPath]] autorelease];
    DIXQueryToken *outsideToken = [outsideStore newQueryToken];
    DIXNodeSnapshot *outsideRoot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [outsideStore fetchNodeWithID: DIXRootNodeID options: DIXViewOptionsMake(NO, NO) token: outsideToken
                           completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    [outsideToken release];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(outsideRoot);
    [self closeStore: outsideStore deleteDatabase: YES];
    XCTAssertTrue([fm fileExistsAtPath: _fixtureRoot]);
    XCTAssertTrue([fm fileExistsAtPath: safeCopyPath], @"closeAndDelete must not remove non-temp paths");
    [fm removeItemAtPath: safeCopyPath error: NULL];

    // Dedicated UUID temp directory containing a sibling: remove only our DB
    // files, leave the sibling and the non-empty directory intact.
    NSURL *dedicatedURL = [self newDatabaseURL];
    NSURL *dedicatedDir = [dedicatedURL URLByDeletingLastPathComponent];
    DIXScanStore *dedicatedStore = [self scannedStoreWithDatabaseURL: dedicatedURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dedicatedSiblingPath = [[dedicatedDir path] stringByAppendingPathComponent: @"keep-sibling.txt"];
    XCTAssertTrue(DIXTestWriteFile(dedicatedSiblingPath, [@"keep" dataUsingEncoding: NSUTF8StringEncoding]));
    [self closeStore: dedicatedStore deleteDatabase: YES];
    XCTAssertFalse([fm fileExistsAtPath: [dedicatedURL path]]);
    XCTAssertTrue([fm fileExistsAtPath: dedicatedSiblingPath], @"sibling file in dedicated dir must survive");
    XCTAssertTrue([fm fileExistsAtPath: [dedicatedDir path]], @"non-empty dedicated dir must survive");
    [fm removeItemAtPath: dedicatedSiblingPath error: NULL];
    DIXRemoveTempScanDirectory(dedicatedDir);
    XCTAssertFalse([fm fileExistsAtPath: [dedicatedDir path]]);

    // Shared/non-UUID parent directly under the app temp scan root: cleanup
    // removes only our DB file/sidecars and never removes the shared parent or
    // sibling entries; DIXRemoveTempScanDirectory refuses that directory.
    NSString *sharedParentPath = [[DIXTempScanRootPath() stringByAppendingPathComponent:
                                   [NSString stringWithFormat: @"shared-%@", [[NSUUID UUID] UUIDString]]] retain];
    XCTAssertTrue([fm createDirectoryAtPath: sharedParentPath withIntermediateDirectories: YES attributes: nil error: NULL]);
    NSURL *sharedDBURL = [NSURL fileURLWithPath: [sharedParentPath stringByAppendingPathComponent: @"shared.sqlite"]];
    DIXScanStore *sharedStore = [self scannedStoreWithDatabaseURL: sharedDBURL usePhysicalSize: NO showPackageContents: NO];
    NSString *sharedSiblingPath = [sharedParentPath stringByAppendingPathComponent: @"unrelated.txt"];
    NSString *sharedSiblingDirPath = [sharedParentPath stringByAppendingPathComponent: @"unrelated-dir"];
    XCTAssertTrue(DIXTestWriteFile(sharedSiblingPath, [@"keep" dataUsingEncoding: NSUTF8StringEncoding]));
    XCTAssertTrue([fm createDirectoryAtPath: sharedSiblingDirPath withIntermediateDirectories: YES attributes: nil error: NULL]);
    DIXNodeSnapshot *sharedRoot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [sharedStore fetchNodeWithID: DIXRootNodeID options: DIXViewOptionsMake(NO, NO) token: token
                          completion: ^(DIXNodeSnapshot *snapshot, NSError *error) { callback(snapshot, error); }];
    }];
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(sharedRoot);
    [self closeStore: sharedStore deleteDatabase: YES];
    XCTAssertFalse([fm fileExistsAtPath: [sharedDBURL path]], @"own DB file should be removed");
    XCTAssertTrue([fm fileExistsAtPath: sharedSiblingPath], @"unrelated sibling file must survive shared cleanup");
    XCTAssertTrue([fm fileExistsAtPath: sharedSiblingDirPath], @"unrelated sibling directory must survive shared cleanup");
    XCTAssertTrue([fm fileExistsAtPath: sharedParentPath], @"shared parent directory must not be removed");
    DIXRemoveTempScanDirectory([NSURL fileURLWithPath: sharedParentPath isDirectory: YES]);
    XCTAssertTrue([fm fileExistsAtPath: sharedParentPath], @"helper must refuse non-dedicated shared parent");
    [fm removeItemAtPath: sharedParentPath error: NULL];
    [sharedParentPath release];

    NSURL *syntheticURL = [self newSyntheticDatabaseWithFolderCount: 1 filesPerFolder: 30000 fileSize: 10];
    DIXScanStore *queryStore = [[[DIXScanStore alloc] initWithDatabaseURL: syntheticURL] autorelease];
    DIXTestCancelAfterToken *cancelToken = [[[DIXTestCancelAfterToken alloc] initWithCancelAfterChecks: 25] autorelease];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    DIXNodePage *interruptedPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [queryStore fetchSelectionPageForKindName: nil zoomedNodeID: DIXRootNodeID searchText: nil scopes: 0
                                  sortDescriptors: nil offset: 0 limit: 100
                                          options: DIXViewOptionsMake(NO, NO) token: cancelToken
                                       completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - start;
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNotNil(interruptedPage);
    XCTAssertEqual([interruptedPage.rows count], 0u);
    XCTAssertFalse(interruptedPage.hasMore);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);
    XCTAssertTrue([cancelToken isCancelled]);
    XCTAssertGreaterThanOrEqual([cancelToken checkCount], 25);
    XCTAssertLessThan(elapsed, 5.0);
    [self closeStore: queryStore deleteDatabase: YES];
    XCTAssertFalse([fm fileExistsAtPath: [[syntheticURL URLByDeletingLastPathComponent] path]]);
    [token release];
}

- (void) testStoreTreeMapZoomedSubfolderUsesDocumentRootForOtherSpace
{
    NSURL *databaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dbPath = [databaseURL path];
    NSArray *dbRows = DIXTestFetchRows(dbPath, @"SELECT id, path, logical_size FROM nodes;", nil);
    NSDictionary *rootRow = DIXTestFindRow(dbRows, @"path", _fixtureRoot);
    NSString *subPath = [_fixtureRoot stringByAppendingPathComponent: @"sub"];
    NSDictionary *subRow = DIXTestFindRow(dbRows, @"path", subPath);
    XCTAssertNotNil(rootRow);
    XCTAssertNotNil(subRow);
    unsigned long long rootLogicalSize = [[rootRow objectForKey: @"logical_size"] unsignedLongLongValue];
    unsigned long long subLogicalSize = [[subRow objectForKey: @"logical_size"] unsignedLongLongValue];
    XCTAssertLessThan(subLogicalSize, rootLogicalSize);
    DIXNodeID subID = (DIXNodeID)[[subRow objectForKey: @"id"] longLongValue];

    DIXQueryToken *token = [store newQueryToken];
    DIXTreeMapOptions options = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, NO), YES, YES);
    DIXTreeMapSnapshot *snapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [store buildTreeMapSnapshotForRootID: subID boundsSize: NSMakeSize(100, 100)
                                     options: options token: token
                                  completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(snapshot);
    XCTAssertEqual(snapshot.rootID, subID);
    XCTAssertEqual(snapshot.rootNode.snapshot.nodeID, subID);
    XCTAssertEqual(snapshot.rootNode.snapshot.sizeValue, subLogicalSize);
    XCTAssertEqual([snapshot.rootNode.children count], 4u); // a.txt, b.txt, other, free
    DIXTreeMapNode *otherNode = [snapshot nodeForNodeID: DIXOtherSpaceNodeID];
    DIXTreeMapNode *freeNode = [snapshot nodeForNodeID: DIXFreeSpaceNodeID];
    XCTAssertNotNil(otherNode);
    XCTAssertNotNil(freeNode);
    XCTAssertEqual(otherNode.snapshot.parentID, subID);
    XCTAssertEqual(freeNode.snapshot.parentID, subID);
    XCTAssertGreaterThan(freeNode.weight, 0ULL);
    NSURL *rootURL = [NSURL fileURLWithPath: _fixtureRoot];
    NSNumber *totalCapacity = nil;
    XCTAssertTrue([rootURL getResourceValue: &totalCapacity forKey: NSURLVolumeTotalCapacityKey error: NULL]);
    XCTAssertNotNil(totalCapacity);
    if ( totalCapacity != nil )
    {
        unsigned long long total = [totalCapacity unsignedLongLongValue];
        unsigned long long expectedOther = (total > rootLogicalSize && (total - rootLogicalSize) > freeNode.weight)
            ? total - rootLogicalSize - freeNode.weight : 0;
        XCTAssertEqual(otherNode.weight, expectedOther, @"other space must use document root size, not zoomed size");
        unsigned long long wrongOther = (total > subLogicalSize && (total - subLogicalSize) > freeNode.weight)
            ? total - subLogicalSize - freeNode.weight : 0;
        XCTAssertNotEqual(otherNode.weight, wrongOther);
        XCTAssertEqual(snapshot.rootNode.weight, subLogicalSize + freeNode.weight + otherNode.weight);
    }
    [self closeStore: store deleteDatabase: NO];
    [token release];
}

- (void) testStoreKindStatisticsShowPackageContentsSubtree
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *scopeRoot = [_fixtureRoot stringByAppendingPathComponent: @"scope"];
    XCTAssertTrue([fm createDirectoryAtPath: [scopeRoot stringByAppendingPathComponent: @"Outer/Inner.app/Contents"]
                               withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue(DIXTestWriteFile([scopeRoot stringByAppendingPathComponent: @"Outer/top.txt"],
                                   [@"abc" dataUsingEncoding: NSUTF8StringEncoding]));
    XCTAssertTrue(DIXTestWriteFile([scopeRoot stringByAppendingPathComponent: @"Outer/Inner.app/Contents/data.json"],
                                   [@"hello" dataUsingEncoding: NSUTF8StringEncoding]));

    NSURL *databaseURL = [self newDatabaseURL];
    DIXSQLiteScanner *scanner = [[[DIXSQLiteScanner alloc] initWithRootURL: [NSURL fileURLWithPath: scopeRoot]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO
                                                               databaseURL: databaseURL] autorelease];
    DIXScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(result.rootSnapshot);
    XCTAssertFalse(result.failed);
    XCTAssertFalse(result.cancelled);
    DIXScanStore *store = [[[DIXScanStore alloc] initWithDatabaseURL: result.databaseURL] autorelease];
    NSString *dbPath = [databaseURL path];
    NSArray *rows = DIXTestFetchRows(dbPath,
        @"SELECT n.id, n.path, n.logical_size, k.name AS kind_name FROM nodes n JOIN kinds k ON k.id = n.kind_id;", nil);
    NSDictionary *outerRow = DIXTestFindRow(rows, @"path", [scopeRoot stringByAppendingPathComponent: @"Outer"]);
    NSDictionary *packageRow = DIXTestFindRow(rows, @"path", [scopeRoot stringByAppendingPathComponent: @"Outer/Inner.app"]);
    NSDictionary *topRow = DIXTestFindRow(rows, @"path", [scopeRoot stringByAppendingPathComponent: @"Outer/top.txt"]);
    NSDictionary *dataRow = DIXTestFindRow(rows, @"path", [scopeRoot stringByAppendingPathComponent: @"Outer/Inner.app/Contents/data.json"]);
    XCTAssertNotNil(outerRow);
    XCTAssertNotNil(packageRow);
    XCTAssertNotNil(topRow);
    XCTAssertNotNil(dataRow);
    DIXNodeID outerID = (DIXNodeID)[[outerRow objectForKey: @"id"] longLongValue];
    NSString *packageKind = [packageRow objectForKey: @"kind_name"];
    NSString *topKind = [topRow objectForKey: @"kind_name"];
    NSString *dataKind = [dataRow objectForKey: @"kind_name"];

    NSDictionary *hiddenStats = [self kindStatsDictionaryForZoomedID: outerID store: store options: DIXViewOptionsMake(NO, NO)];
    unsigned long long hiddenCount = 0, hiddenSize = 0;
    for ( FileKindStatistic *stat in [hiddenStats allValues] )
    {
        hiddenCount += [stat fileCount];
        hiddenSize += [stat size];
    }
    XCTAssertEqual(hiddenCount, 2ULL);
    XCTAssertEqual(hiddenSize, 8ULL);
    FileKindStatistic *hiddenTop = [hiddenStats objectForKey: topKind];
    FileKindStatistic *hiddenPackage = [hiddenStats objectForKey: packageKind];
    XCTAssertEqual((unsigned long long)[hiddenTop fileCount], 1ULL);
    XCTAssertEqual([hiddenTop size], 3ULL);
    XCTAssertEqual((unsigned long long)[hiddenPackage fileCount], 1ULL);
    XCTAssertEqual([hiddenPackage size], 5ULL);
    XCTAssertNil([hiddenStats objectForKey: dataKind]);

    NSDictionary *shownStats = [self kindStatsDictionaryForZoomedID: outerID store: store options: DIXViewOptionsMake(NO, YES)];
    unsigned long long shownCount = 0, shownSize = 0;
    for ( FileKindStatistic *stat in [shownStats allValues] )
    {
        shownCount += [stat fileCount];
        shownSize += [stat size];
    }
    XCTAssertEqual(shownCount, 2ULL);
    XCTAssertEqual(shownSize, 8ULL);
    FileKindStatistic *shownTop = [shownStats objectForKey: topKind];
    FileKindStatistic *shownData = [shownStats objectForKey: dataKind];
    XCTAssertEqual((unsigned long long)[shownTop fileCount], 1ULL);
    XCTAssertEqual([shownTop size], 3ULL);
    XCTAssertNil([shownStats objectForKey: packageKind], @"package folder is a node when contents are shown");
    XCTAssertEqual((unsigned long long)[shownData fileCount], 1ULL);
    XCTAssertEqual([shownData size], 5ULL);

    [self closeStore: store deleteDatabase: NO];
}

- (void) testStoreInFlightCancellationChildrenKindAndTreeMap
{
    // Children query cancellation while SQLite is sorting/scanning.
    NSURL *childrenURL = [self newSyntheticDatabaseWithFolderCount: 30000 filesPerFolder: 0 fileSize: 0];
    DIXScanStore *childrenStore = [[[DIXScanStore alloc] initWithDatabaseURL: childrenURL] autorelease];
    DIXTestCancelAfterToken *childrenToken = [[DIXTestCancelAfterToken alloc] initWithCancelAfterChecks: 8];
    DIXNodePage *childrenPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [childrenStore fetchChildrenOfNodeID: DIXRootNodeID zoomedNodeID: DIXRootNodeID offset: 0 limit: 50
                                     options: DIXViewOptionsMake(NO, NO) token: childrenToken
                                  completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNotNil(childrenPage);
    XCTAssertEqual([childrenPage.rows count], 0u);
    XCTAssertFalse(childrenPage.hasMore);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);
    XCTAssertTrue([childrenToken isCancelled]);
    XCTAssertGreaterThanOrEqual([childrenToken checkCount], 8);
    [childrenToken release];
    [self closeStore: childrenStore deleteDatabase: YES];

    // Kind statistics subtree aggregate cancellation.
    NSURL *kindURL = [self newSyntheticDatabaseWithFolderCount: 1 filesPerFolder: 30000 fileSize: 10];
    DIXScanStore *kindStore = [[[DIXScanStore alloc] initWithDatabaseURL: kindURL] autorelease];
    DIXTestCancelAfterToken *kindToken = [[DIXTestCancelAfterToken alloc] initWithCancelAfterChecks: 8];
    NSArray *stats = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [kindStore fetchKindStatisticsForZoomedNodeID: 2 options: DIXViewOptionsMake(NO, NO) token: kindToken
                                            completion: ^(NSArray *result, NSError *error) { callback(result, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNotNil(stats);
    XCTAssertEqual([stats count], 0u);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);
    XCTAssertTrue([kindToken isCancelled]);
    XCTAssertGreaterThanOrEqual([kindToken checkCount], 8);
    [kindToken release];
    [self closeStore: kindStore deleteDatabase: YES];

    // Tree-map snapshot builder cancellation.
    NSURL *treeURL = [self newSyntheticDatabaseWithFolderCount: 100 filesPerFolder: 10 fileSize: 10];
    DIXScanStore *treeStore = [[[DIXScanStore alloc] initWithDatabaseURL: treeURL] autorelease];
    DIXTestCancelAfterToken *treeToken = [[DIXTestCancelAfterToken alloc] initWithCancelAfterChecks: 8];
    DIXTreeMapOptions options = DIXTreeMapOptionsMake(DIXViewOptionsMake(NO, NO), NO, NO);
    DIXTreeMapSnapshot *treeSnapshot = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [treeStore buildTreeMapSnapshotForRootID: DIXRootNodeID boundsSize: NSMakeSize(5000, 5000)
                                         options: options token: treeToken
                                      completion: ^(DIXTreeMapSnapshot *s, NSError *error) { callback(s, error); }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(treeSnapshot);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);
    XCTAssertTrue([treeToken isCancelled]);
    XCTAssertGreaterThanOrEqual([treeToken checkCount], 8);
    [treeToken release];
    [self closeStore: treeStore deleteDatabase: YES];
}

- (void) testStoreCloseCancelsPendingAndInFlightQueries
{
    NSFileManager *fm = [NSFileManager defaultManager];
    // Pending long selection query when close is requested from main.
    NSURL *pendingURL = [self newSyntheticDatabaseWithFolderCount: 1 filesPerFolder: 30000 fileSize: 10];
    NSURL *pendingDir = [pendingURL URLByDeletingLastPathComponent];
    DIXScanStore *pendingStore = [[[DIXScanStore alloc] initWithDatabaseURL: pendingURL] autorelease];
    DIXQueryToken *pendingToken = [pendingStore newQueryToken];
    __block DIXNodePage *pendingPage = nil;
    __block NSError *pendingError = nil;
    __block BOOL pendingQueryOnMain = NO;
    __block BOOL pendingCloseOnMain = NO;
    XCTestExpectation *queryExpectation = [self expectationWithDescription: @"pending selection query"];
    XCTestExpectation *closeExpectation = [self expectationWithDescription: @"pending close"];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    [pendingStore fetchSelectionPageForKindName: nil zoomedNodeID: DIXRootNodeID searchText: nil scopes: 0
                                 sortDescriptors: nil offset: 0 limit: 100
                                         options: DIXViewOptionsMake(NO, NO) token: pendingToken
                                      completion: ^(DIXNodePage *page, NSError *error) {
        pendingQueryOnMain = [NSThread isMainThread];
        pendingPage = [page retain];
        pendingError = [error retain];
        [queryExpectation fulfill];
    }];
    [pendingStore closeAndDeleteDatabaseWithCompletion: ^{
        pendingCloseOnMain = [NSThread isMainThread];
        [closeExpectation fulfill];
    }];
    [self waitForExpectationsWithTimeout: 10.0 handler: nil];
    NSTimeInterval pendingElapsed = CFAbsoluteTimeGetCurrent() - start;
    XCTAssertTrue(pendingQueryOnMain);
    XCTAssertTrue(pendingCloseOnMain);
    XCTAssertNotNil(pendingPage);
    XCTAssertEqual([pendingPage.rows count], 0u);
    XCTAssertFalse(pendingPage.hasMore);
    XCTAssertNotNil(pendingError);
    XCTAssertEqual(pendingError.code, DIXScanStoreErrorCancelled);
    XCTAssertTrue([pendingToken isCancelled]);
    XCTAssertLessThan(pendingElapsed, 5.0);
    XCTAssertFalse([fm fileExistsAtPath: [pendingURL path]]);
    XCTAssertFalse([fm fileExistsAtPath: [pendingDir path]]);
    [pendingPage release];
    [pendingError release];
    [pendingToken release];

    // Close triggered while a long query is in-flight and stepping progress.
    NSURL *inflightURL = [self newSyntheticDatabaseWithFolderCount: 1 filesPerFolder: 30000 fileSize: 10];
    NSURL *inflightDir = [inflightURL URLByDeletingLastPathComponent];
    DIXScanStore *inflightStore = [[[DIXScanStore alloc] initWithDatabaseURL: inflightURL] autorelease];
    __block BOOL inflightCloseOnMain = NO;
    XCTestExpectation *inflightCloseExpectation = [self expectationWithDescription: @"in-flight close"];
    DIXTestCloseAfterToken *closeToken = [[DIXTestCloseAfterToken alloc] initWithStore: inflightStore
                                                                     closeAfterChecks: 8
                                                                           completion: ^{
        inflightCloseOnMain = [NSThread isMainThread];
        [inflightCloseExpectation fulfill];
    }];
    start = CFAbsoluteTimeGetCurrent();
    DIXNodePage *inflightPage = [self waitForAsync:^(void (^callback)(id, NSError *)) {
        [inflightStore fetchSelectionPageForKindName: nil zoomedNodeID: DIXRootNodeID searchText: nil scopes: 0
                                     sortDescriptors: nil offset: 0 limit: 100
                                             options: DIXViewOptionsMake(NO, NO) token: closeToken
                                          completion: ^(DIXNodePage *page, NSError *error) { callback(page, error); }];
    }];
    NSTimeInterval inflightElapsed = CFAbsoluteTimeGetCurrent() - start;
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNotNil(inflightPage);
    XCTAssertEqual([inflightPage.rows count], 0u);
    XCTAssertFalse(inflightPage.hasMore);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);
    XCTAssertTrue(inflightCloseOnMain);
    XCTAssertTrue([closeToken isCancelled]);
    XCTAssertGreaterThanOrEqual([closeToken checkCount], 8);
    XCTAssertLessThan(inflightElapsed, 5.0);
    XCTAssertFalse([fm fileExistsAtPath: [inflightURL path]]);
    XCTAssertFalse([fm fileExistsAtPath: [inflightDir path]]);
    [closeToken release];
}

- (void) testNodeSnapshotDisplayFoldersWithAndWithoutRootPath
{
    NSString *subPath = [_fixtureRoot stringByAppendingPathComponent: @"sub"];
    NSString *filePath = [subPath stringByAppendingPathComponent: @"a.txt"];
    NSString *topPath = [_fixtureRoot stringByAppendingPathComponent: @"top.txt"];
    NSString *rootDisplayName = [_fixtureRoot lastPathComponent];
    NSString *subDisplayName = @"sub";

    DIXNodeSnapshot *root = DIXTestFileSnapshot(DIXRootNodeID, DIXInvalidNodeID, rootDisplayName, _fixtureRoot, @"Folder",
                                                DIXNodeFlagDirectory, 10, 4096, 10, 3, 0, NO, _fixtureRoot);
    XCTAssertEqualObjects([root displayFolderName], @"");
    XCTAssertEqualObjects([root displayPath], [root displayName]);

    DIXNodeSnapshot *directChild = DIXTestFileSnapshot(10, DIXRootNodeID, @"a.txt", filePath, @"Text", 0,
                                                        3, 4096, 3, 0, 0, NO, _fixtureRoot);
    NSString *expectedRelativeFolder = [NSString pathWithComponents: @[ rootDisplayName, subDisplayName ]];
    XCTAssertEqualObjects([directChild displayFolderName], expectedRelativeFolder);
    XCTAssertEqualObjects([directChild displayPath],
                          [expectedRelativeFolder stringByAppendingPathComponent: [directChild displayName]]);

    DIXNodeSnapshot *topChild = DIXTestFileSnapshot(11, DIXRootNodeID, @"top.txt", topPath, @"Text", 0,
                                                    3, 4096, 3, 0, 0, NO, _fixtureRoot);
    XCTAssertEqualObjects([topChild displayFolderName], rootDisplayName);

    // Without rootPath, displayFolderName falls back to the full displayed parent path.
    DIXNodeSnapshot *withoutRoot = DIXTestFileSnapshot(12, DIXRootNodeID, @"a.txt", filePath, @"Text", 0,
                                                       3, 4096, 3, 0, 0, NO, nil);
    NSArray *fullParentComponents = [[NSFileManager defaultManager] componentsToDisplayForPath: subPath];
    NSString *expectedFullParent = [NSString pathWithComponents: fullParentComponents];
    XCTAssertEqualObjects([withoutRoot displayFolderName], expectedFullParent);
    XCTAssertNotEqualObjects([withoutRoot displayFolderName], expectedRelativeFolder);
    XCTAssertEqualObjects([withoutRoot displayPath],
                          [expectedFullParent stringByAppendingPathComponent: [withoutRoot displayName]]);

    // rootPath must match on a path component boundary (/tmp/rootfoo != /tmp/rootfoobar).
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *fooDir = [_fixtureRoot stringByAppendingPathComponent: @"rootfoo"];
    NSString *foobarDir = [_fixtureRoot stringByAppendingPathComponent: @"rootfoobar"];
    XCTAssertTrue([fm createDirectoryAtPath: fooDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue([fm createDirectoryAtPath: foobarDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    NSString *siblingFilePath = [foobarDir stringByAppendingPathComponent: @"file.txt"];
    DIXNodeSnapshot *sibling = DIXTestFileSnapshot(20, 1, @"file.txt", siblingFilePath, @"Text", 0,
                                                   0, 0, 0, 0, 0, NO, fooDir);
    NSString *expectedSiblingParent = [NSString pathWithComponents:
                                       [fm componentsToDisplayForPath: foobarDir]];
    XCTAssertEqualObjects([sibling displayFolderName], expectedSiblingParent);
    XCTAssertTrue([[sibling displayFolderName] hasSuffix: @"rootfoobar"]);
    XCTAssertNotEqualObjects([sibling displayFolderName], @"rootfoo");

    // Root path "/" still matches absolute paths.
    DIXNodeSnapshot *rootSlashChild = DIXTestFileSnapshot(21, 1, @"file.txt", @"/System/file.txt", @"Text", 0,
                                                          0, 0, 0, 0, 0, NO, @"/");
    XCTAssertTrue([[rootSlashChild displayFolderName] hasSuffix: @"System"]);
    XCTAssertFalse([rootSlashChild displayFolderName] == nil);
}

- (void) testStoreStagingMergeFailureRollsBackAndCleansStaging
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *databaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: databaseURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dbPath = [databaseURL path];
    long long nodeCountBefore = DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil);
    NSString *subPath = [_fixtureRoot stringByAppendingPathComponent: @"sub"];
    NSDictionary *subRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil), @"path", subPath);
    XCTAssertNotNil(subRow);
    DIXNodeID subID = (DIXNodeID)[[subRow objectForKey: @"id"] longLongValue];

    NSError *createError = nil;
    NSURL *stagingDirectoryURL = DIXCreateTemporaryScanDirectoryURL(&createError);
    XCTAssertNotNil(stagingDirectoryURL);
    XCTAssertNil(createError);
    if ( stagingDirectoryURL == nil )
        return;
    [_tempScanDirs addObject: stagingDirectoryURL];
    NSURL *badStagingURL = [stagingDirectoryURL URLByAppendingPathComponent: @"bad.sqlite"];
    XCTAssertTrue([[@"not a sqlite database" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [badStagingURL path] atomically: NO]);

    DIXQueryToken *token = [store newQueryToken];
    DIXNodeSnapshot *newTarget = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [store mergeStagingDatabaseAtURL: badStagingURL
                           replacingPath: subPath
                                targetID: subID
                                parentID: DIXRootNodeID
                                  isRoot: NO
                                 options: DIXViewOptionsMake(NO, NO)
                            zoomedNodeID: DIXRootNodeID
                                   token: token
                              completion: ^(DIXNodeSnapshot *nt, DIXNodeSnapshot *np, DIXNodeSnapshot *nr,
                                            DIXNodeID oid, DIXNodeID nid, NSError *e) {
            callback(nt, e);
        }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(newTarget);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorSQL);
    XCTAssertEqual(DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil), nodeCountBefore);
    XCTAssertNotNil(DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil), @"path", subPath));
    XCTAssertFalse([fm fileExistsAtPath: [badStagingURL path]]);
    XCTAssertFalse([fm fileExistsAtPath: [stagingDirectoryURL path]]);

    // A missing staging file fails safely without touching live rows.
    NSURL *missingStagingURL = [stagingDirectoryURL URLByAppendingPathComponent: @"missing.sqlite"];
    DIXNodeSnapshot *missingTarget = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [store mergeStagingDatabaseAtURL: missingStagingURL
                           replacingPath: subPath
                                targetID: subID
                                parentID: DIXRootNodeID
                                  isRoot: NO
                                 options: DIXViewOptionsMake(NO, NO)
                            zoomedNodeID: DIXRootNodeID
                                   token: token
                              completion: ^(DIXNodeSnapshot *nt, DIXNodeSnapshot *np, DIXNodeSnapshot *nr,
                                            DIXNodeID oid, DIXNodeID nid, NSError *e) {
            callback(nt, e);
        }];
    }];
    XCTAssertNil(missingTarget);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil), nodeCountBefore);

    [self closeStore: store deleteDatabase: YES];
    [token release];
}

- (void) testStoreStagingMergeLargeSubtreeAndRootUsesSQLMapping
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *scopePath = [_fixtureRoot stringByAppendingPathComponent: @"Scope.app"];
    NSString *contentsPath = [scopePath stringByAppendingPathComponent: @"Contents"];
    NSString *bigPath = [contentsPath stringByAppendingPathComponent: @"big"];
    NSString *innerContentsPath = [[contentsPath stringByAppendingPathComponent: @"Inner.app"] stringByAppendingPathComponent: @"Contents"];
    XCTAssertTrue([fm createDirectoryAtPath: bigPath withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue([fm createDirectoryAtPath: innerContentsPath withIntermediateDirectories: YES attributes: nil error: NULL]);
    NSData *oneByte = [@"x" dataUsingEncoding: NSUTF8StringEncoding];
    NSAutoreleasePool *createPool = [[NSAutoreleasePool alloc] init];
    for ( NSUInteger i = 0; i < 1024; i++ )
    {
        NSString *name = [NSString stringWithFormat: @"f%05lu.txt", (unsigned long)i];
        XCTAssertTrue(DIXTestWriteFile([bigPath stringByAppendingPathComponent: name], oneByte));
    }
    [createPool drain];
    XCTAssertTrue(DIXTestWriteFile([contentsPath stringByAppendingPathComponent: @"top.txt"], oneByte));
    XCTAssertTrue(DIXTestWriteFile([innerContentsPath stringByAppendingPathComponent: @"data.json"], oneByte));

    NSURL *liveDatabaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: liveDatabaseURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dbPath = [liveDatabaseURL path];
    NSArray *liveRows = DIXTestFetchRows(dbPath, @"SELECT id, parent_id, path, flags, package_ancestor_id, inside_package FROM nodes;", nil);
    NSDictionary *scopeRow = DIXTestFindRow(liveRows, @"path", scopePath);
    NSDictionary *contentsRow = DIXTestFindRow(liveRows, @"path", contentsPath);
    XCTAssertNotNil(scopeRow);
    XCTAssertNotNil(contentsRow);
    DIXNodeID scopeID = (DIXNodeID)[[scopeRow objectForKey: @"id"] longLongValue];
    DIXNodeID oldContentsID = (DIXNodeID)[[contentsRow objectForKey: @"id"] longLongValue];
    long long nodeCountBefore = DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil);
    long long maxIDBefore = DIXTestCount(dbPath, @"SELECT COALESCE(MAX(id), 0) FROM nodes;", nil);

    NSURL *stagingContentsURL = [self newDatabaseURL];
    DIXSQLiteScanner *contentsScanner = [[[DIXSQLiteScanner alloc] initWithRootURL: [NSURL fileURLWithPath: contentsPath]
                                                                  usePhysicalSize: NO
                                                               showPackageContents: NO
                                                                      databaseURL: stagingContentsURL] autorelease];
    DIXScanResult *contentsResult = [contentsScanner scanWithProgressHandler: nil];
    XCTAssertNotNil(contentsResult.rootSnapshot);
    XCTAssertFalse(contentsResult.failed);
    XCTAssertFalse(contentsResult.cancelled);
    long long stagingContentsNodes = DIXTestCount([stagingContentsURL path], @"SELECT COUNT(*) FROM nodes;", nil);
    XCTAssertGreaterThan(stagingContentsNodes, 1000);

    DIXQueryToken *token = [store newQueryToken];
    DIXNodeSnapshot *newContents = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [store mergeStagingDatabaseAtURL: contentsResult.databaseURL
                           replacingPath: contentsPath
                                targetID: oldContentsID
                                parentID: scopeID
                                  isRoot: NO
                                 options: DIXViewOptionsMake(NO, NO)
                            zoomedNodeID: DIXRootNodeID
                                   token: token
                              completion: ^(DIXNodeSnapshot *nt, DIXNodeSnapshot *np, DIXNodeSnapshot *nr,
                                            DIXNodeID oid, DIXNodeID nid, NSError *e) {
            callback(nt, e);
        }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(newContents);
    XCTAssertNotEqual(newContents.nodeID, oldContentsID);
    XCTAssertEqualObjects(newContents.path, contentsPath);
    XCTAssertTrue(newContents.insidePackage);
    XCTAssertEqual(newContents.packageAncestorID, scopeID);

    NSArray *mergedContentsRows = DIXTestFetchRows(dbPath,
        @"SELECT id, name, path, flags, package_ancestor_id, inside_package FROM nodes "
         "WHERE path = ?1 OR (path >= ?2 AND path < ?3);",
        @[ contentsPath, [contentsPath stringByAppendingString: @"/"], [contentsPath stringByAppendingString: @"0"] ]);
    XCTAssertEqual((long long)[mergedContentsRows count], stagingContentsNodes);
    NSDictionary *topRow = DIXTestFindRow(mergedContentsRows, @"path", [contentsPath stringByAppendingPathComponent: @"top.txt"]);
    NSDictionary *innerAppRow = DIXTestFindRow(mergedContentsRows, @"path", [contentsPath stringByAppendingPathComponent: @"Inner.app"]);
    NSDictionary *dataRow = DIXTestFindRow(mergedContentsRows, @"path", [innerContentsPath stringByAppendingPathComponent: @"data.json"]);
    XCTAssertNotNil(topRow);
    XCTAssertNotNil(innerAppRow);
    XCTAssertNotNil(dataRow);
    XCTAssertEqual([[topRow objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[topRow objectForKey: @"package_ancestor_id"] longLongValue], scopeID);
    XCTAssertEqual([[innerAppRow objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[innerAppRow objectForKey: @"package_ancestor_id"] longLongValue], scopeID);
    XCTAssertNotEqual(([[innerAppRow objectForKey: @"flags"] unsignedLongLongValue] & DIXNodeFlagPackage), 0ULL);
    DIXNodeID newInnerAppID = (DIXNodeID)[[innerAppRow objectForKey: @"id"] longLongValue];
    XCTAssertEqual([[dataRow objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[dataRow objectForKey: @"package_ancestor_id"] longLongValue], newInnerAppID);
    XCTAssertEqual(DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil), nodeCountBefore);
    XCTAssertGreaterThan(DIXTestCount(dbPath, @"SELECT COALESCE(MAX(id), 0) FROM nodes;", nil), maxIDBefore);
    NSMutableSet *uniqueContentsIDs = [NSMutableSet set];
    for ( NSDictionary *row in mergedContentsRows )
    {
        NSNumber *key = [row objectForKey: @"id"];
        XCTAssertFalse([uniqueContentsIDs containsObject: key]);
        [uniqueContentsIDs addObject: key];
    }

    // Root merge of a large structured staging database: preserves root ID 1
    // while remapping all descendants via SQL mapping tables.
    XCTAssertTrue(DIXTestWriteFile([_fixtureRoot stringByAppendingPathComponent: @"appended.txt"], oneByte));
    NSURL *rootStagingURL = [self newDatabaseURL];
    DIXSQLiteScanner *rootScanner = [self scannerWithDatabaseURL: rootStagingURL usePhysicalSize: NO showPackageContents: NO];
    DIXScanResult *rootResult = [rootScanner scanWithProgressHandler: nil];
    XCTAssertNotNil(rootResult.rootSnapshot);
    XCTAssertFalse(rootResult.failed);
    long long rootStagingNodes = DIXTestCount([rootStagingURL path], @"SELECT COUNT(*) FROM nodes;", nil);
    DIXNodeSnapshot *newRoot = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [store mergeStagingDatabaseAtURL: rootResult.databaseURL
                           replacingPath: _fixtureRoot
                                targetID: DIXRootNodeID
                                parentID: DIXInvalidNodeID
                                  isRoot: YES
                                 options: DIXViewOptionsMake(NO, NO)
                            zoomedNodeID: DIXRootNodeID
                                   token: token
                              completion: ^(DIXNodeSnapshot *nt, DIXNodeSnapshot *np, DIXNodeSnapshot *nr,
                                            DIXNodeID oid, DIXNodeID nid, NSError *e) {
            callback(nt, e);
        }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(_lastAsyncError);
    XCTAssertNotNil(newRoot);
    XCTAssertEqual(newRoot.nodeID, DIXRootNodeID);
    XCTAssertEqualObjects(newRoot.path, _fixtureRoot);
    NSArray *rootRowsAfter = DIXTestFetchRows(dbPath,
        @"SELECT id, path, package_ancestor_id, inside_package FROM nodes;", nil);
    XCTAssertNotNil(DIXTestFindRow(rootRowsAfter, @"path", [_fixtureRoot stringByAppendingPathComponent: @"appended.txt"]));
    XCTAssertEqual((long long)[rootRowsAfter count], rootStagingNodes);
    NSDictionary *newScopeRow = DIXTestFindRow(rootRowsAfter, @"path", scopePath);
    NSDictionary *newContentsRow = DIXTestFindRow(rootRowsAfter, @"path", contentsPath);
    NSDictionary *newInnerRow = DIXTestFindRow(rootRowsAfter, @"path", [contentsPath stringByAppendingPathComponent: @"Inner.app"]);
    NSDictionary *newDataRow = DIXTestFindRow(rootRowsAfter, @"path", [innerContentsPath stringByAppendingPathComponent: @"data.json"]);
    XCTAssertNotNil(newScopeRow);
    XCTAssertNotNil(newContentsRow);
    XCTAssertNotNil(newInnerRow);
    XCTAssertNotNil(newDataRow);
    DIXNodeID newScopeID = (DIXNodeID)[[newScopeRow objectForKey: @"id"] longLongValue];
    XCTAssertEqual([[newContentsRow objectForKey: @"inside_package"] intValue], 1);
    XCTAssertEqual([[newContentsRow objectForKey: @"package_ancestor_id"] longLongValue], newScopeID);
    XCTAssertEqual([[newInnerRow objectForKey: @"package_ancestor_id"] longLongValue], newScopeID);
    XCTAssertEqual([[newDataRow objectForKey: @"package_ancestor_id"] longLongValue], [[newInnerRow objectForKey: @"id"] longLongValue]);
    long long nextID = (long long)DIXTestCount(dbPath, @"SELECT CAST(value AS INTEGER) FROM meta WHERE key='next_id';", nil);
    XCTAssertGreaterThan(nextID, maxIDBefore);
    XCTAssertGreaterThanOrEqual(nextID, DIXTestCount(dbPath, @"SELECT COALESCE(MAX(id), 0) FROM nodes;", nil) + 1);

    [self closeStore: store deleteDatabase: YES];
    [token release];
}

- (void) testStoreStagingMergeDetailedCancellationRollsBackBeforeCommit
{
    NSURL *liveDatabaseURL = [self newDatabaseURL];
    DIXScanStore *store = [self scannedStoreWithDatabaseURL: liveDatabaseURL usePhysicalSize: NO showPackageContents: NO];
    NSString *dbPath = [liveDatabaseURL path];
    long long nodeCountBefore = DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil);
    NSString *subPath = [_fixtureRoot stringByAppendingPathComponent: @"sub"];
    NSDictionary *subRow = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil), @"path", subPath);
    XCTAssertNotNil(subRow);
    DIXNodeID oldSubID = (DIXNodeID)[[subRow objectForKey: @"id"] longLongValue];

    NSURL *stagingURL = [self newDatabaseURL];
    NSURL *stagingDirectoryURL = [stagingURL URLByDeletingLastPathComponent];
    DIXSQLiteScanner *contentScanner = [[[DIXSQLiteScanner alloc] initWithRootURL: [NSURL fileURLWithPath: subPath]
                                                                  usePhysicalSize: NO
                                                               showPackageContents: NO
                                                                      databaseURL: stagingURL] autorelease];
    DIXScanResult *scanResult = [contentScanner scanWithProgressHandler: nil];
    XCTAssertNotNil(scanResult.rootSnapshot);
    XCTAssertFalse(scanResult.failed);

    // The detailed merge checks the token before starting, at perform start and
    // immediately before COMMIT (3 checks). Cancelling on the third check must
    // roll back the whole transaction and report committed == NO.
    DIXTestCancelAfterToken *cancelToken = [[[DIXTestCancelAfterToken alloc] initWithCancelAfterChecks: 3] autorelease];
    __block BOOL committedResult = YES;
    DIXNodeSnapshot *newTarget = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [store mergeStagingDatabaseAtURL: stagingURL
                           replacingPath: subPath
                                targetID: oldSubID
                                parentID: DIXRootNodeID
                                  isRoot: NO
                                 options: DIXViewOptionsMake(NO, NO)
                            zoomedNodeID: DIXRootNodeID
                        remapZoomPaths: @[ subPath ]
                          selectedPath: [subPath stringByAppendingPathComponent: @"a.txt"]
                                 token: cancelToken
                            completion: ^(DIXNodeSnapshot *nt, DIXNodeSnapshot *np, DIXNodeSnapshot *nr,
                                          NSArray *zoom, DIXNodeSnapshot *sel, DIXNodeID oldID, DIXNodeID newID,
                                          BOOL committed, NSError *e) {
            committedResult = committed;
            callback(nt, e);
        }];
    }];
    XCTAssertTrue(_lastAsyncOnMain);
    XCTAssertNil(newTarget);
    XCTAssertNotNil(_lastAsyncError);
    XCTAssertEqual(_lastAsyncError.code, DIXScanStoreErrorCancelled);
    XCTAssertFalse(committedResult);
    XCTAssertTrue([cancelToken isCancelled]);
    XCTAssertGreaterThanOrEqual([cancelToken checkCount], 3);
    XCTAssertEqual(DIXTestCount(dbPath, @"SELECT COUNT(*) FROM nodes;", nil), nodeCountBefore);
    NSDictionary *subRowAfter = DIXTestFindRow(DIXTestFetchRows(dbPath, @"SELECT id, path FROM nodes;", nil), @"path", subPath);
    XCTAssertNotNil(subRowAfter);
    XCTAssertEqual([[subRowAfter objectForKey: @"id"] longLongValue], oldSubID);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: [stagingDirectoryURL path]]);

    [self closeStore: store deleteDatabase: YES];
}

- (void)testScanDataPathsHonorEnvOverrides
{
    XCTAssertEqualObjects(DIXScanDataRootPath(), _sandboxSupportPath);
    XCTAssertEqualObjects(DIXScanStoreRootPath(), [_sandboxSupportPath stringByAppendingPathComponent: @"scans"]);
    XCTAssertEqualObjects(DIXLegacyTempScanRootPath(), _sandboxLegacyPath);
    XCTAssertEqualObjects([[DIXLatestScanDatabaseURL() path] stringByStandardizingPath],
                          [[_sandboxSupportPath stringByAppendingPathComponent: @"latest.sqlite"] stringByStandardizingPath]);
}

- (void)testCreateScanDirectoryUsesReadableIDUnderScansRoot
{
    NSError *error = nil;
    NSURL *a = DIXCreateScanDirectoryURL(&error);
    NSURL *b = DIXCreateScanDirectoryURL(&error);
    XCTAssertNotNil(a);
    XCTAssertNil(error);
    XCTAssertEqualObjects([[a path] stringByDeletingLastPathComponent], DIXScanStoreRootPath());
    XCTAssertNotEqualObjects([a path], [b path]);
    NSString *name = [a lastPathComponent];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern: @"^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$" options: 0 error: NULL];
    NSUInteger matches = [re numberOfMatchesInString: name options: 0 range: NSMakeRange(0, [name length])];
    XCTAssertEqual(matches, 1u);
    BOOL isDir = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath: [a path] isDirectory: &isDir];
    XCTAssertTrue(exists && isDir);
}

- (void)testUpdateLatestScanDatabaseLinkIsRelativeAndRepoints
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *d1 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db1 = [d1 URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db1 path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXUpdateLatestScanDatabaseLink(db1);
    NSString *link = [DIXLatestScanDatabaseURL() path];
    NSDictionary *attrs = [fm attributesOfItemAtPath: link error: NULL];
    XCTAssertEqualObjects([attrs fileType], NSFileTypeSymbolicLink);
    NSString *dest1 = [fm destinationOfSymbolicLinkAtPath: link error: NULL];
    NSString *expected1 = [NSString stringWithFormat: @"scans/%@/scan.sqlite", [d1 lastPathComponent]];
    XCTAssertEqualObjects(dest1, expected1);
    NSURL *d2 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db2 = [d2 URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db2 path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXUpdateLatestScanDatabaseLink(db2);
    NSString *dest2 = [fm destinationOfSymbolicLinkAtPath: link error: NULL];
    NSString *expected2 = [NSString stringWithFormat: @"scans/%@/scan.sqlite", [d2 lastPathComponent]];
    XCTAssertEqualObjects(dest2, expected2);
    NSArray *rootEntries = [[fm contentsOfDirectoryAtPath: DIXScanDataRootPath() error: NULL] sortedArrayUsingSelector: @selector(compare:)];
    XCTAssertEqualObjects(rootEntries, (@[ @"latest.sqlite", @"scans" ]));
}

- (void)testStagingScratchHelpersTouchOnlyStagingFiles
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dir = DIXCreateScanDirectoryURL(NULL);
    NSURL *live = [dir URLByAppendingPathComponent: @"scan.sqlite"];
    NSURL *staging = DIXStagingDatabaseURLForScanDatabaseURL(live);
    XCTAssertEqualObjects([staging path], [[dir path] stringByAppendingPathComponent: @"staging.sqlite"]);
    for ( NSString *suffix in @[ @"", @"-wal", @"-shm", @"-journal" ] )
        XCTAssertTrue(DIXTestWriteFile([[staging path] stringByAppendingString: suffix], [@"s" dataUsingEncoding: NSUTF8StringEncoding]));
    XCTAssertTrue(DIXTestWriteFile([live path], [@"l" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXResetScratchDatabaseAtURL(staging);
    XCTAssertTrue([fm fileExistsAtPath: [live path]]);
    for ( NSString *suffix in @[ @"", @"-wal", @"-shm", @"-journal" ] )
        XCTAssertFalse([fm fileExistsAtPath: [[staging path] stringByAppendingString: suffix]]);
    NSString *outside = [_fixtureRoot stringByAppendingPathComponent: @"staging.sqlite"];
    XCTAssertTrue(DIXTestWriteFile(outside, [@"o" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXResetScratchDatabaseAtURL([NSURL fileURLWithPath: outside]);
    XCTAssertTrue([fm fileExistsAtPath: outside]);
}

- (void)testSummarizeScanDataCountsScanDirectoriesAndAllocatedBytes
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *d1 = DIXCreateScanDirectoryURL(NULL);
    NSURL *d2 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db1 = [d1 URLByAppendingPathComponent: @"scan.sqlite"];
    NSURL *staging2 = [d2 URLByAppendingPathComponent: @"staging.sqlite"];
    NSData *big = [NSMutableData dataWithLength: 200 * 1024];
    BOOL wrote = [big writeToFile: [db1 path] atomically: NO];
    XCTAssertTrue(wrote);
    wrote = [big writeToFile: [staging2 path] atomically: NO];
    XCTAssertTrue(wrote);
    NSString *uuid = [[NSUUID UUID] UUIDString];
    NSString *legacyDir = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: uuid];
    BOOL made = [fm createDirectoryAtPath: legacyDir withIntermediateDirectories: YES attributes: nil error: NULL];
    XCTAssertTrue(made);
    wrote = [big writeToFile: [legacyDir stringByAppendingPathComponent: @"scan.sqlite"] atomically: NO];
    XCTAssertTrue(wrote);
    NSString *stray = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: @"stray.txt"];
    XCTAssertTrue(DIXTestWriteFile(stray, [@"stray" dataUsingEncoding: NSUTF8StringEncoding]));
    NSString *outsideBig = [_fixtureRoot stringByAppendingPathComponent: @"outside-big.bin"];
    wrote = [big writeToFile: outsideBig atomically: NO];
    XCTAssertTrue(wrote);
    NSString *linkPath = [[d1 path] stringByAppendingPathComponent: @"link-out"];
    made = [fm createSymbolicLinkAtPath: linkPath withDestinationPath: outsideBig error: NULL];
    XCTAssertTrue(made);

    DIXScanDataSummary s = DIXSummarizeScanData();
    XCTAssertEqual(s.scanCount, 2u);
    XCTAssertGreaterThanOrEqual(s.totalBytes, 3ULL * 200ULL * 1024ULL);
    XCTAssertLessThan(s.totalBytes, 4ULL * 1024ULL * 1024ULL);
}

- (void)testCleanScanDatabasesRemovesOnlyAppOwnedScanData
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *d1 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db1 = [d1 URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db1 path], [@"db" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXUpdateLatestScanDatabaseLink(db1);
    NSString *sentinel = [_fixtureRoot stringByAppendingPathComponent: @"sentinel.txt"];
    XCTAssertTrue(DIXTestWriteFile(sentinel, [@"keep" dataUsingEncoding: NSUTF8StringEncoding]));
    NSString *linkPath = [[d1 path] stringByAppendingPathComponent: @"link-out"];
    BOOL made = [fm createSymbolicLinkAtPath: linkPath withDestinationPath: sentinel error: NULL];
    XCTAssertTrue(made);
    NSString *legacyUUID = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
    made = [fm createDirectoryAtPath: legacyUUID withIntermediateDirectories: YES attributes: nil error: NULL];
    XCTAssertTrue(made);
    NSString *legacyDB = [legacyUUID stringByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile(legacyDB, [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    NSString *legacyStray = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: @"stray.txt"];
    XCTAssertTrue(DIXTestWriteFile(legacyStray, [@"stray" dataUsingEncoding: NSUTF8StringEncoding]));

    DIXCleanScanDatabases();

    XCTAssertFalse([fm fileExistsAtPath: [DIXLatestScanDatabaseURL() path]]);
    NSArray *scanEntries = [fm contentsOfDirectoryAtPath: DIXScanStoreRootPath() error: NULL];
    XCTAssertEqual([scanEntries count], 0u);
    XCTAssertFalse([fm fileExistsAtPath: legacyUUID]);
    XCTAssertTrue([fm fileExistsAtPath: sentinel]);
    XCTAssertTrue([fm fileExistsAtPath: legacyStray]);
    DIXScanDataSummary s = DIXSummarizeScanData();
    XCTAssertEqual(s.scanCount, 0u);
    XCTAssertEqual(s.totalBytes, 0ULL);
}

- (void)testStartupPromptHelperHonorsConfirmation
{
    XCTAssertTrue(DIXIsRunningUnderXCTest());
    __block NSUInteger confirms = 0;
    __block NSUInteger cleans = 0;
    BOOL prompted = DIXHandleStartupCleanupPrompt( ^BOOL(DIXScanDataSummary summary, NSString *root) {
        confirms++;
        return YES;
    }, ^{
        cleans++;
    });
    XCTAssertFalse(prompted);
    XCTAssertEqual(confirms, 0u);
    XCTAssertEqual(cleans, 0u);

    NSURL *d = DIXCreateScanDirectoryURL(NULL);
    NSURL *db = [d URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    prompted = DIXHandleStartupCleanupPrompt( ^BOOL(DIXScanDataSummary summary, NSString *root) {
        XCTAssertEqual(summary.scanCount, 1u);
        XCTAssertGreaterThan(summary.totalBytes, 0ULL);
        XCTAssertEqualObjects(root, DIXScanDataRootPath());
        confirms++;
        return NO;
    }, ^{
        cleans++;
    });
    XCTAssertTrue(prompted);
    XCTAssertEqual(confirms, 1u);
    XCTAssertEqual(cleans, 0u);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: [d path]]);

    __block NSUInteger cleans2 = 0;
    prompted = DIXHandleStartupCleanupPrompt( ^BOOL(DIXScanDataSummary summary, NSString *root) {
        return YES;
    }, ^{
        cleans2++;
        DIXCleanScanDatabases();
    });
    XCTAssertTrue(prompted);
    XCTAssertEqual(cleans2, 1u);
    XCTAssertEqual(DIXSummarizeScanData().scanCount, 0u);
}

@end
