//
//  DIXModelTests.m
//  Disk Inventory X
//
//  Document/model tests for the SQLite-backed async document facade plus
//  retained fixture tests.
//

#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <limits.h>
#import "FileSystemDoc.h"
#import "DIXNodeSnapshot.h"
#import "DIXScanStore.h"
#import "DIXSQLiteScanner.h"
#import "DIXModelChange.h"
#import "DIXTreeMapSnapshot.h"
#import "FileKindStatistic.h"
#import "ScanSettings.h"
#import "DirectoryDeleter.h"
#import "RecentLocations.h"
#import "AppsForItem.h"
#import "NSURL-Extensions.h"
#import "Preferences.h"

extern BOOL g_testCancelLoadingPanel;

@interface DIXTestKVOObserver : NSObject
{
    void (^_block)(NSString *keyPath, id object, NSDictionary *change);
}
- (instancetype)initWithBlock:(void (^)(NSString *keyPath, id object, NSDictionary *change))block;
@end

@implementation DIXTestKVOObserver

- (instancetype)initWithBlock:(void (^)(NSString *keyPath, id object, NSDictionary *change))block
{
    self = [super init];
    if ( self != nil )
        _block = [block copy];
    return self;
}

- (void)dealloc
{
    [_block release];
    [super dealloc];
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context
{
    if ( _block != nil )
        _block(keyPath, object, change);
}

@end

static BOOL DIXTestWriteString(NSString *path, NSString *string)
{
    NSData *data = [string dataUsingEncoding: NSUTF8StringEncoding];
    int fd = open([path fileSystemRepresentation], O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if ( fd < 0 )
        return NO;
    const uint8_t *bytes = [data bytes];
    NSUInteger remaining = [data length];
    NSUInteger offset = 0;
    while ( remaining > 0 )
    {
        ssize_t written = write(fd, bytes + offset, remaining);
        if ( written <= 0 )
        {
            close(fd);
            return NO;
        }
        offset += (NSUInteger)written;
        remaining -= (NSUInteger)written;
    }
    close(fd);
    return YES;
}

@interface FileSystemDoc (DIXTask3TestPrivate)
- (void) dix_resolveRefreshTargetFromNodeID: (DIXNodeID) nodeID
                                   options: (DIXViewOptions) options
                              zoomedNodeID: (DIXNodeID) zoomedID
                                     token: (DIXQueryToken *) token
                                generation: (NSUInteger) generation
                                completion: (void (^)(DIXNodeSnapshot *targetSnapshot, BOOL allMissing, NSError *error)) completion;
- (NSString *) dix_missingRefreshTargetAlertMessage;
- (NSString *) dix_missingRefreshTargetAlertInformativeText;
- (void) dix_testSetInvalidateGenerationAfterRefreshCommit: (BOOL) invalidate;
+ (void) dix_testResetRefreshCommitHooks;
@end

@interface DIXModelTests : XCTestCase
{
    NSString *_fixtureRoot;
    NSString *_sandboxRoot;
    NSString *_sandboxSupportPath;
    NSString *_sandboxLegacyPath;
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

    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"sub/a.txt"], @"hello"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"sub/b.txt"], @"world!"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"top.txt"], @"top"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @".hidden/secret"], @"secret"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"My.app/Contents/info.plist"], @"plist"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"My.app/Contents/extra.json"], @"{\"x\":1}"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"café.txt"], @"unicode"));
    XCTAssertTrue(DIXTestWriteString([root stringByAppendingPathComponent: @"plainfile"], @"plain"));

    [fm createSymbolicLinkAtPath: [root stringByAppendingPathComponent: @"link.txt"]
             withDestinationPath: @"top.txt" error: NULL];

    return root;
}

- (BOOL) writeRelativePath: (NSString *) relative contents: (NSString *) contents
{
    NSString *fullPath = [_fixtureRoot stringByAppendingPathComponent: relative];
    NSString *parent = [fullPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath: parent withIntermediateDirectories: YES attributes: nil error: NULL];
    return DIXTestWriteString(fullPath, contents);
}

- (void) setUp
{
    [super setUp];
    _sandboxRoot = [[NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat: @"dix-model-sandbox-%@", [[NSUUID UUID] UUIDString]]] retain];
    _sandboxSupportPath = [[_sandboxRoot stringByAppendingPathComponent: @"support"] retain];
    _sandboxLegacyPath = [[_sandboxRoot stringByAppendingPathComponent: @"legacy"] retain];
    NSFileManager *sandboxFM = [NSFileManager defaultManager];
    [sandboxFM createDirectoryAtPath: _sandboxSupportPath withIntermediateDirectories: YES attributes: nil error: NULL];
    [sandboxFM createDirectoryAtPath: _sandboxLegacyPath withIntermediateDirectories: YES attributes: nil error: NULL];
    setenv( "DIX_SCAN_DATA_DIR", [_sandboxSupportPath fileSystemRepresentation], 1 );
    setenv( "DIX_LEGACY_TEMP_SCAN_ROOT", [_sandboxLegacyPath fileSystemRepresentation], 1 );
    _fixtureRoot = [[self makeFixture] retain];
    DIXClearCancelledOpenFlag();
    g_testCancelLoadingPanel = NO;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
}

- (void) tearDown
{
    NSFileManager *fm = [NSFileManager defaultManager];
    chmod([[_fixtureRoot stringByAppendingPathComponent: @"locked"] fileSystemRepresentation], 0755);
    chmod([[_fixtureRoot stringByAppendingPathComponent: @"locked/deep"] fileSystemRepresentation], 0755);
    chmod([[_fixtureRoot stringByAppendingPathComponent: @"partial"] fileSystemRepresentation], 0755);
    g_testCancelLoadingPanel = NO;
    DIXClearCancelledOpenFlag();
    [FileSystemDoc dix_testResetRefreshCommitHooks];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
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

#pragma mark ----------------- document test helpers -------------------

- (void) configureLogicalHiddenOptionsForDoc: (FileSystemDoc *) doc
{
    [doc setShowPhysicalFileSize: NO];
    [doc setShowPackageContents: NO];
    [doc setShowFreeSpace: NO];
    [doc setShowOtherSpace: NO];
    [doc setIgnoreCreatorCode: NO];
}

- (FileSystemDoc *) newScannedDocument
{
    FileSystemDoc *doc = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: doc];
    XCTAssertTrue([doc readFromFile: _fixtureRoot ofType: nil], @"initial scan failed");
    return doc;
}

- (id) waitForAsync: (void (^)(void (^callback)(id result, NSError *error))) start
              error: (NSError **) outError
             onMain: (BOOL *) outOnMain
{
    __block id blockResult = nil;
    __block NSError *blockError = nil;
    __block BOOL onMain = NO;
    XCTestExpectation *expectation = [self expectationWithDescription: @"async operation"];
    start(^(id result, NSError *error) {
        onMain = [NSThread isMainThread];
        blockResult = [result retain];
        blockError = [error retain];
        [expectation fulfill];
    });
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    if ( outError != NULL )
        *outError = [blockError autorelease];
    else
        [blockError release];
    if ( outOnMain != NULL )
        *outOnMain = onMain;
    return [blockResult autorelease];
}

- (void) waitForKVOChangeOnObject: (id) object
                          keyPath: (NSString *) keyPath
                           action: (void (^)(void)) action
{
    XCTestExpectation *expectation = [self expectationWithDescription: [@"KVO " stringByAppendingString: keyPath]];
    __block BOOL fulfilled = NO;
    DIXTestKVOObserver *observer = [[DIXTestKVOObserver alloc] initWithBlock: ^(NSString *kp, id obj, NSDictionary *change) {
        if ( !fulfilled )
        {
            fulfilled = YES;
            [expectation fulfill];
        }
    }];
    [object addObserver: observer forKeyPath: keyPath options: 0 context: NULL];
    if ( action != nil )
        action();
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    [object removeObserver: observer forKeyPath: keyPath];
    [observer release];
}

- (NSDictionary *) waitForNotificationNamed: (NSString *) name
                                     object: (id) object
                                     action: (void (^)(void)) action
{
    __block NSDictionary *userInfo = nil;
    XCTestExpectation *expectation = [self expectationWithDescription: name];
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName: name
                                                                     object: object
                                                                      queue: nil
                                                                  usingBlock: ^(NSNotification *note) {
        if ( userInfo == nil )
            userInfo = [[note userInfo] copy];
        [expectation fulfill];
    }];
    if ( action != nil )
        action();
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    [[NSNotificationCenter defaultCenter] removeObserver: observer];
    return [userInfo autorelease];
}

- (BOOL) waitUntilCondition: (BOOL (^)(void)) condition timeout: (NSTimeInterval) timeout
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: timeout];
    while ( !condition() && [deadline timeIntervalSinceNow] > 0 )
        [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
                                 beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.02]];
    return condition();
}

- (DIXNodeSnapshot *) fetchNodeAtRelativePath: (NSString *) relativePath doc: (FileSystemDoc *) doc
{
    NSString *fullPath = [relativePath length] > 0
        ? [_fixtureRoot stringByAppendingPathComponent: relativePath]
        : _fixtureRoot;
    DIXQueryToken *token = [doc newQueryToken];
    NSError *error = nil;
    BOOL onMain = NO;
    DIXNodeSnapshot *snapshot = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [[doc scanStore] fetchPathNodeIDForPath: fullPath
                                nearestAncestor: NO
                                          token: token
                                     completion: ^(DIXNodeSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    [token release];
    XCTAssertNil(error);
    XCTAssertTrue(onMain);
    return snapshot;
}

- (NSArray<DIXNodeSnapshot *> *) fetchAllChildrenOfNodeID: (DIXNodeID) parentID
                                                       doc: (FileSystemDoc *) doc
                                                     limit: (NSUInteger) limit
{
    NSMutableArray *rows = [NSMutableArray array];
    DIXQueryToken *token = [doc newQueryToken];
    NSUInteger offset = 0;
    NSUInteger guard = 0;
    while ( guard++ < 10000 )
    {
        NSError *error = nil;
        BOOL onMain = NO;
        DIXNodePage *page = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
            [doc fetchChildrenOfNodeID: parentID offset: offset limit: limit token: token
                            completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
        } error: &error onMain: &onMain];
        XCTAssertNil(error);
        XCTAssertTrue(onMain);
        XCTAssertNotNil(page);
        if ( page == nil )
            break;
        XCTAssertEqual(page.offset, offset);
        [rows addObjectsFromArray: page.rows];
        if ( !page.hasMore )
            break;
        XCTAssertEqual([page.rows count], limit);
        offset += [page.rows count];
    }
    XCTAssertLessThan(guard, 10000u, @"paging did not terminate");
    [token release];
    return rows;
}

- (NSArray<DIXNodeSnapshot *> *) fetchAllSelectionRowsWithSearchText: (NSString *) searchText
                                                             scopes: (DIXSearchScope) scopes
                                                            options: (NSDictionary *) ignored
                                                                doc: (FileSystemDoc *) doc
{
    NSMutableArray *rows = [NSMutableArray array];
    DIXQueryToken *token = [doc newQueryToken];
    NSUInteger offset = 0;
    NSUInteger guard = 0;
    while ( guard++ < 10000 )
    {
        NSError *error = nil;
        BOOL onMain = NO;
        DIXNodePage *page = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
            [doc fetchSelectionPageForKindName: nil searchText: searchText scopes: scopes
                               sortDescriptors: nil offset: offset limit: 2 token: token
                                    completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
        } error: &error onMain: &onMain];
        XCTAssertNil(error);
        XCTAssertTrue(onMain);
        XCTAssertNotNil(page);
        if ( page == nil )
            break;
        [rows addObjectsFromArray: page.rows];
        if ( !page.hasMore )
            break;
        offset += [page.rows count];
    }
    XCTAssertLessThan(guard, 10000u, @"selection paging did not terminate");
    [token release];
    return rows;
}

- (NSArray *) tempScanDirectoryNames
{
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath: DIXScanStoreRootPath() error: NULL];
    return names != nil ? [names sortedArrayUsingSelector: @selector(compare:)] : @[];
}

#pragma mark ----------------- document tests -------------------

