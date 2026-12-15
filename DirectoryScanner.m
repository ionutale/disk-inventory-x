//
//  DirectoryScanner.m
//  Disk Inventory X
//

#import "DirectoryScanner.h"
#import "FSItem.h"
#import "FileKindStatistic.h"
#import "NSURL-Extensions.h"
#import "ScanSettings.h"
#include <fts.h>
#include <sys/stat.h>
#include <string.h>
#include <stdlib.h>
#include <sys/mount.h>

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
        NSString *path = [[NSString stringWithFileSystemRepresentation: mounts[i].f_mntonname
                                                                 length: strlen(mounts[i].f_mntonname)] stringByStandardizingPath];
        if ( [path length] > 0 )
            [paths addObject: path];
    }
    free(mounts);
    return paths;
}

@interface FSItem (ScannerInitializer)
- (id) initWithURL: (NSURL *) url
            parent: (FSItem *) parent
     setKindString: (BOOL) setKindString
   usePhysicalSize: (BOOL) usePhysicalSize;
- (id) initWithName: (NSString *) name
             parent: (FSItem *) parent
           isFolder: (BOOL) isFolder
          isPackage: (BOOL) isPackage
        logicalSize: (UInt64) logicalSize
       physicalSize: (UInt64) physicalSize
                uti: (NSString *) uti
     usePhysicalSize: (BOOL) usePhysicalSize
      setKindString: (BOOL) setKindString;
- (void) setKindStringFromUTI: (NSString *) uti fallbackURL: (NSURL *) url;
@end

@implementation ScanProgress
@synthesize phase = _phase;
@synthesize currentPath = _currentPath;
@synthesize files = _files;
@synthesize folders = _folders;
@synthesize bytes = _bytes;
@synthesize skippedCount = _skippedCount;
@synthesize errorCount = _errorCount;
@synthesize elapsed = _elapsed;

- (void) dealloc
{
    [_currentPath release];
    [super dealloc];
}

