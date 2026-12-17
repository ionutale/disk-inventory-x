//
//  FileSystemDoc.m
//  Disk Accountant
//
//  Created by Tjark Derlien on Wed Oct 08 2003.
//
//  Copyright (C) 2003 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

//

#import "FileSystemDoc.h"
#import "NSURL-Extensions.h"
#import "MainWindowController.h"
#import "FileSizeFormatter.h"
#import "Timing.h"
#import "InfoPanelController.h"
#import "NSFileManager-Extensions.h"
#import "ScanSettings.h"
#import "RecentLocations.h"
#import "DIXSQLiteScanner.h"
#import "DIXTreeMapSnapshot.h"
#import <unistd.h>
#import <dispatch/dispatch.h>

//============ interface FileSystemDoc(Private) ==========================================================

@interface FileSystemDoc (Private)
- (NSMutableDictionary *) viewOptions;
- (DIXViewOptions) dix_viewOptions;
- (DIXNodeID) dix_zoomedNodeID;
- (void) bumpGeneration;
- (void) dix_cancelKindStatisticsToken;
- (void) postViewOptionChangedNotificationForOption: (NSString *) optionName;
- (void) postNotificationName: (NSString *) name oldItem: (DIXNodeSnapshot *) old newItem: (DIXNodeSnapshot *) new;
- (void) dix_applySelectedItemSnapshot: (DIXNodeSnapshot *) item forceNotify: (BOOL) force;
- (void) reserveColorsForLargestKinds;
- (void) checkForProtectedFolders: (NSString *) folder;
- (DIXScanResult *) runSQLiteScanOfURL: (NSURL *) rootURL
                           databaseURL: (NSURL *) databaseURL
                        progressWindow: (NSWindow *) window
                         operationMode: (LoadingPanelOperationMode) mode;
- (NSWindow *) dix_progressWindow;
- (void) dix_loadKindStatisticsWithToken: (DIXQueryToken *) token
                              generation: (NSUInteger) generation
                              completion: (void (^)(BOOL updated)) completion;
- (void) dix_enqueueMutationBlock: (void (^)(void)) block;
- (void) dix_finishMutation;
- (void) dix_drainPendingMutationBlocks;
- (BOOL) dix_isPath: (NSString *) path insideSubtreePath: (NSString *) root;
- (NSString *) dix_remapPath: (NSString *) path
              throughChanges: (NSArray *) changes
                   removed: (BOOL *) outRemoved;
- (void) dix_resolveZoomPaths: (NSArray *) paths
                      options: (DIXViewOptions) options
                 zoomedNodeID: (DIXNodeID) zoomedID
                        token: (DIXQueryToken *) token
                   generation: (NSUInteger) generation
                        index: (NSUInteger) index
                      results: (NSMutableArray *) results
                   completion: (void (^)(NSArray *resolved)) completion;
- (void) dix_finalizeResolvedZoomResults: (NSMutableArray *) results
                                   paths: (NSArray *) paths
                                 options: (DIXViewOptions) options
                                   token: (DIXQueryToken *) token
                              generation: (NSUInteger) generation
                              completion: (void (^)(NSArray *resolved)) completion;
- (void) dix_resolveRefreshTargetFromNodeID: (DIXNodeID) nodeID
                                   options: (DIXViewOptions) options
                              zoomedNodeID: (DIXNodeID) zoomedID
                                     token: (DIXQueryToken *) token
                                generation: (NSUInteger) generation
                                completion: (void (^)(DIXNodeSnapshot *targetSnapshot, BOOL allMissing, NSError *error)) completion;
- (NSString *) dix_missingRefreshTargetAlertMessage;
- (NSString *) dix_missingRefreshTargetAlertInformativeText;
- (void) dix_startRefreshItem: (DIXNodeSnapshot *) item
                   completion: (void (^)(BOOL changed)) completion;
- (void) dix_applyCommittedRefreshWithOldTarget: (DIXNodeSnapshot *) oldTarget
                                 oldSelectedPath: (NSString *) oldSelectedPath
                                      oldZoomed: (DIXNodeSnapshot *) oldZoomed
                                       newTarget: (DIXNodeSnapshot *) newTarget
                                       newParent: (DIXNodeSnapshot *) newParent
                                         newRoot: (DIXNodeSnapshot *) newRoot
                              remappedZoomStack: (NSArray *) remappedZoomStack
                               selectionSnapshot: (DIXNodeSnapshot *) selectionSnapshot
                                           store: (DIXScanStore *) store
                                      completion: (void (^)(BOOL ok)) completion;
- (void) dix_startItemsMovedToTrash: (NSArray *) items
                       resultingURLs: (NSArray *) newFileURLs
                          completion: (void (^)(void)) completion;
- (void) dix_showRefreshAlertWithMessage: (NSString *) message
                              informative: (NSString *) informative;
@end

//=========== implementation FileSystemDoc ==========================================================

/* keys for Key Value Observing (KVO) */
NSString *DocKeySelectedItem = @"selectedItem";

/* FileSystemDoc Notifications */
NSString *GlobalSelectionChangedNotification = @"GlobalSelectionChanged";
NSString *ZoomedItemChangedNotification = @"ZoomedItemChanged";
NSString *FSItemsChangedNotification = @"FSItemsChanged";
NSString *ViewOptionChangedNotification = @"ViewOptionsChangedNotification";
NSString *ChangedViewOption = @"ChangedViewOption";
NSString *NewItem = @"NewItem";
NSString *OldItem = @"OldItem";
NSString *ScanErrorsChangedNotification = @"ScanErrorsChangedNotification";

static BOOL g_cancelledOpenFlag = NO;
// Test-only hook: invalidate document generation/token at the exact committed
// merge boundary before the document adopts the complete committed result.
static BOOL g_dixTestInvalidateGenerationAfterRefreshCommit = NO;

BOOL DIXConsumeCancelledOpenFlag(void)
{
    BOOL value = g_cancelledOpenFlag;
    g_cancelledOpenFlag = NO;
    return value;
}

void DIXClearCancelledOpenFlag(void)
{
    g_cancelledOpenFlag = NO;
}

@implementation FileSystemDoc

- (id)init
{
    self = [super init];
    if ( self != nil )
    {
        _zoomStack = [[NSMutableArray alloc] init];
        _viewOptions = [[NSMutableDictionary alloc] initWithDefaults];
        _fileKindStatistics = [[NSMutableDictionary alloc] init];
        _scanErrors = [[NSMutableArray alloc] init];
        _scanSkippedPaths = [[NSMutableArray alloc] init];
        _registeredTokens = [[NSHashTable weakObjectsHashTable] retain];
        _pendingMutationBlocks = [[NSMutableArray alloc] init];

        NSUserDefaultsController *sharedDefsController = [NSUserDefaultsController sharedUserDefaultsController];
        [sharedDefsController addObserver: self
                               forKeyPath: [@"values." stringByAppendingString: ShareKindColors]
                                  options: 0
                                  context: ShareKindColors];
        NSArray *optionKeys = @[ ShowPackageContents, ShowFreeSpace, ShowOtherSpace,
                                 ShowPhysicalFileSize, IgnoreCreatorCode ];
        for ( NSString *key in optionKeys )
            [sharedDefsController addObserver: self
                                   forKeyPath: [@"values." stringByAppendingString: key]
                                      options: 0
                                      context: (__bridge void *)key];
    }
    return self;
}

- (void) dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver: self];

    NSUserDefaultsController *sharedDefsController = [NSUserDefaultsController sharedUserDefaultsController];
    [sharedDefsController removeObserver: self forKeyPath: [@"values." stringByAppendingString: ShareKindColors]];
    for ( NSString *key in @[ ShowPackageContents, ShowFreeSpace, ShowOtherSpace, ShowPhysicalFileSize, IgnoreCreatorCode ] )
        [sharedDefsController removeObserver: self forKeyPath: [@"values." stringByAppendingString: key]];

    NSArray *tokens = [[_registeredTokens allObjects] retain];
    for ( DIXQueryToken *token in tokens )
        [token cancel];
    [tokens release];
    [_registeredTokens removeAllObjects];
    [_registeredTokens release];
    _registeredTokens = nil;
    [self dix_cancelKindStatisticsToken];

    [_viewOptions release];
    [_fileKindStatistics release];
    [_zoomStack release];
    [_rootItem release];
    [_selectedItem release];
    [_kindColors release];
    [_progressController release];
    [_activeScanner release];
    [_scanErrors release];
    [_scanSkippedPaths release];
    [_pendingMutationBlocks release];
    _pendingMutationBlocks = nil;

    if ( _scanStore != nil )
    {
        DIXScanStore *store = _scanStore;
        _scanStore = nil;
        [store closeAndDeleteDatabaseWithCompletion: nil];
        [store release];
    }

    [super dealloc];
}

#pragma mark ----------------- state/options/notifications -------------------

- (DIXScanStore *) scanStore
{
    return _scanStore;
}

- (DIXQueryToken *) newQueryToken
{
    DIXQueryToken *token = _scanStore != nil ? [_scanStore newQueryToken] : [[DIXQueryToken alloc] init];
    token.generation = _generation;
    if ( _registeredTokens != nil )
        [_registeredTokens addObject: token];
    return token;
}

- (NSUInteger) generation
{
    return _generation;
}

- (void) dix_testSetInvalidateGenerationAfterRefreshCommit: (BOOL) invalidate
{
    g_dixTestInvalidateGenerationAfterRefreshCommit = invalidate;
}