- (void) testDocumentInitialScanAdoptsSQLiteStoreAndSummaries
{
    XCTAssertTrue([self writeRelativePath: @"skipme/nested/skip.txt" contents: @"skip"]);
    XCTAssertTrue([self writeRelativePath: @"locked/deep/file.txt" contents: @"hidden"]);
    NSString *lockedPath = [_fixtureRoot stringByAppendingPathComponent: @"locked"];
    XCTAssertEqual(chmod([lockedPath fileSystemRepresentation], 0000), 0);
    [ScanSettings setExcludedPatterns: @[ @"skipme" ]];

    DIXClearCancelledOpenFlag();
    FileSystemDoc *doc = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: doc];
    XCTAssertTrue([doc readFromFile: _fixtureRoot ofType: nil]);

    DIXScanStore *store = [doc scanStore];
    XCTAssertNotNil(store);
    XCTAssertNotNil(store.databaseURL);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: [store.databaseURL path]]);

    DIXNodeSnapshot *root = [doc rootItem];
    XCTAssertNotNil(root);
    XCTAssertEqual(root.nodeID, DIXRootNodeID);
    XCTAssertEqual(root.parentID, DIXInvalidNodeID);
    XCTAssertEqualObjects(root.path, _fixtureRoot);
    XCTAssertEqualObjects(root.rootPath, _fixtureRoot);
    XCTAssertTrue(root.isFolder);
    XCTAssertFalse(root.isPackage);
    XCTAssertGreaterThan([[root kindName] length], 0u);
    XCTAssertEqual(root.sizeValue, root.logicalSize);
    XCTAssertGreaterThan(root.logicalSize, 0ULL);
    XCTAssertEqual(root.childCount, 8u); // sub, .hidden, My.app, top.txt, cafe.txt, plainfile, link.txt, locked
    XCTAssertEqualObjects([[doc zoomedItem] path], root.path);
    XCTAssertTrue([[doc zoomedItem] isEqual: root]);
    XCTAssertNil([doc selectedItem]);
    XCTAssertEqual([[doc zoomStack] count], 0u);
    XCTAssertEqualObjects([doc fileName], _fixtureRoot);
    XCTAssertTrue([[doc displayName] rangeOfString: [root displayName]].location != NSNotFound);

    XCTAssertGreaterThanOrEqual([doc scanErrorCount], 1u);
    XCTAssertEqual([doc scanSkippedCount], 1u);
    XCTAssertGreaterThanOrEqual([[doc scanErrors] count], 1u);
    DIXScanErrorEntry *lockedError = nil;
    for ( DIXScanErrorEntry *entry in [doc scanErrors] )
    {
        if ( [[entry path] isEqualToString: lockedPath] )
            lockedError = entry;
    }
    XCTAssertNotNil(lockedError);
    XCTAssertGreaterThan([[lockedError reason] length], 0u);
    XCTAssertEqual([[doc scanSkippedPaths] count], 1u);
    XCTAssertEqualObjects([[[doc scanSkippedPaths] firstObject] lastPathComponent], @"skipme");

    if ( [[doc kindStatistics] count] == 0 )
        [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: nil];
    XCTAssertGreaterThan([[doc kindStatistics] count], 0u);
    NSArray *rootChildren = [self fetchAllChildrenOfNodeID: root.nodeID doc: doc limit: 2];
    XCTAssertEqual([rootChildren count], root.childCount);
    XCTAssertFalse(DIXConsumeCancelledOpenFlag());

    [doc release];
    chmod([lockedPath fileSystemRepresentation], 0755);
}

- (void) testDocumentInitialScanCancellationLeavesEmptyAndKeepsDB
{
    NSArray *tempBefore = [self tempScanDirectoryNames];
    DIXClearCancelledOpenFlag();
    FileSystemDoc *doc = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: doc];
    g_testCancelLoadingPanel = YES;
    BOOL ok = [doc readFromFile: _fixtureRoot ofType: nil];
    g_testCancelLoadingPanel = NO;

    XCTAssertFalse(ok);
    XCTAssertTrue(DIXConsumeCancelledOpenFlag());
    XCTAssertFalse(DIXConsumeCancelledOpenFlag());
    XCTAssertNil([doc rootItem]);
    XCTAssertNil([doc zoomedItem]);
    XCTAssertNil([doc selectedItem]);
    XCTAssertNil([doc scanStore]);
    XCTAssertEqual([[doc kindStatistics] count], 0u);
    XCTAssertEqual([doc scanErrorCount], 0u);
    XCTAssertEqual([doc scanSkippedCount], 0u);
    Ivar progressIvar = class_getInstanceVariable([FileSystemDoc class], "_progressController");
    Ivar scannerIvar = class_getInstanceVariable([FileSystemDoc class], "_activeScanner");
    XCTAssertTrue(progressIvar != NULL);
    XCTAssertTrue(scannerIvar != NULL);
    XCTAssertTrue(object_getIvar(doc, progressIvar) == nil);
    XCTAssertTrue(object_getIvar(doc, scannerIvar) == nil);
    NSArray *tempAfter = [self tempScanDirectoryNames];
    XCTAssertEqual([tempAfter count], [tempBefore count] + 1u);
    NSMutableSet *beforeSet = [NSMutableSet setWithArray: tempBefore];
    NSString *newDir = nil;
    for ( NSString *name in tempAfter )
        if ( ![beforeSet containsObject: name] )
            newDir = name;
    XCTAssertNotNil(newDir);
    NSString *newDirPath = [DIXScanStoreRootPath() stringByAppendingPathComponent: newDir];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: newDirPath]);

    [doc release];
}

