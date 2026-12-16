//
//  DIXModelChange.m
//  Disk Inventory X
//

#import "DIXModelChange.h"
#import "DIXNodeSnapshot.h"

NSString * const DIXModelChangeKey = @"DIXModelChange";

@implementation DIXModelChange
@synthesize type = _type;
@synthesize parentID = _parentID;
@synthesize itemID = _itemID;
@synthesize oldItemID = _oldItemID;
@synthesize newItemID = _newItemID;
@synthesize oldParentID = _oldParentID;
@synthesize newParentID = _newParentID;
@synthesize parent = _parent;
@synthesize item = _item;
@synthesize oldItem = _oldItem;
@synthesize newItem = _newItem;
@synthesize oldParent = _oldParent;
@synthesize newParent = _newParent;
@synthesize index = _index;
@synthesize newIndex = _newIndex;
@synthesize changes = _changes;

- (void) dealloc
{
    [_parent release];
    [_item release];
    [_oldItem release];
    [_newItem release];
    [_oldParent release];
    [_newParent release];
    [_changes release];
    [super dealloc];
}

+ (DIXModelChange *) removeChangeForItem: (DIXNodeSnapshot *) item
                                  parent: (DIXNodeSnapshot *) parent
                                   index: (NSUInteger) index
{
    DIXModelChange *change = [[[DIXModelChange alloc] init] autorelease];
    change.type = DIXModelChangeRemove;
    change.item = item;
    change.parent = parent;
    change.itemID = item.nodeID;
    change.parentID = parent.nodeID;
    change.index = index;
    return change;
}

+ (DIXModelChange *) insertChangeForItem: (DIXNodeSnapshot *) item
                                  parent: (DIXNodeSnapshot *) parent
                                   index: (NSUInteger) index
{
    DIXModelChange *change = [[[DIXModelChange alloc] init] autorelease];
    change.type = DIXModelChangeInsert;
    change.item = item;
    change.parent = parent;
    change.itemID = item.nodeID;
    change.parentID = parent.nodeID;
    change.index = index;
    return change;
}

+ (DIXModelChange *) replaceChangeForOldItem: (DIXNodeSnapshot *) oldItem
                                     newItem: (DIXNodeSnapshot *) newItem
                                      parent: (DIXNodeSnapshot *) parent
                                       index: (NSUInteger) index
{
    DIXModelChange *change = [[[DIXModelChange alloc] init] autorelease];
    change.type = DIXModelChangeReplace;
    change.oldItem = oldItem;
    change.newItem = newItem;
    change.item = newItem;
    change.parent = parent;
    change.oldItemID = oldItem.nodeID;
    change.newItemID = newItem.nodeID;
    change.itemID = newItem.nodeID;
    change.parentID = parent.nodeID;
    change.index = index;
    return change;
}

+ (DIXModelChange *) moveChangeForItem: (DIXNodeSnapshot *) item
                            fromParent: (DIXNodeSnapshot *) oldParent
                                 index: (NSUInteger) index
                              toParent: (DIXNodeSnapshot *) newParent
                              newIndex: (NSUInteger) newIndex
{
    DIXModelChange *change = [[[DIXModelChange alloc] init] autorelease];
    change.type = DIXModelChangeMove;
    change.item = item;
    change.newItem = item;
    change.oldParent = oldParent;
    change.newParent = newParent;
    change.parent = newParent;
    change.itemID = item.nodeID;
    change.oldItemID = item.nodeID;
    change.newItemID = item.nodeID;
    change.oldParentID = oldParent.nodeID;
    change.newParentID = newParent.nodeID;
    change.parentID = newParent.nodeID;
    change.index = index;
    change.newIndex = newIndex;
    return change;
}

+ (DIXModelChange *) reloadChange
{
    DIXModelChange *change = [[[DIXModelChange alloc] init] autorelease];
    change.type = DIXModelChangeReload;
    return change;
}

+ (DIXModelChange *) batchChangeWithChanges: (NSArray<DIXModelChange *> *) changes
{
    DIXModelChange *change = [[[DIXModelChange alloc] init] autorelease];
    change.type = DIXModelChangeBatch;
    change.changes = changes;
    return change;
}

@end