+ (void) dix_testResetRefreshCommitHooks
{
    g_dixTestInvalidateGenerationAfterRefreshCommit = NO;
}

- (void) bumpGeneration
{
    _generation++;
    if ( _registeredTokens != nil )
    {
        NSArray *tokens = [[_registeredTokens allObjects] retain];
        for ( DIXQueryToken *token in tokens )
            [token cancel];
        [tokens release];
        [_registeredTokens removeAllObjects];
    }
    [self dix_cancelKindStatisticsToken];
}

- (void) dix_cancelKindStatisticsToken
{
    if ( _kindStatisticsToken != nil )
    {
        [_kindStatisticsToken cancel];
        [_kindStatisticsToken release];
        _kindStatisticsToken = nil;
    }
}

- (NSMutableDictionary *) viewOptions
{
    return _viewOptions;
}

- (DIXViewOptions) dix_viewOptions
{
    return DIXViewOptionsMake([self showPhysicalFileSize], [self showPackageContents]);
}

- (DIXNodeID) dix_zoomedNodeID
{
    DIXNodeSnapshot *zoomed = [self zoomedItem];
    return zoomed != nil ? zoomed.nodeID : DIXRootNodeID;
}

- (void) postViewOptionChangedNotificationForOption: (NSString *) optionName
{
    NSDictionary *userInfo = [NSDictionary dictionaryWithObject: optionName forKey: ChangedViewOption];
    [[NSNotificationCenter defaultCenter] postNotificationName: ViewOptionChangedNotification
                                                        object: self
                                                      userInfo: userInfo];
}

- (void) postNotificationName: (NSString *) name oldItem: (DIXNodeSnapshot *) old newItem: (DIXNodeSnapshot *) new
{
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if ( old != nil )
        [info setObject: old forKey: OldItem];
    if ( new != nil )
        [info setObject: new forKey: NewItem];
    [[NSNotificationCenter defaultCenter] postNotificationName: name object: self userInfo: info];
}

- (void) dix_showRefreshAlertWithMessage: (NSString *) message
                              informative: (NSString *) informative
{
    NSWindow *window = [self dix_progressWindow];
    NSBeginInformationalAlertSheet( message,
                                   NSLocalizedString(@"OK", @""),
                                   nil, nil,
                                   window,
                                   nil, NULL, NULL, nil,
                                   @"%@",
                                   informative ?: @"" );
}

- (NSWindow *) dix_progressWindow
{
    if ( [[self windowControllers] count] > 0 )
        return [[[self windowControllers] objectAtIndex: 0] window];
    return nil;
}

- (void) makeWindowControllers
{
    MainWindowController *controller = [[MainWindowController alloc] initWithWindowNibName: [self windowNibName]];
    [self addWindowController:controller];
    [controller release];
}

- (NSString *)windowNibName
{
    return @"TreeMap";
}

- (void)windowControllerDidLoadNib:(NSWindowController *) aController
{
    [super windowControllerDidLoadNib:aController];
}

- (void) closeDocumentStoreWithCompletion: (void (^)(void)) completion
{
    [self bumpGeneration];
    _closed = YES;
    _mutationInProgress = NO;
    DIXScanStore *store = _scanStore;
    _scanStore = nil;
    // Release queued mutation blocks and deliver their completions instead of
    // leaving self -> _pendingMutationBlocks -> block -> self retained.
    [self dix_drainPendingMutationBlocks];
    if ( store != nil )
    {
        [store closeAndDeleteDatabaseWithCompletion: completion];
        [store release];
    }
    else if ( completion != nil )
    {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(); });
    }
}

- (void) close
{
    [self bumpGeneration];
    _closed = YES;
    _mutationInProgress = NO;
    DIXScanStore *store = _scanStore;
    _scanStore = nil;
    [self dix_drainPendingMutationBlocks];
    if ( store != nil )
    {
        [store closeAndDeleteDatabaseSynchronously];
        [store release];
    }
    [super close];
}

#pragma mark ----------------- view options -------------------

- (BOOL) showPhysicalFileSize
{
    return [[self viewOptions] showPhysicalFileSize];
}

- (void) setShowPhysicalFileSize: (BOOL) show
{
    [[self viewOptions] setShowPhysicalFileSize: show];
    [self bumpGeneration];
    [self postViewOptionChangedNotificationForOption: ShowPhysicalFileSize];
    [self fetchKindStatisticsWithCompletion: nil];
}

- (BOOL) showPackageContents
{
    return [[self viewOptions] showPackageContents];
}

- (void) setShowPackageContents: (BOOL) show
{
    show = (show == 0) ? NO : YES;
    if ( show == [[self viewOptions] showPackageContents] )
        return;

    [[self viewOptions] setShowPackageContents: show];
    [self bumpGeneration];

    DIXNodeSnapshot *selected = [self selectedItem];
    if ( !show && selected != nil && selected.insidePackage )
        [self setSelectedItem: nil];

    [self postViewOptionChangedNotificationForOption: ShowPackageContents];
    [self fetchKindStatisticsWithCompletion: nil];
}

- (BOOL) showFreeSpace
{
    return [[self viewOptions] showFreeSpace];
}

- (void) setShowFreeSpace: (BOOL) show
{
    [[self viewOptions] setShowFreeSpace: show];
    [self bumpGeneration];
    [self postViewOptionChangedNotificationForOption: ShowFreeSpace];
}

- (BOOL) showOtherSpace
{
    return [[self viewOptions] showOtherSpace];
}

- (void) setShowOtherSpace: (BOOL) show
{
    [[self viewOptions] setShowOtherSpace: show];
    [self bumpGeneration];
    [self postViewOptionChangedNotificationForOption: ShowOtherSpace];
}

- (BOOL) ignoreCreatorCode
{
    return [[self viewOptions] ignoreCreatorCode];
}

- (void) setIgnoreCreatorCode: (BOOL) ignoreIt
{
    if ( [[self viewOptions] ignoreCreatorCode] == ignoreIt )
        return;
    [[self viewOptions] setIgnoreCreatorCode: ignoreIt];
    [self bumpGeneration];
    [self postViewOptionChangedNotificationForOption: IgnoreCreatorCode];
}

- (BOOL) itemIsNode: (DIXNodeSnapshot *) item
{
    if ( item == nil || item.type != DIXNodeTypeFile )
        return NO;
    if ( [[self zoomedItem] isEqual: item] )
        return YES;
    if ( [self showPackageContents] )
        return [item isFolder];
    return [item isFolder] && ![item isPackage];
}

#pragma mark ----------------- scan / load -------------------

static NSString *DIXShortenPath(NSString *path, NSUInteger maxLength)
{
    if ( [path length] <= maxLength || maxLength < 4 )
        return path;
    NSUInteger keep = (maxLength - 3) / 2;
    NSRange headRange = [path rangeOfComposedCharacterSequencesForRange: NSMakeRange(0, keep)];
    NSRange tailRange = [path rangeOfComposedCharacterSequencesForRange: NSMakeRange([path length] - keep, keep)];
    NSString *head = [path substringToIndex: NSMaxRange(headRange) <= [path length] ? NSMaxRange(headRange) : keep];
    NSUInteger tailStart = tailRange.location;
    if ( tailStart > [path length] )
        tailStart = [path length];
    NSString *tail = [path substringFromIndex: tailStart];
    return [NSString stringWithFormat: NSLocalizedString(@"%@...%@", @""), head, tail];
}

- (DIXScanResult *) runSQLiteScanOfURL: (NSURL *) rootURL
                           databaseURL: (NSURL *) databaseURL
                        progressWindow: (NSWindow *) window
                         operationMode: (LoadingPanelOperationMode) mode
{
    NSAssert( _progressController == nil, @"progress panel wasn't destroyed after last use" );
    if ( window != nil )
    {
        _progressController = [[LoadingPanelController alloc] initAsSheetForWindow: window];
        [_progressController setOperationMode: mode];
    }
    else
        _progressController = [[LoadingPanelController alloc] init];
    [_progressController setMessageTextImmediately: NSLocalizedString(@"Preparing scan...", @"")];

    DIXSQLiteScanner *scanner = [[DIXSQLiteScanner alloc] initWithRootURL: rootURL
                                                          usePhysicalSize: [self showPhysicalFileSize]
                                                       showPackageContents: [self showPackageContents]
                                                             databaseURL: databaseURL];
    scanner.excludedPatterns = [ScanSettings excludedPatterns];
    [_activeScanner release];
    _activeScanner = [scanner retain];
    if ( [_progressController cancelPressed] )
        [scanner requestCancel];

    NSCondition *condition = [[NSCondition alloc] init];
    __block DIXScanResult *scanResult = nil;
    __block BOOL finished = NO;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool
        {
            DIXScanResult *result = [[scanner scanWithProgressHandler: nil] retain];
            [condition lock];
            scanResult = result;
            finished = YES;
            [condition broadcast];
            [condition unlock];
        }
    });

    FileSizeFormatter *sizeFormatter = [[FileSizeFormatter alloc] init];
    NSString *rootPath = [rootURL path];

    for ( ;; )
    {
        NSAutoreleasePool *iterationPool = [[NSAutoreleasePool alloc] init];
        [condition lock];
        BOOL done = finished;
        [condition unlock];
        if ( done )
        {
            [iterationPool drain];
            break;
        }

        if ( [_progressController cancelPressed] )
            [scanner requestCancel];

        DIXScanProgress *progress = [scanner latestProgress];
        if ( progress != nil )
        {
            NSString *phase = nil;
            switch ( progress.phase )
            {
                case DIXScanPhasePreparing: phase = NSLocalizedString(@"Preparing", @""); break;
                case DIXScanPhaseEnumerating: phase = NSLocalizedString(@"Scanning", @""); break;
                case DIXScanPhaseClassifying: phase = NSLocalizedString(@"Classifying files", @""); break;
                case DIXScanPhaseFinished: phase = NSLocalizedString(@"Finishing", @""); break;
                case DIXScanPhaseCancelled: phase = NSLocalizedString(@"Cancelling", @""); break;
            }
            unsigned long long totalSeconds = (unsigned long long)MAX(0, progress.elapsed);
            NSString *sizeText = [sizeFormatter stringForObjectValue: [NSNumber numberWithUnsignedLongLong: progress.bytes]];
            NSString *message = [NSString stringWithFormat:
                                 NSLocalizedString(@"%@: %@\n%llu files, %llu folders, %@ - %02llu:%02llu, %llu skipped, %llu errors", @""),
                                 phase,
                                 DIXShortenPath(progress.currentPath ?: rootPath, 90),
                                 progress.files,
                                 progress.folders,
                                 sizeText ?: NSLocalizedString(@"0 B", @""),
                                 totalSeconds / 60,
                                 totalSeconds % 60,
                                 progress.skippedCount,
                                 progress.errorCount];
            [_progressController setMessageTextImmediately: message];
        }

        [_progressController processEvents];
        [iterationPool drain];
        usleep(50000);
    }
    [sizeFormatter release];

    [_progressController close];
    [_progressController release];
    _progressController = nil;

    [condition lock];
    DIXScanResult *finalResult = scanResult;
    scanResult = nil;
    [condition unlock];
    [condition release];

    [_activeScanner release];
    _activeScanner = nil;
    [scanner release];

    return [finalResult autorelease];
}