- (void) testDocumentFetchChildrenPagingAndViewOptionReload
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *root = [doc rootItem];

    DIXQueryToken *token = [doc newQueryToken];
    NSError *error = nil;
    BOOL onMain = NO;
    DIXNodePage *page1 = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchChildrenOfNodeID: root.nodeID offset: 0 limit: 1 token: token
                        completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNil(error);
    XCTAssertTrue(onMain);
    XCTAssertNotNil(page1);
    XCTAssertEqual(page1.offset, 0u);
    XCTAssertEqual([page1.rows count], 1u);
    XCTAssertTrue(page1.hasMore);

    DIXNodePage *page2 = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchChildrenOfNodeID: root.nodeID offset: 1 limit: 1 token: token
                        completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNil(error);
    XCTAssertEqual(page2.offset, 1u);
    XCTAssertEqual([page2.rows count], 1u);
    XCTAssertNotEqual([[page1.rows objectAtIndex: 0] nodeID], [[page2.rows objectAtIndex: 0] nodeID]);
    [token release];

    NSArray *allRootChildren = [self fetchAllChildrenOfNodeID: root.nodeID doc: doc limit: 2];
    XCTAssertEqual([allRootChildren count], root.childCount);
    NSMutableSet *seenIDs = [NSMutableSet set];
    for ( DIXNodeSnapshot *child in allRootChildren )
    {
        NSNumber *key = [NSNumber numberWithLongLong: child.nodeID];
        XCTAssertFalse([seenIDs containsObject: key]);
        [seenIDs addObject: key];
    }

    DIXNodeSnapshot *app = nil;
    DIXNodeSnapshot *sub = nil;
    for ( DIXNodeSnapshot *child in allRootChildren )
    {
        if ( [child.name isEqualToString: @"My.app"] )
            app = child;
        if ( [child.name isEqualToString: @"sub"] )
            sub = child;
    }
    XCTAssertNotNil(app);
    XCTAssertNotNil(sub);
    XCTAssertTrue(app.isPackage);
    XCTAssertEqual(app.childCount, 0u, @"hidden package must have no effective children");
    NSArray *hiddenPackageChildren = [self fetchAllChildrenOfNodeID: app.nodeID doc: doc limit: 10];
    XCTAssertEqual([hiddenPackageChildren count], 0u);

    NSArray *subChildrenLogical = [self fetchAllChildrenOfNodeID: sub.nodeID doc: doc limit: 10];
    XCTAssertEqual([subChildrenLogical count], 2u);
    DIXNodeSnapshot *aLogical = nil;
    for ( DIXNodeSnapshot *child in subChildrenLogical )
    {
        XCTAssertEqual(child.sizeValue, child.logicalSize);
        if ( [child.name isEqualToString: @"a.txt"] )
            aLogical = child;
    }
    XCTAssertNotNil(aLogical);
    XCTAssertEqual(aLogical.logicalSize, 5ULL);
    XCTAssertGreaterThan(aLogical.physicalSize, aLogical.logicalSize);

    NSDictionary *optionInfo = [self waitForNotificationNamed: ViewOptionChangedNotification
                                                        object: doc
                                                        action: ^{ [doc setShowPhysicalFileSize: YES]; }];
    XCTAssertEqualObjects([optionInfo objectForKey: ChangedViewOption], ShowPhysicalFileSize);

    NSArray *subChildrenPhysical = [self fetchAllChildrenOfNodeID: sub.nodeID doc: doc limit: 10];
    XCTAssertEqual([subChildrenPhysical count], 2u);
    DIXNodeSnapshot *aPhysical = nil;
    for ( DIXNodeSnapshot *child in subChildrenPhysical )
    {
        XCTAssertEqual(child.sizeValue, child.physicalSize);
        if ( [child.name isEqualToString: @"a.txt"] )
            aPhysical = child;
    }
    XCTAssertNotNil(aPhysical);
    XCTAssertEqual(aPhysical.sizeValue, aLogical.physicalSize);
    XCTAssertGreaterThan(aPhysical.sizeValue, aLogical.sizeValue);

    optionInfo = [self waitForNotificationNamed: ViewOptionChangedNotification
                                        object: doc
                                        action: ^{ [doc setShowPackageContents: YES]; }];
    XCTAssertEqualObjects([optionInfo objectForKey: ChangedViewOption], ShowPackageContents);

    NSArray *shownPackageChildren = [self fetchAllChildrenOfNodeID: app.nodeID doc: doc limit: 10];
    XCTAssertEqual([shownPackageChildren count], 1u);
    XCTAssertEqualObjects([[shownPackageChildren objectAtIndex: 0] name], @"Contents");
    XCTAssertTrue([[shownPackageChildren objectAtIndex: 0] insidePackage]);

    DIXQueryToken *fetchToken = [doc newQueryToken];
    DIXNodeSnapshot *appSnapshot = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchNodeWithID: app.nodeID token: fetchToken
                  completion: ^(DIXNodeSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    [fetchToken release];
    XCTAssertNil(error);
    XCTAssertNotNil(appSnapshot);
    XCTAssertEqual(appSnapshot.nodeID, app.nodeID);
    XCTAssertEqual(appSnapshot.childCount, 1u);

    // Generation/token invalidation delivers a cancelled completion after an option switch.
    DIXQueryToken *staleToken = [doc newQueryToken];
    NSError *staleError = nil;
    DIXNodePage *stalePage = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchChildrenOfNodeID: root.nodeID offset: 0 limit: 10 token: staleToken
                        completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
        [doc setShowPhysicalFileSize: NO];
    } error: &staleError onMain: &onMain];
    XCTAssertNotNil(stalePage);
    XCTAssertEqual([[stalePage rows] count], 0u);
    XCTAssertFalse([stalePage hasMore]);
    XCTAssertNotNil(staleError);
    XCTAssertEqualObjects([staleError domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([staleError code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    XCTAssertTrue([staleToken isCancelled]);
    [staleToken release];

    // Explicit caller token cancellation also delivers a cancelled completion.
    DIXQueryToken *cancelledToken = [doc newQueryToken];
    [cancelledToken cancel];
    NSError *cancelledError = nil;
    DIXNodePage *cancelledPage = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchChildrenOfNodeID: root.nodeID offset: 0 limit: 10 token: cancelledToken
                        completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
    } error: &cancelledError onMain: &onMain];
    XCTAssertNotNil(cancelledPage);
    XCTAssertEqual([[cancelledPage rows] count], 0u);
    XCTAssertFalse([cancelledPage hasMore]);
    XCTAssertNotNil(cancelledError);
    XCTAssertEqualObjects([cancelledError domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([cancelledError code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    [cancelledToken release];

    [doc release];
}

- (void) testDocumentQueryWrappersDeliverCancelledCompletionsOnGenerationBumpOrCancellation
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *root = [doc rootItem];
    DIXNodeSnapshot *sub = [self fetchNodeAtRelativePath: @"sub" doc: doc];
    XCTAssertNotNil(root);
    XCTAssertNotNil(sub);

    NSError *error = nil;
    BOOL onMain = NO;

    // Selection page invalidated by a generation bump (as happens on a failed/cancelled refresh
    // or failed/empty trash operation that posts no items-changed notification).
    DIXQueryToken *selectionToken = [doc newQueryToken];
    DIXNodePage *selectionPage = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchSelectionPageForKindName: nil searchText: nil scopes: DIXSearchScopeAll
                           sortDescriptors: nil offset: 0 limit: 10 token: selectionToken
                                completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
        [doc setShowPhysicalFileSize: YES];
    } error: &error onMain: &onMain];
    XCTAssertNotNil(selectionPage);
    XCTAssertEqual([[selectionPage rows] count], 0u);
    XCTAssertFalse([selectionPage hasMore]);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects([error domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([error code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    XCTAssertTrue([selectionToken isCancelled]);
    XCTAssertTrue([[doc zoomedItem] isEqual: root]);
    XCTAssertNil([doc selectedItem]);
    [selectionToken release];

    // Explicit token cancellation for node, children, selection and tree-map wrappers.
    DIXQueryToken *cancelToken = [doc newQueryToken];
    [cancelToken cancel];
    DIXNodeSnapshot *node = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchNodeWithID: root.nodeID token: cancelToken
                  completion: ^(DIXNodeSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNil(node);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects([error domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([error code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    [cancelToken release];

    cancelToken = [doc newQueryToken];
    [cancelToken cancel];
    DIXNodePage *childrenPage = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchChildrenOfNodeID: root.nodeID offset: 0 limit: 10 token: cancelToken
                        completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNotNil(childrenPage);
    XCTAssertEqual([[childrenPage rows] count], 0u);
    XCTAssertFalse([childrenPage hasMore]);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects([error domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([error code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    [cancelToken release];

    cancelToken = [doc newQueryToken];
    [cancelToken cancel];
    DIXNodePage *selectionCancelledPage = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchSelectionPageForKindName: nil searchText: nil scopes: DIXSearchScopeAll
                           sortDescriptors: nil offset: 0 limit: 10 token: cancelToken
                                completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNotNil(selectionCancelledPage);
    XCTAssertEqual([[selectionCancelledPage rows] count], 0u);
    XCTAssertFalse([selectionCancelledPage hasMore]);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects([error domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([error code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    [cancelToken release];

    cancelToken = [doc newQueryToken];
    [cancelToken cancel];
    DIXTreeMapSnapshot *treeMapSnapshot = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchTreeMapSnapshotForBoundsSize: NSMakeSize(100, 100) token: cancelToken
                                    completion: ^(DIXTreeMapSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNil(treeMapSnapshot);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects([error domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([error code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(onMain);
    [cancelToken release];

    [doc release];
}

- (void) testDocumentTreeMapSnapshotAppliesZoomedRootAndOptions
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *sub = [self fetchNodeAtRelativePath: @"sub" doc: doc];
    XCTAssertNotNil(sub);
    [doc setShowFreeSpace: YES];
    [doc setShowOtherSpace: YES];
    [doc zoomIntoItem: sub];
    DIXQueryToken *token = [doc newQueryToken];
    NSError *error = nil;
    BOOL onMain = NO;
    DIXTreeMapSnapshot *snapshot = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchTreeMapSnapshotForBoundsSize: NSMakeSize(100, 100) token: token
                                    completion: ^(DIXTreeMapSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    [token release];
    XCTAssertNil(error);
    XCTAssertTrue(onMain);
    XCTAssertNotNil(snapshot);
    XCTAssertEqual(snapshot.rootID, sub.nodeID);
    XCTAssertNotNil(snapshot.rootNode);
    XCTAssertEqual(snapshot.rootNode.snapshot.nodeID, sub.nodeID);
    XCTAssertEqualObjects(snapshot.rootNode.snapshot.path, sub.path);
    XCTAssertNotNil([snapshot nodeForNodeID: DIXFreeSpaceNodeID]);
    XCTAssertNotNil([snapshot nodeForNodeID: DIXOtherSpaceNodeID]);
    [doc release];
}

- (void) testDocumentMutationQueueDrainsOnCloseAndCompletesWhenClosed
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *top = [[self fetchNodeAtRelativePath: @"top.txt" doc: doc] retain];
    XCTAssertNotNil(top);

    XCTestExpectation *firstMutation = [self expectationWithDescription: @"first mutation completion"];
    XCTestExpectation *queuedMutation = [self expectationWithDescription: @"queued mutation completion"];
    XCTestExpectation *closeExpectation = [self expectationWithDescription: @"close completion"];
    __block NSUInteger firstCount = 0;
    __block NSUInteger secondCount = 0;
    __block BOOL secondChanged = YES;

    [doc itemsMovedToTrash: @[ top ] resultingURLs: @[ [NSNull null] ] completion: ^{
        firstCount++;
        [firstMutation fulfill];
    }];
    // Enqueued while the first async mutation is still waiting for its main
    // queue completion.
    [doc refreshItem: nil completion: ^(BOOL changed) {
        secondCount++;
        secondChanged = changed;
        [queuedMutation fulfill];
    }];
    [doc closeDocumentStoreWithCompletion: ^{ [closeExpectation fulfill]; }];
    [self waitForExpectationsWithTimeout: 15.0 handler: nil];

    XCTAssertEqual(firstCount, 1u);
    XCTAssertEqual(secondCount, 1u);
    XCTAssertFalse(secondChanged);

    // Calls arriving after close still receive completions instead of dropping them.
    __block BOOL refreshAfterCloseCalled = NO;
    __block BOOL refreshAfterCloseChanged = YES;
    [doc refreshItem: nil completion: ^(BOOL changed) {
        refreshAfterCloseCalled = YES;
        refreshAfterCloseChanged = changed;
    }];
    XCTAssertTrue(refreshAfterCloseCalled);
    XCTAssertFalse(refreshAfterCloseChanged);

    __block BOOL trashAfterCloseCalled = NO;
    [doc itemsMovedToTrash: @[ top ] resultingURLs: @[ [NSNull null] ] completion: ^{
        trashAfterCloseCalled = YES;
    }];
    XCTAssertTrue(trashAfterCloseCalled);

    [top release];
    [doc release];
}

- (void) testDocumentZoomedPackageRemapKeepsEffectiveChildCountAfterRefreshAndTrash
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *pkg = [[self fetchNodeAtRelativePath: @"My.app" doc: doc] retain];
    DIXNodeSnapshot *top = [[self fetchNodeAtRelativePath: @"top.txt" doc: doc] retain];
    XCTAssertNotNil(pkg);
    XCTAssertNotNil(top);
    XCTAssertEqual(pkg.childCount, 0u, @"hidden package outside zoomed context has no effective children");
    [doc zoomIntoItem: pkg];

    // Root refresh replaces the package ID; the final zoomed package snapshot
    // must still be resolved with its own ID as package-visibility context.
    XCTestExpectation *refreshDone = [self expectationWithDescription: @"zoomed package root refresh"];
    __block BOOL refreshChanged = NO;
    [doc refreshItem: [doc rootItem] completion: ^(BOOL changed) {
        refreshChanged = changed;
        [refreshDone fulfill];
    }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    XCTAssertTrue(refreshChanged);
    DIXNodeSnapshot *zoomedAfterRefresh = [doc zoomedItem];
    XCTAssertNotNil(zoomedAfterRefresh);
    XCTAssertEqualObjects(zoomedAfterRefresh.path, pkg.path);
    XCTAssertNotEqual(zoomedAfterRefresh.nodeID, pkg.nodeID);
    XCTAssertEqual(zoomedAfterRefresh.childCount, 1u);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] childCount], 1u);

    // Trash mutation remaps the zoom stack; a zoomed package snapshot must not
    // lose its effective child count.
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath: top.path error: NULL]);
    XCTestExpectation *trashDone = [self expectationWithDescription: @"zoomed package trash op"];
    [doc itemsMovedToTrash: @[ top ] resultingURLs: @[ [NSNull null] ] completion: ^{ [trashDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    DIXNodeSnapshot *zoomedAfterTrash = [doc zoomedItem];
    XCTAssertNotNil(zoomedAfterTrash);
    XCTAssertEqualObjects(zoomedAfterTrash.path, pkg.path);
    XCTAssertEqual(zoomedAfterTrash.childCount, 1u);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] childCount], 1u);

    [pkg release];
    [top release];
    [doc release];
}

- (void) testDocumentRefreshAdoptsCommittedMergeAfterPostCommitInvalidation
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *rootOld = [[doc rootItem] retain];
    DIXNodeSnapshot *subOld = [[self fetchNodeAtRelativePath: @"sub" doc: doc] retain];
    DIXNodeSnapshot *bOld = [[self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc] retain];
    XCTAssertNotNil(rootOld);
    XCTAssertNotNil(subOld);
    XCTAssertNotNil(bOld);
    [doc zoomIntoItem: subOld];
    [doc setSelectedItem: bOld];
    XCTestExpectation *statsReady = [self expectationWithDescription: @"stats before committed refresh test"];
    [doc fetchKindStatisticsWithCompletion: ^{ [statsReady fulfill]; }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];

    XCTAssertTrue([self writeRelativePath: @"sub/new.txt" contents: @"new file"]);
    NSData *bigData = [NSMutableData dataWithLength: 65536];
    XCTAssertTrue([bigData writeToFile: [_fixtureRoot stringByAppendingPathComponent: @"sub/b.txt"] atomically: NO]);
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"] error: NULL]);

    NSUInteger generationBefore = [doc generation];
    XCTAssertFalse([doc showFreeSpace]);
    // Test hook runs on main at the exact post-COMMIT document merge
    // completion boundary, bumping generation and cancelling the refresh token
    // after the store transaction has already committed.
    [doc dix_testSetInvalidateGenerationAfterRefreshCommit: YES];

    XCTestExpectation *refreshDone = [self expectationWithDescription: @"committed refresh with post-commit invalidation"];
    __block BOOL refreshChanged = NO;
    __block BOOL refreshOnMain = NO;
    [doc refreshItem: subOld completion: ^(BOOL changed) {
        refreshChanged = changed;
        refreshOnMain = [NSThread isMainThread];
        [refreshDone fulfill];
    }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];

    XCTAssertTrue(refreshOnMain);
    XCTAssertTrue(refreshChanged, @"committed store merge result must be adopted even after token/generation invalidation");
    XCTAssertGreaterThan([doc generation], generationBefore);
    XCTAssertTrue([doc showFreeSpace]);

    // Store rows and document root/zoom/selection must be mutually consistent
    // with the committed refresh (no old deleted IDs left in document state).
    DIXNodeSnapshot *newRoot = [doc rootItem];
    DIXNodeSnapshot *newSub = [doc zoomedItem];
    DIXNodeSnapshot *newB = [doc selectedItem];
    XCTAssertNotNil(newRoot);
    XCTAssertNotNil(newSub);
    XCTAssertNotNil(newB);
    XCTAssertEqual(newRoot.nodeID, DIXRootNodeID);
    XCTAssertEqualObjects(newRoot.path, _fixtureRoot);
    XCTAssertEqual(newRoot.logicalSize, rootOld.logicalSize - subOld.logicalSize + newSub.logicalSize);
    XCTAssertEqualObjects(newSub.path, subOld.path);
    XCTAssertNotEqual(newSub.nodeID, subOld.nodeID);
    XCTAssertEqual(newSub.childCount, 2u);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] nodeID], newSub.nodeID);
    XCTAssertEqualObjects(newB.path, bOld.path);
    XCTAssertNotEqual(newB.nodeID, bOld.nodeID);
    XCTAssertEqual(newB.logicalSize, 65536ULL);

    XCTAssertNil([self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc]);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"sub/new.txt" doc: doc]);

    DIXQueryToken *token = [doc newQueryToken];
    NSError *error = nil;
    BOOL onMain = NO;
    DIXNodeSnapshot *oldSubInStore = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchNodeWithID: subOld.nodeID token: token
                  completion: ^(DIXNodeSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    XCTAssertNil(error);
    XCTAssertTrue(onMain);
    XCTAssertNil(oldSubInStore, @"old refreshed subtree ID must be gone from store");
    DIXNodeSnapshot *storedSub = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchNodeWithID: newSub.nodeID token: token
                  completion: ^(DIXNodeSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    [token release];
    XCTAssertNil(error);
    XCTAssertNotNil(storedSub);
    XCTAssertEqualObjects(storedSub.path, newSub.path);
    XCTAssertEqual(storedSub.childCount, newSub.childCount);
    DIXNodeSnapshot *storedB = [self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc];
    XCTAssertNotNil(storedB);
    XCTAssertEqual(storedB.nodeID, newB.nodeID);

    unsigned long long kindCount = 0, kindSize = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        kindCount += [stat fileCount];
        kindSize += [stat size];
    }
    XCTAssertEqual(kindCount, 2ULL);
    XCTAssertEqual(kindSize, newSub.logicalSize);

    [rootOld release];
    [subOld release];
    [bOld release];
    [doc release];
}

- (void) testDocumentRefreshTargetResolutionWalksSnapshotParentsAndMissingAlert
{
    NSFileManager *fm = [NSFileManager defaultManager];
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *rootOld = [[doc rootItem] retain];
    DIXNodeSnapshot *subOld = [[self fetchNodeAtRelativePath: @"sub" doc: doc] retain];
    XCTAssertNotNil(subOld);

    // Deleting the requested subfolder resolves its surviving parent snapshot
    // (root) through the store tree rather than climbing arbitrary filesystem dirs.
    XCTAssertTrue([fm removeItemAtPath: subOld.path error: NULL]);
    DIXQueryToken *token = [doc newQueryToken];
    NSUInteger generation = [doc generation];
    XCTestExpectation *resolveParentExp = [self expectationWithDescription: @"resolve refresh parent"];
    __block DIXNodeSnapshot *resolvedTarget = nil;
    __block BOOL resolvedMissingAll = YES;
    __block NSError *resolveError = nil;
    [doc dix_resolveRefreshTargetFromNodeID: subOld.nodeID
                                    options: DIXViewOptionsMake(NO, NO)
                               zoomedNodeID: DIXRootNodeID
                                      token: token
                                 generation: generation
                                 completion: ^(DIXNodeSnapshot *targetSnapshot, BOOL allMissing, NSError *error) {
        resolvedTarget = [targetSnapshot retain];
        resolvedMissingAll = allMissing;
        resolveError = [error retain];
        [resolveParentExp fulfill];
    }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    XCTAssertNil(resolveError);
    XCTAssertFalse(resolvedMissingAll);
    XCTAssertNotNil(resolvedTarget);
    XCTAssertEqual(resolvedTarget.nodeID, DIXRootNodeID);
    XCTAssertEqualObjects(resolvedTarget.path, _fixtureRoot);
    [resolvedTarget release];
    [resolveError release];

    // Actual refresh of the vanished subfolder falls back to the root snapshot.
    XCTestExpectation *refreshDone = [self expectationWithDescription: @"missing subfolder refresh"];
    __block BOOL refreshChanged = NO;
    [doc refreshItem: subOld completion: ^(BOOL changed) {
        refreshChanged = changed;
        [refreshDone fulfill];
    }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    XCTAssertTrue(refreshChanged);
    XCTAssertNil([self fetchNodeAtRelativePath: @"sub" doc: doc]);
    XCTAssertEqual([doc rootItem].nodeID, DIXRootNodeID);
    XCTAssertLessThan([doc rootItem].logicalSize, rootOld.logicalSize);
    [token release];

    // Removing the scanned root means the whole parent chain vanished: expose
    // the legacy "does not exist any more" alert path/message via testable helper.
    NSString *rootLastComponent = [[[doc rootItem] path] lastPathComponent];
    NSString *alertMessage = [[doc dix_missingRefreshTargetAlertMessage] retain];
    XCTAssertTrue([alertMessage rangeOfString: @"does not exist any more."].location != NSNotFound);
    XCTAssertTrue([alertMessage rangeOfString: rootLastComponent].location != NSNotFound);
    XCTAssertGreaterThan([[doc dix_missingRefreshTargetAlertInformativeText] length], 0u);

    XCTAssertTrue([fm removeItemAtPath: _fixtureRoot error: NULL]);
    DIXQueryToken *rootToken = [doc newQueryToken];
    XCTestExpectation *resolveRootExp = [self expectationWithDescription: @"resolve missing refresh root"];
    __block DIXNodeSnapshot *rootResolvedTarget = nil;
    __block BOOL rootMissingAll = NO;
    __block NSError *rootResolveError = nil;
    [doc dix_resolveRefreshTargetFromNodeID: [doc rootItem].nodeID
                                    options: DIXViewOptionsMake(NO, [doc showPackageContents])
                               zoomedNodeID: DIXRootNodeID
                                      token: rootToken
                                 generation: [doc generation]
                                 completion: ^(DIXNodeSnapshot *targetSnapshot, BOOL allMissing, NSError *error) {
        rootResolvedTarget = [targetSnapshot retain];
        rootMissingAll = allMissing;
        rootResolveError = [error retain];
        [resolveRootExp fulfill];
    }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    XCTAssertNil(rootResolveError);
    XCTAssertTrue(rootMissingAll);
    XCTAssertNil(rootResolvedTarget);
    XCTAssertEqualObjects([doc dix_missingRefreshTargetAlertMessage], alertMessage);
    [rootResolvedTarget release];
    [rootResolveError release];
    [rootToken release];
    [alertMessage release];
    [rootOld release];
    [subOld release];
    [doc release];
}

- (void) testDocumentSelectionAndZoomStateWithSnapshots
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *root = [doc rootItem];
    DIXNodeSnapshot *sub = [self fetchNodeAtRelativePath: @"sub" doc: doc];
    DIXNodeSnapshot *a = [self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc];
    DIXNodeSnapshot *pkg = [self fetchNodeAtRelativePath: @"My.app" doc: doc];
    XCTAssertNotNil(root);
    XCTAssertNotNil(sub);
    XCTAssertNotNil(a);
    XCTAssertNotNil(pkg);

    __block NSUInteger selectionNotes = 0;
    __block NSDictionary *lastSelectionInfo = nil;
    id selectionObserver = [[NSNotificationCenter defaultCenter] addObserverForName: GlobalSelectionChangedNotification
                                                                              object: doc
                                                                               queue: nil
                                                                           usingBlock: ^(NSNotification *note) {
        selectionNotes++;
        [lastSelectionInfo release];
        lastSelectionInfo = [[note userInfo] copy];
    }];

    [doc setSelectedItem: sub];
    XCTAssertEqual(selectionNotes, 1u);
    XCTAssertTrue([lastSelectionInfo objectForKey: NewItem] == sub);
    XCTAssertNil([lastSelectionInfo objectForKey: OldItem]);
    XCTAssertTrue([[doc selectedItem] isEqual: sub]);

    [self waitForKVOChangeOnObject: doc keyPath: DocKeySelectedItem action: ^{ [doc setSelectedItem: a]; }];
    XCTAssertTrue([[doc selectedItem] isEqual: a]);
    XCTAssertEqual(selectionNotes, 2u);

    DIXNodeSnapshot *sameIdentityA = [self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc];
    XCTAssertNotNil(sameIdentityA);
    XCTAssertFalse(sameIdentityA == a);
    XCTAssertTrue([sameIdentityA isEqual: a]);
    [doc setSelectedItem: sameIdentityA];
    XCTAssertEqual(selectionNotes, 2u, @"equal nodeID/type selection must not post a change");

    [doc setSelectedItem: nil];
    XCTAssertNil([doc selectedItem]);
    XCTAssertEqual(selectionNotes, 3u);
    [[NSNotificationCenter defaultCenter] removeObserver: selectionObserver];
    [lastSelectionInfo release];
    lastSelectionInfo = nil;

    __block NSUInteger zoomNotes = 0;
    __block NSDictionary *lastZoomInfo = nil;
    id zoomObserver = [[NSNotificationCenter defaultCenter] addObserverForName: ZoomedItemChangedNotification
                                                                         object: doc
                                                                          queue: nil
                                                                      usingBlock: ^(NSNotification *note) {
        zoomNotes++;
        [lastZoomInfo release];
        lastZoomInfo = [[note userInfo] copy];
    }];

    [doc zoomIntoItem: sub];
    XCTAssertEqual(zoomNotes, 1u);
    XCTAssertTrue([lastZoomInfo objectForKey: NewItem] == sub);
    XCTAssertTrue([lastZoomInfo objectForKey: OldItem] == root);
    XCTAssertTrue([[doc zoomedItem] isEqual: sub]);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertTrue([[[doc zoomStack] lastObject] isEqual: sub]);
    XCTAssertNil([doc selectedItem]);
    XCTAssertTrue([doc itemIsNode: sub]);
    XCTAssertFalse([doc itemIsNode: pkg]);

    DIXNodeSnapshot *spec = [DIXNodeSnapshot specialItemWithType: DIXNodeTypeFreeSpace parentID: 1 size: 10];
    XCTAssertFalse([doc itemIsNode: spec]);
    XCTAssertFalse([doc itemIsNode: nil]);

    [doc zoomIntoItem: pkg];
    XCTAssertEqual(zoomNotes, 2u);
    XCTAssertTrue([[doc zoomedItem] isEqual: pkg]);
    XCTAssertTrue([doc itemIsNode: pkg], @"zoomed package root is always a node");
    XCTAssertEqual([[doc zoomStack] count], 2u);

    [doc zoomOutToItem: sub];
    XCTAssertEqual(zoomNotes, 3u);
    XCTAssertTrue([[doc zoomedItem] isEqual: sub]);
    XCTAssertEqual([[doc zoomStack] count], 1u);

    [doc zoomOutOneStep];
    XCTAssertEqual(zoomNotes, 4u);
    XCTAssertTrue([[doc zoomedItem] isEqual: root]);
    XCTAssertEqual([[doc zoomStack] count], 0u);

    // Stale fetch after zoom is delivered as a cancelled completion by generation/token cancellation.
    DIXQueryToken *staleZoomToken = [doc newQueryToken];
    NSError *staleZoomError = nil;
    BOOL staleZoomOnMain = NO;
    DIXNodePage *staleZoomPage = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchChildrenOfNodeID: root.nodeID offset: 0 limit: 5 token: staleZoomToken
                        completion: ^(DIXNodePage *p, NSError *e) { callback(p, e); }];
        [doc zoomIntoItem: sub];
    } error: &staleZoomError onMain: &staleZoomOnMain];
    XCTAssertNotNil(staleZoomPage);
    XCTAssertEqual([[staleZoomPage rows] count], 0u);
    XCTAssertFalse([staleZoomPage hasMore]);
    XCTAssertNotNil(staleZoomError);
    XCTAssertEqualObjects([staleZoomError domain], DIXScanStoreErrorDomain);
    XCTAssertEqual([staleZoomError code], DIXScanStoreErrorCancelled);
    XCTAssertTrue(staleZoomOnMain);
    XCTAssertTrue([staleZoomToken isCancelled]);
    [staleZoomToken release];

    [[NSNotificationCenter defaultCenter] removeObserver: zoomObserver];
    [lastZoomInfo release];
    [doc release];
}

- (void) testDocumentKindStatisticsScopedToZoomedNodeAndOptions
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *root = [doc rootItem];
    DIXNodeSnapshot *sub = [self fetchNodeAtRelativePath: @"sub" doc: doc];
    DIXNodeSnapshot *a = [self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc];
    DIXNodeSnapshot *b = [self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc];
    DIXNodeSnapshot *top = [self fetchNodeAtRelativePath: @"top.txt" doc: doc];
    DIXNodeSnapshot *pkg = [self fetchNodeAtRelativePath: @"My.app" doc: doc];
    XCTAssertNotNil(sub);
    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertNotNil(top);
    XCTAssertNotNil(pkg);

    XCTestExpectation *initialStats = [self expectationWithDescription: @"initial kind stats"];
    [doc fetchKindStatisticsWithCompletion: ^{ [initialStats fulfill]; }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];

    NSDictionary *rootStats = [doc kindStatistics];
    XCTAssertGreaterThan([rootStats count], 0u);
    unsigned long long count = 0, size = 0;
    for ( FileKindStatistic *stat in [rootStats allValues] )
    {
        count += [stat fileCount];
        size += [stat size];
    }
    XCTAssertEqual(count, 8ULL); // 7 outside files + hidden package as one file
    XCTAssertEqual(size, root.logicalSize);

    XCTAssertEqualObjects([a kindName], [top kindName]);
    FileKindStatistic *textStat = [doc kindStatisticForItem: a];
    XCTAssertNotNil(textStat);
    XCTAssertEqualObjects([textStat kindName], [a kindName]);
    XCTAssertGreaterThanOrEqual([textStat fileCount], 2u);
    XCTAssertTrue([doc kindStatisticForKind: [a kindName]] == textStat);

    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc setShowPhysicalFileSize: YES]; }];
    NSDictionary *physicalStats = [doc kindStatistics];
    XCTAssertFalse(physicalStats == rootStats);
    unsigned long long physicalSum = 0;
    for ( FileKindStatistic *stat in [physicalStats allValues] )
        physicalSum += [stat size];
    DIXQueryToken *rootToken = [doc newQueryToken];
    NSError *error = nil;
    BOOL onMain = NO;
    DIXNodeSnapshot *rootPhysical = [self waitForAsync: ^(void (^callback)(id, NSError *)) {
        [doc fetchNodeWithID: DIXRootNodeID token: rootToken
                  completion: ^(DIXNodeSnapshot *s, NSError *e) { callback(s, e); }];
    } error: &error onMain: &onMain];
    [rootToken release];
    XCTAssertNil(error);
    XCTAssertNotNil(rootPhysical);
    XCTAssertEqual(rootPhysical.sizeValue, rootPhysical.physicalSize);
    XCTAssertEqual(physicalSum, rootPhysical.physicalSize);
    XCTAssertGreaterThan(rootPhysical.physicalSize, root.logicalSize);

    // Switch back to logical while zooming into subfolder.
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc setShowPhysicalFileSize: NO]; }];
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc zoomIntoItem: sub]; }];
    unsigned long long subCount = 0, subSize = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        subCount += [stat fileCount];
        subSize += [stat size];
    }
    XCTAssertEqual(subCount, 2ULL);
    XCTAssertEqual(subSize, sub.logicalSize);

    // Zoomed package root in hidden-package mode counts its children as visible files.
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc zoomOutToItem: nil]; }];
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc zoomIntoItem: pkg]; }];
    unsigned long long pkgCount = 0, pkgSize = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        pkgCount += [stat fileCount];
        pkgSize += [stat size];
    }
    XCTAssertEqual(pkgCount, 2ULL);
    XCTAssertEqual(pkgSize, pkg.logicalSize);

    // Root with package contents shown counts all files, no package-as-file row.
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc zoomOutToItem: nil]; }];
    NSDictionary *hiddenStats = [doc kindStatistics];
    NSString *packageKind = [pkg kindName];
    XCTAssertNotNil([hiddenStats objectForKey: packageKind]);
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc setShowPackageContents: YES]; }];
    NSDictionary *shownStats = [doc kindStatistics];
    unsigned long long shownCount = 0;
    for ( FileKindStatistic *stat in [shownStats allValues] )
        shownCount += [stat fileCount];
    XCTAssertEqual(shownCount, 9ULL);
    XCTAssertNil([shownStats objectForKey: packageKind]);

    [doc release];
}