- (id) copyWithZone: (NSZone *) zone
{
    ScanProgress *copy = [[ScanProgress allocWithZone: zone] init];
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

@implementation ScanErrorEntry
@synthesize path = _path;
@synthesize reason = _reason;

+ (ScanErrorEntry *) entryWithPath: (NSString *) path reason: (NSString *) reason
{
    ScanErrorEntry *entry = [[[ScanErrorEntry alloc] init] autorelease];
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

@implementation ScanResult
@synthesize rootItem = _rootItem;
@synthesize kindStatistics = _kindStatistics;
@synthesize errors = _errors;
@synthesize skippedPaths = _skippedPaths;
@synthesize files = _files;
@synthesize folders = _folders;
@synthesize bytes = _bytes;
@synthesize skippedCount = _skippedCount;
@synthesize elapsed = _elapsed;
@synthesize cancelled = _cancelled;
@synthesize failed = _failed;
@synthesize failureReason = _failureReason;

- (void) dealloc
{
    [_rootItem release];
    [_kindStatistics release];
    [_errors release];
    [_skippedPaths release];
    [_failureReason release];
    [super dealloc];
}
@end

@implementation DirectoryScanner

- (id) initWithRootURL: (NSURL *) rootURL
       usePhysicalSize: (BOOL) usePhysicalSize
    showPackageContents: (BOOL) showPackageContents
{
    self = [super init];
    if ( self != nil )
    {
        _rootURL = [rootURL copy];
        _usePhysicalSize = usePhysicalSize;
        _showPackageContents = showPackageContents;
        _excludedPatterns = [[NSArray alloc] init];
        _progressCondition = [[NSCondition alloc] init];
        _utiCache = [[NSMutableDictionary alloc] init];
        _cancelled = 0;
    }
    return self;
}

- (void) dealloc
{
    [_rootURL release];
    [_excludedPatterns release];
    [_progressCondition release];
    [_latestProgress release];
    [_utiCache release];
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

- (ScanProgress *) latestProgress
{
    [_progressCondition lock];
    ScanProgress *progress = [[_latestProgress retain] autorelease];
    [_progressCondition unlock];
    return progress;
}

- (void) publishProgress: (ScanProgress *) progress
             withHandler: (DirectoryScannerProgressBlock) handler
                   force: (BOOL) force
{
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if ( !force && _hasEmittedInitialProgress && (now - _lastProgressTime) < 0.1 )
        return;

    _hasEmittedInitialProgress = YES;
    _lastProgressTime = now;

    ScanProgress *snapshot = [[progress copy] autorelease];
    [_progressCondition lock];
    [_latestProgress release];
    _latestProgress = [snapshot retain];
    [_progressCondition unlock];

    if ( handler != nil )
        handler(snapshot);
}

- (ScanResult *) cancelledResultWithProgress: (ScanProgress *) progress
                                     handler: (DirectoryScannerProgressBlock) handler
                                   startTime: (NSTimeInterval) startTime
{
    progress.phase = ScanPhaseCancelled;
    progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
    [self publishProgress: progress withHandler: handler force: YES];
    ScanResult *result = [[[ScanResult alloc] init] autorelease];
    result.cancelled = YES;
    result.files = progress.files;
    result.folders = progress.folders;
    result.bytes = progress.bytes;
    result.skippedCount = progress.skippedCount;
    result.elapsed = progress.elapsed;
    return result;
}

- (BOOL) pathIsExcluded: (NSString *) path
{
    if ( [_excludedPatterns count] == 0 )
        return NO;
    return [ScanSettings path: path matchesAnyPattern: _excludedPatterns];
}

- (void) addItem: (FSItem *) item toKindStatistics: (NSMutableDictionary *) stats
{
    if ( item == nil || [item isSpecialItem] )
        return;
    
    NSString *kindName = [item kindName];
    if ( kindName == nil )
        return;
    
    FileKindStatistic *stat = [stats objectForKey: kindName];
    if ( stat == nil )
    {
        stat = [[FileKindStatistic alloc] initWithItem: item];
        [stats setObject: stat forKey: kindName];
        [stat release];
    }
    else
    {
        [stat addItem: item];
    }
}

- (BOOL) itemIsNode: (FSItem *) item
{
    if ( !item.isFolder )
        return NO;
    if ( item.isPackage && !_showPackageContents )
        return NO;
    return YES;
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
        uti = (NSString *)cfUTI;
        [_utiCache setObject: uti forKey: key];
        CFRelease(cfUTI);
    }
    else
    {
        [_utiCache setObject: [NSNull null] forKey: key];
    }
    if ( uti == nil )
        uti = @"public.data";
    return uti;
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
            uti = candidate;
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

- (ScanResult *) scanWithProgressHandler: (DirectoryScannerProgressBlock) handler
{
    NSTimeInterval startTime = [NSDate timeIntervalSinceReferenceDate];
    NSString *rootPath = [_rootURL path];

    ScanProgress *progress = [[[ScanProgress alloc] init] autorelease];
    progress.phase = ScanPhasePreparing;
    progress.currentPath = rootPath;
    progress.elapsed = 0;
    [self publishProgress: progress withHandler: handler force: YES];

    if ( [self isCancelled] )
        return [self cancelledResultWithProgress: progress handler: handler startTime: startTime];

    FSItem *rootItem = [[FSItem alloc] initWithURL: _rootURL];
    if ( rootItem == nil )
    {
        ScanResult *result = [[[ScanResult alloc] init] autorelease];
        result.failed = YES;
        result.failureReason = NSLocalizedString(@"Unable to initialize root item", @"");
        result.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
        return result;
    }

    NSMutableArray *errors = [NSMutableArray array];
    NSMutableArray *skippedPaths = [NSMutableArray array];
    NSMutableArray<FSItem *> *itemStack = [[NSMutableArray alloc] init];
    [itemStack addObject: rootItem];

    struct stat rootStat;
    BOOL haveRootStat = (lstat([rootPath fileSystemRepresentation], &rootStat) == 0);
    dev_t rootDevice = haveRootStat ? rootStat.st_dev : 0;

    char *pathCopy = strdup([rootPath fileSystemRepresentation]);
    char *paths[2] = { pathCopy, NULL };
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if ( fts == NULL )
    {
        [itemStack release];
        [rootItem release];
        free(pathCopy);
        ScanResult *result = [[[ScanResult alloc] init] autorelease];
        result.failed = YES;
        result.failureReason = NSLocalizedString(@"Unable to start directory traversal", @"");
        result.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
        return result;
    }

    NSSet *mountedVolumePaths = DIXMountedVolumePaths();
    NSString *standardizedRootPath = [rootPath stringByStandardizingPath];
    BOOL cancelled = NO;
    BOOL firstItem = YES;
    progress.phase = ScanPhaseEnumerating;
    FTSENT *entry = NULL;
    NSAutoreleasePool *batchPool = [[NSAutoreleasePool alloc] init];
    NSUInteger batchCount = 0;

    while ( (entry = fts_read(fts)) != NULL )
    {
        if ( [self isCancelled] )
        {
            cancelled = YES;
            break;
        }

        int info = entry->fts_info;
        if ( entry->fts_level == 0 )
        {
            if ( info == FTS_DNR || info == FTS_ERR || info == FTS_NS )
            {
                [rootItem setInaccessible: YES];
                [errors addObject: [ScanErrorEntry entryWithPath: rootPath
                                                          reason: (info == FTS_DNR) ? NSLocalizedString(@"Folder could not be read", @"") : NSLocalizedString(@"Folder could not be accessed", @"")]];
                progress.errorCount = [errors count];
            }
            continue;
        }
        if ( info == FTS_DP )
            continue;

        while ( [itemStack count] > (NSUInteger)entry->fts_level )
            [itemStack removeLastObject];
        if ( [itemStack count] == 0 )
            [itemStack addObject: rootItem];
        FSItem *parent = [itemStack lastObject];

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
                // FTS may report FTS_D first and then FTS_DNR for the same unreadable directory.
                FSItem *existing = nil;
                for ( unsigned i = 0; i < [parent childCount]; i++ )
                {
                    FSItem *candidate = [parent childAtIndex: i];
                    if ( [[candidate name] isEqualToString: name] )
                    {
                        existing = candidate;
                        break;
                    }
                }
                if ( existing != nil )
                {
                    [existing setInaccessible: YES];
                }
                else
                {
                    NSString *urlUTI = [[NSURL fileURLWithPath: fullPath] getStringValue: NSURLTypeIdentifierKey] ?: @"public.folder";
                    BOOL package = [[NSURL fileURLWithPath: fullPath] getBoolValue: NSURLIsPackageKey];
                    FSItem *item = [[FSItem alloc] initWithName: name
                                                         parent: parent
                                                       isFolder: YES
                                                      isPackage: package
                                                    logicalSize: 0
                                                   physicalSize: 0
                                                            uti: urlUTI
                                                 usePhysicalSize: _usePhysicalSize
                                                  setKindString: YES];
                    [item setInaccessible: YES];
                    [item release];
                    progress.folders++;
                }
            }
            [errors addObject: [ScanErrorEntry entryWithPath: fullPath reason: reason]];
            progress.errorCount = [errors count];
            progress.currentPath = fullPath;
            [self publishProgress: progress withHandler: handler force: NO];
            continue;
        }

        if ( [self pathIsExcluded: fullPath] )
        {
            progress.skippedCount++;
            [skippedPaths addObject: fullPath];
            if ( info == FTS_D || (entry->fts_statp != NULL && S_ISDIR(entry->fts_statp->st_mode)) )
                fts_set(fts, entry, FTS_SKIP);
            progress.currentPath = fullPath;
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

        UInt64 logicalSize = 0;
        UInt64 physicalSize = 0;
        if ( !isFolder && entry->fts_statp != NULL )
        {
            if ( entry->fts_statp->st_size > 0 )
                logicalSize = (UInt64)entry->fts_statp->st_size;
            if ( entry->fts_statp->st_blocks > 0 )
                physicalSize = (UInt64)entry->fts_statp->st_blocks * 512ULL;
        }

        FSItem *item = [[FSItem alloc] initWithName: name
                                             parent: parent
                                           isFolder: isFolder
                                          isPackage: isPackage
                                        logicalSize: logicalSize
                                       physicalSize: physicalSize
                                                uti: uti
                                     usePhysicalSize: _usePhysicalSize
                                      setKindString: YES];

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
                // Volume mount point: include the folder itself, but do not descend.
                skipDescendants = YES;
                fts_set(fts, entry, FTS_SKIP);
                NSString *urlUTI = [[NSURL fileURLWithPath: fullPath] getStringValue: NSURLTypeIdentifierKey];
                if ( urlUTI != nil )
                    [item setKindStringFromUTI: urlUTI fallbackURL: nil];
            }
            if ( !skipDescendants )
                [itemStack addObject: item];
            progress.folders++;
        }
        else
        {
            progress.files++;
            progress.bytes += [item sizeValue];
        }

        progress.currentPath = fullPath;
        [item release];

        [self publishProgress: progress withHandler: handler force: firstItem];
        firstItem = NO;
        batchCount++;
        if ( batchCount >= 512 )
        {
            batchCount = 0;
            [batchPool release];
            batchPool = [[NSAutoreleasePool alloc] init];
        }
    }
    [batchPool release];

    fts_close(fts);
    free(pathCopy);
    [itemStack release];

    if ( cancelled || [self isCancelled] )
    {
        [rootItem release];
        return [self cancelledResultWithProgress: progress handler: handler startTime: startTime];
    }

    [rootItem recalculateSize: _usePhysicalSize updateParent: NO];
    progress.phase = ScanPhaseClassifying;
    progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
    [self publishProgress: progress withHandler: handler force: YES];

    NSMutableDictionary *stats = [[NSMutableDictionary alloc] init];
    NSMutableArray *classifyStack = [NSMutableArray arrayWithObject: rootItem];
    while ( [classifyStack count] > 0 )
    {
        if ( [self isCancelled] )
        {
            cancelled = YES;
            break;
        }

        FSItem *item = [classifyStack lastObject];
        [classifyStack removeLastObject];

        if ( [self itemIsNode: item] )
        {
            for ( unsigned i = 0; i < [item childCount]; i++ )
                [classifyStack addObject: [item childAtIndex: i]];
        }
        else
        {
            [self addItem: item toKindStatistics: stats];
        }
    }

    if ( cancelled || [self isCancelled] )
    {
        [stats release];
        [rootItem release];
        return [self cancelledResultWithProgress: progress handler: handler startTime: startTime];
    }

    progress.phase = ScanPhaseFinished;
    progress.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
    [self publishProgress: progress withHandler: handler force: YES];

    ScanResult *result = [[[ScanResult alloc] init] autorelease];
    result.rootItem = rootItem;
    result.kindStatistics = stats;
    result.errors = errors;
    result.skippedPaths = skippedPaths;
    result.files = progress.files;
    result.folders = progress.folders;
    result.bytes = progress.bytes;
    result.skippedCount = progress.skippedCount;
    result.elapsed = progress.elapsed;
    result.cancelled = NO;
    result.failed = NO;

    [stats release];
    [rootItem release];
    return result;
}

@end