- (BOOL) readFromFile: (NSString *) folder ofType: (NSString *) docType
{
    [self checkForProtectedFolders: folder];

    NSURL *rootURL = [NSURL fileURLWithPath: folder];
    if ( ![rootURL stillExists] )
    {
        LOG( @"readFromFile: path '%@' doesn't exits", folder );
        return NO;
    }

    NSError *tempError = nil;
    NSURL *tempDirectoryURL = DIXCreateTemporaryScanDirectoryURL(&tempError);
    if ( tempDirectoryURL == nil )
    {
        LOG( @"readFromFile: unable to create temporary scan directory: %@", tempError );
        return NO;
    }
    NSURL *databaseURL = [tempDirectoryURL URLByAppendingPathComponent: @"scan.sqlite"];

    uint64_t startTime = getTime();
    DIXScanResult *result = [self runSQLiteScanOfURL: rootURL
                                         databaseURL: databaseURL
                                      progressWindow: nil
                                       operationMode: LoadingPanelOperationModeScan];
    LOG (@"loading time: %.2f seconds", subtractTime(getTime(), startTime));

    if ( result == nil || result.cancelled )
    {
        DIXRemoveTempScanDirectory(tempDirectoryURL);
        LOG( @"scan cancelled" );
        g_cancelledOpenFlag = YES;
        return NO;
    }

    if ( result.failed || result.rootSnapshot == nil || result.databaseURL == nil )
    {
        DIXRemoveTempScanDirectory(tempDirectoryURL);
        NSRunInformationalAlertPanel( NSLocalizedString( @"The folder's content could not be loaded.", @""),
                                      @"%@", nil, nil, nil,
                                      result.failureReason ?: @"");
        return NO;
    }

    [self bumpGeneration];
    _closed = NO;

    DIXScanStore *oldStore = _scanStore;
    DIXScanStore *newStore = [[DIXScanStore alloc] initWithDatabaseURL: result.databaseURL];
    _scanStore = newStore;

    [_rootItem release];
    _rootItem = [result.rootSnapshot retain];
    [_zoomStack removeAllObjects];
    [_selectedItem release];
    _selectedItem = nil;

    [self willChangeValueForKey: @"kindStatistics"];
    [_fileKindStatistics release];
    _fileKindStatistics = [[NSMutableDictionary alloc] init];
    [self didChangeValueForKey: @"kindStatistics"];

    _scanErrorCount = (NSUInteger)result.errorCount;
    _scanSkippedCount = (NSUInteger)result.skippedCount;
    [_scanErrors removeAllObjects];
    [_scanSkippedPaths removeAllObjects];

    // Populate the small scan-issue summary arrays before returning so the
    // summary accessors behave like the legacy synchronous scan result.
    __block BOOL errorsLoaded = NO;
    __block BOOL skippedLoaded = NO;
    [newStore fetchScanErrorsWithCompletion: ^(NSArray<DIXScanErrorEntry *> *errors, NSError *error) {
        if ( errors != nil )
        {
            [_scanErrors setArray: errors];
            _scanErrorCount = [_scanErrors count];
        }
        errorsLoaded = YES;
    }];
    [newStore fetchSkippedPathsWithCompletion: ^(NSArray<NSString *> *paths, NSError *error) {
        if ( paths != nil )
        {
            [_scanSkippedPaths setArray: paths];
            _scanSkippedCount = [_scanSkippedPaths count];
        }
        skippedLoaded = YES;
    }];
    NSDate *issueDeadline = [NSDate dateWithTimeIntervalSinceNow: 5.0];
    while ( (!errorsLoaded || !skippedLoaded) && [issueDeadline timeIntervalSinceNow] > 0 )
        [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
                                 beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
    [[NSNotificationCenter defaultCenter] postNotificationName: ScanErrorsChangedNotification object: self];

    [self fetchKindStatisticsWithCompletion: nil];
    [RecentLocations addLocation: folder];

    if ( oldStore != nil && oldStore != newStore )
        [oldStore closeAndDeleteDatabaseWithCompletion: nil];
    [oldStore release];

    LOG(@"************** Loading complete *******************" );
    return YES;
}

- (IBAction) cancelScanningFolder: (id) sender
{
    [[NSApplication sharedApplication] stopModal];
}

#pragma mark ----------------- snapshots / selection / zoom -------------------

- (DIXNodeSnapshot *) rootItem
{
    return _rootItem;
}

- (DIXNodeSnapshot *) zoomedItem
{
    return [_zoomStack count] == 0 ? [self rootItem] : [_zoomStack lastObject];
}

- (NSArray *) zoomStack
{
    return [NSArray arrayWithArray: _zoomStack];
}

- (DIXNodeSnapshot *) selectedItem
{
    return _selectedItem;
}

- (void) dix_applySelectedItemSnapshot: (DIXNodeSnapshot *) item forceNotify: (BOOL) force
{
    if ( _selectedItem == nil && item == nil )
        return;
    if ( _selectedItem == item )
        return;

    BOOL sameIdentity = _selectedItem != nil && item != nil && [_selectedItem isEqual: item];
    BOOL metadataSame = sameIdentity &&
                        _selectedItem.childCount == item.childCount &&
                        _selectedItem.sizeValue == item.sizeValue &&
                        [[_selectedItem path] isEqualToString: [item path]];
    if ( metadataSame )
    {
        DIXNodeSnapshot *old = _selectedItem;
        _selectedItem = [item retain];
        [old release];
        if ( [[InfoPanelController sharedController] panelIsVisible] )
            [[InfoPanelController sharedController] showPanelWithNode: _selectedItem];
        return;
    }

    DIXNodeSnapshot *old = _selectedItem;
    [self willChangeValueForKey: DocKeySelectedItem];
    _selectedItem = [item retain];
    [self didChangeValueForKey: DocKeySelectedItem];
    [self postNotificationName: GlobalSelectionChangedNotification oldItem: old newItem: _selectedItem];
    if ( [[InfoPanelController sharedController] panelIsVisible] )
        [[InfoPanelController sharedController] showPanelWithNode: _selectedItem];
    [old release];
    (void)force;
}

- (void) setSelectedItem: (DIXNodeSnapshot *) item
{
    if ( _selectedItem == item )
        return;
    if ( _selectedItem == nil && item == nil )
        return;

    if ( _selectedItem != nil && item != nil && [_selectedItem isEqual: item] )
    {
        DIXNodeSnapshot *old = _selectedItem;
        _selectedItem = [item retain];
        [old release];
        if ( [[InfoPanelController sharedController] panelIsVisible] )
            [[InfoPanelController sharedController] showPanelWithNode: _selectedItem];
        return;
    }

    DIXNodeSnapshot *old = _selectedItem;
    [self willChangeValueForKey: DocKeySelectedItem];
    _selectedItem = [item retain];
    [self didChangeValueForKey: DocKeySelectedItem];
    [self postNotificationName: GlobalSelectionChangedNotification oldItem: old newItem: _selectedItem];
    if ( [[InfoPanelController sharedController] panelIsVisible] )
        [[InfoPanelController sharedController] showPanelWithNode: _selectedItem];
    [old release];
}

- (void) zoomIntoItem: (DIXNodeSnapshot *) item
{
    if ( item == nil )
        return;
    if ( [_zoomStack count] > 0 && [item isEqual: [_zoomStack lastObject]] )
        return;

    DIXNodeSnapshot *oldZoomedItem = [[[self zoomedItem] retain] autorelease];
    [self bumpGeneration];
    [self dix_applySelectedItemSnapshot: nil forceNotify: YES];
    [_zoomStack addObject: item];
    [self fetchKindStatisticsWithCompletion: nil];
    [self postNotificationName: ZoomedItemChangedNotification oldItem: oldZoomedItem newItem: [self zoomedItem]];
}

- (void) zoomOutOneStep
{
    if ( [_zoomStack count] > 0 )
    {
        DIXNodeSnapshot *oldZoomedItem = [[[self zoomedItem] retain] autorelease];
        [self bumpGeneration];
        [_zoomStack removeLastObject];
        DIXNodeSnapshot *newZoomed = [self zoomedItem];
        if ( [[self viewOptions] showOtherSpace] && [[newZoomed fileURL] isVolume] )
            [[self viewOptions] setShowOtherSpace: NO];
        [self fetchKindStatisticsWithCompletion: nil];
        [self postNotificationName: ZoomedItemChangedNotification oldItem: oldZoomedItem newItem: newZoomed];
    }
}

- (void) zoomOutToItem: (DIXNodeSnapshot *) item
{
    NSAssert( [_zoomStack count] > 0, @"can't zoom out if zoom stack is empty" );
    NSParameterAssert( item == nil
                       || [item isEqual: [self rootItem]]
                       || [_zoomStack indexOfObject: item] != NSNotFound );

    DIXNodeSnapshot *oldZoomedItem = [[[self zoomedItem] retain] autorelease];
    [self bumpGeneration];

    if ( item == nil || [item isEqual: [self rootItem]] )
    {
        [_zoomStack removeAllObjects];
    }
    else if ( [_zoomStack count] == 1 )
    {
        NSAssert( [item isEqual: [_zoomStack lastObject]], @"zoom error" );
        [_zoomStack removeAllObjects];
    }
    else
    {
        NSUInteger itemIndex = [_zoomStack indexOfObject: item];
        if ( itemIndex != NSNotFound )
        {
            while ( [_zoomStack count] > itemIndex + 1 )
                [_zoomStack removeLastObject];
        }
    }

    DIXNodeSnapshot *newZoomed = [self zoomedItem];
    if ( [[self viewOptions] showOtherSpace] && [[newZoomed fileURL] isVolume] )
        [[self viewOptions] setShowOtherSpace: NO];
    [self fetchKindStatisticsWithCompletion: nil];
    [self postNotificationName: ZoomedItemChangedNotification oldItem: oldZoomedItem newItem: newZoomed];
}

- (NSString *) fileName
{
    return [[self zoomedItem] path];
}

- (NSString *) displayName
{
    DIXNodeSnapshot *zoomed = [self zoomedItem];
    if ( zoomed == nil )
        return [super displayName];
    FileSizeFormatter *sizeFormatter = [[[FileSizeFormatter alloc] init] autorelease];
    NSString *displayName = [[zoomed displayName] stringByAppendingFormat: @" (%@)",
                             [sizeFormatter stringForObjectValue: [zoomed size]]];
    return displayName;
}

#pragma mark ----------------- kind statistics -------------------

- (NSDictionary *) kindStatistics
{
    return _fileKindStatistics != nil ? _fileKindStatistics : [NSDictionary dictionary];
}

- (FileKindStatistic *) kindStatisticForItem: (DIXNodeSnapshot *) item
{
    if ( item == nil )
        return nil;
    return [self kindStatisticForKind: [item kindName]];
}

- (FileKindStatistic *) kindStatisticForKind: (NSString *) kindName
{
    if ( kindName == nil )
        return nil;
    return [[self kindStatistics] objectForKey: kindName];
}

- (void) reserveColorsForLargestKinds
{
    NSArray *kinds = [[self kindStatistics] allValues];
    kinds = [kinds sortedArrayUsingSelector: @selector(compareSizeDescendingly:)];
    for ( FileKindStatistic *kindStat in kinds )
        [[self fileTypeColors] colorForKind: [kindStat kindName]];
}

- (void) dix_loadKindStatisticsWithToken: (DIXQueryToken *) token
                              generation: (NSUInteger) generation
                              completion: (void (^)(BOOL updated)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil )
    {
        if ( completion != nil )
            completion(NO);
        return;
    }
    DIXNodeID zoomedID = [self dix_zoomedNodeID];
    DIXViewOptions options = [self dix_viewOptions];
    [store fetchKindStatisticsForZoomedNodeID: zoomedID options: options token: token
                                   completion: ^(NSArray<FileKindStatistic *> *stats, NSError *error) {
        BOOL stale = (generation != _generation) || [token isCancelled];
        if ( stale || error != nil || stats == nil )
        {
            if ( completion != nil )
                completion(NO);
            return;
        }
        NSMutableDictionary *dictionary = [NSMutableDictionary dictionary];
        for ( FileKindStatistic *stat in stats )
        {
            if ( [stat kindName] != nil )
                [dictionary setObject: stat forKey: [stat kindName]];
        }
        [self willChangeValueForKey: @"kindStatistics"];
        [_fileKindStatistics release];
        _fileKindStatistics = [dictionary retain];
        [self reserveColorsForLargestKinds];
        [self didChangeValueForKey: @"kindStatistics"];
        if ( completion != nil )
            completion(YES);
    }];
}

