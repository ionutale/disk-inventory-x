#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import "FSItem.h"
#import "FSItem-Utilities.h"
#import "FileSystemDoc.h"
#import "FSItemIndex.h"
#import "NSURL-Extensions.h"

@interface FSItem (TestPrivate)
- (id) initWithURL: (NSURL *) url parent: (FSItem *) parent setKindString: (BOOL) setKindString usePhysicalSize: (BOOL) usePhysicalSize;
@end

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

    XCTAssertNotNil(a);
    XCTAssertNotNil(b);
    XCTAssertNotNil(top);
    XCTAssertNotNil(pkg);
    XCTAssertNotNil(plist);
    XCTAssertNotNil(link);
    XCTAssertNotNil(unicode);
    XCTAssertNotNil(hidden);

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
    XCTAssertTrue([[stat items] containsObject: a]);
    XCTAssertTrue([[stat items] containsObject: top]);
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

    [sub retain];
    NSURL *originalURL = [[sub fileURL] retain];
    NSURL *fakeNewURL = [[NSURL alloc] initFileURLWithPath: @"/nonexistent-trash-location/sub"];

    [doc itemMovedToTrash: sub originalURL: originalURL resultingURL: fakeNewURL];

    XCTAssertNil([self findRelativePath: @"sub" inItem: root]);
    unsigned afterCount = [stat fileCount];
    XCTAssertLessThan(afterCount, beforeCount);
    XCTAssertLessThan([stat size], beforeSize);
    XCTAssertFalse([[stat items] containsObject: a]);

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

    FSItemIndex *index = [[[FSItemIndex alloc] initWithKindStatistics: [doc kindStatistics]] autorelease];
    [index addItemsFromArray: items];

    NSArray *nameResults = [index searchItems: @"a.txt" inIndex: FSItemIndexName];
    XCTAssertTrue([nameResults containsObject: [self findRelativePath: @"sub/a.txt" inItem: root]]);
    NSArray *pathResults = [index searchItems: @"sub" inIndex: FSItemIndexPath];
    XCTAssertTrue([pathResults containsObject: [self findRelativePath: @"sub/b.txt" inItem: root]]);
    NSArray *allResults = [index searchItems: @"txt" inIndex: FSItemIndexAll];
    XCTAssertFalse([allResults count] == 0);
}

@end
