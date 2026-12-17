//
//  DIXTreeMapSnapshot.m
//  Disk Inventory X
//

#import "DIXTreeMapSnapshot.h"

const NSUInteger DIXTreeMapChildLimit = 4096;
const NSUInteger DIXTreeMapMaxNodeCount = 50000;
const double DIXTreeMapMinimumNodeArea = 1.0;

@implementation DIXTreeMapNode

@synthesize snapshot = _snapshot;
@synthesize weight = _weight;
@synthesize children = _children;
@synthesize parent = _parent;
@synthesize rootID = _rootID;

- (instancetype) initWithSnapshot: (DIXNodeSnapshot *) snapshot
                          weight: (unsigned long long) weight
                        children: (NSArray<DIXTreeMapNode *> *) children
                          rootID: (DIXNodeID) rootID
{
    self = [super init];
    if ( self != nil )
    {
        _snapshot = [snapshot retain];
        _weight = weight;
        _children = children != nil ? [children copy] : [[NSArray alloc] init];
        _parent = nil;
        _rootID = rootID;
    }
    return self;
}

+ (instancetype) nodeWithSnapshot: (DIXNodeSnapshot *) snapshot
                          weight: (unsigned long long) weight
                        children: (NSArray<DIXTreeMapNode *> *) children
                          rootID: (DIXNodeID) rootID
{
    return [[[self alloc] initWithSnapshot: snapshot weight: weight children: children rootID: rootID] autorelease];
}

- (void) dealloc
{
    [_snapshot release];
    [_children release];
    [super dealloc];
}

- (BOOL) isSynthetic
{
    return _snapshot == nil || _snapshot.type != DIXNodeTypeFile;
}

- (BOOL) isAggregate
{
    return _snapshot != nil && _snapshot.type == DIXNodeTypeAggregate;
}

- (BOOL) isPlaceholder
{
    return _snapshot != nil && _snapshot.type == DIXNodeTypePlaceholder;
}

- (void) dix_setParent: (DIXTreeMapNode *) parent
{
    _parent = parent;
}

- (NSArray<DIXTreeMapNode *> *) pathFromRoot
{
    NSMutableArray<DIXTreeMapNode *> *reversePath = [NSMutableArray array];
    DIXTreeMapNode *node = self;
    while ( node != nil )
    {
        [reversePath addObject: node];
        node = node->_parent;
    }
    NSMutableArray<DIXTreeMapNode *> *path = [NSMutableArray arrayWithCapacity: [reversePath count]];
    for ( NSInteger i = (NSInteger)[reversePath count] - 1; i >= 0; i-- )
        [path addObject: [reversePath objectAtIndex: (NSUInteger)i]];
    return path;
}

@end

@implementation DIXTreeMapSnapshot

@synthesize rootNode = _rootNode;
@synthesize rootID = _rootID;
@synthesize boundsSize = _boundsSize;
@synthesize nodesByID = _nodesByID;

- (instancetype) initWithRootNode: (DIXTreeMapNode *) rootNode
                          rootID: (DIXNodeID) rootID
                      boundsSize: (NSSize) boundsSize
                      nodesByID: (NSDictionary<NSNumber *, DIXTreeMapNode *> *) nodesByID
{
    self = [super init];
    if ( self != nil )
    {
        _rootNode = [rootNode retain];
        _rootID = rootID;
        _boundsSize = boundsSize;
        _nodesByID = nodesByID != nil ? [nodesByID copy] : [[NSDictionary alloc] init];
    }
    return self;
}

- (void) dealloc
{
    [_rootNode release];
    [_nodesByID release];
    [super dealloc];
}

- (DIXTreeMapNode *) nodeForNodeID: (DIXNodeID) nodeID
{
    return [_nodesByID objectForKey: [NSNumber numberWithLongLong: nodeID]];
}

@end
