//
//  DIXSQLiteScanner.m
//  Disk Inventory X
//

#import "DIXSQLiteScanner.h"
#import "DIXScanStore.h"
#import "NSURL-Extensions.h"
#import "ScanSettings.h"
#import <sqlite3.h>
#include <fts.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <string.h>
#include <stdlib.h>
#include <stdarg.h>

#pragma mark -----------------progress/result value objects-----------------------

@implementation DIXScanProgress
@synthesize phase = _phase;
@synthesize currentPath = _currentPath;
@synthesize files = _files;
@synthesize folders = _folders;
@synthesize bytes = _bytes;
@synthesize skippedCount = _skippedCount;
@synthesize errorCount = _errorCount;
@synthesize elapsed = _elapsed;
@dynamic path;
@dynamic skipped;
@dynamic error;

- (NSString *) path
{
    return _currentPath;
}

- (void) setPath: (NSString *) path
{
    NSString *copied = [path copy];
    [_currentPath release];
    _currentPath = copied;
}

- (unsigned long long) skipped
{
    return _skippedCount;
}

- (void) setSkipped: (unsigned long long) skipped
{
    _skippedCount = skipped;
}

- (unsigned long long) error
{
    return _errorCount;
}

- (void) setError: (unsigned long long) error
{
    _errorCount = error;
}

- (void) dealloc
{
    [_currentPath release];
    [super dealloc];
}

- (id) copyWithZone: (NSZone *) zone
{
    DIXScanProgress *copy = [[DIXScanProgress allocWithZone: zone] init];
    copy.phase = _phase;
    copy.currentPath = _currentPath;
    copy.files = _files;
    copy.folders = _folders;
    copy.bytes = _bytes;
    copy.skippedCount = _skippedCount;
    copy.errorCount = _errorCount;
    copy.elapsed = _elapsed;
    return copy;
}
@end

@implementation DIXScanErrorEntry
@synthesize path = _path;
@synthesize reason = _reason;

+ (DIXScanErrorEntry *) entryWithPath: (NSString *) path reason: (NSString *) reason
{
    DIXScanErrorEntry *entry = [[[DIXScanErrorEntry alloc] init] autorelease];
    entry.path = path;
    entry.reason = reason;
    return entry;
}

- (void) dealloc
{
    [_path release];
    [_reason release];
    [super dealloc];
}
@end

@implementation DIXScanResult
@synthesize databaseURL = _databaseURL;
@synthesize rootSnapshot = _rootSnapshot;
@synthesize files = _files;
@synthesize folders = _folders;
@synthesize bytes = _bytes;
@synthesize skippedCount = _skippedCount;
@synthesize errorCount = _errorCount;
@synthesize elapsed = _elapsed;
@synthesize cancelled = _cancelled;
@synthesize failed = _failed;
@synthesize failureReason = _failureReason;

- (void) dealloc
{
    [_databaseURL release];
    [_rootSnapshot release];
    [_failureReason release];
    [super dealloc];
}
@end

#pragma mark -----------------C helpers-----------------------

static NSString *DIXStringFromFSRep(const char *rep)
{
    if ( rep == NULL )
        return @"";
    NSString *string = [[NSString alloc] initWithBytes: rep length: strlen(rep) encoding: NSUTF8StringEncoding];
    if ( string == nil )
        return [[NSFileManager defaultManager] stringWithFileSystemRepresentation: rep length: strlen(rep)];
    return [string autorelease];
}

static NSSet *DIXMountedVolumePaths(void)
{
    NSMutableSet *paths = [NSMutableSet set];
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if ( count <= 0 )
        return paths;
    struct statfs *mounts = malloc(sizeof(struct statfs) * (size_t)count);
    if ( mounts == NULL )
        return paths;
    int actual = getfsstat(mounts, (int)(sizeof(struct statfs) * (size_t)count), MNT_NOWAIT);
    for ( int i = 0; i < actual; i++ )
    {
        if ( mounts[i].f_mntonname[0] == '\0' )
            continue;
        NSString *path = [[[NSString alloc] initWithBytes: mounts[i].f_mntonname
                                                   length: strlen(mounts[i].f_mntonname)
                                                 encoding: NSUTF8StringEncoding] autorelease];
        if ( path == nil )
            path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation: mounts[i].f_mntonname
                                                                                length: strlen(mounts[i].f_mntonname)];
        path = [path stringByStandardizingPath];
        if ( [path length] > 0 )
            [paths addObject: path];
    }
    free(mounts);
    return paths;
}

static void DIXSetFailure(NSString **slot, NSString *format, ...)
{
    if ( slot == NULL || *slot != nil )
        return;
    va_list args;
    va_start(args, format);
    *slot = [[NSString alloc] initWithFormat: format arguments: args];
    va_end(args);
}

static BOOL DIXExecSQL(sqlite3 *db, const char *sql, NSString **failureReason)
{
    char *errorMessage = NULL;
    int rc = sqlite3_exec(db, sql, NULL, NULL, &errorMessage);
    if ( rc != SQLITE_OK )
    {
        NSString *message = errorMessage != NULL ? [NSString stringWithUTF8String: errorMessage] : @"unknown error";
        DIXSetFailure(failureReason, @"Scan database error: %@", message ?: @"unknown error");
        if ( errorMessage != NULL )
            sqlite3_free(errorMessage);
        return NO;
    }
    return YES;
}

#pragma mark -----------------SQLite writer-----------------------

typedef struct
{
    sqlite3 *db;
    sqlite3_stmt *insertKind;
    sqlite3_stmt *selectKindID;
    sqlite3_stmt *insertNode;
    sqlite3_stmt *updateNode;
    sqlite3_stmt *updateFlags;
    sqlite3_stmt *insertMeta;
    sqlite3_stmt *insertKindStat;
    sqlite3_stmt *insertError;
    sqlite3_stmt *insertSkipped;
    BOOL inTransaction;
    NSUInteger pendingRows;
    NSTimeInterval lastCommitTime;
} DIXScanWriter;

typedef struct
{
    unsigned long long countAll;
    unsigned long long logicalAll;
    unsigned long long physicalAll;
    unsigned long long countNoPkg;
    unsigned long long logicalNoPkg;
    unsigned long long physicalNoPkg;
} DIXKindAccumulator;

typedef struct
{
    DIXNodeID nodeID;
    DIXNodeID kindID;
    char *path;
    unsigned long long logical;
    unsigned long long physical;
    uint64_t childCount;
    DIXNodeFlags flags;
    BOOL isPackage;
    BOOL insidePackage;
    DIXNodeID packageAncestorID;
} DIXFolderFrame;

static BOOL DIXPrepareStatement(sqlite3 *db, const char *sql, sqlite3_stmt **outStatement, NSString **failureReason)
{
    int rc = sqlite3_prepare_v2(db, sql, -1, outStatement, NULL);
    if ( rc != SQLITE_OK )
    {
        DIXSetFailure(failureReason, @"Unable to prepare scan statement: %s", sqlite3_errmsg(db));
        return NO;
    }
    return YES;
}