- (void) testDocumentRefreshSuccessAndCancelPreservesState
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *rootOld = [[doc rootItem] retain];
    DIXNodeSnapshot *subOld = [[self fetchNodeAtRelativePath: @"sub" doc: doc] retain];
    DIXNodeSnapshot *aOld = [[self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc] retain];
    DIXNodeSnapshot *bOld = [[self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc] retain];
    [doc zoomIntoItem: subOld];
    [doc setSelectedItem: bOld];
    XCTestExpectation *zoomStats = [self expectationWithDescription: @"zoomed kind stats"];
    [doc fetchKindStatisticsWithCompletion: ^{ [zoomStats fulfill]; }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];

    XCTAssertTrue([self writeRelativePath: @"sub/new.txt" contents: @"new file"]);
    NSData *bigData = [NSMutableData dataWithLength: 65536];
    XCTAssertTrue([bigData writeToFile: [_fixtureRoot stringByAppendingPathComponent: @"sub/b.txt"] atomically: NO]);
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"] error: NULL]);

    XCTestExpectation *refreshExpectation = [self expectationWithDescription: @"refresh completion"];
    XCTestExpectation *changeExpectation = [self expectationWithDescription: @"refresh change"];
    __block BOOL refreshChanged = NO;
    __block BOOL refreshOnMain = NO;
    __block DIXModelChange *refreshChange = nil;
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                    object: doc
                                                                     queue: nil
                                                                 usingBlock: ^(NSNotification *note) {
        if ( refreshChange == nil )
        {
            refreshChange = [[[note userInfo] objectForKey: DIXModelChangeKey] retain];
            [changeExpectation fulfill];
        }
    }];
    [doc refreshItem: subOld completion: ^(BOOL changed) {
        refreshChanged = changed;
        refreshOnMain = [NSThread isMainThread];
        [refreshExpectation fulfill];
    }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    [[NSNotificationCenter defaultCenter] removeObserver: observer];
    XCTAssertTrue(refreshOnMain);
    XCTAssertTrue(refreshChanged);
    XCTAssertNotNil(refreshChange);
    XCTAssertEqual(refreshChange.type, DIXModelChangeReplace);
    XCTAssertEqual(refreshChange.oldItem.nodeID, subOld.nodeID);
    XCTAssertEqual(refreshChange.newItem.nodeID, [[doc zoomedItem] nodeID]);
    XCTAssertNotEqual(refreshChange.newItem.nodeID, subOld.nodeID);
    XCTAssertEqualObjects(refreshChange.oldItem.path, subOld.path);
    XCTAssertEqualObjects(refreshChange.newItem.path, subOld.path);

    DIXNodeSnapshot *newSub = [doc zoomedItem];
    DIXNodeSnapshot *newRoot = [doc rootItem];
    XCTAssertNotEqual(newSub.nodeID, subOld.nodeID);
    XCTAssertEqualObjects(newSub.path, subOld.path);
    XCTAssertEqual(newSub.logicalSize, 65544ULL); // 65536 + "new file"
    XCTAssertEqual(newSub.childCount, 2u);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] nodeID], newSub.nodeID);
    XCTAssertEqual(newRoot.childCount, rootOld.childCount);
    XCTAssertEqual(newRoot.logicalSize, rootOld.logicalSize - subOld.logicalSize + newSub.logicalSize);

    DIXNodeSnapshot *newB = [doc selectedItem];
    XCTAssertNotNil(newB);
    XCTAssertNotEqual(newB.nodeID, bOld.nodeID);
    XCTAssertEqualObjects(newB.path, [_fixtureRoot stringByAppendingPathComponent: @"sub/b.txt"]);
    XCTAssertEqual(newB.logicalSize, 65536ULL);
    XCTAssertNil([self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc]);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"sub/new.txt" doc: doc]);

    unsigned long long kindCount = 0, kindSize = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        kindCount += [stat fileCount];
        kindSize += [stat size];
    }
    XCTAssertEqual(kindCount, 2ULL);
    XCTAssertEqual(kindSize, newSub.logicalSize);
    [refreshChange release];
    refreshChange = nil;

    // Cancellation preserves all live rows, selection, zoom stack and kind stats,
    // and keeps refresh staging inside the live scan directory (no new scan dir).
    XCTAssertTrue([self writeRelativePath: @"sub/cancelled.txt" contents: @"x"]);
    NSArray *subChildrenBefore = [self fetchAllChildrenOfNodeID: newSub.nodeID doc: doc limit: 10];
    XCTAssertEqual([subChildrenBefore count], 2u);
    unsigned long long kindSizeBefore = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
        kindSizeBefore += [stat size];
    NSArray *tempBefore = [self tempScanDirectoryNames];

    g_testCancelLoadingPanel = YES;
    XCTestExpectation *cancelExpectation = [self expectationWithDescription: @"refresh cancel completion"];
    __block BOOL cancelFinished = NO;
    __block BOOL cancelChanged = YES;
    [doc refreshItem: nil completion: ^(BOOL changed) {
        cancelFinished = YES;
        cancelChanged = changed;
        [cancelExpectation fulfill];
    }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    g_testCancelLoadingPanel = NO;

    XCTAssertTrue(cancelFinished);
    XCTAssertFalse(cancelChanged);
    DIXNodeSnapshot *afterCancelZoomed = [doc zoomedItem];
    XCTAssertEqual(afterCancelZoomed.nodeID, newSub.nodeID);
    XCTAssertEqualObjects(afterCancelZoomed.path, newSub.path);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] nodeID], newSub.nodeID);
    DIXNodeSnapshot *afterCancelSelected = [doc selectedItem];
    XCTAssertNotNil(afterCancelSelected);
    XCTAssertEqual(afterCancelSelected.nodeID, newB.nodeID);
    XCTAssertEqualObjects(afterCancelSelected.path, newB.path);
    NSArray *subChildrenAfter = [self fetchAllChildrenOfNodeID: newSub.nodeID doc: doc limit: 10];
    XCTAssertEqual([subChildrenAfter count], 2u);
    NSMutableSet *beforeIDs = [NSMutableSet set];
    for ( DIXNodeSnapshot *child in subChildrenBefore )
        [beforeIDs addObject: [NSNumber numberWithLongLong: child.nodeID]];
    for ( DIXNodeSnapshot *child in subChildrenAfter )
        XCTAssertTrue([beforeIDs containsObject: [NSNumber numberWithLongLong: child.nodeID]]);
    XCTAssertNil([self fetchNodeAtRelativePath: @"sub/cancelled.txt" doc: doc]);
    XCTAssertEqual([doc rootItem].logicalSize, newRoot.logicalSize);
    unsigned long long kindSizeAfter = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
        kindSizeAfter += [stat size];
    XCTAssertEqual(kindSizeAfter, kindSizeBefore);
    XCTAssertEqualObjects([self tempScanDirectoryNames], tempBefore);
    NSURL *liveRefreshDB = [[doc scanStore] databaseURL];
    NSURL *stagingForRefresh = DIXStagingDatabaseURLForScanDatabaseURL(liveRefreshDB);
    XCTAssertEqualObjects([[stagingForRefresh path] stringByDeletingLastPathComponent],
                          [[liveRefreshDB path] stringByDeletingLastPathComponent]);

    [rootOld release];
    [subOld release];
    [aOld release];
    [bOld release];
    [doc release];
}