- (void) fetchKindStatisticsWithCompletion: (void (^)(void)) completion
{
    [self fetchKindStatisticsWithToken: nil completion: completion];
}

- (void) fetchKindStatisticsWithToken: (DIXQueryToken *) token
                           completion: (void (^)(void)) completion
{
    NSUInteger generation = _generation;
    DIXQueryToken *effectiveToken = token;
    BOOL ownsToken = NO;
    if ( effectiveToken == nil )
    {
        [self dix_cancelKindStatisticsToken];
        effectiveToken = [self newQueryToken]; // retained (+1)
        _kindStatisticsToken = [effectiveToken retain];
        ownsToken = YES;
    }
    else
    {
        [self dix_cancelKindStatisticsToken];
    }

    [self dix_loadKindStatisticsWithToken: effectiveToken
                               generation: generation
                               completion: ^(BOOL updated) {
        (void)updated;
        if ( ownsToken )
        {
            if ( _kindStatisticsToken == effectiveToken )
            {
                [_kindStatisticsToken release];
                _kindStatisticsToken = nil;
            }
            [effectiveToken release];
        }
        if ( completion != nil )
            completion();
    }];
}

- (FileTypeColors *) fileTypeColors
{
    if ( _kindColors == nil )
    {
        if ( [[NSUserDefaults standardUserDefaults] boolForKey: ShareKindColors] )
            _kindColors = [[FileTypeColors instance] retain];
        else
            _kindColors = [[FileTypeColors alloc] init];
    }
    return _kindColors;
}

#pragma mark ----------------- async queries -------------------

static NSError *DIXDocumentCancelledQueryError(void)
{
    return [NSError errorWithDomain: DIXScanStoreErrorDomain
                               code: DIXScanStoreErrorCancelled
                           userInfo: nil];
}

static void DIXDocumentDeliverSnapshotCompletion(void (^completion)(DIXNodeSnapshot *, NSError *),
                                                 DIXNodeSnapshot *snapshot,
                                                 NSError *error)
{
    if ( completion == nil )
        return;
    if ( [NSThread isMainThread] )
        completion(snapshot, error);
    else
        dispatch_async(dispatch_get_main_queue(), ^{ completion(snapshot, error); });
}

static void DIXDocumentDeliverPageCompletion(void (^completion)(DIXNodePage *, NSError *),
                                             DIXNodePage *page,
                                             NSError *error)
{
    if ( completion == nil )
        return;
    if ( [NSThread isMainThread] )
        completion(page, error);
    else
        dispatch_async(dispatch_get_main_queue(), ^{ completion(page, error); });
}

static void DIXDocumentDeliverTreeMapCompletion(void (^completion)(DIXTreeMapSnapshot *, NSError *),
                                                DIXTreeMapSnapshot *snapshot,
                                                NSError *error)
{
    if ( completion == nil )
        return;
    if ( [NSThread isMainThread] )
        completion(snapshot, error);
    else
        dispatch_async(dispatch_get_main_queue(), ^{ completion(snapshot, error); });
}


- (void)fetchNodeWithID: (DIXNodeID) nodeID
                  token: (DIXQueryToken *) token
             completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil )
    {
        if ( completion != nil )
            completion(nil, [NSError errorWithDomain: DIXScanStoreErrorDomain
                                                code: DIXScanStoreErrorDatabaseUnavailable
                                            userInfo: nil]);
        return;
    }
    NSUInteger generation = _generation;
    DIXQueryToken *effectiveToken = token;
    BOOL ownsToken = NO;
    if ( effectiveToken == nil )
    {
        effectiveToken = [self newQueryToken];
        ownsToken = YES;
    }
    DIXNodeID zoomedID = [self dix_zoomedNodeID];
    DIXViewOptions options = [self dix_viewOptions];
    [store fetchNodeWithID: nodeID options: options zoomedNodeID: zoomedID token: effectiveToken
               completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        BOOL stale = (generation != _generation) || [effectiveToken isCancelled];
        if ( stale )
            DIXDocumentDeliverSnapshotCompletion(completion, nil, DIXDocumentCancelledQueryError());
        else
            DIXDocumentDeliverSnapshotCompletion(completion, error != nil ? nil : snapshot, error);
        if ( ownsToken )
        {
            [_registeredTokens removeObject: effectiveToken];
            [effectiveToken release];
        }
    }];
}

