//
//  FSItemChange.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

@class FSItem;

extern NSString * const FSItemChangeKey;

typedef NS_ENUM(NSInteger, FSItemChangeType)
{
    FSItemChangeRemove = 0,
    FSItemChangeInsert,
    FSItemChangeReplace,
    FSItemChangeMove,
    FSItemChangeReload,
    FSItemChangeBatch
};

@interface FSItemChange : NSObject
{
    FSItemChangeType _type;
    FSItem *_parent;
    FSItem *_item;
    FSItem *_oldItem;
    FSItem *_newItem;
    FSItem *_oldParent;
    FSItem *_newParent;
    NSUInteger _index;
    NSUInteger _newIndex;
    NSArray *_changes;
}

@property (nonatomic, assign) FSItemChangeType type;
@property (nonatomic, retain) FSItem *parent;
@property (nonatomic, retain) FSItem *item;
@property (nonatomic, retain) FSItem *oldItem;
@property (nonatomic, retain) FSItem *newItem;
@property (nonatomic, retain) FSItem *oldParent;
@property (nonatomic, retain) FSItem *newParent;
@property (nonatomic, assign) NSUInteger index;
@property (nonatomic, assign) NSUInteger newIndex;
@property (nonatomic, retain) NSArray *changes;

+ (FSItemChange *) removeChangeForItem: (FSItem *) item
                                parent: (FSItem *) parent
                                 index: (NSUInteger) index;
+ (FSItemChange *) replaceChangeForOldItem: (FSItem *) oldItem
                                   newItem: (FSItem *) newItem
                                    parent: (FSItem *) parent
                                     index: (NSUInteger) index;
+ (FSItemChange *) moveChangeForItem: (FSItem *) item
                          fromParent: (FSItem *) oldParent
                               index: (NSUInteger) index
                            toParent: (FSItem *) newParent
                            newIndex: (NSUInteger) newIndex;
+ (FSItemChange *) reloadChange;
+ (FSItemChange *) batchChangeWithChanges: (NSArray *) changes;

@end