static void DIXFinalizeWriterStatements(DIXScanWriter *writer)
{
    sqlite3_stmt **statements[] = {
        &writer->insertKind, &writer->selectKindID, &writer->insertNode,
        &writer->updateNode, &writer->updateFlags, &writer->insertMeta,
        &writer->insertKindStat, &writer->insertError, &writer->insertSkipped
    };
    for ( size_t i = 0; i < sizeof(statements) / sizeof(statements[0]); i++ )
    {
        if ( *statements[i] != NULL )
        {
            sqlite3_finalize(*statements[i]);
            *statements[i] = NULL;
        }
    }
}

static BOOL DIXBindText(sqlite3_stmt *stmt, int index, NSString *string)
{
    const char *utf8 = string != nil ? [string UTF8String] : "";
    if ( utf8 == NULL )
        utf8 = "";
    return sqlite3_bind_text(stmt, index, utf8, -1, SQLITE_TRANSIENT) == SQLITE_OK;
}

static BOOL DIXStepExpectDone(sqlite3_stmt *stmt, sqlite3 *db, NSString **failureReason)
{
    int rc = sqlite3_step(stmt);
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    if ( rc != SQLITE_DONE )
    {
        DIXSetFailure(failureReason, @"Scan database write failed: %s", sqlite3_errmsg(db));
        return NO;
    }
    return YES;
}

