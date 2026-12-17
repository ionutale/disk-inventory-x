//
//  DIXTreeMapSnapshot.h
//  Disk Inventory X
//
//  Immutable, bounded tree-map snapshot descriptors built asynchronously by
//  DIXScanStore. Nodes reference immutable row snapshots; synthetic aggregate
//  children represent omitted children beyond the per-folder child cap.
//

#import <Foundation/Foundation.h>
#import "DIXScanStore.h"
#import "DIXNodeSnapshot.h"

extern const NSUInteger DIXTreeMapChildLimit;       // 4096
extern const NSUInteger DIXTreeMapMaxNodeCount;     // 50,000
extern const double DIXTreeMapMinimumNodeArea;      // 1.0 pt^2

@interface DIXTreeMapNode : NSObject
{
    DIXNodeSnapshot *_snapshot;
    unsigned long long _weight;
    NSArray *_children;
    DIXTreeMapNode *_parent; // non-retained (assign), root has nil parent
    DIXNodeID _rootID;
}

@property (nonatomic, readonly, retain) DIXNodeSnapshot *snapshot;
@property (nonatomic, readonly) unsigned long long weight;
@property (nonatomic, readonly, copy) NSArray<DIXTreeMapNode *> *children;
@property (nonatomic, readonly, assign) DIXTreeMapNode *parent;
@property (nonatomic, readonly) DIXNodeID rootID;
@property (nonatomic, readonly) BOOL isSynthetic;
@property (nonatomic, readonly) BOOL isAggregate;
@property (nonatomic, readonly) BOOL isPlaceholder;

- (instancetype)initWithSnapshot: (DIXNodeSnapshot *) snapshot
                          weight: (unsigned long long) weight
                        children: (NSArray<DIXTreeMapNode *> *) children
                          rootID: (DIXNodeID) rootID;

+ (instancetype)nodeWithSnapshot: (DIXNodeSnapshot *) snapshot
                          weight: (unsigned long long) weight
                        children: (NSArray<DIXTreeMapNode *> *) children
                          rootID: (DIXNodeID) rootID;

// Autoreleased array of nodes ordered root..self by walking the non-retained
// parent chain; stops at the top if the chain is broken.
- (NSArray<DIXTreeMapNode *> *) pathFromRoot;

@end

@interface DIXTreeMapSnapshot : NSObject
{
    DIXTreeMapNode *_rootNode;
    DIXNodeID _rootID;
    NSSize _boundsSize;
    NSDictionary *_nodesByID;
}

@property (nonatomic, readonly, retain) DIXTreeMapNode *rootNode;
@property (nonatomic, readonly) DIXNodeID rootID;
@property (nonatomic, readonly) NSSize boundsSize;
// Contains real nodes and free/other-space special nodes keyed by node ID;
// synthetic aggregate remainder nodes are excluded.
@property (nonatomic, readonly, copy) NSDictionary<NSNumber *, DIXTreeMapNode *> *nodesByID;

- (instancetype)initWithRootNode: (DIXTreeMapNode *) rootNode
                          rootID: (DIXNodeID) rootID
                      boundsSize: (NSSize) boundsSize
                      nodesByID: (NSDictionary<NSNumber *, DIXTreeMapNode *> *) nodesByID;

- (DIXTreeMapNode *)nodeForNodeID: (DIXNodeID) nodeID;

@end
