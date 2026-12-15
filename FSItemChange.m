//
//  FSItemChange.m
//  Disk Inventory X
//

#import "FSItemChange.h"
#import "FSItem.h"

NSString * const FSItemChangeKey = @"FSItemChange";

@implementation FSItemChange
@synthesize type = _type;
@synthesize parent = _parent;
@synthesize item = _item;
@synthesize oldItem = _oldItem;
@synthesize newItem = _newItem;
@synthesize oldParent = _oldParent;
@synthesize newParent = _newParent;
@synthesize index = _index;
@synthesize newIndex = _newIndex;

- (void) dealloc
{
    [_parent release];
    [_item release];
    [_oldItem release];
    [_newItem release];
    [_oldParent release];
    [_newParent release];
    [super dealloc];
}

+ (FSItemChange *) removeChangeForItem: (FSItem *) item
                                parent: (FSItem *) parent
                                 index: (NSUInteger) index
{
    FSItemChange *change = [[[FSItemChange alloc] init] autorelease];
    change.type = FSItemChangeRemove;
    change.item = item;
    change.parent = parent;
    change.index = index;
    return change;
}

+ (FSItemChange *) replaceChangeForOldItem: (FSItem *) oldItem
                                   newItem: (FSItem *) newItem
                                    parent: (FSItem *) parent
                                     index: (NSUInteger) index
{
    FSItemChange *change = [[[FSItemChange alloc] init] autorelease];
    change.type = FSItemChangeReplace;
    change.oldItem = oldItem;
    change.newItem = newItem;
    change.item = newItem;
    change.parent = parent;
    change.index = index;
    return change;
}

+ (FSItemChange *) moveChangeForItem: (FSItem *) item
                          fromParent: (FSItem *) oldParent
                               index: (NSUInteger) index
                            toParent: (FSItem *) newParent
                            newIndex: (NSUInteger) newIndex
{
    FSItemChange *change = [[[FSItemChange alloc] init] autorelease];
    change.type = FSItemChangeMove;
    change.item = item;
    change.oldParent = oldParent;
    change.newParent = newParent;
    change.parent = newParent;
    change.index = index;
    change.newIndex = newIndex;
    return change;
}

+ (FSItemChange *) reloadChange
{
    FSItemChange *change = [[[FSItemChange alloc] init] autorelease];
    change.type = FSItemChangeReload;
    return change;
}

@end
