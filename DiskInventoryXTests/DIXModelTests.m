#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <limits.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#import "FSItem.h"
#import "FSItem-Utilities.h"
#import "FileSystemDoc.h"
#import "FSItemIndex.h"
#import "NSURL-Extensions.h"
#import "DirectoryScanner.h"
#import "ScanSettings.h"
#import "DirectoryDeleter.h"
#import "RecentLocations.h"
#import "AppsForItem.h"

@interface FSItem (TestPrivate)
- (id) initWithURL: (NSURL *) url parent: (FSItem *) parent setKindString: (BOOL) setKindString usePhysicalSize: (BOOL) usePhysicalSize;
@end

@interface FileSystemDoc (TestPrivate)
- (ScanResult *) runScanOfURL: (NSURL *) rootURL progressWindow: (NSWindow *) window;
@end

extern BOOL g_testCancelLoadingPanel;


static uint64_t DIXPhysicalFootprint(void)
{
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if ( task_info( mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count ) == KERN_SUCCESS )
        return info.phys_footprint;
    return 0;
}

@interface DIXModelTests : XCTestCase
{
    NSString *_fixtureRoot;
}
@end

@implementation DIXModelTests

- (NSString *) makeFixture
{
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat: @"dix-tests-%@", [[NSUUID UUID] UUIDString]]];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: NULL];

    [fm createDirectoryAtPath: [root stringByAppendingPathComponent: @"sub"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: [root stringByAppendingPathComponent: @".hidden"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: [root stringByAppendingPathComponent: @"My.app/Contents"]
  withIntermediateDirectories: YES attributes: nil error: NULL];

    [[@"hello" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @"sub/a.txt"] atomically: NO];
    [[@"world!" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @"sub/b.txt"] atomically: NO];
    [[@"top" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @"top.txt"] atomically: NO];
    [[@"secret" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @".hidden/secret"] atomically: NO];
    [[@"plist" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @"My.app/Contents/info.plist"] atomically: NO];
    [[@"unicode" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @"café.txt"] atomically: NO];
    [[@"plain" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [root stringByAppendingPathComponent: @"plainfile"] atomically: NO];

    [fm createSymbolicLinkAtPath: [root stringByAppendingPathComponent: @"link.txt"]
             withDestinationPath: @"top.txt" error: NULL];

    return root;
}

- (void) setUp
{
    [super setUp];
    _fixtureRoot = [self makeFixture];
}

- (void) tearDown
{
    if ( _fixtureRoot != nil )
    {
        chmod([[_fixtureRoot stringByAppendingPathComponent: @"locked"] fileSystemRepresentation], 0755);
        chmod([[_fixtureRoot stringByAppendingPathComponent: @"locked/deep"] fileSystemRepresentation], 0755);
    }
    if ( _fixtureRoot != nil )
        [[NSFileManager defaultManager] removeItemAtPath: _fixtureRoot error: NULL];
    _fixtureRoot = nil;
    [super tearDown];
}

- (FSItem *) scanFixture
{
    FSItem *root = [[[FSItem alloc] initWithPath: _fixtureRoot] autorelease];
    [root loadChildren];
    return root;
}

- (FSItem *) findRelativePath: (NSString *) relativePath inItem: (FSItem *) item
{
    FSItem *current = item;
    for ( NSString *component in [relativePath pathComponents] )
    {
        if ( [component isEqualToString: @"/"] || [component length] == 0 )
            continue;
        FSItem *found = nil;
        NSString *normalizedComponent = [component precomposedStringWithCanonicalMapping];
        for ( unsigned i = 0; i < [current childCount]; i++ )
        {
            FSItem *child = [current childAtIndex: i];
            if ( [[[child name] precomposedStringWithCanonicalMapping] isEqualToString: normalizedComponent] )
            {
                found = child;
                break;
            }
        }
        if ( found == nil )
            return nil;
        current = found;
    }
    return current;
}

- (FileSystemDoc *) documentWithRoot: (FSItem *) root
{
    FileSystemDoc *doc = [[[FileSystemDoc alloc] init] autorelease];
    object_setIvar(doc, class_getInstanceVariable([FileSystemDoc class], "_rootItem"), [root retain]);
    return doc;
}

- (void) testScanMetadata
{
    FSItem *root = [self scanFixture];
    XCTAssertNotNil(root);
    XCTAssertTrue([root isFolder]);
    XCTAssertEqualObjects([root path], _fixtureRoot);

    FSItem *a = [self findRelativePath: @"sub/a.txt" inItem: root];
    FSItem *b = [self findRelativePath: @"sub/b.txt" inItem: root];
    FSItem *top = [self findRelativePath: @"top.txt" inItem: root];
    FSItem *pkg = [self findRelativePath: @"My.app" inItem: root];
    FSItem *plist = [self findRelativePath: @"My.app/Contents/info.plist" inItem: root];
    FSItem *link = [self findRelativePath: @"link.txt" inItem: root];
    FSItem *unicode = [self findRelativePath: @"café.txt" inItem: root];
    FSItem *hidden = [self findRelativePath: @".hidden/secret" inItem: root];
    FSItem *plain = [self findRelativePath: @"plainfile" inItem: root];

    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertNotNil(top);
    XCTAssertNotNil(pkg);
    XCTAssertNotNil(plist);
    XCTAssertNotNil(link);
    XCTAssertNotNil(unicode);
    XCTAssertNotNil(hidden);
    XCTAssertNotNil(plain);

    XCTAssertFalse([a isFolder]);
    XCTAssertFalse([a isPackage]);
    XCTAssertGreaterThan([a sizeValue], 0ULL);
    XCTAssertGreaterThan([b sizeValue], 0ULL);
    XCTAssertTrue([pkg isFolder]);
    XCTAssertTrue([pkg isPackage]);
    XCTAssertTrue([link isAlias]);
    XCTAssertFalse([link isFolder]);
    XCTAssertEqualObjects([[unicode name] precomposedStringWithCanonicalMapping], @"café.txt");
    XCTAssertTrue([[a kindName] length] > 0);
    XCTAssertTrue([[pkg kindName] length] > 0);
    XCTAssertEqualObjects([[pkg path] lastPathComponent], @"My.app");
    XCTAssertTrue([[pkg path] hasPrefix: _fixtureRoot]);
    XCTAssertGreaterThanOrEqual([root sizeValue], [a sizeValue] + [b sizeValue] + [top sizeValue]);

    // logical and physical size toggles both remain available for files
    unsigned long long scannedLogical = [a sizeValue];
    [root recalculateSize: NO updateParent: NO];
    unsigned long long logical = [a sizeValue];
    [root recalculateSize: YES updateParent: NO];
    unsigned long long physical = [a sizeValue];
    XCTAssertGreaterThan(logical, 0ULL);
    XCTAssertGreaterThan(physical, 0ULL);
    XCTAssertGreaterThanOrEqual(physical, logical);
    XCTAssertEqual(scannedLogical, logical);
}

- (void) testPathLookupPrefixBoundary
{
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @"bar"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @"barbaz"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [[@"child" dataUsingEncoding: NSUTF8StringEncoding] writeToFile:
     [_fixtureRoot stringByAppendingPathComponent: @"bar/inner.txt"] atomically: NO];

    FSItem *root = [self scanFixture];
    FSItem *bar = [self findRelativePath: @"bar" inItem: root];
    FSItem *barbaz = [self findRelativePath: @"barbaz" inItem: root];
    FSItem *inner = [self findRelativePath: @"bar/inner.txt" inItem: root];
    XCTAssertNotNil(bar);
    XCTAssertNotNil(barbaz);
    XCTAssertNotNil(inner);

    XCTAssertNil([bar findItemByAbsolutePath: [barbaz path] allowAncestors: NO]);
    XCTAssertNil([bar findItemByAbsolutePath: [barbaz path] allowAncestors: YES]);
    XCTAssertEqualObjects([bar findItemByAbsolutePath: [inner path] allowAncestors: NO], inner);
    XCTAssertEqualObjects([bar findItemByAbsolutePath: [inner path] allowAncestors: YES], inner);
    XCTAssertEqualObjects([bar findItemByAbsolutePath: [[inner path] stringByAppendingPathComponent: @"missing"] allowAncestors: YES], inner);
    XCTAssertEqualObjects([root findItemByAbsolutePath: _fixtureRoot allowAncestors: NO], root);
    XCTAssertEqualObjects([root findItemByAbsolutePath: [barbaz path] allowAncestors: NO], barbaz);
}

- (void) testSizeFallbackSelection
{
    NSNumber *fallback = [NSNumber numberWithUnsignedLongLong: 42];
    NSNumber *primary = [NSNumber numberWithUnsignedLongLong: 7];
    XCTAssertEqualObjects(DIXSelectNumberValue(primary, fallback), primary);
    XCTAssertEqualObjects(DIXSelectNumberValue(nil, fallback), fallback);
    XCTAssertNil(DIXSelectNumberValue(nil, nil));
}

- (void) testDeepTreeTraversalIsStackSafe
{
    NSString *fakeDirPath = [_fixtureRoot stringByAppendingPathComponent: @"sub"];
    NSURL *fakeDirURL = [NSURL fileURLWithPath: fakeDirPath];
    FSItem *root = [[[FSItem alloc] initWithPath: _fixtureRoot] autorelease];
    FSItem *parent = root;
    const NSUInteger depth = 3000;
    for ( NSUInteger i = 0; i < depth; i++ )
    {
        FSItem *node = [[FSItem alloc] initWithURL: fakeDirURL
                                            parent: parent
                                     setKindString: NO
                                   usePhysicalSize: NO];
        parent = node;
        [node release];
    }
    NSURL *leafURL = [NSURL fileURLWithPath: [_fixtureRoot stringByAppendingPathComponent: @"top.txt"]];
    FSItem *leaf = [[FSItem alloc] initWithURL: leafURL parent: parent setKindString: YES usePhysicalSize: NO];
    [leaf release];

    [root recalculateSize: NO updateParent: NO];
    XCTAssertGreaterThan([leaf sizeValue], 0ULL);
    XCTAssertEqual([root deepFileCountIncludingPackages: YES], 1u);

    NSMutableString *deepPath = [NSMutableString stringWithString: _fixtureRoot];
    for ( NSUInteger i = 0; i < depth; i++ )
        [deepPath appendString: @"/sub"];
    [deepPath appendString: @"/top.txt"];
    XCTAssertEqualObjects([root findItemByAbsolutePath: deepPath allowAncestors: NO], leaf);
    XCTAssertEqualObjects([root findItemByAbsolutePath: [deepPath stringByAppendingPathComponent: @"missing"] allowAncestors: YES], leaf);

    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FileKindStatistic *stat = [doc kindStatisticForItem: leaf];
    XCTAssertNotNil(stat);
    XCTAssertEqual([stat fileCount], 1u);
}

- (void) testKindStatistics
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];

    FSItem *a = [self findRelativePath: @"sub/a.txt" inItem: root];
    FSItem *top = [self findRelativePath: @"top.txt" inItem: root];
    XCTAssertNotNil(a);
    XCTAssertNotNil(top);

    NSString *kind = [a kindName];
    XCTAssertEqualObjects(kind, [top kindName]);
    FileKindStatistic *stat = [doc kindStatisticForKind: kind];
    XCTAssertNotNil(stat);
    XCTAssertGreaterThanOrEqual([stat fileCount], 2u);
    XCTAssertGreaterThanOrEqual([stat size], [a sizeValue] + [top sizeValue]);
    NSSet *kindItems = [doc itemsForKind: kind];
    XCTAssertEqual(kindItems, [doc itemsForKind: kind]);
    XCTAssertTrue([kindItems containsObject: a]);
    XCTAssertTrue([kindItems containsObject: top]);
    NSSet *allItems = [doc allItemsForKindStatistics];
    XCTAssertEqual(allItems, [doc allItemsForKindStatistics]);
    XCTAssertTrue([allItems containsObject: a]);
    XCTAssertFalse([allItems containsObject: root]);
}

