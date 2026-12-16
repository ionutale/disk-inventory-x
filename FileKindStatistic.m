//
//  FileKindStatistic.m
//  Disk Inventory X
//

#import "FileKindStatistic.h"
#import "FSItem.h"

@implementation FileKindStatistic

- (id) initWithItem: (FSItem*) item
{
    self = [super init];
    if ( self != nil )
    {
        _kindName = [[item kindName] retain];
        _size = [item sizeValue];
        _fileCount = 1;
    }
    return self;
}

- (instancetype) initWithKindName: (NSString *) kindName
                        fileCount: (NSUInteger) fileCount
                             size: (unsigned long long) size
{
    self = [super init];
    if ( self != nil )
    {
        _kindName = [kindName copy] ?: [@"" retain];
        _fileCount = fileCount;
        _size = size;
    }
    return self;
}

- (void) dealloc
{
    [_kindName release];
    [super dealloc];
}

- (void) addItem: (FSItem* )item
{
    _fileCount++;
    _size += [item sizeValue];
}

- (void) removeItem: (FSItem* )item
{
    unsigned long long itemSize = [item sizeValue];
    if ( _fileCount > 0 )
        _fileCount--;
    if ( _size >= itemSize )
        _size -= itemSize;
    else
        _size = 0;
}

- (NSString*) description
{
    return [[self kindName] stringByAppendingFormat: @" {%lu files; %.1f kB}", (unsigned long)[self fileCount], (float) [self size]/1024]; 
}

- (NSString*) kindName
{
    return _kindName;
}

- (unsigned) fileCount
{
	return (unsigned)_fileCount;
}

- (unsigned long long) size
{
	return _size;
}

//compare the size descendingly
- (NSComparisonResult) compareSizeDescendingly: (FileKindStatistic*) other
{
	UInt64 mySize = [self size];
	UInt64 otherSize = [other size];
	
	//we want the sorting to be descending
	if ( mySize < otherSize )
		return NSOrderedDescending;
	if ( mySize > otherSize )
		return NSOrderedAscending;
	
	//if both object have the same size, order by their names
	return [[self kindName] compare: [other kindName] options: NSNumericSearch];
}

@end