static BOOL DIXInsertNodeRow(DIXScanWriter *writer,
                             DIXNodeID nodeID,
                             DIXNodeID parentID,
                             NSString *name,
                             NSString *path,
                             DIXNodeID kindID,
                             DIXNodeFlags flags,
                             unsigned long long logicalSize,
                             unsigned long long physicalSize,
                             uint64_t childCount,
                             DIXNodeID packageAncestorID,
                             BOOL insidePackage,
                             NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->insertNode;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    BOOL ok = sqlite3_bind_int64(stmt, 1, nodeID) == SQLITE_OK;
    if ( parentID == DIXInvalidNodeID )
        ok = ok && sqlite3_bind_null(stmt, 2) == SQLITE_OK;
    else
        ok = ok && sqlite3_bind_int64(stmt, 2, parentID) == SQLITE_OK;
    ok = ok && DIXBindText(stmt, 3, name);
    ok = ok && DIXBindText(stmt, 4, path);
    ok = ok && sqlite3_bind_int64(stmt, 5, kindID) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 6, (int64_t)flags) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 7, (int64_t)logicalSize) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 8, (int64_t)physicalSize) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 9, (int64_t)childCount) == SQLITE_OK;
    if ( packageAncestorID == DIXInvalidNodeID )
        ok = ok && sqlite3_bind_null(stmt, 10) == SQLITE_OK;
    else
        ok = ok && sqlite3_bind_int64(stmt, 10, packageAncestorID) == SQLITE_OK;
    ok = ok && sqlite3_bind_int(stmt, 11, insidePackage ? 1 : 0) == SQLITE_OK;
    if ( !ok )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan node row: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXUpdateNodeRow(DIXScanWriter *writer,
                             DIXNodeID nodeID,
                             unsigned long long logicalSize,
                             unsigned long long physicalSize,
                             uint64_t childCount,
                             DIXNodeFlags flags,
                             NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->updateNode;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    BOOL ok = sqlite3_bind_int64(stmt, 1, nodeID) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 2, (int64_t)logicalSize) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 3, (int64_t)physicalSize) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 4, (int64_t)childCount) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 5, (int64_t)flags) == SQLITE_OK;
    if ( !ok )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan folder update: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXUpdateFlagsRow(DIXScanWriter *writer,
                              DIXNodeID nodeID,
                              DIXNodeFlags flags,
                              NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->updateFlags;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    BOOL ok = sqlite3_bind_int64(stmt, 1, nodeID) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 2, (int64_t)flags) == SQLITE_OK;
    if ( !ok )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan flags update: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXInsertMetaRow(DIXScanWriter *writer, NSString *key, NSString *value, NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->insertMeta;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    if ( !DIXBindText(stmt, 1, key) || !DIXBindText(stmt, 2, value) )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan meta row: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXInsertKindStatRow(DIXScanWriter *writer,
                                 DIXNodeID kindID,
                                 const DIXKindAccumulator *acc,
                                 NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->insertKindStat;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    BOOL ok = sqlite3_bind_int64(stmt, 1, kindID) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 2, (int64_t)acc->countAll) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 3, (int64_t)acc->logicalAll) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 4, (int64_t)acc->physicalAll) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 5, (int64_t)acc->countNoPkg) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 6, (int64_t)acc->logicalNoPkg) == SQLITE_OK;
    ok = ok && sqlite3_bind_int64(stmt, 7, (int64_t)acc->physicalNoPkg) == SQLITE_OK;
    if ( !ok )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan kind stats row: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXInsertErrorRow(DIXScanWriter *writer, NSString *path, NSString *reason, NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->insertError;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    if ( !DIXBindText(stmt, 1, path) || !DIXBindText(stmt, 2, reason) )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan error row: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXInsertSkippedRow(DIXScanWriter *writer, NSString *path, NSString **failureReason)
{
    sqlite3_stmt *stmt = writer->insertSkipped;
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    if ( !DIXBindText(stmt, 1, path) )
    {
        DIXSetFailure(failureReason, @"Unable to bind scan skipped row: %s", sqlite3_errmsg(writer->db));
        sqlite3_reset(stmt);
        return NO;
    }
    if ( !DIXStepExpectDone(stmt, writer->db, failureReason) )
        return NO;
    writer->pendingRows++;
    return YES;
}

static BOOL DIXTransactionCommand(DIXScanWriter *writer, const char *sql, NSString **failureReason)
{
    char *errorMessage = NULL;
    int rc = sqlite3_exec(writer->db, sql, NULL, NULL, &errorMessage);
    if ( rc != SQLITE_OK )
    {
        if ( errorMessage != NULL )
        {
            DIXSetFailure(failureReason, @"Scan database transaction failed: %s", errorMessage);
            sqlite3_free(errorMessage);
        }
        else
            DIXSetFailure(failureReason, @"Scan database transaction failed: %s", sqlite3_errmsg(writer->db));
        return NO;
    }
    return YES;
}

static BOOL DIXCommitAndBegin(DIXScanWriter *writer, NSString **failureReason)
{
    if ( !DIXTransactionCommand(writer, "COMMIT;", failureReason) )
        return NO;
    writer->inTransaction = NO;
    writer->pendingRows = 0;
    writer->lastCommitTime = [NSDate timeIntervalSinceReferenceDate];
    if ( !DIXTransactionCommand(writer, "BEGIN;", failureReason) )
        return NO;
    writer->inTransaction = YES;
    return YES;
}

static DIXKindAccumulator *DIXKindAccumulatorFor(DIXKindAccumulator **accumulators, size_t *capacity, DIXNodeID kindID)
{
    if ( kindID <= 0 )
        return NULL;
    size_t needed = (size_t)kindID + 1;
    if ( needed > *capacity )
    {
        size_t newCapacity = *capacity > 0 ? *capacity : 16;
        while ( newCapacity < needed )
            newCapacity *= 2;
        DIXKindAccumulator *grown = realloc(*accumulators, newCapacity * sizeof(DIXKindAccumulator));
        if ( grown == NULL )
            return NULL;
        memset(grown + *capacity, 0, (newCapacity - *capacity) * sizeof(DIXKindAccumulator));
        *accumulators = grown;
        *capacity = newCapacity;
    }
    return &(*accumulators)[kindID];
}

static BOOL DIXFinalizeTopFolder(DIXFolderFrame *frames,
                                 NSUInteger *count,
                                 DIXScanWriter *writer,
                                 DIXKindAccumulator **kindAccumulators,
                                 size_t *kindCapacity,
                                 NSString **failureReason)
{
    if ( *count <= 1 )
        return YES;
    DIXFolderFrame *frame = &frames[*count - 1];
    if ( frame->isPackage && frame->nodeID != DIXRootNodeID )
    {
        BOOL hiddenByPackage = frame->insidePackage && frame->packageAncestorID != DIXRootNodeID;
        if ( !hiddenByPackage )
        {
            DIXKindAccumulator *acc = DIXKindAccumulatorFor(kindAccumulators, kindCapacity, frame->kindID);
            if ( acc == NULL )
            {
                DIXSetFailure(failureReason, @"Out of memory accumulating kind statistics");
                return NO;
            }
            acc->countNoPkg += 1;
            acc->logicalNoPkg += frame->logical;
            acc->physicalNoPkg += frame->physical;
        }
    }
    if ( !DIXUpdateNodeRow(writer, frame->nodeID, frame->logical, frame->physical,
                           frame->childCount, frame->flags, failureReason) )
        return NO;
    DIXFolderFrame *parent = &frames[*count - 2];
    parent->logical += frame->logical;
    parent->physical += frame->physical;
    free(frame->path);
    frame->path = NULL;
    (*count)--;
    return YES;
}

static void DIXRemoveScanDatabaseArtifacts(NSURL *databaseURL)
{
    if ( databaseURL == nil || ![databaseURL isFileURL] )
        return;
    NSString *path = [databaseURL path];
    if ( [path length] == 0 )
        return;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if ( [fm fileExistsAtPath: path isDirectory: &isDirectory] )
        [fm removeItemAtPath: path error: NULL];
    NSArray *sidecars = @[ @"-wal", @"-shm", @"-journal" ];
    for ( NSString *suffix in sidecars )
    {
        NSString *sidecar = [path stringByAppendingString: suffix];
        if ( [fm fileExistsAtPath: sidecar] )
            [fm removeItemAtPath: sidecar error: NULL];
    }
    NSURL *parentURL = [databaseURL URLByDeletingLastPathComponent];
    if ( parentURL != nil )
        DIXRemoveTempScanDirectory(parentURL);
}

#pragma mark -----------------scanner-----------------------

@interface DIXSQLiteScanner ()
- (void) publishProgress: (DIXScanProgress *) progress
             withHandler: (DIXSQLiteScannerProgressBlock) handler
                   force: (BOOL) force;
- (DIXScanResult *) cancelledResultWithProgress: (DIXScanProgress *) progress
                                         handler: (DIXSQLiteScannerProgressBlock) handler
                                       startTime: (NSTimeInterval) startTime;
- (BOOL) pathIsExcluded: (NSString *) path;
- (NSString *) fileUTIForExtension: (NSString *) ext;
- (NSString *) packageUTIForExtension: (NSString *) ext;
- (DIXNodeID) kindIDForUTI: (NSString *) uti
              fallbackPath: (NSString *) path
                   writer: (DIXScanWriter *) writer
            failureReason: (NSString **) failureReason;
@end

@implementation DIXSQLiteScanner

- (id) initWithRootURL: (NSURL *) rootURL
       usePhysicalSize: (BOOL) usePhysicalSize
    showPackageContents: (BOOL) showPackageContents
           databaseURL: (NSURL *) databaseURL
{
    self = [super init];
    if ( self != nil )
    {
        _rootURL = [rootURL copy];
        _usePhysicalSize = usePhysicalSize;
        _showPackageContents = showPackageContents;
        _databaseURL = [databaseURL copy];
        _excludedPatterns = [[NSArray alloc] init];
        _progressCondition = [[NSCondition alloc] init];
        _cancelled = 0;
        _utiCache = [[NSMutableDictionary alloc] init];
        _kindNameByUTI = [[NSMutableDictionary alloc] init];
        _kindIDByUTI = [[NSMutableDictionary alloc] init];
        _kindIDByName = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (void) dealloc
{
    [_rootURL release];
    [_databaseURL release];
    [_excludedPatterns release];
    [_progressCondition release];
    [_latestProgress release];
    [_utiCache release];
    [_kindNameByUTI release];
    [_kindIDByUTI release];
    [_kindIDByName release];
    [super dealloc];
}

@synthesize excludedPatterns = _excludedPatterns;

- (void) requestCancel
{
    __atomic_store_n(&_cancelled, 1, __ATOMIC_RELAXED);
}

- (BOOL) isCancelled
{
    return __atomic_load_n(&_cancelled, __ATOMIC_RELAXED) != 0;
}

- (DIXScanProgress *) latestProgress
{
    [_progressCondition lock];
    DIXScanProgress *progress = [[_latestProgress retain] autorelease];
    [_progressCondition unlock];
    return progress;
}

- (void) publishProgress: (DIXScanProgress *) progress
             withHandler: (DIXSQLiteScannerProgressBlock) handler
                   force: (BOOL) force
{
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if ( !force && _hasEmittedInitialProgress && (now - _lastProgressTime) < 0.1 )
        return;

    _hasEmittedInitialProgress = YES;
    _lastProgressTime = now;

    DIXScanProgress *snapshot = [[progress copy] autorelease];
    [_progressCondition lock];
    [_latestProgress release];
    _latestProgress = [snapshot retain];
    [_progressCondition unlock];

    if ( handler != nil )
        handler(snapshot);
}

- (DIXScanResult *) cancelledResultWithProgress: (DIXScanProgress *) progress
                                         handler: (DIXSQLiteScannerProgressBlock) handler
                                       startTime: (NSTimeInterval) startTime
{
    progress.phase = DIXScanPhaseCancelled;
    progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
    [self publishProgress: progress withHandler: handler force: YES];

    DIXScanResult *result = [[[DIXScanResult alloc] init] autorelease];
    result.cancelled = YES;
    result.files = progress.files;
    result.folders = progress.folders;
    result.bytes = progress.bytes;
    result.skippedCount = progress.skippedCount;
    result.errorCount = progress.errorCount;
    result.elapsed = progress.elapsed;
    result.databaseURL = nil;
    result.rootSnapshot = nil;
    return result;
}

- (BOOL) pathIsExcluded: (NSString *) path
{
    if ( [_excludedPatterns count] == 0 )
        return NO;
    return [ScanSettings path: path matchesAnyPattern: _excludedPatterns];
}

- (NSString *) fileUTIForExtension: (NSString *) ext
{
    if ( [ext length] == 0 )
        return @"public.data";

    NSString *key = [@"file:" stringByAppendingString: ext];
    id cached = [_utiCache objectForKey: key];
    if ( cached != nil )
        return (cached == [NSNull null]) ? @"public.data" : cached;

    CFStringRef cfUTI = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension,
                                                             (__bridge CFStringRef)ext,
                                                             NULL);
    NSString *uti = nil;
    if ( cfUTI != NULL )
    {
        uti = [[(NSString *)cfUTI retain] autorelease];
        [_utiCache setObject: uti forKey: key];
        CFRelease(cfUTI);
    }
    else
    {
        [_utiCache setObject: [NSNull null] forKey: key];
    }
    return uti != nil ? uti : @"public.data";
}

- (NSString *) packageUTIForExtension: (NSString *) ext
{
    if ( [ext length] == 0 )
        return nil;

    NSString *key = [@"pkg:" stringByAppendingString: ext];
    id cached = [_utiCache objectForKey: key];
    if ( cached != nil )
        return (cached == [NSNull null]) ? nil : cached;

    CFStringRef cfUTI = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension,
                                                             (__bridge CFStringRef)ext,
                                                             (__bridge CFStringRef)@"com.apple.package");
    NSString *uti = nil;
    if ( cfUTI != NULL )
    {
        NSString *candidate = (NSString *)cfUTI;
        if ( ![candidate hasPrefix: @"dyn."] )
            uti = [[candidate retain] autorelease];
        if ( uti != nil )
            [_utiCache setObject: uti forKey: key];
        else
            [_utiCache setObject: [NSNull null] forKey: key];
        CFRelease(cfUTI);
        return uti;
    }
    [_utiCache setObject: [NSNull null] forKey: key];
    return nil;
}

- (DIXNodeID) kindIDForUTI: (NSString *) uti
              fallbackPath: (NSString *) path
                   writer: (DIXScanWriter *) writer
            failureReason: (NSString **) failureReason
{
    NSString *cacheKey = uti != nil ? uti : @"public.data";
    NSNumber *cachedID = [_kindIDByUTI objectForKey: cacheKey];
    if ( cachedID != nil )
        return (DIXNodeID)[cachedID longLongValue];

    NSString *kindName = [_kindNameByUTI objectForKey: cacheKey];
    if ( kindName == nil )
    {
        NSString *computed = nil;
        if ( uti != nil )
        {
            CFStringRef description = UTTypeCopyDescription((CFStringRef)uti);
            if ( description != NULL )
            {
                computed = [(NSString *)description copy];
                CFRelease(description);
            }
        }
        if ( [computed length] == 0 )
        {
            [computed release];
            NSString *fallback = nil;
            if ( path != nil )
                fallback = [[NSURL fileURLWithPath: path] getStringValue: NSURLLocalizedTypeDescriptionKey];
            if ( [fallback length] == 0 )
                fallback = uti != nil ? uti : NSLocalizedString(@"Unknown", @"");
            computed = [fallback copy];
        }
        if ( computed == nil )
            computed = [@"" copy];
        [_kindNameByUTI setObject: computed forKey: cacheKey];
        [computed release];
        kindName = [_kindNameByUTI objectForKey: cacheKey];
    }
    if ( [kindName length] == 0 )
        kindName = NSLocalizedString(@"Unknown", @"");

    NSNumber *kindNumber = [_kindIDByName objectForKey: kindName];
    if ( kindNumber == nil )
    {
        sqlite3_stmt *insertStmt = writer->insertKind;
        sqlite3_reset(insertStmt);
        sqlite3_clear_bindings(insertStmt);
        if ( !DIXBindText(insertStmt, 1, kindName) ||
             !DIXStepExpectDone(insertStmt, writer->db, failureReason) )
            return 0;

        sqlite3_stmt *selectStmt = writer->selectKindID;
        sqlite3_reset(selectStmt);
        sqlite3_clear_bindings(selectStmt);
        if ( !DIXBindText(selectStmt, 1, kindName) )
        {
            DIXSetFailure(failureReason, @"Unable to bind kind lookup: %s", sqlite3_errmsg(writer->db));
            sqlite3_reset(selectStmt);
            return 0;
        }
        int rc = sqlite3_step(selectStmt);
        if ( rc != SQLITE_ROW )
        {
            DIXSetFailure(failureReason, @"Kind lookup failed: %s", sqlite3_errmsg(writer->db));
            sqlite3_reset(selectStmt);
            sqlite3_clear_bindings(selectStmt);
            return 0;
        }
        DIXNodeID kindID = (DIXNodeID)sqlite3_column_int64(selectStmt, 0);
        sqlite3_reset(selectStmt);
        sqlite3_clear_bindings(selectStmt);
        kindNumber = [NSNumber numberWithLongLong: kindID];
        [_kindIDByName setObject: kindNumber forKey: kindName];
        writer->pendingRows++;
    }
    [_kindIDByUTI setObject: kindNumber forKey: cacheKey];
    return (DIXNodeID)[kindNumber longLongValue];
}

- (DIXScanResult *) scanWithProgressHandler: (DIXSQLiteScannerProgressBlock) handler
{
    NSTimeInterval startTime = [NSDate timeIntervalSinceReferenceDate];
    NSString *rootPath = [_rootURL path] ?: @"";
    NSURL *databaseURL = _databaseURL;

    DIXScanProgress *progress = [[DIXScanProgress alloc] init];
    progress.phase = DIXScanPhasePreparing;
    progress.currentPath = rootPath;
    progress.elapsed = 0;
    [self publishProgress: progress withHandler: handler force: YES];

    DIXScanWriter writer;
    memset(&writer, 0, sizeof(writer));
    BOOL failure = NO;
    BOOL cancelled = NO;
    BOOL success = NO;
    NSString *failureReason = nil;
    DIXFolderFrame *stack = NULL;
    NSUInteger stackCount = 0;
    NSUInteger stackCapacity = 0;
    DIXKindAccumulator *kindAccumulators = NULL;
    size_t kindCapacity = 0;
    FTS *fts = NULL;
    char *pathCopy = NULL;
    NSAutoreleasePool *batchPool = nil;
    NSSet *mountedVolumePaths = nil;
    NSString *rootName = nil;
    NSString *rootKindName = nil;
    DIXNodeID rootKindID = 0;
    DIXNodeFlags rootFlags = 0;
    BOOL rootIsDirectory = NO;
    DIXNodeID nextID = 2;
    NSString *standardizedRootPath = nil;
    struct stat rootStat;
    BOOL haveRootStat = NO;
    dev_t rootDevice = 0;
    NSTimeInterval finalElapsed = 0;
    unsigned long long rootLogicalFinal = 0;
    unsigned long long rootPhysicalFinal = 0;
    uint64_t rootChildCountFinal = 0;
    DIXNodeFlags rootFlagsFinal = 0;
    NSError *fileError = nil;
    DIXScanResult *result = nil;

    if ( [self isCancelled] )
    {
        cancelled = YES;
        goto cleanup;
    }
    if ( _rootURL == nil || databaseURL == nil )
    {
        DIXSetFailure(&failureReason, NSLocalizedString(@"Unable to initialize root item", @""));
        failure = YES;
        goto cleanup;
    }

    {
        NSString *dbPath = [databaseURL path];
        if ( [dbPath length] == 0 )
        {
            DIXSetFailure(&failureReason, NSLocalizedString(@"Unable to create scan database", @""));
            failure = YES;
            goto cleanup;
        }
        NSString *dbDirectory = [dbPath stringByDeletingLastPathComponent];
        if ( [dbDirectory length] > 0 &&
             ![[NSFileManager defaultManager] createDirectoryAtPath: dbDirectory
                                       withIntermediateDirectories: YES
                                                        attributes: nil
                                                             error: &fileError] )
        {
            DIXSetFailure(&failureReason, NSLocalizedString(@"Unable to create scan database directory", @""));
            failure = YES;
            goto cleanup;
        }

        int openRC = sqlite3_open_v2([dbPath fileSystemRepresentation], &writer.db,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL);
        if ( openRC != SQLITE_OK || writer.db == NULL )
        {
            DIXSetFailure(&failureReason, NSLocalizedString(@"Unable to create scan database", @""));
            failure = YES;
            goto cleanup;
        }
        sqlite3_busy_timeout(writer.db, 5000);

        const char *pragmas =
            "PRAGMA foreign_keys = ON;"
            "PRAGMA journal_mode = OFF;"
            "PRAGMA synchronous = OFF;"
            "PRAGMA temp_store = FILE;"
            "PRAGMA cache_size = -8192;"
            "PRAGMA user_version = 1;";
        if ( !DIXExecSQL(writer.db, pragmas, &failureReason) ||
             !DIXExecSQL(writer.db, [DIXScanSchemaV1SQL UTF8String], &failureReason) )
        {
            failure = YES;
            goto cleanup;
        }

        if ( !DIXPrepareStatement(writer.db, "INSERT OR IGNORE INTO kinds(name) VALUES (?1);", &writer.insertKind, &failureReason) ||
             !DIXPrepareStatement(writer.db, "SELECT id FROM kinds WHERE name = ?1;", &writer.selectKindID, &failureReason) ||
             !DIXPrepareStatement(writer.db,
                "INSERT INTO nodes (id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count, package_ancestor_id, inside_package) "
                "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);", &writer.insertNode, &failureReason) ||
             !DIXPrepareStatement(writer.db,
                "UPDATE nodes SET logical_size = ?2, physical_size = ?3, child_count = ?4, flags = ?5 WHERE id = ?1;",
                &writer.updateNode, &failureReason) ||
             !DIXPrepareStatement(writer.db, "UPDATE nodes SET flags = ?2 WHERE id = ?1;", &writer.updateFlags, &failureReason) ||
             !DIXPrepareStatement(writer.db, "INSERT OR REPLACE INTO meta(key, value) VALUES (?1, ?2);", &writer.insertMeta, &failureReason) ||
             !DIXPrepareStatement(writer.db,
                "INSERT OR REPLACE INTO kind_stats (kind_id, count_all, logical_all, physical_all, count_no_pkg, logical_no_pkg, physical_no_pkg) "
                "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);", &writer.insertKindStat, &failureReason) ||
             !DIXPrepareStatement(writer.db, "INSERT INTO scan_errors(path, reason) VALUES (?1, ?2);", &writer.insertError, &failureReason) ||
             !DIXPrepareStatement(writer.db, "INSERT INTO skipped_paths(path) VALUES (?1);", &writer.insertSkipped, &failureReason) )
        {
            failure = YES;
            goto cleanup;
        }

        if ( !DIXTransactionCommand(&writer, "BEGIN;", &failureReason) )
        {
            failure = YES;
            goto cleanup;
        }
        writer.inTransaction = YES;
        writer.lastCommitTime = [NSDate timeIntervalSinceReferenceDate];
    }

    // Root row (id 1, parent NULL).
    rootName = [_rootURL lastPathComponent];
    if ( [rootName length] == 0 )
        rootName = [rootPath lastPathComponent];
    if ( [rootName length] == 0 )
        rootName = rootPath;
    rootIsDirectory = [_rootURL isDirectory];
    BOOL rootIsPackage = rootIsDirectory && [_rootURL isPackage];
    BOOL rootIsAlias = [_rootURL isAliasOrSymbolicLink];
    rootFlags = (rootIsDirectory ? DIXNodeFlagDirectory : 0)
              | (rootIsPackage ? DIXNodeFlagPackage : 0)
              | (rootIsAlias ? DIXNodeFlagAlias : 0);
    NSString *rootUTI = [_rootURL getStringValue: NSURLTypeIdentifierKey];
    if ( [rootUTI length] == 0 )
        rootUTI = rootIsDirectory ? @"public.folder" : @"public.data";
    rootKindID = [self kindIDForUTI: rootUTI fallbackPath: rootPath writer: &writer failureReason: &failureReason];
    if ( rootKindID == 0 )
    {
        failure = YES;
        goto cleanup;
    }
    rootKindName = [[_kindNameByUTI objectForKey: (rootUTI != nil ? rootUTI : @"public.data")] retain];
    if ( rootKindName == nil )
        rootKindName = [@"" retain];

    if ( !DIXInsertNodeRow(&writer, DIXRootNodeID, DIXInvalidNodeID, rootName, rootPath, rootKindID,
                           rootFlags, 0, 0, 0, DIXInvalidNodeID, NO, &failureReason) )
    {
        failure = YES;
        goto cleanup;
    }

    stackCapacity = 64;
    stack = calloc(stackCapacity, sizeof(DIXFolderFrame));
    if ( stack == NULL )
    {
        DIXSetFailure(&failureReason, @"Out of memory allocating scan stack");
        failure = YES;
        goto cleanup;
    }
    stack[0].nodeID = DIXRootNodeID;
    stack[0].kindID = rootKindID;
    stack[0].path = strdup([rootPath fileSystemRepresentation] ?: "");
    if ( stack[0].path == NULL )
    {
        DIXSetFailure(&failureReason, @"Out of memory allocating scan stack");
        failure = YES;
        goto cleanup;
    }
    stack[0].logical = 0;
    stack[0].physical = 0;
    stack[0].childCount = 0;
    stack[0].flags = rootFlags;
    stack[0].isPackage = rootIsPackage;
    stack[0].insidePackage = NO;
    stack[0].packageAncestorID = DIXInvalidNodeID;
    stackCount = 1;

    haveRootStat = (lstat([rootPath fileSystemRepresentation], &rootStat) == 0);
    rootDevice = haveRootStat ? rootStat.st_dev : 0;

    pathCopy = strdup([rootPath fileSystemRepresentation] ?: "");
    if ( pathCopy == NULL )
    {
        DIXSetFailure(&failureReason, @"Out of memory allocating scan path");
        failure = YES;
        goto cleanup;
    }
    char *ftsPaths[2] = { pathCopy, NULL };
    fts = fts_open(ftsPaths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if ( fts == NULL )
    {
        DIXSetFailure(&failureReason, NSLocalizedString(@"Unable to start directory traversal", @""));
        failure = YES;
        goto cleanup;
    }

    mountedVolumePaths = DIXMountedVolumePaths();
    standardizedRootPath = [rootPath stringByStandardizingPath];
    progress.phase = DIXScanPhaseEnumerating;
    BOOL firstItem = YES;
    NSUInteger entryBatchCount = 0;
    batchPool = [[NSAutoreleasePool alloc] init];

    FTSENT *entry = NULL;
    while ( (entry = fts_read(fts)) != NULL )
    {
        if ( [self isCancelled] )
        {
            cancelled = YES;
            break;
        }

        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if ( writer.pendingRows >= 4096 || (now - writer.lastCommitTime) >= 0.1 )
        {
            if ( [self isCancelled] )
            {
                cancelled = YES;
                break;
            }
            if ( !DIXCommitAndBegin(&writer, &failureReason) )
            {
                failure = YES;
                break;
            }
        }

        entryBatchCount++;
        if ( entryBatchCount >= 512 )
        {
            [batchPool release];
            batchPool = [[NSAutoreleasePool alloc] init];
            entryBatchCount = 0;
        }

        int info = entry->fts_info;
        if ( entry->fts_level == 0 )
        {
            if ( info == FTS_DNR || info == FTS_ERR || info == FTS_NS )
            {
                NSString *reason = (info == FTS_DNR) ? NSLocalizedString(@"Folder could not be read", @"")
                                                      : NSLocalizedString(@"Folder could not be accessed", @"");
                rootFlags |= DIXNodeFlagInaccessible;
                if ( !DIXUpdateFlagsRow(&writer, DIXRootNodeID, rootFlags, &failureReason) )
                {
                    failure = YES;
                    break;
                }
                stack[0].flags |= DIXNodeFlagInaccessible;
                if ( !DIXInsertErrorRow(&writer, rootPath, reason, &failureReason) )
                {
                    failure = YES;
                    break;
                }
                progress.errorCount++;
            }
            continue;
        }

        if ( info == FTS_DP )
        {
            if ( stackCount > 1 && stack[stackCount - 1].path != NULL && entry->fts_path != NULL &&
                 strcmp(stack[stackCount - 1].path, entry->fts_path) == 0 )
            {
                if ( !DIXFinalizeTopFolder(stack, &stackCount, &writer, &kindAccumulators, &kindCapacity, &failureReason) )
                {
                    failure = YES;
                    break;
                }
            }
            continue;
        }

        BOOL topIsErrorEntry = info == FTS_DNR
            && stackCount > 1
            && stack[stackCount - 1].path != NULL
            && entry->fts_path != NULL
            && strcmp(stack[stackCount - 1].path, entry->fts_path) == 0;
        while ( !topIsErrorEntry && stackCount > (NSUInteger)entry->fts_level && stackCount > 1 )
        {
            if ( !DIXFinalizeTopFolder(stack, &stackCount, &writer, &kindAccumulators, &kindCapacity, &failureReason) )
            {
                failure = YES;
                break;
            }
        }
        if ( failure )
            break;
        if ( stackCount == 0 )
        {
            DIXSetFailure(&failureReason, @"Invalid scan folder stack");
            failure = YES;
            break;
        }

        DIXFolderFrame *parentFrame = &stack[stackCount - 1];
        NSString *name = DIXStringFromFSRep(entry->fts_name);
        NSString *fullPath = DIXStringFromFSRep(entry->fts_path);

        if ( info == FTS_DNR || info == FTS_NS || info == FTS_ERR )
        {
            NSString *reason = nil;
            if ( info == FTS_DNR )
                reason = NSLocalizedString(@"Folder could not be read", @"");
            else if ( info == FTS_NS )
                reason = NSLocalizedString(@"Item attributes could not be read", @"");
            else
                reason = NSLocalizedString(@"Directory traversal error", @"");

            if ( info == FTS_DNR )
            {
                BOOL alreadyInserted = stackCount > 1
                    && stack[stackCount - 1].path != NULL
                    && entry->fts_path != NULL
                    && strcmp(stack[stackCount - 1].path, entry->fts_path) == 0;
                if ( alreadyInserted )
                {
                    DIXFolderFrame *top = &stack[stackCount - 1];
                    DIXNodeFlags newFlags = top->flags | DIXNodeFlagInaccessible;
                    if ( !DIXUpdateFlagsRow(&writer, top->nodeID, newFlags, &failureReason) )
                    {
                        failure = YES;
                        break;
                    }
                    top->flags = newFlags;
                }
                else
                {
                    NSURL *url = [NSURL fileURLWithPath: fullPath];
                    NSString *urlUTI = [url getStringValue: NSURLTypeIdentifierKey];
                    if ( [urlUTI length] == 0 )
                        urlUTI = @"public.folder";
                    BOOL package = [url isPackage];
                    DIXNodeID kindID = [self kindIDForUTI: urlUTI fallbackPath: fullPath writer: &writer failureReason: &failureReason];
                    if ( kindID == 0 )
                    {
                        failure = YES;
                        break;
                    }
                    DIXNodeFlags flags = DIXNodeFlagDirectory
                                       | (package ? DIXNodeFlagPackage : 0)
                                       | DIXNodeFlagInaccessible;
                    BOOL insidePackage = parentFrame->insidePackage || parentFrame->isPackage;
                    DIXNodeID packageAncestorID = parentFrame->isPackage ? parentFrame->nodeID : parentFrame->packageAncestorID;
                    DIXNodeID nodeID = nextID++;
                    if ( !DIXInsertNodeRow(&writer, nodeID, parentFrame->nodeID, name, fullPath, kindID,
                                           flags, 0, 0, 0, packageAncestorID, insidePackage, &failureReason) )
                    {
                        failure = YES;
                        break;
                    }
                    parentFrame->childCount++;
                    progress.folders++;
                }
            }

            if ( !DIXInsertErrorRow(&writer, fullPath, reason, &failureReason) )
            {
                failure = YES;
                break;
            }
            progress.errorCount++;
            progress.currentPath = fullPath;
            progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
            [self publishProgress: progress withHandler: handler force: NO];
            continue;
        }

        if ( [self pathIsExcluded: fullPath] )
        {
            if ( !DIXInsertSkippedRow(&writer, fullPath, &failureReason) )
            {
                failure = YES;
                break;
            }
            progress.skippedCount++;
            if ( info == FTS_D || (entry->fts_statp != NULL && S_ISDIR(entry->fts_statp->st_mode)) )
                fts_set(fts, entry, FTS_SKIP);
            progress.currentPath = fullPath;
            progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
            [self publishProgress: progress withHandler: handler force: NO];
            continue;
        }

        BOOL isSymlink = (info == FTS_SL || info == FTS_SLNONE)
                         || (entry->fts_statp != NULL && S_ISLNK(entry->fts_statp->st_mode));
        BOOL isFolder = !isSymlink
                        && ((info == FTS_D)
                            || (entry->fts_statp != NULL && S_ISDIR(entry->fts_statp->st_mode)));
        BOOL isPackage = NO;
        NSString *uti = nil;
        NSString *ext = [name pathExtension];

        if ( isSymlink )
        {
            uti = @"public.symlink";
        }
        else if ( isFolder )
        {
            if ( [ext length] == 0 )
            {
                uti = @"public.folder";
            }
            else
            {
                NSString *packageUTI = [self packageUTIForExtension: ext];
                if ( packageUTI != nil )
                {
                    isPackage = YES;
                    uti = packageUTI;
                }
                else
                {
                    uti = [self fileUTIForExtension: ext];
                    if ( uti == nil || [uti hasPrefix: @"dyn."] )
                    {
                        NSString *urlUTI = [[NSURL fileURLWithPath: fullPath] getStringValue: NSURLTypeIdentifierKey];
                        if ( urlUTI != nil )
                            uti = urlUTI;
                    }
                }
            }
        }
        else
        {
            uti = [self fileUTIForExtension: ext];
        }
        if ( uti == nil )
            uti = isFolder ? @"public.folder" : @"public.data";

        BOOL skipDescendants = NO;
        if ( isFolder )
        {
            NSString *standardizedFullPath = [fullPath stringByStandardizingPath];
            BOOL isMountPoint = entry->fts_level > 0
                && standardizedFullPath != nil
                && ![standardizedFullPath isEqualToString: standardizedRootPath]
                && [mountedVolumePaths containsObject: standardizedFullPath];
            BOOL isForeignDevice = entry->fts_statp != NULL && rootDevice != 0 && entry->fts_statp->st_dev != rootDevice;
            if ( isMountPoint || (isForeignDevice && ![[NSURL fileURLWithPath: fullPath] isFirmlink]) )
            {
                skipDescendants = YES;
                fts_set(fts, entry, FTS_SKIP);
                NSString *urlUTI = [[NSURL fileURLWithPath: fullPath] getStringValue: NSURLTypeIdentifierKey];
                if ( urlUTI != nil )
                    uti = urlUTI;
            }
        }

        DIXNodeID kindID = [self kindIDForUTI: uti fallbackPath: fullPath writer: &writer failureReason: &failureReason];
        if ( kindID == 0 )
        {
            failure = YES;
            break;
        }

        unsigned long long logicalSize = 0;
        unsigned long long physicalSize = 0;
        if ( !isFolder && entry->fts_statp != NULL )
        {
            if ( entry->fts_statp->st_size > 0 )
                logicalSize = (unsigned long long)entry->fts_statp->st_size;
            if ( entry->fts_statp->st_blocks > 0 )
                physicalSize = (unsigned long long)entry->fts_statp->st_blocks * 512ULL;
        }

        DIXNodeFlags flags = (isFolder ? DIXNodeFlagDirectory : 0)
                           | (isPackage ? DIXNodeFlagPackage : 0)
                           | (isSymlink ? DIXNodeFlagAlias : 0);
        BOOL insidePackage = parentFrame->insidePackage || parentFrame->isPackage;
        DIXNodeID packageAncestorID = parentFrame->isPackage ? parentFrame->nodeID : parentFrame->packageAncestorID;
        DIXNodeID nodeID = nextID++;

        if ( !DIXInsertNodeRow(&writer, nodeID, parentFrame->nodeID, name, fullPath, kindID,
                               flags, logicalSize, physicalSize, 0, packageAncestorID, insidePackage, &failureReason) )
        {
            failure = YES;
            break;
        }
        parentFrame->childCount++;

        if ( isFolder )
        {
            progress.folders++;
            if ( !skipDescendants )
            {
                if ( stackCount == stackCapacity )
                {
                    NSUInteger newCapacity = stackCapacity * 2;
                    DIXFolderFrame *grown = realloc(stack, newCapacity * sizeof(DIXFolderFrame));
                    if ( grown == NULL )
                    {
                        DIXSetFailure(&failureReason, @"Out of memory growing scan stack");
                        failure = YES;
                        break;
                    }
                    stack = grown;
                    stackCapacity = newCapacity;
                }
                char *framePath = strdup([fullPath fileSystemRepresentation] ?: "");
                if ( framePath == NULL )
                {
                    DIXSetFailure(&failureReason, @"Out of memory allocating scan stack path");
                    failure = YES;
                    break;
                }
                DIXFolderFrame frame;
                frame.nodeID = nodeID;
                frame.kindID = kindID;
                frame.path = framePath;
                frame.logical = 0;
                frame.physical = 0;
                frame.childCount = 0;
                frame.flags = flags;
                frame.isPackage = isPackage;
                frame.insidePackage = insidePackage;
                frame.packageAncestorID = packageAncestorID;
                stack[stackCount++] = frame;
            }
        }
        else
        {
            progress.files++;
            unsigned long long selectedSize = _usePhysicalSize ? physicalSize : logicalSize;
            progress.bytes += selectedSize;
            parentFrame->logical += logicalSize;
            parentFrame->physical += physicalSize;

            DIXKindAccumulator *acc = DIXKindAccumulatorFor(&kindAccumulators, &kindCapacity, kindID);
            if ( acc == NULL )
            {
                DIXSetFailure(&failureReason, @"Out of memory accumulating kind statistics");
                failure = YES;
                break;
            }
            acc->countAll += 1;
            acc->logicalAll += logicalSize;
            acc->physicalAll += physicalSize;
            BOOL hiddenByPackage = insidePackage && packageAncestorID != DIXRootNodeID;
            if ( !hiddenByPackage )
            {
                acc->countNoPkg += 1;
                acc->logicalNoPkg += logicalSize;
                acc->physicalNoPkg += physicalSize;
            }
        }

        progress.currentPath = fullPath;
        progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
        [self publishProgress: progress withHandler: handler force: firstItem];
        firstItem = NO;
    }

    if ( batchPool != nil )
    {
        [batchPool release];
        batchPool = nil;
    }
    if ( fts != NULL )
    {
        fts_close(fts);
        fts = NULL;
    }

    if ( failure )
        goto cleanup;
    if ( cancelled || [self isCancelled] )
    {
        cancelled = YES;
        goto cleanup;
    }

    while ( stackCount > 1 )
    {
        if ( !DIXFinalizeTopFolder(stack, &stackCount, &writer, &kindAccumulators, &kindCapacity, &failureReason) )
        {
            failure = YES;
            goto cleanup;
        }
    }

    progress.phase = DIXScanPhaseClassifying;
    progress.currentPath = rootPath;
    progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
    [self publishProgress: progress withHandler: handler force: YES];
    if ( [self isCancelled] )
    {
        cancelled = YES;
        goto cleanup;
    }

    if ( !DIXUpdateNodeRow(&writer, DIXRootNodeID, stack[0].logical, stack[0].physical,
                           stack[0].childCount, stack[0].flags, &failureReason) )
    {
        failure = YES;
        goto cleanup;
    }

    DIXNodeID kindCount = (DIXNodeID)[_kindIDByName count];
    for ( DIXNodeID kid = 1; kid <= kindCount; kid++ )
    {
        DIXKindAccumulator *acc = DIXKindAccumulatorFor(&kindAccumulators, &kindCapacity, kid);
        if ( acc == NULL )
        {
            DIXSetFailure(&failureReason, @"Out of memory accumulating kind statistics");
            failure = YES;
            goto cleanup;
        }
        if ( acc->countAll == 0 && acc->countNoPkg == 0 )
            continue;
        if ( !DIXInsertKindStatRow(&writer, kid, acc, &failureReason) )
        {
            failure = YES;
            goto cleanup;
        }
    }

    NSTimeInterval writeElapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
    NSArray *metaKeys = @[ @"root_path", @"root_id", @"total_files", @"total_folders", @"total_bytes",
                           @"elapsed", @"scan_physical_size", @"scan_show_packages", @"schema_version", @"next_id" ];
    NSArray *metaValues = @[ rootPath,
                             [NSString stringWithFormat: @"%d", (int)DIXRootNodeID],
                             [NSString stringWithFormat: @"%llu", progress.files],
                             [NSString stringWithFormat: @"%llu", progress.folders],
                             [NSString stringWithFormat: @"%llu", progress.bytes],
                             [NSString stringWithFormat: @"%.6f", writeElapsed],
                             _usePhysicalSize ? @"1" : @"0",
                             _showPackageContents ? @"1" : @"0",
                             [NSString stringWithFormat: @"%ld", (long)DIXScanSchemaVersion],
                             [NSString stringWithFormat: @"%lld", (long long)nextID] ];
    for ( NSUInteger i = 0; i < [metaKeys count]; i++ )
    {
        if ( !DIXInsertMetaRow(&writer, [metaKeys objectAtIndex: i], [metaValues objectAtIndex: i], &failureReason) )
        {
            failure = YES;
            goto cleanup;
        }
    }

    if ( [self isCancelled] )
    {
        cancelled = YES;
        goto cleanup;
    }
    if ( !DIXTransactionCommand(&writer, "COMMIT;", &failureReason) )
    {
        failure = YES;
        goto cleanup;
    }
    writer.inTransaction = NO;

    rootLogicalFinal = stack[0].logical;
    rootPhysicalFinal = stack[0].physical;
    rootChildCountFinal = stack[0].childCount;
    rootFlagsFinal = stack[0].flags;
    finalElapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;

    progress.phase = DIXScanPhaseFinished;
    progress.currentPath = rootPath;
    progress.elapsed = finalElapsed;
    [self publishProgress: progress withHandler: handler force: YES];
    success = YES;

cleanup:
    if ( !success && writer.inTransaction && writer.db != NULL )
    {
        sqlite3_exec(writer.db, "ROLLBACK;", NULL, NULL, NULL);
        writer.inTransaction = NO;
    }
    DIXFinalizeWriterStatements(&writer);
    if ( writer.db != NULL )
    {
        sqlite3_close(writer.db);
        writer.db = NULL;
    }
    if ( batchPool != nil )
    {
        [batchPool release];
        batchPool = nil;
    }
    if ( fts != NULL )
    {
        fts_close(fts);
        fts = NULL;
    }
    free(pathCopy);
    pathCopy = NULL;
    if ( stack != NULL )
    {
        for ( NSUInteger i = 0; i < stackCount; i++ )
            free(stack[i].path);
        free(stack);
        stack = NULL;
    }
    free(kindAccumulators);
    kindAccumulators = NULL;

    if ( success )
    {
        DIXNodeSnapshot *rootSnapshot = [[DIXNodeSnapshot alloc] initWithNodeID: DIXRootNodeID
                                                                       parentID: DIXInvalidNodeID
                                                                           name: rootName
                                                                           path: rootPath
                                                                       kindName: rootKindName
                                                                          flags: rootFlagsFinal
                                                                    logicalSize: rootLogicalFinal
                                                                   physicalSize: rootPhysicalFinal
                                                                      sizeValue: _usePhysicalSize ? rootPhysicalFinal : rootLogicalFinal
                                                                     childCount: (NSUInteger)rootChildCountFinal
                                                              packageAncestorID: DIXInvalidNodeID
                                                                  insidePackage: NO
                                                                           type: DIXNodeTypeFile
                                                                       rootPath: rootPath];
        result = [[DIXScanResult alloc] init];
        result.databaseURL = databaseURL;
        result.rootSnapshot = rootSnapshot;
        result.files = progress.files;
        result.folders = progress.folders;
        result.bytes = progress.bytes;
        result.skippedCount = progress.skippedCount;
        result.errorCount = progress.errorCount;
        result.elapsed = finalElapsed;
        result.cancelled = NO;
        result.failed = NO;
        [rootSnapshot release];
        [result autorelease];
    }
    else
    {
        DIXRemoveScanDatabaseArtifacts(databaseURL);
        if ( cancelled )
        {
            result = [self cancelledResultWithProgress: progress handler: handler startTime: startTime];
        }
        else
        {
            DIXScanResult *failedResult = [[[DIXScanResult alloc] init] autorelease];
            failedResult.failed = YES;
            failedResult.cancelled = NO;
            failedResult.failureReason = failureReason ?: NSLocalizedString(@"Scan failed", @"");
            failedResult.files = progress.files;
            failedResult.folders = progress.folders;
            failedResult.bytes = progress.bytes;
            failedResult.skippedCount = progress.skippedCount;
            failedResult.errorCount = progress.errorCount;
            failedResult.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
            failedResult.databaseURL = nil;
            failedResult.rootSnapshot = nil;
            result = failedResult;
        }
    }

    [progress release];
    [failureReason release];
    [rootKindName release];
    return result;
}

@end