- (void) testDeleteModelUpdate
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];

    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    XCTAssertNotNil(sub);
    FSItem *a = [self findRelativePath: @"sub/a.txt" inItem: root];
    NSString *kind = [a kindName];
    FileKindStatistic *stat = [doc kindStatisticForKind: kind];
    unsigned beforeCount = [stat fileCount];
    unsigned long long beforeSize = [stat size];
    NSSet *kindItems = [doc itemsForKind: kind];

    [sub retain];
    NSURL *originalURL = [[sub fileURL] retain];
    NSURL *fakeNewURL = [[NSURL alloc] initFileURLWithPath: @"/nonexistent-trash-location/sub"];

    __block FSItemChange *observedChange = nil;
    id token = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                 object: doc
                                                                  queue: nil
                                                             usingBlock: ^(NSNotification *note) {
        observedChange = [[[note userInfo] objectForKey: FSItemChangeKey] retain];
    }];
    NSUInteger oldIndex = [root indexOfChild: sub];
    [doc itemMovedToTrash: sub originalURL: originalURL resultingURL: fakeNewURL];
    [[NSNotificationCenter defaultCenter] removeObserver: token];
    XCTAssertNotNil(observedChange);
    XCTAssertEqual(observedChange.type, FSItemChangeRemove);
    XCTAssertEqualObjects(observedChange.parent, root);
    XCTAssertEqualObjects(observedChange.item, sub);
    XCTAssertEqual(observedChange.index, oldIndex);
    [observedChange release];

    XCTAssertNil([self findRelativePath: @"sub" inItem: root]);
    unsigned afterCount = [stat fileCount];
    XCTAssertLessThan(afterCount, beforeCount);
    XCTAssertLessThan([stat size], beforeSize);
    NSSet *remainingItems = [doc itemsForKind: kind];
    XCTAssertNotEqual(remainingItems, kindItems);
    XCTAssertFalse([remainingItems containsObject: a]);

    [sub release];
    [originalURL release];
    [fakeNewURL release];
}