- (void)fetchChildrenOfNodeID: (DIXNodeID) parentID
                       offset: (NSUInteger) offset
                        limit: (NSUInteger) limit
                        token: (DIXQueryToken *) token
                   completion: (void (^)(DIXNodePage *page, NSError *error)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil )
    {
        if ( completion != nil )
            completion([DIXNodePage pageWithRows: nil offset: offset hasMore: NO],
                       [NSError errorWithDomain: DIXScanStoreErrorDomain
                                           code: DIXScanStoreErrorDatabaseUnavailable
                                       userInfo: nil]);
        return;
    }
    NSUInteger generation = _generation;
    DIXQueryToken *effectiveToken = token;
    BOOL ownsToken = NO;
    if ( effectiveToken == nil )
    {
        effectiveToken = [self newQueryToken];
        ownsToken = YES;
    }
    DIXNodeID zoomedID = [self dix_zoomedNodeID];
    DIXViewOptions options = [self dix_viewOptions];
    [store fetchChildrenOfNodeID: parentID zoomedNodeID: zoomedID offset: offset limit: limit
                         options: options token: effectiveToken
                      completion: ^(DIXNodePage *page, NSError *error) {
        BOOL stale = (generation != _generation) || [effectiveToken isCancelled];
        if ( stale )
        {
            DIXDocumentDeliverPageCompletion(completion,
                                             [DIXNodePage pageWithRows: nil offset: offset hasMore: NO],
                                             DIXDocumentCancelledQueryError());
        }
        else
            DIXDocumentDeliverPageCompletion(completion, page, error);
        if ( ownsToken )
        {
            [_registeredTokens removeObject: effectiveToken];
            [effectiveToken release];
        }
    }];
}

- (void)fetchSelectionPageForKindName: (NSString *) kindName
                           searchText: (NSString *) searchText
                               scopes: (DIXSearchScope) scopes
                      sortDescriptors: (NSArray *) sortDescriptors
                               offset: (NSUInteger) offset
                                limit: (NSUInteger) limit
                                token: (DIXQueryToken *) token
                           completion: (void (^)(DIXNodePage *page, NSError *error)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil )
    {
        if ( completion != nil )
            completion([DIXNodePage pageWithRows: nil offset: offset hasMore: NO],
                       [NSError errorWithDomain: DIXScanStoreErrorDomain
                                           code: DIXScanStoreErrorDatabaseUnavailable
                                       userInfo: nil]);
        return;
    }
    NSUInteger generation = _generation;
    DIXQueryToken *effectiveToken = token;
    BOOL ownsToken = NO;
    if ( effectiveToken == nil )
    {
        effectiveToken = [self newQueryToken];
        ownsToken = YES;
    }
    DIXNodeID zoomedID = [self dix_zoomedNodeID];
    DIXViewOptions options = [self dix_viewOptions];
    [store fetchSelectionPageForKindName: kindName
                            zoomedNodeID: zoomedID
                              searchText: searchText
                                  scopes: scopes
                         sortDescriptors: sortDescriptors
                                  offset: offset
                                   limit: limit
                                 options: options
                                   token: effectiveToken
                              completion: ^(DIXNodePage *page, NSError *error) {
        BOOL stale = (generation != _generation) || [effectiveToken isCancelled];
        if ( stale )
        {
            DIXDocumentDeliverPageCompletion(completion,
                                             [DIXNodePage pageWithRows: nil offset: offset hasMore: NO],
                                             DIXDocumentCancelledQueryError());
        }
        else
            DIXDocumentDeliverPageCompletion(completion, page, error);
        if ( ownsToken )
        {
            [_registeredTokens removeObject: effectiveToken];
            [effectiveToken release];
        }
    }];
}

- (void)fetchTreeMapSnapshotForBoundsSize: (NSSize) size
                                    token: (DIXQueryToken *) token
                               completion: (void (^)(DIXTreeMapSnapshot *snapshot, NSError *error)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil )
    {
        if ( completion != nil )
            completion(nil, [NSError errorWithDomain: DIXScanStoreErrorDomain
                                                code: DIXScanStoreErrorDatabaseUnavailable
                                            userInfo: nil]);
        return;
    }
    NSUInteger generation = _generation;
    DIXQueryToken *effectiveToken = token;
    BOOL ownsToken = NO;
    if ( effectiveToken == nil )
    {
        effectiveToken = [self newQueryToken];
        ownsToken = YES;
    }
    DIXNodeID zoomedID = [self dix_zoomedNodeID];
    DIXTreeMapOptions options = DIXTreeMapOptionsMake([self dix_viewOptions], [self showFreeSpace], [self showOtherSpace]);
    [store buildTreeMapSnapshotForRootID: zoomedID boundsSize: size options: options token: effectiveToken
                              completion: ^(DIXTreeMapSnapshot *snapshot, NSError *error) {
        BOOL stale = (generation != _generation) || [effectiveToken isCancelled];
        if ( stale )
            DIXDocumentDeliverTreeMapCompletion(completion, nil, DIXDocumentCancelledQueryError());
        else
            DIXDocumentDeliverTreeMapCompletion(completion, snapshot, error);
        if ( ownsToken )
        {
            [_registeredTokens removeObject: effectiveToken];
            [effectiveToken release];
        }
    }];
}

#pragma mark ----------------- scan issues -------------------

- (NSArray *) scanErrors
{
    return _scanErrors != nil ? _scanErrors : [NSArray array];
}

- (NSUInteger) scanErrorCount
{
    return _scanErrorCount;
}

- (NSUInteger) scanSkippedCount
{
    return _scanSkippedCount;
}

- (NSArray *) scanSkippedPaths
{
    return _scanSkippedPaths != nil ? _scanSkippedPaths : [NSArray array];
}

- (void)fetchScanErrorsWithCompletion: (void (^)(NSArray<DIXScanErrorEntry *> *errors, NSError *error)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil )
    {
        if ( completion != nil )
            completion([NSArray array], [NSError errorWithDomain: DIXScanStoreErrorDomain
                                                            code: DIXScanStoreErrorDatabaseUnavailable
                                                        userInfo: nil]);
        return;
    }
    NSUInteger generation = _generation;
    [store fetchScanErrorsWithCompletion: ^(NSArray<DIXScanErrorEntry *> *errors, NSError *error) {
        if ( generation == _generation && errors != nil )
        {
            [_scanErrors setArray: errors];
            _scanErrorCount = [_scanErrors count];
            [[NSNotificationCenter defaultCenter] postNotificationName: ScanErrorsChangedNotification object: self];
        }
        if ( completion != nil )
            completion(errors, error);
    }];
}

- (void)fetchSkippedPathsWithCompletion: (void (^)(NSArray<NSString *> *paths, NSError *error)) completion
{
    DIXScanStore *store = _scanStore;
    if ( store == nil )
    {
        if ( completion != nil )
            completion([NSArray array], [NSError errorWithDomain: DIXScanStoreErrorDomain
                                                            code: DIXScanStoreErrorDatabaseUnavailable
                                                        userInfo: nil]);
        return;
    }
    NSUInteger generation = _generation;
    [store fetchSkippedPathsWithCompletion: ^(NSArray<NSString *> *paths, NSError *error) {
        if ( generation == _generation && paths != nil )
        {
            [_scanSkippedPaths setArray: paths];
            _scanSkippedCount = [_scanSkippedPaths count];
            [[NSNotificationCenter defaultCenter] postNotificationName: ScanErrorsChangedNotification object: self];
        }
        if ( completion != nil )
            completion(paths, error);
    }];
}

#pragma mark ----------------- mutations / refresh -------------------

- (void) dix_enqueueMutationBlock: (void (^)(void)) block
{
    if ( block == nil )
        return;
    if ( _closed )
    {
        // The document is already closed; invoke the start block so its
        // embedded completion is still delivered (it sees nil store and fails
        // cleanly) without retaining it in a pending cycle.
        void (^copied)(void) = [block copy];
        copied();
        [copied release];
        return;
    }
    if ( !_mutationInProgress )
    {
        _mutationInProgress = YES;
        void (^copied)(void) = [block copy];
        copied();
        [copied release];
    }
    else
    {
        void (^copied)(void) = [block copy];
        [_pendingMutationBlocks addObject: copied];
        [copied release];
    }
}

- (void) dix_drainPendingMutationBlocks
{
    while ( [_pendingMutationBlocks count] > 0 )
    {
        void (^block)(void) = [[_pendingMutationBlocks objectAtIndex: 0] copy];
        [_pendingMutationBlocks removeObjectAtIndex: 0];
        block();
        [block release];
    }
}

- (void) dix_finishMutation
{
    if ( !_mutationInProgress )
        return;
    _mutationInProgress = NO;
    if ( _closed )
    {
        [self dix_drainPendingMutationBlocks];
        return;
    }
    if ( [_pendingMutationBlocks count] > 0 )
    {
        void (^next)(void) = [[_pendingMutationBlocks objectAtIndex: 0] copy];
        [_pendingMutationBlocks removeObjectAtIndex: 0];
        _mutationInProgress = YES;
        next();
        [next release];
    }
}

- (BOOL) dix_isPath: (NSString *) path insideSubtreePath: (NSString *) root
{
    if ( [path length] == 0 || [root length] == 0 )
        return NO;
    if ( [path isEqualToString: root] )
        return YES;
    if ( [root isEqualToString: @"/"] )
        return [path hasPrefix: @"/"] && [path length] > 1;
    return [path hasPrefix: [root stringByAppendingString: @"/"]];
}