- (void) testDocumentRootRefreshKeepsRootIDAndReplacesDescendants
{
    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *oldRoot = [[doc rootItem] retain];
    DIXNodeSnapshot *subOld = [[self fetchNodeAtRelativePath: @"sub" doc: doc] retain];
    DIXNodeSnapshot *bOld = [[self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc] retain];
    DIXNodeSnapshot *topOld = [[self fetchNodeAtRelativePath: @"top.txt" doc: doc] retain];
    XCTAssertNotNil(subOld);
    XCTAssertNotNil(bOld);
    XCTAssertNotNil(topOld);

    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{
        [doc zoomIntoItem: subOld];
        [doc setSelectedItem: bOld];
    }];

    XCTAssertTrue([self writeRelativePath: @"added.txt" contents: @"added!"]);
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath: [_fixtureRoot stringByAppendingPathComponent: @"sub/a.txt"] error: NULL]);

    XCTestExpectation *completion = [self expectationWithDescription: @"root refresh completion"];
    XCTestExpectation *changeExpectation = [self expectationWithDescription: @"root refresh change"];
    __block BOOL changed = NO;
    __block DIXModelChange *refreshChange = nil;
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                    object: doc
                                                                     queue: nil
                                                                 usingBlock: ^(NSNotification *note) {
        if ( refreshChange == nil )
        {
            refreshChange = [[[note userInfo] objectForKey: DIXModelChangeKey] retain];
            [changeExpectation fulfill];
        }
    }];
    [doc refreshItem: oldRoot completion: ^(BOOL result) {
        changed = result;
        [completion fulfill];
    }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    [[NSNotificationCenter defaultCenter] removeObserver: observer];

    XCTAssertTrue(changed);
    XCTAssertNotNil(refreshChange);
    XCTAssertEqual(refreshChange.type, DIXModelChangeReplace);
    XCTAssertEqual(refreshChange.oldItem.nodeID, DIXRootNodeID);
    XCTAssertEqual(refreshChange.newItem.nodeID, DIXRootNodeID);

    DIXNodeSnapshot *newRoot = [doc rootItem];
    XCTAssertEqual(newRoot.nodeID, DIXRootNodeID);
    XCTAssertEqualObjects(newRoot.path, _fixtureRoot);
    XCTAssertEqualObjects(newRoot.rootPath, _fixtureRoot);
    // + "added!" (6) - "hello" (5)
    XCTAssertEqual(newRoot.logicalSize, oldRoot.logicalSize + 1ULL);
    DIXNodeSnapshot *newTop = [self fetchNodeAtRelativePath: @"top.txt" doc: doc];
    XCTAssertNotNil(newTop);
    XCTAssertNotEqual(newTop.nodeID, topOld.nodeID);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"added.txt" doc: doc]);
    XCTAssertNil([self fetchNodeAtRelativePath: @"sub/a.txt" doc: doc]);

    DIXNodeSnapshot *newSub = [doc zoomedItem];
    XCTAssertNotNil(newSub);
    XCTAssertEqualObjects(newSub.path, subOld.path);
    XCTAssertNotEqual(newSub.nodeID, subOld.nodeID);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] nodeID], newSub.nodeID);
    DIXNodeSnapshot *newB = [doc selectedItem];
    XCTAssertNotNil(newB);
    XCTAssertEqualObjects(newB.path, bOld.path);
    XCTAssertNotEqual(newB.nodeID, bOld.nodeID);

    unsigned long long kindCount = 0, kindSize = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        kindCount += [stat fileCount];
        kindSize += [stat size];
    }
    XCTAssertEqual(kindCount, 1ULL); // only b.txt remains in zoomed sub
    XCTAssertEqual(kindSize, newB.logicalSize);

    [refreshChange release];
    [oldRoot release];
    [subOld release];
    [bOld release];
    [topOld release];
    [doc release];
}