- (void) testSearchIndex
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];

    NSMutableArray *items = [NSMutableArray array];
    for ( unsigned i = 0; i < [root childCount]; i++ )
        [items addObject: [root childAtIndex: i]];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    for ( unsigned i = 0; i < [sub childCount]; i++ )
        [items addObject: [sub childAtIndex: i]];

    FSItemIndex *index = [[[FSItemIndex alloc] initWithKindStatistics: [doc kindStatistics] itemProvider: doc] autorelease];
    [index addItemsFromArray: items];

    NSArray *nameResults = [index searchItems: @"a.txt" inIndex: FSItemIndexName];
    XCTAssertTrue([nameResults containsObject: [self findRelativePath: @"sub/a.txt" inItem: root]]);
    NSArray *pathResults = [index searchItems: @"sub" inIndex: FSItemIndexPath];
    XCTAssertTrue([pathResults containsObject: [self findRelativePath: @"sub/b.txt" inItem: root]]);
    NSArray *allResults = [index searchItems: @"txt" inIndex: FSItemIndexAll];
    XCTAssertFalse([allResults count] == 0);
    NSString *kind = [[self findRelativePath: @"sub/a.txt" inItem: root] kindName];
    if ( [kind length] > 0 )
    {
        NSArray *kindResults = [index searchItems: kind inIndex: FSItemIndexKind];
        XCTAssertTrue([kindResults containsObject: [self findRelativePath: @"sub/a.txt" inItem: root]]);
    }

    // index built from an explicit item snapshot supports kind search without a provider
    FSItemIndex *snapshotIndex = [[[FSItemIndex alloc] initWithKindStatistics: [doc kindStatistics]] autorelease];
    [snapshotIndex addItemsFromArray: items];
    NSArray *snapshotKindResults = [snapshotIndex searchItems: @"text" inIndex: FSItemIndexKind];
    XCTAssertTrue([snapshotKindResults containsObject: [self findRelativePath: @"sub/a.txt" inItem: root]]);

    // cancellation-aware index build stops early when asked
    __block NSUInteger checks = 0;
    FSItemIndex *cancelIndex = [[[FSItemIndex alloc] initWithKindStatistics: [doc kindStatistics]] autorelease];
    [cancelIndex addItemsFromArray: items cancelChecker: ^BOOL{
        checks++;
        return checks > 0;
    }];
    __block BOOL neverCancel = NO;
    FSItemIndex *fullIndex = [[[FSItemIndex alloc] initWithKindStatistics: [doc kindStatistics]] autorelease];
    [fullIndex addItemsFromArray: items cancelChecker: ^BOOL{ return neverCancel; }];
    NSArray *fullNameResults = [fullIndex searchItems: @"a.txt" inIndex: FSItemIndexName];
    XCTAssertTrue([fullNameResults containsObject: [self findRelativePath: @"sub/a.txt" inItem: root]]);
}

- (void) testDirectoryScannerProgressAndResult
{
    NSURL *rootURL = [NSURL fileURLWithPath: _fixtureRoot];
    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: rootURL
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    NSMutableArray *events = [NSMutableArray array];
    ScanResult *result = [scanner scanWithProgressHandler: ^(ScanProgress *progress) {
        [events addObject: [[progress copy] autorelease]];
    }];

    XCTAssertNotNil(result);
    XCTAssertFalse(result.cancelled);
    XCTAssertNotNil(result.rootItem);
    XCTAssertEqual(result.files, 8ULL);
    XCTAssertEqual(result.folders, 4ULL);
    XCTAssertGreaterThan(result.bytes, 0ULL);
    XCTAssertNotNil(result.kindStatistics);
    XCTAssertGreaterThanOrEqual([events count], 2u);

    ScanProgress *first = [events firstObject];
    ScanProgress *last = [events lastObject];
    XCTAssertEqual(first.phase, ScanPhasePreparing);
    XCTAssertEqualObjects(first.currentPath, _fixtureRoot);
    XCTAssertEqual(last.phase, ScanPhaseFinished);
    XCTAssertEqual(last.files, result.files);
    XCTAssertEqual(last.folders, result.folders);
    XCTAssertEqual(last.skippedCount, 0ULL);
    XCTAssertEqual(last.errorCount, 0ULL);
    XCTAssertNotNil(last.currentPath);
    XCTAssertGreaterThanOrEqual(last.elapsed, 0.0);

    unsigned long long previousFiles = 0;
    unsigned long long previousFolders = 0;
    ScanPhase previousPhase = ScanPhasePreparing;
    BOOL sawEnumerating = NO, sawClassifying = NO;
    for ( ScanProgress *event in events )
    {
        XCTAssertGreaterThanOrEqual(event.phase, previousPhase);
        XCTAssertGreaterThanOrEqual(event.files, previousFiles);
        XCTAssertGreaterThanOrEqual(event.folders, previousFolders);
        XCTAssertGreaterThanOrEqual(event.elapsed, 0.0);
        if ( event.phase == ScanPhaseEnumerating ) sawEnumerating = YES;
        if ( event.phase == ScanPhaseClassifying ) sawClassifying = YES;
        previousPhase = event.phase;
        previousFiles = event.files;
        previousFolders = event.folders;
    }
    XCTAssertTrue(sawEnumerating);
    XCTAssertTrue(sawClassifying);
}

- (void) testDirectoryScannerCancellation
{
    NSURL *rootURL = [NSURL fileURLWithPath: _fixtureRoot];

    // pre-cancelled scan returns a cancelled result and adopts no tree
    DirectoryScanner *preCancelled = [[[DirectoryScanner alloc] initWithRootURL: rootURL
                                                                usePhysicalSize: NO
                                                             showPackageContents: NO] autorelease];
    [preCancelled requestCancel];
    ScanResult *preResult = [preCancelled scanWithProgressHandler: nil];
    XCTAssertTrue(preResult.cancelled);
    XCTAssertNil(preResult.rootItem);

    // cancellation requested mid-scan stops enumeration and discards partial tree
    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: rootURL
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    __block BOOL requested = NO;
    NSMutableArray *events = [NSMutableArray array];
    ScanResult *result = [scanner scanWithProgressHandler: ^(ScanProgress *progress) {
        [events addObject: [[progress copy] autorelease]];
        if ( !requested && progress.phase == ScanPhaseEnumerating && (progress.files + progress.folders) >= 1 )
        {
            requested = YES;
            [scanner requestCancel];
        }
    }];
    XCTAssertTrue(result.cancelled);
    XCTAssertNil(result.rootItem);
    XCTAssertEqual([[events lastObject] phase], ScanPhaseCancelled);
}

- (void) testRefreshSuccessUpdatesModelAndStats
{
    NSFileManager *fm = [NSFileManager defaultManager];
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];

    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    NSString *oldSubPath = [[sub path] copy];

    // change filesystem: add a new file in sub and remove sub/a.txt
    [[@"new file" dataUsingEncoding: NSUTF8StringEncoding] writeToFile:
     [_fixtureRoot stringByAppendingPathComponent: @"sub/new.txt"] atomically: NO];
    [fm removeItemAtPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"] error: NULL];

    __block FSItemChange *refreshChange = nil;
    id refreshToken = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                        object: doc
                                                                         queue: nil
                                                                    usingBlock: ^(NSNotification *note) {
        refreshChange = [[[note userInfo] objectForKey: FSItemChangeKey] retain];
    }];
    [doc refreshItem: sub];
    [[NSNotificationCenter defaultCenter] removeObserver: refreshToken];

    FSItem *newSub = [root findItemByAbsolutePath: oldSubPath allowAncestors: NO];
    XCTAssertNotNil(newSub);
    XCTAssertNotEqual(newSub, sub);
    FSItem *newFile = [self findRelativePath: @"sub/new.txt" inItem: root];
    FSItem *removedFile = [self findRelativePath: @"sub/a.txt" inItem: root];
    XCTAssertNotNil(newFile);
    XCTAssertNil(removedFile);
    XCTAssertNotNil([self findRelativePath: @"top.txt" inItem: root]);

    XCTAssertNotNil(refreshChange);
    XCTAssertEqual(refreshChange.type, FSItemChangeReplace);
    XCTAssertEqualObjects(refreshChange.parent, root);
    XCTAssertEqualObjects(refreshChange.oldItem, sub);
    XCTAssertEqualObjects(refreshChange.newItem, newSub);
    XCTAssertEqual(refreshChange.index, [root indexOfChild: newSub]);
    [refreshChange release];

    FileKindStatistic *textStat = [doc kindStatisticForKind: [newFile kindName]];
    XCTAssertNotNil(textStat);
    XCTAssertTrue([[doc itemsForKind: [newFile kindName]] containsObject: newFile]);

    [oldSubPath release];
}

