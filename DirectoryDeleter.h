//
//  DirectoryDeleter.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

typedef void (^DirectoryDeleterProgressBlock)(NSString *currentPath, unsigned long long deletedCount);

// Progress-capable, cancellable recursive deletion for destructive deletes
// (e.g. network volumes). Local Move to Trash continues to use the system trash API.
@interface DirectoryDeleter : NSObject
{
    NSURL *_url;
    NSCondition *_progressCondition;
    NSString *_currentPath;
    unsigned long long _deletedCount;
    unsigned long long _deletedBytes;
    int32_t _cancelled;
    BOOL _fullyDeleted;
}

- (id) initWithURL: (NSURL *) url;

- (void) requestCancel;
- (BOOL) isCancelled;

// Thread-safe snapshots for UI polling.
- (NSString *) currentPath;
- (unsigned long long) deletedCount;
- (unsigned long long) deletedBytes;
- (BOOL) fullyDeleted;

// Synchronous; call from a background thread. Returns YES only when the item
// was completely deleted. If cancelled or an error occurs, returns NO and
// leaves the item in place (partially deleted if some descendants were removed).
- (BOOL) deleteItemWithError: (NSError **) error;
- (BOOL) deleteItemWithError: (NSError **) error progressHandler: (DirectoryDeleterProgressBlock) handler;

@end
