//
//  FileKindStatistic.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

@class FSItem;

// Holds eager counts/sizes for files of one kind. Item collections are
// materialized on demand by FileSystemDoc so scans do not retain every item.
@interface FileKindStatistic : NSObject
{
    NSString *_kindName;
	unsigned long long _size;
    NSUInteger _fileCount;
}

- (id) initWithItem: (FSItem*) item;
// Async store value constructor (`fileCount` is also exposed via the legacy
// `fileCount` getter below).
- (instancetype) initWithKindName: (NSString *) kindName
                        fileCount: (NSUInteger) fileCount
                             size: (unsigned long long) size;

- (void) addItem: (FSItem* )item;
- (void) removeItem: (FSItem* )item;

- (NSString*) kindName;
- (NSString*) description;

- (unsigned) fileCount;		//# of files of this kind
- (unsigned long long) size; //sum of sizes of files of this kind

- (NSComparisonResult) compareSizeDescendingly: (FileKindStatistic*) other;

@end