- (void) testRefreshCancellationPreservesModel
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    FSItem *b = [self findRelativePath: @"sub/b.txt" inItem: root];
    NSString *kind = [b kindName];
    [doc zoomIntoItem: sub];
    [doc setSelectedItem: b];
    FileKindStatistic *stat = [doc kindStatisticForKind: kind];
    unsigned beforeCount = [stat fileCount];

    [[@"x" dataUsingEncoding: NSUTF8StringEncoding] writeToFile:
     [_fixtureRoot stringByAppendingPathComponent: @"sub/cancelled.txt"] atomically: NO];

    g_testCancelLoadingPanel = YES;
    [doc refreshItem: sub];
    g_testCancelLoadingPanel = NO;

    XCTAssertEqualObjects([self findRelativePath: @"sub" inItem: root], sub);
    XCTAssertNil([self findRelativePath: @"sub/cancelled.txt" inItem: root]);
    XCTAssertEqual([stat fileCount], beforeCount);
    XCTAssertEqual([doc zoomedItem], sub);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[doc zoomStack] lastObject], sub);
    XCTAssertEqual([doc selectedItem], b);
}

- (void) testInitialScanCancellationLeavesDocumentEmpty
{
    DIXClearCancelledOpenFlag();
    FileSystemDoc *doc = [[[FileSystemDoc alloc] init] autorelease];
    g_testCancelLoadingPanel = YES;
    ScanResult *result = [doc runScanOfURL: [NSURL fileURLWithPath: _fixtureRoot] progressWindow: nil];
    g_testCancelLoadingPanel = NO;
    XCTAssertNotNil(result);
    XCTAssertTrue(result.cancelled);
    XCTAssertNil(result.rootItem);
    XCTAssertNil([doc rootItem]);
    Ivar progressIvar = class_getInstanceVariable([FileSystemDoc class], "_progressController");
    Ivar scannerIvar = class_getInstanceVariable([FileSystemDoc class], "_activeScanner");
    XCTAssertTrue(object_getIvar(doc, progressIvar) == nil);
    XCTAssertTrue(object_getIvar(doc, scannerIvar) == nil);
    XCTAssertFalse(DIXConsumeCancelledOpenFlag());
}

- (void) testRefreshUpdatesSizesAndRestoresSelection
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    FSItem *b = [self findRelativePath: @"sub/b.txt" inItem: root];
    NSString *kind = [b kindName];
    FileKindStatistic *stat = [doc kindStatisticForKind: kind];
    unsigned beforeCount = [stat fileCount];
    unsigned long long rootSizeBefore = [root sizeValue];
    unsigned long long statSizeBefore = [stat size];

    NSData *big = [NSMutableData dataWithLength: 65536];
    XCTAssertTrue([big writeToFile: [_fixtureRoot stringByAppendingPathComponent: @"sub/b.txt"] atomically: NO]);
    [doc setSelectedItem: b];
    [doc refreshItem: sub];

    FSItem *newSub = [self findRelativePath: @"sub" inItem: root];
    FSItem *newB = [self findRelativePath: @"sub/b.txt" inItem: root];
    XCTAssertNotNil(newSub);
    XCTAssertNotEqual(newSub, sub);
    XCTAssertNotNil(newB);
    XCTAssertNotEqual(newB, b);
    XCTAssertEqual([root sizeValue] > rootSizeBefore, YES);
    XCTAssertEqual([stat size] > statSizeBefore, YES);
    XCTAssertEqual([stat fileCount], beforeCount);
    XCTAssertEqual([doc selectedItem], newB);
    XCTAssertTrue([[doc itemsForKind: kind] containsObject: newB]);
    XCTAssertFalse([[doc itemsForKind: kind] containsObject: b]);
}

- (void) testRefreshRestoresNearestAncestorSelectionWhenSelectedItemRemoved
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    FSItem *a = [self findRelativePath: @"sub/a.txt" inItem: root];
    XCTAssertNotNil(a);
    [doc setSelectedItem: a];

    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"] error: NULL]);
    [doc refreshItem: sub];

    FSItem *newSub = [self findRelativePath: @"sub" inItem: root];
    XCTAssertNotNil(newSub);
    XCTAssertNotEqual(newSub, sub);
    XCTAssertEqual([doc selectedItem], newSub);
}

- (void) testRefreshRemapsZoomStackAndRestoresSelection
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    FSItem *b = [self findRelativePath: @"sub/b.txt" inItem: root];
    [doc zoomIntoItem: sub];
    [doc setSelectedItem: b];

    [[@"changed" dataUsingEncoding: NSUTF8StringEncoding] writeToFile:
     [_fixtureRoot stringByAppendingPathComponent: @"sub/b.txt"] atomically: NO];
    [[@"new" dataUsingEncoding: NSUTF8StringEncoding] writeToFile:
     [_fixtureRoot stringByAppendingPathComponent: @"sub/new.txt"] atomically: NO];
    [doc refreshItem: sub];

    FSItem *newSub = [self findRelativePath: @"sub" inItem: root];
    FSItem *newB = [self findRelativePath: @"sub/b.txt" inItem: root];
    XCTAssertNotNil(newSub);
    XCTAssertNotEqual(newSub, sub);
    XCTAssertEqual([doc zoomedItem], newSub);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[doc zoomStack] lastObject], newSub);
    XCTAssertEqual([doc selectedItem], newB);
    XCTAssertNotNil([self findRelativePath: @"sub/new.txt" inItem: root]);
}

- (NSDictionary *) metadataByPathForTree: (FSItem *) root
{
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSMutableArray *stack = [NSMutableArray arrayWithObject: root];
    while ( [stack count] > 0 )
    {
        FSItem *item = [stack lastObject];
        [stack removeLastObject];
        NSString *path = [[item path] precomposedStringWithCanonicalMapping];
        map[path] = @{
            @"name": [[item name] precomposedStringWithCanonicalMapping] ?: @"",
            @"folder": @([item isFolder]),
            @"package": @([item isPackage]),
            @"alias": @([item isAlias]),
            @"kind": [item kindName] ?: @"",
            @"size": @([item sizeValue])
        };
        if ( [item isFolder] )
            for ( unsigned i = 0; i < [item childCount]; i++ )
                [stack addObject: [item childAtIndex: i]];
    }
    return map;
}

- (void) testDirectoryScannerMetadataParity
{
    FSItem *referenceRoot = [[[FSItem alloc] initWithPath: _fixtureRoot] autorelease];
    [referenceRoot loadChildren];

    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: _fixtureRoot]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    ScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(result.rootItem);

    NSDictionary *reference = [self metadataByPathForTree: referenceRoot];
    NSDictionary *scanned = [self metadataByPathForTree: result.rootItem];
    XCTAssertEqualObjects(scanned, reference);
    XCTAssertEqual([scanned count], (NSUInteger)(result.files + result.folders + 1));
}