- (NSString *) dix_remapPath: (NSString *) path
              throughChanges: (NSArray *) changes
                   removed: (BOOL *) outRemoved
{
    NSString *current = path;
    BOOL removed = NO;
    for ( DIXModelChange *change in changes )
    {
        if ( current == nil )
            break;
        NSString *oldPath = change.oldItem.path;
        if ( [oldPath length] == 0 && change.oldItem != nil )
            oldPath = change.oldItem.path;
        if ( [oldPath length] == 0 )
            continue;
        if ( ! [self dix_isPath: current insideSubtreePath: oldPath] )
            continue;
        if ( change.type == DIXModelChangeMove )
        {
            NSString *newPath = change.newItem.path;
            if ( [newPath length] == 0 )
                continue;
            if ( [current isEqualToString: oldPath] )
                current = newPath;
            else
                current = [newPath stringByAppendingString: [current substringFromIndex: [oldPath length]]];
        }
        else if ( change.type == DIXModelChangeRemove )
        {
            removed = YES;
            current = nil;
            break;
        }
    }
    if ( outRemoved != NULL )
        *outRemoved = removed;
    return current;
}

- (void) dix_finalizeResolvedZoomResults: (NSMutableArray *) results
                                   paths: (NSArray *) paths
                                 options: (DIXViewOptions) options
                                   token: (DIXQueryToken *) token
                              generation: (NSUInteger) generation
                              completion: (void (^)(NSArray *resolved)) completion
{
    if ( generation != _generation || [token isCancelled] )
    {
        if ( completion != nil )
            completion(nil);
        return;
    }
    if ( [results count] == 0 )
    {
        if ( completion != nil )
            completion(results);
        return;
    }
    NSUInteger lastIndex = [results count] - 1;
    DIXNodeSnapshot *lastSnapshot = [results objectAtIndex: lastIndex];
    if ( lastIndex >= [paths count] )
    {
        if ( completion != nil )
            completion(results);
        return;
    }
    NSString *lastPath = [paths objectAtIndex: lastIndex];
    DIXScanStore *store = _scanStore;
    if ( store == nil )
    {
        if ( completion != nil )
            completion(nil);
        return;
    }
    // Re-resolve the effective zoomed root with its own node ID as package
    // visibility context so a zoomed package keeps its effective childCount in
    // hidden-package mode.
    [store fetchPathNodeIDForPath: lastPath
                  nearestAncestor: NO
                          options: options
                     zoomedNodeID: lastSnapshot.nodeID
                            token: token
                       completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        if ( generation != _generation || [token isCancelled] || error != nil )
        {
            if ( completion != nil )
                completion(nil);
            return;
        }
        if ( snapshot != nil && snapshot.nodeID != DIXRootNodeID )
            [results replaceObjectAtIndex: lastIndex withObject: snapshot];
        if ( completion != nil )
            completion(results);
    }];
}

- (void) dix_resolveZoomPaths: (NSArray *) paths
                      options: (DIXViewOptions) options
                 zoomedNodeID: (DIXNodeID) zoomedID
                        token: (DIXQueryToken *) token
                   generation: (NSUInteger) generation
                        index: (NSUInteger) index
                      results: (NSMutableArray *) results
                   completion: (void (^)(NSArray *resolved)) completion
{
    if ( generation != _generation || [token isCancelled] )
    {
        if ( completion != nil )
            completion(nil);
        return;
    }
    if ( index >= [paths count] )
    {
        [self dix_finalizeResolvedZoomResults: results
                                        paths: paths
                                      options: options
                                        token: token
                                   generation: generation
                                   completion: completion];
        return;
    }
    DIXScanStore *store = _scanStore;
    if ( store == nil )
    {
        if ( completion != nil )
            completion(nil);
        return;
    }
    NSString *path = [paths objectAtIndex: index];
    [store fetchPathNodeIDForPath: path nearestAncestor: NO options: options zoomedNodeID: zoomedID
                            token: token
                       completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        if ( generation != _generation || [token isCancelled] || error != nil )
        {
            if ( completion != nil )
                completion(nil);
            return;
        }
        if ( snapshot == nil || snapshot.nodeID == DIXRootNodeID )
        {
            [self dix_finalizeResolvedZoomResults: results
                                            paths: paths
                                          options: options
                                            token: token
                                       generation: generation
                                       completion: completion];
            return;
        }
        [results addObject: snapshot];
        [self dix_resolveZoomPaths: paths options: options zoomedNodeID: zoomedID token: token
                       generation: generation index: index + 1 results: results completion: completion];
    }];
}

- (void)refreshItem: (DIXNodeSnapshot *) item
         completion: (void (^)(BOOL changed)) completion
{
    void (^start)(void) = ^{
        [self dix_startRefreshItem: item completion: completion];
    };
    [self dix_enqueueMutationBlock: [[start copy] autorelease]];
}

- (NSString *) dix_missingRefreshTargetAlertMessage
{
    NSString *displayPath = [[self rootItem] displayPath];
    return [NSString stringWithFormat: NSLocalizedString(@"\"%@\" does not exist any more.", @""),
            displayPath ?: @""];
}

- (NSString *) dix_missingRefreshTargetAlertInformativeText
{
    return NSLocalizedString(@"The folder will remain visible in Disk Inventory X, but the files cannot be accessed (e.g. shown in the Finder).", @"");
}

- (void) dix_resolveRefreshTargetFromNodeID: (DIXNodeID) nodeID
                                   options: (DIXViewOptions) options
                              zoomedNodeID: (DIXNodeID) zoomedID
                                     token: (DIXQueryToken *) token
                                generation: (NSUInteger) generation
                                completion: (void (^)(DIXNodeSnapshot *targetSnapshot, BOOL allMissing, NSError *error)) completion
{
    if ( nodeID <= 0 )
    {
        if ( completion != nil )
            completion(nil, YES, nil);
        return;
    }
    if ( generation != _generation || [token isCancelled] )
    {
        if ( completion != nil )
            completion(nil, NO, nil);
        return;
    }
    DIXScanStore *store = _scanStore;
    if ( store == nil )
    {
        if ( completion != nil )
            completion(nil, NO, [NSError errorWithDomain: DIXScanStoreErrorDomain
                                                    code: DIXScanStoreErrorDatabaseUnavailable
                                                userInfo: nil]);
        return;
    }
    [store fetchNodeWithID: nodeID options: options zoomedNodeID: zoomedID token: token
               completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        if ( generation != _generation || [token isCancelled] )
        {
            if ( completion != nil )
                completion(nil, NO, nil);
            return;
        }
        if ( error != nil || snapshot == nil )
        {
            if ( completion != nil )
                completion(nil, error != nil ? NO : YES, error);
            return;
        }
        if ( [[NSFileManager defaultManager] fileExistsAtPath: snapshot.path] )
        {
            if ( completion != nil )
                completion(snapshot, NO, nil);
            return;
        }
        if ( snapshot.nodeID == DIXRootNodeID || snapshot.parentID <= 0 )
        {
            if ( completion != nil )
                completion(nil, YES, nil);
            return;
        }
        [self dix_resolveRefreshTargetFromNodeID: snapshot.parentID
                                         options: options
                                    zoomedNodeID: zoomedID
                                           token: token
                                      generation: generation
                                      completion: completion];
    }];
}

