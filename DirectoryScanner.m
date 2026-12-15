//
//  DirectoryScanner.m
//  Disk Inventory X
//

#import "DirectoryScanner.h"
#import "FSItem.h"
#import "FileKindStatistic.h"
#import "NSURL-Extensions.h"

@interface FSItem (ScannerInitializer)
- (id) initWithURL: (NSURL *) url
            parent: (FSItem *) parent
     setKindString: (BOOL) setKindString
   usePhysicalSize: (BOOL) usePhysicalSize;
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
    
    NSString *normalized = [path stringByStandardizingPath];
    for ( NSString *pattern in _excludedPatterns )
    {
        if ( [pattern length] == 0 )
            continue;
        NSString *expanded = [pattern stringByStandardizingPath];
        if ( [normalized isEqualToString: expanded] || [normalized hasPrefix: [expanded stringByAppendingString: @"/"]] )
            return YES;
        if ( [pattern rangeOfString: @"/"].location == NSNotFound
            && [[normalized lastPathComponent] isEqualToString: pattern] )
            return YES;
        if ( [pattern hasPrefix: @"/"] )
        {
            // absolute prefix match
            if ( [normalized isEqualToString: pattern] || [normalized hasPrefix: [pattern stringByAppendingString: @"/"]] )
                return YES;
        }
    }
    return NO;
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

- (ScanResult *) scanWithProgressHandler: (DirectoryScannerProgressBlock) handler
{
    NSTimeInterval startTime = [NSDate timeIntervalSinceReferenceDate];
    ScanProgress *progress = [[[ScanProgress alloc] init] autorelease];
    progress.phase = ScanPhasePreparing;
    progress.currentPath = [_rootURL path];
    progress.elapsed = 0;
    [self publishProgress: progress withHandler: handler force: YES];

    if ( [self isCancelled] )
        return [self cancelledResultWithProgress: progress handler: handler startTime: startTime];

    FSItem *rootItem = [[FSItem alloc] initWithURL: _rootURL];
    if ( rootItem == nil )
    {
        ScanResult *result = [[[ScanResult alloc] init] autorelease];
        result.failed = YES;
        result.failureReason = @"Unable to initialize root item";
        result.elapsed = [NSDate timeIntervalSinceReferenceDate] - startTime;
        return result;
    }

    NSMutableArray *errors = [NSMutableArray array];
    NSArray<NSString *> *urlProperties = [NSArray arrayWithObjects:
                                          NSURLNameKey,
                                          NSURLIsVolumeKey,
                                          NSURLIsPackageKey,
                                          NSURLIsDirectoryKey,
                                          NSURLTypeIdentifierKey,
                                          NSURLTotalFileSizeKey,
                                          NSURLFileSizeKey,
                                          NSURLTotalFileAllocatedSizeKey,
                                          nil];

    NSMutableArray<FSItem *> *itemStack = [[NSMutableArray alloc] init];
    [itemStack addObject: rootItem];

    NSURL *enumeratedURL = _rootURL;
    __block BOOL rootEnumerationError = NO;
    NSDirectoryEnumerator *dirEnum = [[NSFileManager defaultManager] enumeratorAtURL: enumeratedURL
                                                          includingPropertiesForKeys: urlProperties
                                                                             options: 0
                                                                        errorHandler: ^(NSURL *url, NSError *error)
                                      {
                                          if ( error != nil )
                                          {
                                              ScanErrorEntry *entry = [ScanErrorEntry entryWithPath: [url path]
                                                                                             reason: [error localizedDescription] ?: @"Enumeration error"];
                                              [errors addObject: entry];
                                              progress.errorCount = [errors count];
                                          }
                                          if ( [url isEqualToURL: enumeratedURL] )
                                          {
                                              rootEnumerationError = YES;
                                              return NO;
                                          }
                                          return YES;
                                      }];

    NSUInteger lastEnumLevel = 1;
    BOOL lastItemWasDir = NO;
    FSItem *lastDirItem = nil;
    BOOL cancelled = NO;
    BOOL firstEnumeratedItem = YES;
    progress.phase = ScanPhaseEnumerating;

    for ( NSURL *currentUrl in dirEnum )
    {
        if ( [self isCancelled] )
        {
            cancelled = YES;
            break;
        }

        if ( [dirEnum level] > lastEnumLevel )
        {
            if ( lastDirItem != nil )
                [itemStack addObject: lastDirItem];
        }
        else if ( [dirEnum level] < lastEnumLevel )
        {
            NSUInteger levelsWalkedUp = lastEnumLevel - [dirEnum level];
            for ( NSUInteger i = 0; i < levelsWalkedUp && [itemStack count] > 1; i++ )
                [itemStack removeLastObject];
        }

        FSItem *parent = [itemStack lastObject];
        FSItem *currentItem = [[FSItem alloc] initWithURL: currentUrl
                                                   parent: parent
                                            setKindString: YES
                                          usePhysicalSize: _usePhysicalSize];

        if ( [currentUrl isFirmlink] )
        {
            // Keep parity with the previous scanner: do not let the enumerator
            // descend into firmlinks automatically; it is added as a normal child.
            [dirEnum skipDescendants];
        }
        else if ( [currentUrl isVolume] )
        {
            [dirEnum skipDescendants];
        }

        lastItemWasDir = [currentItem isFolder];
        lastDirItem = lastItemWasDir ? currentItem : nil;
        lastEnumLevel = [dirEnum level];

        if ( lastItemWasDir )
            progress.folders++;
        else
        {
            progress.files++;
            progress.bytes += [currentItem sizeValue];
        }
        progress.currentPath = [currentUrl path];
        [currentItem release];

        [self publishProgress: progress withHandler: handler force: firstEnumeratedItem];
        firstEnumeratedItem = NO;
    }

    // pop remaining stack entries (no delegate callbacks needed)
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
    result.files = progress.files;
    result.folders = progress.folders;
    result.bytes = progress.bytes;
    result.skippedCount = progress.skippedCount;
    result.elapsed = progress.elapsed;
    result.cancelled = NO;
    result.failed = rootEnumerationError && [errors count] > 0;
    if ( result.failed )
        result.failureReason = [[errors lastObject] reason];

    [stats release];
    [rootItem release];
    return result;
}

@end