- (void) testScannerMemoryFootprint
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
    NSUInteger totalItems = actualFiles + dirs + 1;
    uint64_t before = DIXPhysicalFootprint();
    malloc_statistics_t mallocBefore = {0};
    malloc_zone_statistics(malloc_default_zone(), &mallocBefore);
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    DirectoryScanner *scanner = [[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: benchPath]
                                                         usePhysicalSize: NO
                                                      showPackageContents: NO];
    ScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertEqual( (NSUInteger)result.files, actualFiles );
    uint64_t after = DIXPhysicalFootprint();
    malloc_statistics_t mallocAfter = {0};
    malloc_zone_statistics(malloc_default_zone(), &mallocAfter);
    uint64_t delta = after > before ? after - before : 0;
    uint64_t mallocDelta = mallocAfter.size_in_use > mallocBefore.size_in_use ? mallocAfter.size_in_use - mallocBefore.size_in_use : 0;
    unsigned long blocksDelta = mallocAfter.blocks_in_use > mallocBefore.blocks_in_use ? mallocAfter.blocks_in_use - mallocBefore.blocks_in_use : 0;
    NSLog( @"DIXScannerMemory items=%lu footprint_delta=%.1fMB (%.1f B/item) malloc_live=%.1fMB (%.1f B/item, %lu blocks, %.1f blocks/item)",
          (unsigned long)totalItems, delta / (1024.0 * 1024.0), (double)delta / (double)totalItems,
          mallocDelta / (1024.0 * 1024.0), (double)mallocDelta / (double)totalItems,
          blocksDelta, (double)blocksDelta / (double)totalItems );
    XCTAssertLessThan( (double)mallocDelta / (double)totalItems, 180.0, @"Scanned item memory regressed" );
    [scanner release];
    [pool drain];
}

- (void) testDirectoryScannerPhysicalSizeParity
{
    FSItem *referenceRoot = [[[FSItem alloc] initWithPath: _fixtureRoot] autorelease];
    [referenceRoot loadChildren];
    [referenceRoot recalculateSize: YES updateParent: NO];

    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: _fixtureRoot]
                                                           usePhysicalSize: YES
                                                        showPackageContents: NO] autorelease];
    ScanResult *result = [scanner scanWithProgressHandler: nil];
    XCTAssertNotNil(result.rootItem);
    XCTAssertEqualObjects([self metadataByPathForTree: result.rootItem], [self metadataByPathForTree: referenceRoot]);
}

- (void) testScannerBenchmarkAgainstReferenceWalk
{
    if ( getenv( "DIX_RUN_BENCHMARK" ) == NULL )
        return;
    NSUInteger totalFiles = 10000;
    const char *envFiles = getenv( "DIX_BENCHMARK_FILES" );
    if ( envFiles != NULL && strtoul( envFiles, NULL, 10 ) > 0 )
        totalFiles = strtoul( envFiles, NULL, 10 );
    NSUInteger dirs = MIN( (NSUInteger)100, totalFiles );
    NSUInteger perDir = totalFiles / dirs;
    NSUInteger actualFiles = dirs * perDir;

    NSString *benchPath = [_fixtureRoot stringByAppendingPathComponent: @"benchmark"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: benchPath withIntermediateDirectories: YES attributes: nil error: NULL];
    for ( NSUInteger d = 0; d < dirs; d++ )
    {
        NSString *dirPath = [benchPath stringByAppendingPathComponent: [NSString stringWithFormat: @"d%03lu", (unsigned long)d]];
        [fm createDirectoryAtPath: dirPath withIntermediateDirectories: YES attributes: nil error: NULL];
        const char *dirRep = [dirPath fileSystemRepresentation];
        for ( NSUInteger i = 0; i < perDir; i++ )
        {
            char filePath[PATH_MAX];
            snprintf( filePath, sizeof(filePath), "%s/f%05lu.txt", dirRep, (unsigned long)i );
            int fd = open( filePath, O_CREAT | O_WRONLY | O_TRUNC, 0644 );
            if ( fd >= 0 )
            {
                write( fd, "x", 1 );
                close( fd );
            }
        }
    }

    // Warm up UTI/LaunchServices caches so the comparison measures traversal, not first-use init.
    FSItem *warmRef = [[[FSItem alloc] initWithPath: [_fixtureRoot stringByAppendingPathComponent: @"sub"]] autorelease];
    [warmRef loadChildren];
    DirectoryScanner *warmScanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: [_fixtureRoot stringByAppendingPathComponent: @"sub"]]
                                                              usePhysicalSize: NO
                                                           showPackageContents: NO] autorelease];
    [warmScanner scanWithProgressHandler: nil];

    // Reference walk: legacy NSDirectoryEnumerator + per-URL resource-value traversal.
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    FSItem *referenceRoot = [[FSItem alloc] initWithPath: benchPath];
    [referenceRoot loadChildren];
    CFAbsoluteTime referenceTime = CFAbsoluteTimeGetCurrent() - start;
    unsigned referenceFiles = [referenceRoot deepFileCountIncludingPackages: YES];
    [referenceRoot release];

    // New walk: batched FTS traversal with extension-UTI cache and compact FSItem initializer.
    start = CFAbsoluteTimeGetCurrent();
    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: benchPath]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    ScanResult *result = [scanner scanWithProgressHandler: nil];
    CFAbsoluteTime scannerTime = CFAbsoluteTimeGetCurrent() - start;

    XCTAssertEqual( (NSUInteger)result.files, actualFiles );
    XCTAssertEqual( (NSUInteger)referenceFiles, actualFiles );
    NSLog( @"DIXScannerBenchmark files=%lu dirs=%lu reference=%.3fs scanner=%.3fs speedup=%.2fx",
          (unsigned long)actualFiles, (unsigned long)dirs, referenceTime, scannerTime,
          scannerTime > 0 ? referenceTime / scannerTime : 0.0 );
    XCTAssertLessThanOrEqual( scannerTime, referenceTime, @"FTS scanner should be at least as fast as the reference walk" );
}

- (void) testUnreadableFolderErrorsAndSummary
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *lockedPath = [_fixtureRoot stringByAppendingPathComponent: @"locked"];
    [fm createDirectoryAtPath: [lockedPath stringByAppendingPathComponent: @"deep"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    [[@"hidden" dataUsingEncoding: NSUTF8StringEncoding] writeToFile:
     [lockedPath stringByAppendingPathComponent: @"deep/file.txt"] atomically: NO];
    XCTAssertEqual(chmod([lockedPath fileSystemRepresentation], 0000), 0);

    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: _fixtureRoot]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    __block ScanProgress *lastProgress = nil;
    ScanResult *result = [scanner scanWithProgressHandler: ^(ScanProgress *progress) {
        [lastProgress release];
        lastProgress = [progress copy];
    }];
    XCTAssertNotNil(result.rootItem);
    XCTAssertGreaterThanOrEqual([result.errors count], 1u);
    XCTAssertGreaterThanOrEqual(lastProgress.errorCount, 1ULL);
    XCTAssertNotNil(lastProgress.currentPath);
    [lastProgress release];
    ScanErrorEntry *entry = nil;
    for ( ScanErrorEntry *candidate in result.errors )
    {
        if ( [[candidate path] isEqualToString: lockedPath] )
            entry = candidate;
    }
    XCTAssertNotNil(entry);
    XCTAssertTrue([[entry reason] length] > 0);
    XCTAssertNotNil([self findRelativePath: @"sub/a.txt" inItem: result.rootItem]);

    FSItem *locked = [self findRelativePath: @"locked" inItem: result.rootItem];
    XCTAssertNotNil(locked);
    XCTAssertTrue([locked isInaccessible]);

    // document exposes the error summary and notification on refresh
    FSItem *refRoot = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: refRoot];
    [doc refreshFileKindStatistics];
    __block BOOL notified = NO;
    id token = [[NSNotificationCenter defaultCenter] addObserverForName: ScanErrorsChangedNotification
                                                                 object: doc
                                                                  queue: nil
                                                             usingBlock: ^(NSNotification *note) { notified = YES; }];
    [doc refreshItem: nil];
    [[NSNotificationCenter defaultCenter] removeObserver: token];
    XCTAssertGreaterThanOrEqual([doc scanErrorCount], 1u);
    XCTAssertTrue(notified);

    chmod([lockedPath fileSystemRepresentation], 0755);
}