- (void) dix_startRefreshItem: (DIXNodeSnapshot *) item
                   completion: (void (^)(BOOL changed)) completion
{
    [self bumpGeneration];
    NSUInteger generation = _generation;
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil )
    {
        if ( completion != nil ) completion(NO);
        [self dix_finishMutation];
        return;
    }

    DIXNodeSnapshot *requested = item != nil ? item : [self zoomedItem];
    if ( requested == nil )
    {
        if ( completion != nil ) completion(NO);
        [self dix_finishMutation];
        return;
    }

    DIXQueryToken *token = [[self newQueryToken] autorelease];
    DIXViewOptions options = [self dix_viewOptions];
    DIXNodeID zoomedID = [self dix_zoomedNodeID];

    [self dix_resolveRefreshTargetFromNodeID: requested.nodeID
                                     options: options
                                zoomedNodeID: zoomedID
                                       token: token
                                  generation: generation
                                  completion: ^(DIXNodeSnapshot *targetSnapshot, BOOL allMissing, NSError *error) {
        if ( generation != _generation || [token isCancelled] )
        {
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }
        if ( allMissing )
        {
            [self dix_applySelectedItemSnapshot: nil forceNotify: YES];
            [self dix_showRefreshAlertWithMessage: [self dix_missingRefreshTargetAlertMessage]
                                      informative: [self dix_missingRefreshTargetAlertInformativeText]];
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }
        if ( targetSnapshot == nil )
        {
            [self dix_showRefreshAlertWithMessage: NSLocalizedString(@"The folder's content could not be loaded.", @"")
                                      informative: error != nil ? [error localizedDescription] : @""];
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }

        NSError *tempError = nil;
        NSURL *stagingDirectoryURL = DIXCreateTemporaryScanDirectoryURL(&tempError);
        if ( stagingDirectoryURL == nil )
        {
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }
        NSURL *stagingDatabaseURL = [stagingDirectoryURL URLByAppendingPathComponent: @"staging.sqlite"];
        NSWindow *window = [self dix_progressWindow];
        DIXScanResult *result = [self runSQLiteScanOfURL: [NSURL fileURLWithPath: targetSnapshot.path]
                                             databaseURL: stagingDatabaseURL
                                          progressWindow: window
                                           operationMode: LoadingPanelOperationModeRefresh];
        if ( generation != _generation || [token isCancelled] )
        {
            DIXRemoveTempScanDirectory(stagingDirectoryURL);
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }
        if ( result == nil || result.cancelled )
        {
            DIXRemoveTempScanDirectory(stagingDirectoryURL);
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }
        if ( result.failed || result.rootSnapshot == nil )
        {
            DIXRemoveTempScanDirectory(stagingDirectoryURL);
            [self dix_showRefreshAlertWithMessage: NSLocalizedString(@"The folder's content could not be loaded.", @"")
                                      informative: result.failureReason ?: @""];
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
            return;
        }

        DIXNodeSnapshot *oldTarget = [[targetSnapshot retain] autorelease];
        DIXNodeSnapshot *oldZoomed = [[[self zoomedItem] retain] autorelease];
        NSMutableArray *oldZoomPaths = [NSMutableArray array];
        for ( DIXNodeSnapshot *stackItem in _zoomStack )
        {
            if ( stackItem.path != nil )
                [oldZoomPaths addObject: stackItem.path];
        }
        NSString *oldSelectedPath = _selectedItem != nil ? [[[_selectedItem path] copy] autorelease] : nil;
        BOOL isRoot = (oldTarget.nodeID == DIXRootNodeID);

        [store mergeStagingDatabaseAtURL: result.databaseURL
                           replacingPath: oldTarget.path
                                targetID: oldTarget.nodeID
                                parentID: oldTarget.parentID
                                  isRoot: isRoot
                                 options: options
                            zoomedNodeID: zoomedID
                        remapZoomPaths: oldZoomPaths
                          selectedPath: oldSelectedPath
                                 token: token
                            completion: ^(DIXNodeSnapshot *newTarget,
                                          DIXNodeSnapshot *newParent,
                                          DIXNodeSnapshot *newRoot,
                                          NSArray<DIXNodeSnapshot *> *remappedZoomStack,
                                          DIXNodeSnapshot *selectionSnapshot,
                                          DIXNodeID oldTargetID,
                                          DIXNodeID newTargetID,
                                          BOOL committed,
                                          NSError *mergeError) {
            (void)oldTargetID;
            (void)newTargetID;
            DIXRemoveTempScanDirectory(stagingDirectoryURL);
            if ( committed )
            {
                if ( g_dixTestInvalidateGenerationAfterRefreshCommit )
                {
                    g_dixTestInvalidateGenerationAfterRefreshCommit = NO;
                    [self setShowFreeSpace: YES];
                }
                // Store already committed refreshed rows: adopt the complete
                // committed result even if generation/token was invalidated in
                // the merge window, unless this document was closed/replaced.
                [self dix_applyCommittedRefreshWithOldTarget: oldTarget
                                             oldSelectedPath: oldSelectedPath
                                                  oldZoomed: oldZoomed
                                                   newTarget: newTarget
                                                   newParent: newParent
                                                     newRoot: newRoot
                                          remappedZoomStack: remappedZoomStack
                                           selectionSnapshot: selectionSnapshot
                                                       store: store
                                                 completion: ^(BOOL ok) {
                    if ( completion != nil ) completion(ok);
                    [self dix_finishMutation];
                }];
                return;
            }
            if ( mergeError != nil && generation == _generation && ![token isCancelled] )
                [self dix_showRefreshAlertWithMessage: NSLocalizedString(@"The folder's content could not be loaded.", @"")
                                          informative: [mergeError localizedDescription]];
            if ( completion != nil ) completion(NO);
            [self dix_finishMutation];
        }];
    }];
}

- (void) dix_applyCommittedRefreshWithOldTarget: (DIXNodeSnapshot *) oldTarget
                                 oldSelectedPath: (NSString *) oldSelectedPath
                                      oldZoomed: (DIXNodeSnapshot *) oldZoomed
                                       newTarget: (DIXNodeSnapshot *) newTarget
                                       newParent: (DIXNodeSnapshot *) newParent
                                         newRoot: (DIXNodeSnapshot *) newRoot
                              remappedZoomStack: (NSArray *) remappedZoomStack
                               selectionSnapshot: (DIXNodeSnapshot *) selectionSnapshot
                                           store: (DIXScanStore *) store
                                      completion: (void (^)(BOOL ok)) completion
{
    if ( store != _scanStore )
    {
        if ( _closed && _scanStore == nil )
        {
            [_rootItem release];
            _rootItem = nil;
            [_zoomStack removeAllObjects];
            [_selectedItem release];
            _selectedItem = nil;
        }
        if ( completion != nil ) completion(NO);
        return;
    }
    if ( _closed )
    {
        [_rootItem release];
        _rootItem = nil;
        [_zoomStack removeAllObjects];
        [_selectedItem release];
        _selectedItem = nil;
        if ( completion != nil ) completion(NO);
        return;
    }

    DIXNodeSnapshot *effectiveRoot = newRoot != nil ? newRoot : newTarget;
    if ( effectiveRoot != nil )
    {
        [_rootItem release];
        _rootItem = [effectiveRoot retain];
    }
    [_zoomStack removeAllObjects];
    if ( remappedZoomStack != nil )
        [_zoomStack addObjectsFromArray: remappedZoomStack];

    DIXNodeSnapshot *actualNewZoomed = [self zoomedItem];
    BOOL zoomedChanged = oldZoomed == nil || actualNewZoomed == nil ||
                         oldZoomed.nodeID != actualNewZoomed.nodeID ||
                         ![oldZoomed.path isEqualToString: actualNewZoomed.path];
    if ( zoomedChanged )
        [self postNotificationName: ZoomedItemChangedNotification oldItem: oldZoomed newItem: actualNewZoomed];

    DIXModelChange *change = [DIXModelChange replaceChangeForOldItem: oldTarget
                                                              newItem: newTarget
                                                               parent: newParent
                                                                index: 0];
    [[NSNotificationCenter defaultCenter] postNotificationName: FSItemsChangedNotification
                                                        object: self
                                                      userInfo: [NSDictionary dictionaryWithObject: change forKey: DIXModelChangeKey]];

    if ( oldSelectedPath != nil )
    {
        DIXNodeSnapshot *newSelection = selectionSnapshot;
        if ( newSelection != nil && actualNewZoomed != nil && [newSelection isEqual: actualNewZoomed] )
            newSelection = nil;
        [self dix_applySelectedItemSnapshot: newSelection forceNotify: YES];
    }
    else if ( _selectedItem != nil )
        [self dix_applySelectedItemSnapshot: nil forceNotify: YES];

    [self fetchScanErrorsWithCompletion: nil];
    [self fetchSkippedPathsWithCompletion: nil];

    NSUInteger statsGeneration = _generation;
    DIXQueryToken *statsToken = [[self newQueryToken] autorelease];
    [self dix_loadKindStatisticsWithToken: statsToken
                               generation: statsGeneration
                               completion: ^(BOOL updated) {
        (void)updated;
        if ( completion != nil ) completion(YES);
    }];
}

- (void)itemsMovedToTrash: (NSArray *) items
            resultingURLs: (NSArray *) newFileURLs
               completion: (void (^)(void)) completion
{
    void (^start)(void) = ^{
        [self dix_startItemsMovedToTrash: items resultingURLs: newFileURLs completion: completion];
    };
    [self dix_enqueueMutationBlock: [[start copy] autorelease]];
}