- (void) testDocumentTrashRemovalAndMoveInsideScannedTree
{
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @".Trash"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    XCTAssertTrue([self writeRelativePath: @"move-src/Inner.app/Contents/data.json" contents: @"data"]);
    XCTAssertTrue([self writeRelativePath: @"move-src/file.txt" contents: @"file"]);
    XCTAssertTrue([self writeRelativePath: @"victim/inner.txt" contents: @"inner"]);

    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *rootOld = [[doc rootItem] retain];
    DIXNodeSnapshot *trash = [[self fetchNodeAtRelativePath: @".Trash" doc: doc] retain];
    DIXNodeSnapshot *moveSrc = [[self fetchNodeAtRelativePath: @"move-src" doc: doc] retain];
    DIXNodeSnapshot *fileTxt = [[self fetchNodeAtRelativePath: @"move-src/file.txt" doc: doc] retain];
    DIXNodeSnapshot *innerApp = [[self fetchNodeAtRelativePath: @"move-src/Inner.app" doc: doc] retain];
    DIXNodeSnapshot *dataJson = [[self fetchNodeAtRelativePath: @"move-src/Inner.app/Contents/data.json" doc: doc] retain];
    DIXNodeSnapshot *sub = [[self fetchNodeAtRelativePath: @"sub" doc: doc] retain];
    DIXNodeSnapshot *b = [[self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc] retain];
    DIXNodeSnapshot *victim = [[self fetchNodeAtRelativePath: @"victim" doc: doc] retain];
    XCTAssertNotNil(trash);
    XCTAssertNotNil(moveSrc);
    XCTAssertNotNil(fileTxt);
    XCTAssertNotNil(innerApp);
    XCTAssertNotNil(dataJson);
    XCTAssertNotNil(sub);
    XCTAssertNotNil(b);
    XCTAssertNotNil(victim);
    XCTAssertTrue(innerApp.isPackage);

    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{
        [doc zoomIntoItem: moveSrc];
        [doc setSelectedItem: fileTxt];
    }];
    unsigned long long kindCountBeforeMove = 0, kindSizeBeforeMove = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        kindCountBeforeMove += [stat fileCount];
        kindSizeBeforeMove += [stat size];
    }

    NSString *newMovePath = [_fixtureRoot stringByAppendingPathComponent: @".Trash/move-src"];
    XCTAssertTrue([fm moveItemAtPath: moveSrc.path toPath: newMovePath error: NULL]);

    XCTestExpectation *moveDone = [self expectationWithDescription: @"move trash completion"];
    XCTestExpectation *moveChangeExp = [self expectationWithDescription: @"move trash change"];
    __block DIXModelChange *moveBatch = nil;
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                    object: doc
                                                                     queue: nil
                                                                 usingBlock: ^(NSNotification *note) {
        if ( moveBatch == nil )
        {
            moveBatch = [[[note userInfo] objectForKey: DIXModelChangeKey] retain];
            [moveChangeExp fulfill];
        }
    }];
    [doc itemsMovedToTrash: @[ moveSrc ] resultingURLs: @[ [NSURL fileURLWithPath: newMovePath] ]
               completion: ^{ [moveDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    [[NSNotificationCenter defaultCenter] removeObserver: observer];
    XCTAssertNotNil(moveBatch);
    XCTAssertEqual(moveBatch.type, DIXModelChangeBatch);
    XCTAssertEqual([moveBatch.changes count], 1u);
    DIXModelChange *moveChange = [moveBatch.changes objectAtIndex: 0];
    XCTAssertEqual(moveChange.type, DIXModelChangeMove);
    XCTAssertEqual(moveChange.itemID, moveSrc.nodeID);
    XCTAssertEqual(moveChange.oldItemID, moveSrc.nodeID);
    XCTAssertEqual(moveChange.newItemID, moveSrc.nodeID);
    XCTAssertEqualObjects(moveChange.oldItem.path, moveSrc.path);
    XCTAssertEqualObjects(moveChange.newItem.path, newMovePath);
    XCTAssertEqual(moveChange.oldParentID, DIXRootNodeID);
    XCTAssertEqual(moveChange.newParentID, trash.nodeID);

    XCTAssertNil([self fetchNodeAtRelativePath: @"move-src" doc: doc]);
    DIXNodeSnapshot *newMoveSrc = [self fetchNodeAtRelativePath: @".Trash/move-src" doc: doc];
    XCTAssertNotNil(newMoveSrc);
    XCTAssertEqual(newMoveSrc.nodeID, moveSrc.nodeID);
    XCTAssertEqualObjects(newMoveSrc.path, newMovePath);
    XCTAssertEqual(newMoveSrc.parentID, trash.nodeID);
    XCTAssertEqual(newMoveSrc.logicalSize, moveSrc.logicalSize);

    DIXNodeSnapshot *newFileTxt = [self fetchNodeAtRelativePath: @".Trash/move-src/file.txt" doc: doc];
    XCTAssertNotNil(newFileTxt);
    XCTAssertEqual(newFileTxt.nodeID, fileTxt.nodeID);
    XCTAssertNil([self fetchNodeAtRelativePath: @"move-src/file.txt" doc: doc]);
    DIXNodeSnapshot *newDataJson = [self fetchNodeAtRelativePath: @".Trash/move-src/Inner.app/Contents/data.json" doc: doc];
    XCTAssertNotNil(newDataJson);
    XCTAssertEqual(newDataJson.nodeID, dataJson.nodeID);
    XCTAssertTrue(newDataJson.insidePackage);
    XCTAssertEqual(newDataJson.packageAncestorID, innerApp.nodeID);
    DIXNodeSnapshot *newInnerApp = [self fetchNodeAtRelativePath: @".Trash/move-src/Inner.app" doc: doc];
    XCTAssertNotNil(newInnerApp);
    XCTAssertTrue(newInnerApp.isPackage);

    DIXNodeSnapshot *selectedAfterMove = [doc selectedItem];
    XCTAssertNotNil(selectedAfterMove);
    XCTAssertEqual(selectedAfterMove.nodeID, fileTxt.nodeID);
    XCTAssertEqualObjects(selectedAfterMove.path, newFileTxt.path);
    DIXNodeSnapshot *zoomedAfterMove = [doc zoomedItem];
    XCTAssertNotNil(zoomedAfterMove);
    XCTAssertEqual(zoomedAfterMove.nodeID, moveSrc.nodeID);
    XCTAssertEqualObjects(zoomedAfterMove.path, newMovePath);
    XCTAssertEqual([[doc zoomStack] count], 1u);
    XCTAssertEqual([[[doc zoomStack] lastObject] nodeID], moveSrc.nodeID);
    XCTAssertEqualObjects([[[doc zoomStack] lastObject] path], newMovePath);

    unsigned long long kindCountAfterMove = 0, kindSizeAfterMove = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        kindCountAfterMove += [stat fileCount];
        kindSizeAfterMove += [stat size];
    }
    XCTAssertEqual(kindCountAfterMove, kindCountBeforeMove);
    XCTAssertEqual(kindSizeAfterMove, kindSizeBeforeMove);

    // Zoom back out to the document root for removal coverage.
    [self waitForKVOChangeOnObject: doc keyPath: @"kindStatistics" action: ^{ [doc zoomOutOneStep]; }];
    unsigned long long rootKindCountBefore = 0, rootKindSizeBefore = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        rootKindCountBefore += [stat fileCount];
        rootKindSizeBefore += [stat size];
    }
    DIXNodeSnapshot *rootBeforeRemove = [[doc rootItem] retain];
    XCTAssertTrue([fm removeItemAtPath: b.path error: NULL]);
    [doc setSelectedItem: b];

    XCTestExpectation *removeDone = [self expectationWithDescription: @"remove trash completion"];
    XCTestExpectation *removeChangeExp = [self expectationWithDescription: @"remove trash change"];
    __block DIXModelChange *removeBatch = nil;
    observer = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                 object: doc
                                                                  queue: nil
                                                              usingBlock: ^(NSNotification *note) {
        if ( removeBatch == nil )
        {
            removeBatch = [[[note userInfo] objectForKey: DIXModelChangeKey] retain];
            [removeChangeExp fulfill];
        }
    }];
    [doc itemsMovedToTrash: @[ b ] resultingURLs: @[ [NSNull null] ] completion: ^{ [removeDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    [[NSNotificationCenter defaultCenter] removeObserver: observer];
    XCTAssertNotNil(removeBatch);
    XCTAssertEqual(removeBatch.type, DIXModelChangeBatch);
    XCTAssertEqual([removeBatch.changes count], 1u);
    DIXModelChange *removeChange = [removeBatch.changes objectAtIndex: 0];
    XCTAssertEqual(removeChange.type, DIXModelChangeRemove);
    XCTAssertEqual(removeChange.itemID, b.nodeID);
    XCTAssertEqual(removeChange.parentID, sub.nodeID);
    XCTAssertNotNil(removeChange.parent);
    XCTAssertEqual(removeChange.parent.childCount, 1u);

    XCTAssertNil([self fetchNodeAtRelativePath: @"sub/b.txt" doc: doc]);
    DIXNodeSnapshot *subAfter = [self fetchNodeAtRelativePath: @"sub" doc: doc];
    XCTAssertNotNil(subAfter);
    XCTAssertEqual(subAfter.childCount, 1u);
    DIXNodeSnapshot *rootAfter = [doc rootItem];
    XCTAssertEqual(rootAfter.logicalSize, rootBeforeRemove.logicalSize - b.logicalSize);
    DIXNodeSnapshot *selectedAfterRemove = [doc selectedItem];
    XCTAssertNotNil(selectedAfterRemove);
    XCTAssertEqual(selectedAfterRemove.nodeID, sub.nodeID);
    XCTAssertEqualObjects(selectedAfterRemove.path, sub.path);
    XCTAssertEqual(selectedAfterRemove.childCount, 1u);
    unsigned long long rootKindCountAfter = 0, rootKindSizeAfter = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
    {
        rootKindCountAfter += [stat fileCount];
        rootKindSizeAfter += [stat size];
    }
    XCTAssertEqual(rootKindCountAfter + 1ULL, rootKindCountBefore);
    XCTAssertEqual(rootKindSizeAfter + b.logicalSize, rootKindSizeBefore);

    // Removing a folder subtree removes descendants and updates totals/kind stats.
    DIXNodeSnapshot *innerVictim = [[self fetchNodeAtRelativePath: @"victim/inner.txt" doc: doc] retain];
    XCTAssertNotNil(innerVictim);
    [doc setSelectedItem: innerVictim];
    DIXNodeSnapshot *rootBeforeSubtreeRemove = [[doc rootItem] retain];
    XCTAssertTrue([fm removeItemAtPath: victim.path error: NULL]);
    XCTestExpectation *subtreeDone = [self expectationWithDescription: @"subtree removal completion"];
    [doc itemsMovedToTrash: @[ victim ] resultingURLs: @[ [NSNull null] ] completion: ^{ [subtreeDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    XCTAssertNil([self fetchNodeAtRelativePath: @"victim" doc: doc]);
    XCTAssertNil([self fetchNodeAtRelativePath: @"victim/inner.txt" doc: doc]);
    XCTAssertEqual([doc rootItem].logicalSize, rootBeforeSubtreeRemove.logicalSize - victim.logicalSize);
    unsigned long long rootKindSizeAfterSubtree = 0;
    for ( FileKindStatistic *stat in [[doc kindStatistics] allValues] )
        rootKindSizeAfterSubtree += [stat size];
    XCTAssertEqual(rootKindSizeAfterSubtree, rootKindSizeAfter - victim.logicalSize);
    XCTAssertNil([doc selectedItem]);

    [innerVictim release];
    [rootBeforeSubtreeRemove release];
    [rootBeforeRemove release];
    [moveBatch release];
    [removeBatch release];
    [rootOld release];
    [trash release];
    [moveSrc release];
    [fileTxt release];
    [innerApp release];
    [dataJson release];
    [sub release];
    [b release];
    [victim release];
    [doc release];
}

- (void) testDocumentBatchSuccessAndPartialDeletionRefresh
{
    NSFileManager *fm = [NSFileManager defaultManager];
    XCTAssertTrue([self writeRelativePath: @"partial/inner/keep.txt" contents: @"keep"]);
    XCTAssertTrue([self writeRelativePath: @"partial/inner/del.txt" contents: @"delete"]);
    XCTAssertTrue([self writeRelativePath: @"success.txt" contents: @"ok"]);
    XCTAssertTrue([self writeRelativePath: @"untouched.txt" contents: @"u"]);
    XCTAssertTrue([self writeRelativePath: @"failed.txt" contents: @"f"]);

    FileSystemDoc *doc = [self newScannedDocument];
    DIXNodeSnapshot *partial = [[self fetchNodeAtRelativePath: @"partial" doc: doc] retain];
    DIXNodeSnapshot *success = [[self fetchNodeAtRelativePath: @"success.txt" doc: doc] retain];
    DIXNodeSnapshot *untouched = [[self fetchNodeAtRelativePath: @"untouched.txt" doc: doc] retain];
    DIXNodeSnapshot *failed = [[self fetchNodeAtRelativePath: @"failed.txt" doc: doc] retain];
    XCTAssertNotNil(partial);
    XCTAssertNotNil(success);
    XCTAssertNotNil(untouched);
    XCTAssertNotNil(failed);

    NSMutableArray *modelChanges = [NSMutableArray array];
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName: FSItemsChangedNotification
                                                                    object: doc
                                                                     queue: nil
                                                                 usingBlock: ^(NSNotification *note) {
        DIXModelChange *change = [[note userInfo] objectForKey: DIXModelChangeKey];
        if ( change != nil )
            [modelChanges addObject: change];
    }];

    // Successful batch mutation.
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath: success.path error: NULL]);
    XCTestExpectation *batchDone = [self expectationWithDescription: @"success batch done"];
    [doc itemsMovedToTrash: @[ success ] resultingURLs: @[ [NSNull null] ] completion: ^{ [batchDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    XCTAssertNil([self fetchNodeAtRelativePath: @"success.txt" doc: doc]);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"untouched.txt" doc: doc]);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"failed.txt" doc: doc]);
    XCTAssertEqual([modelChanges count], 1u);
    DIXModelChange *successBatch = [modelChanges objectAtIndex: 0];
    XCTAssertEqual(successBatch.type, DIXModelChangeBatch);
    XCTAssertEqual([successBatch.changes count], 1u);
    XCTAssertEqual([[successBatch.changes objectAtIndex: 0] type], DIXModelChangeRemove);

    // Partial permanent deletion: descendants were removed on disk, refresh the target.
    XCTAssertTrue([fm removeItemAtPath: [_fixtureRoot stringByAppendingPathComponent: @"partial/inner/del.txt"] error: NULL]);
    XCTestExpectation *refreshDone = [self expectationWithDescription: @"partial refresh done"];
    __block BOOL refreshChanged = NO;
    [doc refreshItem: partial completion: ^(BOOL changed) {
        refreshChanged = changed;
        [refreshDone fulfill];
    }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    XCTAssertTrue(refreshChanged);
    XCTAssertEqual([modelChanges count], 2u);
    DIXModelChange *partialChange = [modelChanges objectAtIndex: 1];
    XCTAssertEqual(partialChange.type, DIXModelChangeReplace);
    XCTAssertEqual(partialChange.oldItem.nodeID, partial.nodeID);

    DIXNodeSnapshot *newPartial = [self fetchNodeAtRelativePath: @"partial" doc: doc];
    XCTAssertNotNil(newPartial);
    XCTAssertEqualObjects(newPartial.path, partial.path);
    XCTAssertNotEqual(newPartial.nodeID, partial.nodeID);
    NSArray *innerRows = [self fetchAllChildrenOfNodeID: newPartial.nodeID doc: doc limit: 10];
    XCTAssertEqual([innerRows count], 1u);
    XCTAssertEqualObjects([[innerRows objectAtIndex: 0] name], @"inner");
    DIXNodeID newInnerID = [[innerRows objectAtIndex: 0] nodeID];
    NSArray *innerChildren = [self fetchAllChildrenOfNodeID: newInnerID doc: doc limit: 10];
    XCTAssertEqual([innerChildren count], 1u);
    XCTAssertEqualObjects([[innerChildren objectAtIndex: 0] name], @"keep.txt");
    XCTAssertNil([self fetchNodeAtRelativePath: @"partial/inner/del.txt" doc: doc]);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"untouched.txt" doc: doc]);
    XCTAssertNotNil([self fetchNodeAtRelativePath: @"failed.txt" doc: doc]);
    NSURL *partialLiveDB = [[doc scanStore] databaseURL];

    // Cancelled partial refresh leaves rows/notifications unchanged; staging stays inside the scan dir.
    DIXNodeID keepIDBeforeCancel = [[innerChildren objectAtIndex: 0] nodeID];
    XCTAssertTrue([self writeRelativePath: @"partial/inner/cancelled.txt" contents: @"cancel"]);
    NSArray *tempBefore = [self tempScanDirectoryNames];
    g_testCancelLoadingPanel = YES;
    XCTestExpectation *cancelDone = [self expectationWithDescription: @"partial refresh cancel"];
    __block BOOL cancelChanged = YES;
    [doc refreshItem: newPartial completion: ^(BOOL changed) {
        cancelChanged = changed;
        [cancelDone fulfill];
    }];
    [self waitForExpectationsWithTimeout: 20.0 handler: nil];
    g_testCancelLoadingPanel = NO;
    XCTAssertFalse(cancelChanged);
    XCTAssertEqual([modelChanges count], 2u);
    NSArray *innerChildrenAfter = [self fetchAllChildrenOfNodeID: newInnerID doc: doc limit: 10];
    XCTAssertEqual([innerChildrenAfter count], 1u);
    XCTAssertEqual([[innerChildrenAfter objectAtIndex: 0] nodeID], keepIDBeforeCancel);
    XCTAssertNil([self fetchNodeAtRelativePath: @"partial/inner/cancelled.txt" doc: doc]);
    XCTAssertEqualObjects([self tempScanDirectoryNames], tempBefore);
    NSURL *partialStaging = DIXStagingDatabaseURLForScanDatabaseURL(partialLiveDB);
    XCTAssertEqualObjects([[partialStaging path] stringByDeletingLastPathComponent],
                          [[partialLiveDB path] stringByDeletingLastPathComponent]);

    [[NSNotificationCenter defaultCenter] removeObserver: observer];
    [partial release];
    [success release];
    [untouched release];
    [failed release];
    [doc release];
}