- (void) testScanSettingsPatternsDefaultsAndPersistence
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
    NSArray *defaultPatterns = [ScanSettings excludedPatterns];
    XCTAssertGreaterThan([defaultPatterns count], 0u);
    XCTAssertEqualObjects(defaultPatterns, [ScanSettings defaultExcludedPatterns]);
    for ( NSString *pattern in defaultPatterns )
        XCTAssertFalse([pattern isEqualToString: NSHomeDirectory()]);

    XCTAssertTrue([ScanSettings path: @"/foo/bar" matchesPattern: @"/foo/bar"]);
    XCTAssertTrue([ScanSettings path: @"/foo/bar/child" matchesPattern: @"/foo/bar/"]);
    XCTAssertFalse([ScanSettings path: @"/foo/barbaz" matchesPattern: @"/foo/bar"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/a/b/skipme/file" matchesPattern: @"skipme"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/a/file.log" matchesPattern: @"*.log"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/a/sub/cache/data" matchesPattern: @"sub/cache"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/a/sub/cache" matchesPattern: @"sub/cache/"]);
    XCTAssertFalse([ScanSettings path: @"/tmp/a/sub/cache2/data" matchesPattern: @"sub/cache"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/café/file" matchesPattern: @"café"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/cafe\u0301/file" matchesPattern: @"café"]);
    XCTAssertTrue([ScanSettings path: @"/tmp/café/file" matchesPattern: @"/tmp/cafe\u0301"]);
    XCTAssertFalse([ScanSettings path: @"/tmp/café/file" matchesPattern: @"cafe"]);

    NSArray *custom = @[ @"  ~/Library/Caches  ", @"", @"*.tmp", @"sub" ];
    [ScanSettings setExcludedPatterns: custom];
    NSArray *saved = [ScanSettings excludedPatterns];
    XCTAssertEqualObjects(saved, (@[ @"~/Library/Caches", @"*.tmp", @"sub" ]));
    [defaults removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
    XCTAssertEqualObjects([ScanSettings excludedPatterns], [ScanSettings defaultExcludedPatterns]);
}

- (void) testScannerExclusionsAndSummary
{
    NSMutableArray *presets = [[ScanSettings scanPresets] mutableCopy];
    XCTAssertGreaterThanOrEqual([presets count], 2u);
    BOOL hasHome = NO, hasRoot = NO;
    for ( NSDictionary *preset in presets )
    {
        NSString *path = [preset objectForKey: @"path"];
        XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: path]);
        if ( [path isEqualToString: NSHomeDirectory()] )
            hasHome = YES;
        if ( [path isEqualToString: @"/"] )
            hasRoot = YES;
    }
    XCTAssertTrue(hasHome);
    XCTAssertTrue(hasRoot);
    [presets release];

    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: _fixtureRoot]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    scanner.excludedPatterns = @[ @"sub" ];
    __block ScanProgress *lastProgress = nil;
    ScanResult *result = [scanner scanWithProgressHandler: ^(ScanProgress *progress) {
        [lastProgress release];
        lastProgress = [progress copy];
    }];
    XCTAssertNotNil(result.rootItem);
    XCTAssertGreaterThanOrEqual(lastProgress.skippedCount, 1ULL);
    XCTAssertEqual(lastProgress.skippedCount, result.skippedCount);
    [lastProgress release];
    XCTAssertNil([self findRelativePath: @"sub" inItem: result.rootItem]);
    XCTAssertNotNil([self findRelativePath: @"top.txt" inItem: result.rootItem]);
    XCTAssertGreaterThanOrEqual(result.skippedCount, 1ULL);
    XCTAssertEqual([result.skippedPaths count], 1u);
    XCTAssertEqualObjects([[result.skippedPaths firstObject] lastPathComponent], @"sub");

    // document exposes skipped summary and refreshes with exclusions
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [ScanSettings setExcludedPatterns: @[ @"sub" ]];
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    [doc refreshItem: nil];
    XCTAssertGreaterThanOrEqual([doc scanSkippedCount], 1u);
    XCTAssertEqualObjects([[doc scanSkippedPaths] firstObject], [_fixtureRoot stringByAppendingPathComponent: @"sub"]);
    [defaults removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
}

- (void) testScannerDoesNotRetainFileURLsForUnknownTypes
{
    NSString *name1 = @"unknown-a.zzzzunknown";
    NSString *name2 = @"unknown-b.zzzzunknown";
    [[@"a" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [_fixtureRoot stringByAppendingPathComponent: name1] atomically: NO];
    [[@"b" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [_fixtureRoot stringByAppendingPathComponent: name2] atomically: NO];

    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: _fixtureRoot]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    ScanResult *result = [scanner scanWithProgressHandler: nil];
    FSItem *item1 = [self findRelativePath: name1 inItem: result.rootItem];
    FSItem *item2 = [self findRelativePath: name2 inItem: result.rootItem];
    XCTAssertNotNil(item1);
    XCTAssertNotNil(item2);

    Ivar auxIvar = class_getInstanceVariable([FSItem class], "_aux");
    XCTAssertNotNil(auxIvar);
    XCTAssertTrue(object_getIvar(item1, auxIvar) == nil);
    XCTAssertTrue(object_getIvar(item2, auxIvar) == nil);
    XCTAssertNotNil([item1 kindName]);
    XCTAssertEqualObjects([item1 kindName], [item2 kindName]);
    XCTAssertTrue([item1 kindName] == [item2 kindName]);
}

- (void) testSharedIconCache
{
    FSItem *root = [self scanFixture];
    FSItem *a = [self findRelativePath: @"sub/a.txt" inItem: root];
    FSItem *b = [self findRelativePath: @"sub/b.txt" inItem: root];
    FSItem *top = [self findRelativePath: @"top.txt" inItem: root];
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertNotNil(top);

    NSImage *iconA16 = [a iconWithSize: 16];
    NSImage *iconTop16 = [top iconWithSize: 16];
    XCTAssertNotNil(iconA16);
    XCTAssertNotNil(iconTop16);
    XCTAssertEqual(iconA16, iconTop16);
    XCTAssertNotEqual(iconA16, [a iconWithSize: 32]);

    // standard icons must not allocate per-item icon storage; compact node layout stays small
    XCTAssertTrue(class_getInstanceVariable([FSItem class], "_icons") == NULL);
    XCTAssertLessThanOrEqual(class_getInstanceSize([FSItem class]), (size_t)88);


}

- (void) testBatchMoveToTrashUpdatesModelOnce
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    FSItem *top = [self findRelativePath: @"top.txt" inItem: root];
    XCTAssertNotNil(sub);
    XCTAssertNotNil(top);
    NSString *kind = [top kindName];
    FileKindStatistic *stat = [doc kindStatisticForKind: kind];
    unsigned beforeCount = [stat fileCount];
    NSUInteger beforeRootChildren = [root childCount];

    __block NSUInteger notificationCount = 0;
    __block FSItemChange *batch = nil;
    id token = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                 object: doc
                                                                  queue: nil
                                                             usingBlock: ^(NSNotification *note) {
        notificationCount++;
        FSItemChange *c = [[note userInfo] objectForKey: FSItemChangeKey];
        if ( c != nil )
            batch = [c retain];
    }];
    [doc itemsMovedToTrash: @[ sub, top ] resultingURLs: @[ [NSNull null], [NSNull null] ]];
    [[NSNotificationCenter defaultCenter] removeObserver: token];

    XCTAssertEqual(notificationCount, 1u);
    XCTAssertNotNil(batch);
    XCTAssertEqual(batch.type, FSItemChangeBatch);
    XCTAssertEqual([batch.changes count], 2u);
    XCTAssertNil([self findRelativePath: @"sub" inItem: root]);
    XCTAssertNil([self findRelativePath: @"top.txt" inItem: root]);
    XCTAssertEqual([root childCount], beforeRootChildren - 2);
    XCTAssertLessThan([stat fileCount], beforeCount);
    XCTAssertEqual([[doc itemsForKind: kind] count], (NSUInteger)[stat fileCount]);
    [batch release];
}

