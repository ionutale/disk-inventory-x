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

@interface DIXSQLiteModelTests : XCTestCase
{
    NSString *_fixtureRoot;
    NSMutableArray<NSURL *> *_tempScanDirs;
}
@end

@implementation DIXSQLiteModelTests

- (void) setUp
{
    [super setUp];
    _tempScanDirs = [[NSMutableArray alloc] init];
    _fixtureRoot = [[NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat: @"dix-sqlite-tests-%@", [[NSUUID UUID] UUIDString]]] retain];
    NSFileManager *fm = [NSFileManager defaultManager];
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
    if ( _fixtureRoot != nil )
        [fm removeItemAtPath: _fixtureRoot error: NULL];
    [_fixtureRoot release];
    _fixtureRoot = nil;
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
    // Starting budget from the brief (180 B/item); tighten only with measured baselines.
    XCTAssertLessThan( bytesPerItem, 180.0, @"SQLite scanner live memory regressed" );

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

    // Special/placeholder/aggregate identity is by type, not node ID/name/size.
    DIXNodeSnapshot *free1 = [DIXNodeSnapshot freeSpaceItemForParentID: 1 size: 100];
    DIXNodeSnapshot *free2 = [DIXNodeSnapshot specialItemWithType: DIXNodeTypeFreeSpace parentID: 9 size: 999];
    DIXNodeSnapshot *other = [DIXNodeSnapshot otherSpaceItemForParentID: 1 size: 100];
    XCTAssertEqualObjects(free1, free2);
    XCTAssertEqual([free1 hash], [free2 hash]);
    XCTAssertNotEqualObjects(free1, other);
    XCTAssertNotEqualObjects(free1, original);

    DIXNodeSnapshot *placeholder1 = [DIXNodeSnapshot placeholderWithNodeID: -1001 parentID: 1 name: @"Loading 1..."];
    DIXNodeSnapshot *placeholder2 = [DIXNodeSnapshot placeholderWithNodeID: -1002 parentID: 2 name: @"Loading 2..."];
    XCTAssertEqualObjects(placeholder1, placeholder2);
    XCTAssertEqual([placeholder1 hash], [placeholder2 hash]);
    XCTAssertNotEqualObjects(placeholder1, free1);
    XCTAssertNotEqualObjects(placeholder1, original);

    DIXNodeSnapshot *aggregate1 = [DIXNodeSnapshot aggregateWithNodeID: -2001 parentID: 1 name: @"10 smaller items" size: 500 childCount: 10];
    DIXNodeSnapshot *aggregate2 = [DIXNodeSnapshot aggregateWithNodeID: -2002 parentID: 2 name: @"5 smaller items" size: 50 childCount: 5];
    XCTAssertEqualObjects(aggregate1, aggregate2);
    XCTAssertEqual([aggregate1 hash], [aggregate2 hash]);
    XCTAssertNotEqualObjects(aggregate1, placeholder1);
    XCTAssertNotEqualObjects(aggregate1, free1);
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

@end