- (void) dix_startItemsMovedToTrash: (NSArray *) items
                       resultingURLs: (NSArray *) newFileURLs
                          completion: (void (^)(void)) completion
{
    [self bumpGeneration];
    NSUInteger generation = _generation;
    DIXScanStore *store = _scanStore;
    if ( store == nil || _rootItem == nil || [items count] == 0 )
    {
        if ( completion != nil ) completion();
        [self dix_finishMutation];
        return;
    }

    DIXNodeSnapshot *oldZoomed = [[[self zoomedItem] retain] autorelease];
    NSMutableArray *oldZoomPaths = [NSMutableArray array];
    for ( DIXNodeSnapshot *stackItem in _zoomStack )
    {
        if ( stackItem.path != nil )
            [oldZoomPaths addObject: stackItem.path];
    }
    NSString *oldSelectedPath = _selectedItem != nil ? [[[_selectedItem path] copy] autorelease] : nil;
    DIXQueryToken *token = [[self newQueryToken] autorelease];
    DIXViewOptions options = [self dix_viewOptions];
    DIXNodeID zoomedID = [self dix_zoomedNodeID];

    [store applyTrashOperationsWithItems: items resultingURLs: newFileURLs options: options
                             zoomedNodeID: zoomedID token: token
                              completion: ^(NSArray<DIXModelChange *> *changes,
                                            DIXNodeSnapshot *newRootSnapshot,
                                            NSError *error) {
        if ( generation != _generation || [token isCancelled] )
        {
            if ( completion != nil ) completion();
            [self dix_finishMutation];
            return;
        }
        if ( error != nil || changes == nil )
        {
            if ( completion != nil ) completion();
            [self dix_finishMutation];
            return;
        }
        if ( newRootSnapshot != nil )
        {
            [_rootItem release];
            _rootItem = [newRootSnapshot retain];
        }
        if ( [changes count] == 0 )
        {
            if ( completion != nil ) completion();
            [self dix_finishMutation];
            return;
        }

        NSMutableArray *mappedZoomPaths = [NSMutableArray array];
        for ( NSString *oldPath in oldZoomPaths )
        {
            BOOL removed = NO;
            NSString *mapped = [self dix_remapPath: oldPath throughChanges: changes removed: &removed];
            if ( removed || mapped == nil )
                break;
            [mappedZoomPaths addObject: mapped];
        }

        NSMutableArray *resolvedZoom = [NSMutableArray array];
        [self dix_resolveZoomPaths: mappedZoomPaths
                           options: options
                      zoomedNodeID: DIXRootNodeID
                             token: token
                        generation: generation
                             index: 0
                           results: resolvedZoom
                        completion: ^(NSArray *resolved) {
            if ( generation != _generation || [token isCancelled] || resolved == nil )
            {
                if ( completion != nil ) completion();
                [self dix_finishMutation];
                return;
            }
            [_zoomStack removeAllObjects];
            [_zoomStack addObjectsFromArray: resolved];
            DIXNodeSnapshot *newZoomed = [self zoomedItem];
            BOOL zoomedChanged = oldZoomed == nil || newZoomed == nil ||
                                 oldZoomed.nodeID != newZoomed.nodeID ||
                                 ![oldZoomed.path isEqualToString: newZoomed.path];
            if ( zoomedChanged )
                [self postNotificationName: ZoomedItemChangedNotification oldItem: oldZoomed newItem: newZoomed];

            DIXModelChange *batch = [DIXModelChange batchChangeWithChanges: changes];
            [[NSNotificationCenter defaultCenter] postNotificationName: FSItemsChangedNotification
                                                                object: self
                                                              userInfo: [NSDictionary dictionaryWithObject: batch forKey: DIXModelChangeKey]];
            [self fetchScanErrorsWithCompletion: nil];
            [self fetchSkippedPathsWithCompletion: nil];

            void (^finishWithUpdatedStats)(void) = ^{
                [self dix_loadKindStatisticsWithToken: token
                                           generation: generation
                                           completion: ^(BOOL updated) {
                    (void)updated;
                    if ( completion != nil ) completion();
                    [self dix_finishMutation];
                }];
            };

            if ( oldSelectedPath == nil )
            {
                finishWithUpdatedStats();
                return;
            }

            NSString *targetSelectionPath = nil;
            BOOL selectedRemoved = NO;
            NSString *mappedSelection = [self dix_remapPath: oldSelectedPath throughChanges: changes removed: &selectedRemoved];
            if ( !selectedRemoved && mappedSelection != nil )
            {
                targetSelectionPath = mappedSelection;
            }
            else
            {
                NSString *candidate = [oldSelectedPath stringByDeletingLastPathComponent];
                while ( [candidate length] > 0 )
                {
                    BOOL candidateRemoved = NO;
                    NSString *candidateMapped = [self dix_remapPath: candidate throughChanges: changes removed: &candidateRemoved];
                    if ( !candidateRemoved && candidateMapped != nil )
                    {
                        targetSelectionPath = candidateMapped;
                        break;
                    }
                    if ( [candidate isEqualToString: @"/"] )
                        break;
                    candidate = [candidate stringByDeletingLastPathComponent];
                }
            }

            if ( targetSelectionPath == nil )
            {
                [self dix_applySelectedItemSnapshot: nil forceNotify: YES];
                finishWithUpdatedStats();
                return;
            }

            DIXNodeID newZoomedID = newZoomed != nil ? newZoomed.nodeID : DIXRootNodeID;
            [store fetchPathNodeIDForPath: targetSelectionPath
                           nearestAncestor: YES
                                   options: options
                              zoomedNodeID: newZoomedID
                                     token: token
                                completion: ^(DIXNodeSnapshot *snapshot, NSError *fetchError) {
                if ( generation != _generation || [token isCancelled] )
                {
                    if ( completion != nil ) completion();
                    [self dix_finishMutation];
                    return;
                }
                DIXNodeSnapshot *newSelection = nil;
                if ( snapshot != nil && (newZoomed == nil || ![snapshot isEqual: newZoomed]) )
                    newSelection = snapshot;
                [self dix_applySelectedItemSnapshot: newSelection forceNotify: YES];
                finishWithUpdatedStats();
            }];
        }];
    }];
}

#pragma mark ----------------- filesystem trash helper -------------------

+ (BOOL) moveItemAtURLToTrash: (NSURL *) itemURL
                 resultingURL: (NSURL **) newFileInTrash
                       error: (NSError **) error
{
    if ( newFileInTrash != NULL )
        *newFileInTrash = nil;

    if ( [itemURL isLocalVolume] )
    {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *resultingURL = nil;
        if ( ![fm trashItemAtURL: itemURL resultingItemURL: &resultingURL error: error] )
            return NO;
        if ( newFileInTrash != NULL )
            *newFileInTrash = [resultingURL retain];
        return YES;
    }
    return [[NSFileManager defaultManager] removeItemAtURL: itemURL error: error];
}

#pragma mark --------KVO-----------------

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	LOG( @"FileSystemDoc.observeValueForKeyPath: keyPath: %@, change dict:%@", keyPath, change );

	if ( context == ShareKindColors )
	{
		[_kindColors reset];
		[_kindColors release];
		_kindColors = nil;
		[self reserveColorsForLargestKinds];
        return;
	}
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ( context == (__bridge void *)ShowPackageContents )
    {
        BOOL value = [defaults boolForKey: ShowPackageContents];
        if ( [self showPackageContents] != value )
            [self setShowPackageContents: value];
    }
    else if ( context == (__bridge void *)ShowFreeSpace )
    {
        BOOL value = [defaults boolForKey: ShowFreeSpace];
        if ( [self showFreeSpace] != value )
            [self setShowFreeSpace: value];
    }
    else if ( context == (__bridge void *)ShowOtherSpace )
    {
        BOOL value = [defaults boolForKey: ShowOtherSpace];
        if ( [self showOtherSpace] != value )
            [self setShowOtherSpace: value];
    }
    else if ( context == (__bridge void *)ShowPhysicalFileSize )
    {
        BOOL value = [defaults boolForKey: ShowPhysicalFileSize];
        if ( [self showPhysicalFileSize] != value )
            [self setShowPhysicalFileSize: value];
    }
    else if ( context == (__bridge void *)IgnoreCreatorCode )
    {
        BOOL value = [defaults boolForKey: IgnoreCreatorCode];
        if ( [self ignoreCreatorCode] != value )
            [self setIgnoreCreatorCode: value];
    }
}

- (void)checkForProtectedFolders:(NSString * _Nonnull)folder
{
    NSFileManager *fileMgr = [NSFileManager defaultManager];
    NSArray<NSURL*> *protectedFolders = [fileMgr privacyProtectedFoldersInURL:[NSURL fileURLWithPath:folder]];
    if ( [protectedFolders count] > 0 )
    {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ( ![defaults boolForVersionDependantKey: DontShowPrivacyWarningMessage] )
        {
            NSAlert *alert = [[[NSAlert alloc] init] autorelease];

            alert.alertStyle = NSAlertStyleInformational;

            alert.messageText = NSLocalizedString(@"Some folders which will be scanned contain private files. The access is protected by the macOS privacy protection.\n\nUpon first access macOS will ask whether you allow Disk Inventory X access to these folders and files.\n\nDisk Inventory X does not read any data - just information like file sizes and types are collected.", @"");
            alert.informativeText = NSLocalizedString(@"You can change the access settings in the System Preferences (Security/Privacy).", @"");

            alert.showsSuppressionButton = YES;
            alert.suppressionButton.title = NSLocalizedString(@"Do not show this information again.", @"");

            [alert runModal];

            if (alert.suppressionButton.state == NSOnState)
            {
                // Suppress this alert for the current version
                [defaults setBool: YES forVersionDependantKey: DontShowPrivacyWarningMessage];
            }

            // let the alert disappear before the consent dialogs pop up
            [[NSRunLoop currentRunLoop] runUntilDate: [NSDate date]];
        }

        [fileMgr triggerConsentDialogForPrivacyProtectedFolders:protectedFolders];
    }
}

//@@test
- (void)canCloseDocumentWithDelegate:(id)delegate
                 shouldCloseSelector:(nullable SEL)shouldCloseSelector
                         contextInfo:(nullable void *)contextInfo
{
    @try
    {
        [super canCloseDocumentWithDelegate:delegate
                        shouldCloseSelector:shouldCloseSelector
                                contextInfo:contextInfo];
    }
    @catch (NSException *exception)
    {
        NSString *msg = [exception reason];

        NSLog(@"%@ exception catched: %@", [exception className], msg);

        NSError *error = NULL;
        NSRegularExpression *regex = [NSRegularExpression
                                      regularExpressionWithPattern:@"0x([a-f]*\\d*)*(\\w|$)"
                                      options:NSRegularExpressionCaseInsensitive
                                      error:&error];

        [regex enumerateMatchesInString:msg
                                options:NSMatchingReportCompletion
                                  range:NSMakeRange(0, [msg length])
                             usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop)
         {
             for (NSUInteger i = 0; i < [match numberOfRanges]; i++)
             {
                 NSObject *obj = nil;
                 NSString *objAddress = [msg substringWithRange:[match rangeAtIndex:i]];

                 NSScanner* scanner = [NSScanner scannerWithString:objAddress];
                 if ( [scanner scanHexLongLong:(unsigned long long*)&objAddress] )
                 {
                     NSLog(@"%@: %@", objAddress, [obj className]);
                 }
                 else
                 {
                     NSLog(@"'%@' could not be parsed as hex string", objAddress);
                 }
             }
         }];

        @throw exception;
    }
}

@end