- (void) testDirectoryDeleterProgressAndCancellation
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *fullDir = [_fixtureRoot stringByAppendingPathComponent: @"delete-full"];
    NSString *partialDir = [_fixtureRoot stringByAppendingPathComponent: @"delete-partial"];
    [fm createDirectoryAtPath: fullDir withIntermediateDirectories: YES attributes: nil error: NULL];
    [fm createDirectoryAtPath: partialDir withIntermediateDirectories: YES attributes: nil error: NULL];
    for ( int i = 0; i < 8; i++ )
    {
        NSString *name = [NSString stringWithFormat: @"f%d.txt", i];
        [[@"content" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [fullDir stringByAppendingPathComponent: name] atomically: NO];
        [[@"content" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [partialDir stringByAppendingPathComponent: name] atomically: NO];
    }

    DirectoryDeleter *fullDeleter = [[[DirectoryDeleter alloc] initWithURL: [NSURL fileURLWithPath: fullDir]] autorelease];
    __block NSUInteger progressCalls = 0;
    NSError *error = nil;
    BOOL fullSuccess = [fullDeleter deleteItemWithError: &error progressHandler: ^(NSString *path, unsigned long long count) {
        progressCalls++;
    }];
    XCTAssertTrue(fullSuccess);
    XCTAssertNil(error);
    XCTAssertTrue([fullDeleter fullyDeleted]);
    XCTAssertFalse([fm fileExistsAtPath: fullDir]);
    XCTAssertEqual([fullDeleter deletedCount], 9ULL); // 8 files + directory
    XCTAssertGreaterThanOrEqual(progressCalls, 9u);

    DirectoryDeleter *partialDeleter = [[[DirectoryDeleter alloc] initWithURL: [NSURL fileURLWithPath: partialDir]] autorelease];
    __block BOOL cancelRequested = NO;
    BOOL partialSuccess = [partialDeleter deleteItemWithError: &error progressHandler: ^(NSString *path, unsigned long long count) {
        if ( !cancelRequested && count >= 2 )
        {
            cancelRequested = YES;
            [partialDeleter requestCancel];
        }
    }];
    XCTAssertFalse(partialSuccess);
    XCTAssertTrue([partialDeleter isCancelled]);
    XCTAssertFalse([partialDeleter fullyDeleted]);
    XCTAssertGreaterThan([partialDeleter deletedCount], 0ULL);
    XCTAssertLessThan([partialDeleter deletedCount], 9ULL);
    XCTAssertTrue([fm fileExistsAtPath: partialDir]);
    NSUInteger remaining = [[fm contentsOfDirectoryAtPath: partialDir error: NULL] count];
    XCTAssertGreaterThan(remaining, 0u);
    XCTAssertLessThan(remaining, 8u);

    // partial model sync: refresh the partially deleted item after scanning the fixture
    NSString *rootPath = _fixtureRoot;
    DirectoryDeleter *cleanup = [[[DirectoryDeleter alloc] initWithURL: [NSURL fileURLWithPath: partialDir]] autorelease];
    [cleanup deleteItemWithError: NULL];
    [fm createDirectoryAtPath: fullDir withIntermediateDirectories: YES attributes: nil error: NULL];
    for ( int i = 0; i < 8; i++ )
    {
        NSString *name = [NSString stringWithFormat: @"f%d.txt", i];
        [[@"content" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: [fullDir stringByAppendingPathComponent: name] atomically: NO];
    }
    DirectoryScanner *scanner = [[[DirectoryScanner alloc] initWithRootURL: [NSURL fileURLWithPath: rootPath]
                                                           usePhysicalSize: NO
                                                        showPackageContents: NO] autorelease];
    ScanResult *preScan = [scanner scanWithProgressHandler: nil];
    FileSystemDoc *doc = [self documentWithRoot: preScan.rootItem];
    [doc refreshFileKindStatistics];
    FSItem *partialItem = [self findRelativePath: @"delete-full" inItem: preScan.rootItem];
    XCTAssertNotNil(partialItem);
    // delete only files inside delete-full partially
    DirectoryDeleter *partial2 = [[[DirectoryDeleter alloc] initWithURL: [NSURL fileURLWithPath: fullDir]] autorelease];
    __block BOOL cancel2 = NO;
    BOOL ok2 = [partial2 deleteItemWithError: NULL progressHandler: ^(NSString *path, unsigned long long count) {
        if ( !cancel2 && count >= 3 ) { cancel2 = YES; [partial2 requestCancel]; }
    }];
    XCTAssertFalse(ok2);
    [doc refreshItem: partialItem];
    NSUInteger diskCount = [[fm contentsOfDirectoryAtPath: fullDir error: NULL] count];
    FSItem *refreshedPartial = [self findRelativePath: @"delete-full" inItem: [doc rootItem]];
    XCTAssertNotNil(refreshedPartial);
    XCTAssertEqual([refreshedPartial childCount], (unsigned)diskCount);
}

- (void) testRecentLocationsPersistenceCapAndPrune
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey: DIXRecentLocationsDefaultsKey];
    XCTAssertEqual([[RecentLocations recentLocations] count], 0u);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *dirs = [NSMutableArray array];
    for ( int i = 0; i < 12; i++ )
    {
        NSString *dir = [_fixtureRoot stringByAppendingPathComponent: [NSString stringWithFormat: @"recent%d", i]];
        [fm createDirectoryAtPath: dir withIntermediateDirectories: YES attributes: nil error: NULL];
        [dirs addObject: dir];
    }
    for ( int i = 0; i < 12; i++ )
        [RecentLocations addLocation: [dirs objectAtIndex: i]];
    NSArray *recent = [RecentLocations recentLocations];
    XCTAssertEqual([recent count], 10u);
    XCTAssertEqualObjects([recent firstObject], [dirs objectAtIndex: 11]);
    [RecentLocations addLocation: [dirs objectAtIndex: 5]];
    recent = [RecentLocations recentLocations];
    XCTAssertEqualObjects([recent firstObject], [dirs objectAtIndex: 5]);
    XCTAssertEqual([recent count], 10u);
    NSString *removed = [recent objectAtIndex: 2];
    [fm removeItemAtPath: removed error: NULL];
    recent = [RecentLocations recentLocations];
    XCTAssertTrue([recent containsObject: removed]); // offline paths are preserved
    [RecentLocations clearRecentLocations];
    XCTAssertEqual([[RecentLocations recentLocations] count], 0u);
    [defaults removeObjectForKey: DIXRecentLocationsDefaultsKey];
}

