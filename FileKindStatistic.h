//
//  FileKindStatistic.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

// Holds counts/sizes for files of one kind.
@interface FileKindStatistic : NSObject
{
    NSString *_kindName;
	unsigned long long _size;
    NSUInteger _fileCount;
}

- (instancetype) initWithKindName: (NSString *) kindName
                        fileCount: (NSUInteger) fileCount
                             size: (unsigned long long) size;

- (NSString*) kindName;
- (NSString*) description;

- (unsigned) fileCount;		//# of files of this kind
- (unsigned long long) size; //sum of sizes of files of this kind

- (NSComparisonResult) compareSizeDescendingly: (FileKindStatistic*) other;

@end
