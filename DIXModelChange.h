//
//  DIXModelChange.h
//  Disk Inventory X
//
//  ID/snapshot based change descriptor replacing FSItemChange for the
//  SQLite-backed document model. Notifications still use
//  FSItemsChangedNotification; userInfo carries the change under
//  DIXModelChangeKey.
//

#import <Foundation/Foundation.h>
#import "DIXScanStore.h"

@class DIXNodeSnapshot;

extern NSString * const DIXModelChangeKey;

typedef NS_ENUM(NSInteger, DIXModelChangeType)
{
    DIXModelChangeRemove = 0,
    DIXModelChangeInsert,
    DIXModelChangeReplace,
    DIXModelChangeMove,
    DIXModelChangeReload,
    DIXModelChangeBatch
};

@interface DIXModelChange : NSObject
{
    DIXModelChangeType _type;
    DIXNodeID _parentID;
    DIXNodeID _itemID;
    DIXNodeID _oldItemID;
    DIXNodeID _newItemID;
    DIXNodeID _oldParentID;
    DIXNodeID _newParentID;
    DIXNodeSnapshot *_parent;
    DIXNodeSnapshot *_item;
    DIXNodeSnapshot *_oldItem;
    DIXNodeSnapshot *_newItem;
    DIXNodeSnapshot *_oldParent;
    DIXNodeSnapshot *_newParent;
    NSUInteger _index;
    NSUInteger _newIndex;
    NSArray *_changes;
}

@property (nonatomic, assign) DIXModelChangeType type;
@property (nonatomic, assign) DIXNodeID parentID;
@property (nonatomic, assign) DIXNodeID itemID;
@property (nonatomic, assign) DIXNodeID oldItemID;
@property (nonatomic, assign) DIXNodeID newItemID;
@property (nonatomic, assign) DIXNodeID oldParentID;
@property (nonatomic, assign) DIXNodeID newParentID;
@property (nonatomic, retain) DIXNodeSnapshot *parent;
@property (nonatomic, retain) DIXNodeSnapshot *item;
@property (nonatomic, retain) DIXNodeSnapshot *oldItem;
@property (nonatomic, retain) DIXNodeSnapshot *newItem;
@property (nonatomic, retain) DIXNodeSnapshot *oldParent;
@property (nonatomic, retain) DIXNodeSnapshot *newParent;
@property (nonatomic, assign) NSUInteger index;
@property (nonatomic, assign) NSUInteger newIndex;
@property (nonatomic, retain) NSArray<DIXModelChange *> *changes;

+ (DIXModelChange *) removeChangeForItem: (DIXNodeSnapshot *) item
                                  parent: (DIXNodeSnapshot *) parent
                                   index: (NSUInteger) index;
+ (DIXModelChange *) insertChangeForItem: (DIXNodeSnapshot *) item
                                  parent: (DIXNodeSnapshot *) parent
                                   index: (NSUInteger) index;
+ (DIXModelChange *) replaceChangeForOldItem: (DIXNodeSnapshot *) oldItem
                                     newItem: (DIXNodeSnapshot *) newItem
                                      parent: (DIXNodeSnapshot *) parent
                                       index: (NSUInteger) index;
+ (DIXModelChange *) moveChangeForItem: (DIXNodeSnapshot *) item
                            fromParent: (DIXNodeSnapshot *) oldParent
                                 index: (NSUInteger) index
                              toParent: (DIXNodeSnapshot *) newParent
                              newIndex: (NSUInteger) newIndex;
+ (DIXModelChange *) reloadChange;
+ (DIXModelChange *) batchChangeWithChanges: (NSArray<DIXModelChange *> *) changes;

@end