- (void) testAppsForItemAsyncCache
{
    [AppsForItem resetCacheForTesting];
    NSString *path = [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"];
    NSURL *url = [NSURL fileURLWithPath: path];
    NSDate *start = [NSDate date];
    AppsForItem *apps = [AppsForItem appsForItemURL: url];
    XCTAssertNotNil(apps);
    NSURL *initialDefault = [apps defaultAppURL];
    XCTAssertLessThan([[NSDate date] timeIntervalSinceDate: start], 0.5);
    AppsForItem *appsAgain = [AppsForItem appsForItemURL: [NSURL fileURLWithPath: [_fixtureRoot stringByAppendingPathComponent: @"top.txt"]]];
    XCTAssertEqual(apps, appsAgain);

    if ( initialDefault == nil )
    {
        XCTestExpectation *expectation = [self expectationWithDescription: @"apps cache update"];
        id token = [[NSNotificationCenter defaultCenter] addObserverForName: AppsForItemCacheDidUpdateNotification
                                                                     object: nil
                                                                      queue: nil
                                                                 usingBlock: ^(NSNotification *note) { [expectation fulfill]; }];
        [self waitForExpectationsWithTimeout: 5.0 handler: nil];
        [[NSNotificationCenter defaultCenter] removeObserver: token];
    }
    NSURL *resolvedDefault = [apps defaultAppURL];
    XCTAssertNotNil(resolvedDefault);
    XCTAssertNotNil([apps additionalAppURLs]);
    XCTAssertNotNil([AppsForItem appsForItemURL: url]);
    [AppsForItem resetCacheForTesting];
}

- (void) testDefaultPreferencesRegistration
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for ( NSString *key in @[ ShowPhysicalFileSize, ShowPackageContents, ShareKindColors ] )
        [defaults removeObjectForKey: key];
    DIXRegisterDefaultPreferences();
    XCTAssertTrue([defaults boolForKey: ShowPhysicalFileSize]);
    XCTAssertTrue([defaults boolForKey: AnimatedZooming]);
    XCTAssertFalse([defaults boolForKey: ShowPackageContents]);
    XCTAssertTrue([defaults boolForKey: ShareKindColors]);
}

- (void) testRootRefreshRetainsRootAndInvalidatesLazyKindItems
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    [doc refreshFileKindStatistics];
    FSItem *oldTop = [self findRelativePath: @"top.txt" inItem: root];
    XCTAssertNotNil(oldTop);
    NSString *kind = [oldTop kindName];
    XCTAssertEqual([[doc itemsForKind: kind] count] > 0, YES);

    NSString *addedPath = [_fixtureRoot stringByAppendingPathComponent: @"added.txt"];
    [[@"new" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: addedPath atomically: NO];

    NSAutoreleasePool *innerPool = [[NSAutoreleasePool alloc] init];
    [doc refreshItem: nil];
    [innerPool drain];

    FSItem *newRoot = [doc rootItem];
    XCTAssertNotNil(newRoot);
    FSItem *newTop = [self findRelativePath: @"top.txt" inItem: newRoot];
    XCTAssertNotNil(newTop);
    XCTAssertNotEqual(newTop, oldTop);
    XCTAssertNotNil([self findRelativePath: @"added.txt" inItem: newRoot]);
    NSSet *refreshedItems = [doc itemsForKind: kind];
    XCTAssertTrue([refreshedItems containsObject: newTop]);
}

- (void) testDirectoryDeleterRejectsRootAndReturnsUsableFailureError
{
    NSError *error = nil;
    DirectoryDeleter *rootDeleter = [[[DirectoryDeleter alloc] initWithURL: [NSURL fileURLWithPath: @"/"]] autorelease];
    XCTAssertFalse([rootDeleter deleteItemWithError: &error]);
    XCTAssertNotNil(error);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *lockedDir = [_fixtureRoot stringByAppendingPathComponent: @"locked"];
    [fm createDirectoryAtPath: lockedDir withIntermediateDirectories: YES attributes: nil error: NULL];
    NSString *inside = [lockedDir stringByAppendingPathComponent: @"file.txt"];
    [[@"x" dataUsingEncoding: NSUTF8StringEncoding] writeToFile: inside atomically: NO];
    chmod([lockedDir fileSystemRepresentation], 0555);

    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSError *deleteError = nil;
    DirectoryDeleter *deleter = [[[DirectoryDeleter alloc] initWithURL: [NSURL fileURLWithPath: lockedDir]] autorelease];
    BOOL success = [deleter deleteItemWithError: &deleteError];
    XCTAssertFalse(success);
    XCTAssertNotNil(deleteError);
    NSError *heldError = [deleteError retain];
    [pool drain];
    XCTAssertNotNil([heldError localizedDescription]);
    [heldError release];
    chmod([lockedDir fileSystemRepresentation], 0755);
}

- (void) testScanSettingsEmptyExclusionsAndRelativeQuestionMark
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
    XCTAssertEqual([[ScanSettings excludedPatterns] count], [ScanSettings defaultExcludedPatterns].count);
    [ScanSettings setExcludedPatterns: @[]];
    XCTAssertEqual([[ScanSettings excludedPatterns] count], 0u);
    XCTAssertFalse([ScanSettings path: @"/foo/bar" matchesPattern: @"?"]);
    XCTAssertTrue([ScanSettings path: @"/foo/a" matchesPattern: @"?"]);
    [defaults removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
}

- (void) testSetFileURLUpdatesNameAndDescendantPaths
{
    FSItem *root = [self scanFixture];
    FSItem *sub = [self findRelativePath: @"sub" inItem: root];
    FSItem *a = [self findRelativePath: @"sub/a.txt" inItem: root];
    XCTAssertNotNil(sub);
    XCTAssertNotNil(a);
    XCTAssertNotNil([a fileURL]);

    NSURL *newChildURL = [NSURL fileURLWithPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/renamed.txt"]];
    [a setFileURL: newChildURL];
    XCTAssertEqualObjects([a name], @"renamed.txt");
    XCTAssertEqualObjects([a path], [newChildURL path]);

    NSURL *newFolderURL = [NSURL fileURLWithPath: [_fixtureRoot stringByAppendingPathComponent: @"sub-renamed"]];
    [sub setFileURL: newFolderURL];
    XCTAssertEqualObjects([sub name], @"sub-renamed");
    XCTAssertEqualObjects([a path], [newFolderURL.path stringByAppendingPathComponent: @"renamed.txt"]);
}

- (void) testPreferenceChangePropagatesToOpenDocument
{
    FSItem *root = [self scanFixture];
    FileSystemDoc *doc = [self documentWithRoot: root];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL oldFree = [defaults boolForKey: ShowFreeSpace];
    BOOL oldOther = [defaults boolForKey: ShowOtherSpace];
    BOOL oldPhysical = [defaults boolForKey: ShowPhysicalFileSize];
    NSUserDefaultsController *controller = [NSUserDefaultsController sharedUserDefaultsController];
    [controller setValue: [NSNumber numberWithBool: !oldFree] forKeyPath: @"values.ShowFreeSpace"];
    XCTAssertEqual([doc showFreeSpace], !oldFree);
    [controller setValue: [NSNumber numberWithBool: !oldOther] forKeyPath: @"values.ShowOtherSpace"];
    XCTAssertEqual([doc showOtherSpace], !oldOther);
    [controller setValue: [NSNumber numberWithBool: !oldPhysical] forKeyPath: @"values.ShowPhysicalFileSize"];
    XCTAssertEqual([doc showPhysicalFileSize], !oldPhysical);
    [controller setValue: [NSNumber numberWithBool: oldFree] forKeyPath: @"values.ShowFreeSpace"];
    [controller setValue: [NSNumber numberWithBool: oldOther] forKeyPath: @"values.ShowOtherSpace"];
    [controller setValue: [NSNumber numberWithBool: oldPhysical] forKeyPath: @"values.ShowPhysicalFileSize"];
}

@end