- (void) testDocumentSQLSpecialNamesAcrossOperations
{
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath: [_fixtureRoot stringByAppendingPathComponent: @".Trash"]
  withIntermediateDirectories: YES attributes: nil error: NULL];
    NSString *weirdDir = @"weird's_%dir";
    NSArray *specialNames = @[ @"quote's%.txt", @"percent%_under.txt", @"double\"quote.txt",
                               @"line\nbreak.txt", @"semi;drop--.txt",
                               @"café-nfc.txt", @"cafe\u0301-nfd.txt" ];
    for ( NSString *name in specialNames )
        XCTAssertTrue([self writeRelativePath: [weirdDir stringByAppendingPathComponent: name] contents: name],
                      @"write %@", name);

    FileSystemDoc *doc = [self newScannedDocument];
    NSArray *rootChildren = [self fetchAllChildrenOfNodeID: DIXRootNodeID doc: doc limit: 2];
    DIXNodeSnapshot *weird = nil;
    for ( DIXNodeSnapshot *child in rootChildren )
    {
        if ( [child.name isEqualToString: weirdDir] )
            weird = child;
    }
    XCTAssertNotNil(weird);
    XCTAssertEqualObjects(weird.path, [_fixtureRoot stringByAppendingPathComponent: weirdDir]);

    NSArray *weirdChildren = [self fetchAllChildrenOfNodeID: weird.nodeID doc: doc limit: 2];
    XCTAssertEqual([weirdChildren count], [specialNames count]);
    for ( NSString *name in specialNames )
    {
        NSString *fullPath = [[[_fixtureRoot stringByAppendingPathComponent: weirdDir] stringByAppendingPathComponent: name]
                              precomposedStringWithCanonicalMapping];
        BOOL found = NO;
        for ( DIXNodeSnapshot *child in weirdChildren )
        {
            if ( [[child.path precomposedStringWithCanonicalMapping] isEqualToString: fullPath] )
            {
                found = YES;
                XCTAssertEqualObjects([child.name precomposedStringWithCanonicalMapping],
                                      [name precomposedStringWithCanonicalMapping]);
            }
        }
        XCTAssertTrue(found, @"missing special path %@", name);
    }

    NSArray *quoteSearch = [self fetchAllSelectionRowsWithSearchText: @"quote's" scopes: DIXSearchScopeName options: nil doc: doc];
    XCTAssertEqual([quoteSearch count], 1u);
    XCTAssertEqualObjects([[quoteSearch objectAtIndex: 0] name], @"quote's%.txt");
    NSArray *percentSearch = [self fetchAllSelectionRowsWithSearchText: @"percent%_under" scopes: DIXSearchScopeName options: nil doc: doc];
    XCTAssertEqual([percentSearch count], 1u);
    XCTAssertEqualObjects([[percentSearch objectAtIndex: 0] name], @"percent%_under.txt");
    NSArray *underscoreSearch = [self fetchAllSelectionRowsWithSearchText: @"_" scopes: DIXSearchScopeName options: nil doc: doc];
    XCTAssertEqual([underscoreSearch count], 1u);
    XCTAssertEqualObjects([[underscoreSearch objectAtIndex: 0] name], @"percent%_under.txt");
    NSArray *pathSearch = [self fetchAllSelectionRowsWithSearchText: weirdDir scopes: DIXSearchScopePath options: nil doc: doc];
    XCTAssertEqual([pathSearch count], [specialNames count]);

    // Refresh the special folder after adding another special-named file.
    XCTAssertTrue([self writeRelativePath: [weirdDir stringByAppendingPathComponent: @"new'file%.txt"] contents: @"new"]);
    XCTestExpectation *refreshDone = [self expectationWithDescription: @"special refresh done"];
    __block BOOL refreshChanged = NO;
    [doc refreshItem: weird completion: ^(BOOL changed) {
        refreshChanged = changed;
        [refreshDone fulfill];
    }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    XCTAssertTrue(refreshChanged);
    DIXNodeSnapshot *newWeird = [self fetchNodeAtRelativePath: weirdDir doc: doc];
    XCTAssertNotNil(newWeird);
    XCTAssertNotEqual(newWeird.nodeID, weird.nodeID);
    NSArray *refreshedChildren = [self fetchAllChildrenOfNodeID: newWeird.nodeID doc: doc limit: 2];
    XCTAssertEqual([refreshedChildren count], [specialNames count] + 1u);
    XCTAssertNotNil([self fetchNodeAtRelativePath: [weirdDir stringByAppendingPathComponent: @"new'file%.txt"] doc: doc]);

    // Trash-move a special-named file inside the scanned tree (into .Trash).
    DIXNodeSnapshot *quoteSnapshot = [[self fetchNodeAtRelativePath: [weirdDir stringByAppendingPathComponent: @"quote's%.txt"] doc: doc] retain];
    XCTAssertNotNil(quoteSnapshot);
    NSString *oldQuotePath = quoteSnapshot.path;
    NSString *newQuotePath = [_fixtureRoot stringByAppendingPathComponent: @".Trash/quote's%.txt"];
    XCTAssertTrue([fm moveItemAtPath: oldQuotePath toPath: newQuotePath error: NULL]);
    [doc setSelectedItem: quoteSnapshot];
    XCTestExpectation *moveDone = [self expectationWithDescription: @"special move done"];
    [doc itemsMovedToTrash: @[ quoteSnapshot ] resultingURLs: @[ [NSURL fileURLWithPath: newQuotePath] ]
               completion: ^{ [moveDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    XCTAssertNil([self fetchNodeAtRelativePath: [weirdDir stringByAppendingPathComponent: @"quote's%.txt"] doc: doc]);
    DIXNodeSnapshot *movedQuote = [self fetchNodeAtRelativePath: @".Trash/quote's%.txt" doc: doc];
    XCTAssertNotNil(movedQuote);
    XCTAssertEqual(movedQuote.nodeID, quoteSnapshot.nodeID);
    XCTAssertEqualObjects(movedQuote.path, newQuotePath);
    XCTAssertEqual([doc selectedItem].nodeID, quoteSnapshot.nodeID);
    XCTAssertEqualObjects([doc selectedItem].path, newQuotePath);

    // Remove the moved special-named file.
    XCTestExpectation *removeDone = [self expectationWithDescription: @"special remove done"];
    [doc itemsMovedToTrash: @[ movedQuote ] resultingURLs: @[ [NSNull null] ] completion: ^{ [removeDone fulfill]; }];
    [self waitForExpectationsWithTimeout: 25.0 handler: nil];
    XCTAssertNil([self fetchNodeAtRelativePath: @".Trash/quote's%.txt" doc: doc]);
    [quoteSnapshot release];

    [doc release];
}

- (void) testDocumentScanDBPersistsOnCloseAndDealloc
{
    NSFileManager *fm = [NSFileManager defaultManager];
    DIXClearCancelledOpenFlag();
    FileSystemDoc *doc = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: doc];
    XCTAssertTrue([doc readFromFile: _fixtureRoot ofType: nil]);
    NSURL *dbURL = [[[doc scanStore] databaseURL] retain];
    NSURL *dbDir = [[dbURL URLByDeletingLastPathComponent] retain];
    XCTAssertTrue([fm fileExistsAtPath: [dbURL path]]);
    XCTAssertTrue([fm fileExistsAtPath: [dbDir path]]);

    [doc close];
    XCTAssertTrue([fm fileExistsAtPath: [dbURL path]]);
    XCTAssertTrue([fm fileExistsAtPath: [dbDir path]]);
    [doc release];

    // A second document (deallocated) also keeps its own scan database.
    DIXClearCancelledOpenFlag();
    FileSystemDoc *second = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: second];
    XCTAssertTrue([second readFromFile: _fixtureRoot ofType: nil]);
    NSURL *secondDBURL = [[[second scanStore] databaseURL] retain];
    NSURL *secondDir = [[secondDBURL URLByDeletingLastPathComponent] retain];
    XCTAssertFalse([[secondDir path] isEqualToString: [dbDir path]]);
    XCTAssertTrue([fm fileExistsAtPath: [secondDBURL path]]);
    [second release];
    XCTAssertTrue([fm fileExistsAtPath: [secondDBURL path]]);
    XCTAssertTrue([fm fileExistsAtPath: [secondDir path]]);

    [dbURL release];
    [dbDir release];
    [secondDBURL release];
    [secondDir release];
}

- (void) testDocumentInitialScanUpdatesLatestLinkAndIsQueryable
{
    NSFileManager *fm = [NSFileManager defaultManager];
    FileSystemDoc *doc = [self newScannedDocument];
    NSURL *dbURL = [[[doc scanStore] databaseURL] retain];
    NSString *linkPath = [DIXLatestScanDatabaseURL() path];
    NSDictionary *attrs = [fm attributesOfItemAtPath: linkPath error: NULL];
    XCTAssertEqualObjects([attrs fileType], NSFileTypeSymbolicLink);
    NSString *dest = [fm destinationOfSymbolicLinkAtPath: linkPath error: NULL];
    NSString *dirName = [[dbURL URLByDeletingLastPathComponent] lastPathComponent];
    NSString *expected = [NSString stringWithFormat: @"scans/%@/%@", dirName, [dbURL lastPathComponent]];
    XCTAssertEqualObjects(dest, expected);

    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2([linkPath fileSystemRepresentation], &db, SQLITE_OPEN_READONLY, NULL);
    XCTAssertEqual(rc, SQLITE_OK);
    sqlite3_stmt *stmt = NULL;
    rc = sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM nodes;", -1, &stmt, NULL);
    XCTAssertEqual(rc, SQLITE_OK);
    XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW);
    long long nodeCount = sqlite3_column_int64(stmt, 0);
    XCTAssertGreaterThan(nodeCount, 0LL);
    sqlite3_finalize(stmt);
    sqlite3_close(db);

    [dbURL release];
    [doc release];
}

- (void) testDocumentRescanKeepsPreviousScanDatabase
{
    NSFileManager *fm = [NSFileManager defaultManager];
    DIXClearCancelledOpenFlag();
    FileSystemDoc *doc = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: doc];
    XCTAssertTrue([doc readFromFile: _fixtureRoot ofType: nil]);
    NSURL *firstDB = [[[doc scanStore] databaseURL] retain];
    XCTAssertTrue([doc readFromFile: _fixtureRoot ofType: nil]);
    NSURL *secondDB = [[[doc scanStore] databaseURL] retain];
    XCTAssertNotEqualObjects([firstDB path], [secondDB path]);
    XCTAssertTrue([fm fileExistsAtPath: [firstDB path]]);
    NSString *dest = [fm destinationOfSymbolicLinkAtPath: [DIXLatestScanDatabaseURL() path] error: NULL];
    NSString *expected = [NSString stringWithFormat: @"scans/%@/%@",
                          [[secondDB URLByDeletingLastPathComponent] lastPathComponent],
                          [secondDB lastPathComponent]];
    XCTAssertEqualObjects(dest, expected);
    [firstDB release];
    [secondDB release];
    [doc release];
}

- (void) testDocumentRefreshUsesStagingInScanDirectoryAndKeepsIt
{
    NSFileManager *fm = [NSFileManager defaultManager];
    FileSystemDoc *doc = [self newScannedDocument];
    NSURL *liveDB = [[[doc scanStore] databaseURL] retain];
    NSArray *dirsBefore = [[self tempScanDirectoryNames] retain];

    XCTestExpectation *first = [self expectationWithDescription: @"refresh 1"];
    __block BOOL firstChanged = NO;
    [doc refreshItem: nil completion: ^(BOOL changed) {
        firstChanged = changed;
        [first fulfill];
    }];
    [self waitForExpectationsWithTimeout: 30.0 handler: nil];
    XCTAssertTrue(firstChanged);
    NSURL *staging = DIXStagingDatabaseURLForScanDatabaseURL(liveDB);
    NSString *expectedStaging = [[[liveDB path] stringByDeletingLastPathComponent] stringByAppendingPathComponent: @"staging.sqlite"];
    XCTAssertEqualObjects([staging path], expectedStaging);
    XCTAssertTrue([fm fileExistsAtPath: [staging path]]);
    XCTAssertEqualObjects([[[doc scanStore] databaseURL] path], [liveDB path]);
    XCTAssertEqualObjects([self tempScanDirectoryNames], dirsBefore);

    // A second refresh resets and recreates the same staging scratch without a CREATE TABLE error.
    XCTestExpectation *second = [self expectationWithDescription: @"refresh 2"];
    __block BOOL secondChanged = NO;
    [doc refreshItem: nil completion: ^(BOOL changed) {
        secondChanged = changed;
        [second fulfill];
    }];
    [self waitForExpectationsWithTimeout: 30.0 handler: nil];
    XCTAssertTrue(secondChanged);
    XCTAssertTrue([fm fileExistsAtPath: [staging path]]);

    [dirsBefore release];
    [liveDB release];
    [doc release];
}

- (void) testCancelledScanNeverUpdatesLatestLink
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *linkPath = [DIXLatestScanDatabaseURL() path];
    DIXClearCancelledOpenFlag();
    FileSystemDoc *cancelledFirst = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: cancelledFirst];
    g_testCancelLoadingPanel = YES;
    BOOL ok = [cancelledFirst readFromFile: _fixtureRoot ofType: nil];
    g_testCancelLoadingPanel = NO;
    XCTAssertFalse(ok);
    NSDictionary *attrs = [fm attributesOfItemAtPath: linkPath error: NULL];
    XCTAssertNil(attrs);
    [cancelledFirst release];

    DIXClearCancelledOpenFlag();
    FileSystemDoc *good = [self newScannedDocument];
    NSString *destBefore = [[fm destinationOfSymbolicLinkAtPath: linkPath error: NULL] retain];
    XCTAssertNotNil(destBefore);

    DIXClearCancelledOpenFlag();
    FileSystemDoc *cancelledSecond = [[FileSystemDoc alloc] init];
    [self configureLogicalHiddenOptionsForDoc: cancelledSecond];
    g_testCancelLoadingPanel = YES;
    ok = [cancelledSecond readFromFile: _fixtureRoot ofType: nil];
    g_testCancelLoadingPanel = NO;
    XCTAssertFalse(ok);
    NSString *destAfter = [fm destinationOfSymbolicLinkAtPath: linkPath error: NULL];
    XCTAssertEqualObjects(destAfter, destBefore);
    BOOL linkResolves = [fm fileExistsAtPath: linkPath];
    XCTAssertTrue(linkResolves);
    [cancelledSecond release];
    [destBefore release];
    [good release];
}

#pragma mark ----------------- model change tests -------------------

- (void) testModelChangeFactoriesMirrorSnapshotSemantics
{
    DIXNodeSnapshot *parent = [DIXNodeSnapshot placeholderWithNodeID: 10 parentID: 1 name: @"parent"];
    DIXNodeSnapshot *item = [DIXNodeSnapshot placeholderWithNodeID: 11 parentID: 10 name: @"item"];
    DIXNodeSnapshot *oldItem = [DIXNodeSnapshot placeholderWithNodeID: 12 parentID: 10 name: @"old"];
    DIXNodeSnapshot *newItem = [DIXNodeSnapshot placeholderWithNodeID: 13 parentID: 10 name: @"new"];
    DIXNodeSnapshot *otherParent = [DIXNodeSnapshot placeholderWithNodeID: 14 parentID: 1 name: @"other"];

    DIXModelChange *remove = [DIXModelChange removeChangeForItem: item parent: parent index: 3];
    XCTAssertEqual(remove.type, DIXModelChangeRemove);
    XCTAssertEqual(remove.itemID, item.nodeID);
    XCTAssertEqual(remove.parentID, parent.nodeID);
    XCTAssertEqual(remove.index, 3u);
    XCTAssertTrue(remove.item == item);
    XCTAssertTrue(remove.parent == parent);

    DIXModelChange *insert = [DIXModelChange insertChangeForItem: item parent: parent index: 2];
    XCTAssertEqual(insert.type, DIXModelChangeInsert);
    XCTAssertEqual(insert.index, 2u);

    DIXModelChange *replace = [DIXModelChange replaceChangeForOldItem: oldItem newItem: newItem parent: parent index: 1];
    XCTAssertEqual(replace.type, DIXModelChangeReplace);
    XCTAssertEqual(replace.oldItemID, oldItem.nodeID);
    XCTAssertEqual(replace.newItemID, newItem.nodeID);
    XCTAssertEqual(replace.itemID, newItem.nodeID);
    XCTAssertTrue(replace.oldItem == oldItem);
    XCTAssertTrue(replace.newItem == newItem);
    XCTAssertTrue(replace.parent == parent);

    DIXModelChange *move = [DIXModelChange moveChangeForItem: item fromParent: parent index: 4 toParent: otherParent newIndex: 5];
    XCTAssertEqual(move.type, DIXModelChangeMove);
    XCTAssertEqual(move.itemID, item.nodeID);
    XCTAssertEqual(move.oldParentID, parent.nodeID);
    XCTAssertEqual(move.newParentID, otherParent.nodeID);
    XCTAssertTrue(move.item == item);
    XCTAssertTrue(move.parent == otherParent);
    XCTAssertTrue(move.newParent == otherParent);
    XCTAssertEqual(move.index, 4u);
    XCTAssertEqual(move.newIndex, 5u);

    DIXModelChange *reload = [DIXModelChange reloadChange];
    XCTAssertEqual(reload.type, DIXModelChangeReload);
    DIXModelChange *batch = [DIXModelChange batchChangeWithChanges: @[ remove, insert ]];
    XCTAssertEqual(batch.type, DIXModelChangeBatch);
    XCTAssertEqual([batch.changes count], 2u);
}

#pragma mark ----------------- retained fixture tests -------------------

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
        XCTAssertTrue(DIXTestWriteString([fullDir stringByAppendingPathComponent: name], @"content"));
        XCTAssertTrue(DIXTestWriteString([partialDir stringByAppendingPathComponent: name], @"content"));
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
    XCTAssertTrue(DIXTestWriteString(inside, @"x"));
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

- (void) testPreferenceChangePropagatesToOpenDocument
{
    FileSystemDoc *doc = [[[FileSystemDoc alloc] init] autorelease];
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

@end
