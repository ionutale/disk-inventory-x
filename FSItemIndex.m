//
//  FSItemIndex.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on 01.04.05.
//
//  Copyright (C) 2005 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import "FSItemIndex.h"

@interface NSMutableDictionary(Indexing)
- (void) addObject: (id) object forTerm: (id) term; 
- (NSArray*) objectsForTerm: (id) term; 
@end

@implementation NSMutableDictionary(Indexing)

- (void) addObject: (id) object forTerm: (id) term
{
	NSMutableArray *objects = [self objectForKey: term];
	if ( objects == nil )
	{
		objects = [[NSMutableArray alloc] initWithObjects: &object count: 1];
		[self setObject: objects forKey: term];
		[objects release];
	}
	else
		[objects addObject: object];
}

- (NSArray*) objectsForTerm: (id) term
{
	return [self objectForKey: term];
}

@end

@implementation FSItemIndexEntry
@synthesize item = _item;
@synthesize displayName = _displayName;
@synthesize displayPath = _displayPath;
@synthesize kindName = _kindName;

+ (id) entryWithItem: (FSItem *) item
         displayName: (NSString *) displayName
         displayPath: (NSString *) displayPath
            kindName: (NSString *) kindName
{
    FSItemIndexEntry *entry = [[[FSItemIndexEntry alloc] init] autorelease];
    entry.item = item;
    entry.displayName = displayName ?: @"";
    entry.displayPath = displayPath ?: @"";
    entry.kindName = kindName ?: @"";
    return entry;
}

- (void) dealloc
{
    [_item release];
    [_displayName release];
    [_displayPath release];
    [_kindName release];
    [super dealloc];
}
@end

@interface FSItemIndex(Privat)
/*
- (SKIndexRef) createIndexWithName: (NSString*) indexName;
- (FSItem*) itemForDocument: (SKDocumentRef) document;
*/
@end

@implementation FSItemIndex

- (id) initWithKindStatistics: (NSDictionary*) kindStatistics;
{
    return [self initWithKindStatistics: kindStatistics itemProvider: nil];
}

- (id) initWithKindStatistics: (NSDictionary*) kindStatistics itemProvider: (id) itemProvider;
{
	self = [super init];
	
	_displayNameIndex = [[NSMutableDictionary alloc] init];
	_displayFolderIndex = [[NSMutableDictionary alloc] init];
	_kindItemsByName = [[NSMutableDictionary alloc] init];
	_kindStatistics = [kindStatistics retain];
    _itemProvider = itemProvider;
	
/*	_indexedItems = [[NSMutableDictionary alloc] init];
	
	//create indexes
	_displayNameIndex = [self createIndexWithName: @"DisplayNameIndex"];
	_kindNameIndex = [self createIndexWithName: @"KindNameIndex"];
	
	//create search groups
	SKIndexRef indexArray[2];
    indexArray[0] = _displayNameIndex;
    indexArray[1] = _kindNameIndex;
	
    CFArrayRef searchArray = CFArrayCreate( kCFAllocatorDefault, (void *)indexArray, 2, &kCFTypeArrayCallBacks );
	_searchGroupAll = SKSearchGroupCreate( searchArray );
	CFRelease( searchArray );
*/	
	return self;
}

- (void) dealloc
{
	[_kindStatistics release];
	[_displayNameIndex release];
	[_displayFolderIndex release];
    [_kindItemsByName release];
	
/*	CFRelease( _searchGroupAll );	
	CFRelease( _displayNameIndex );
	CFRelease( _kindNameIndex );
	[_indexedItems release];
*/	
	[super dealloc];
}

- (void) addEntry: (FSItemIndexEntry *) entry
{
    FSItem *item = entry.item;
    if ( item == nil )
        return;
    NSString *displayName = entry.displayName ?: @"";
    NSString *displayPath = entry.displayPath ?: @"";
    NSString *kind = entry.kindName ?: @"";
    [_displayNameIndex addObject: item forTerm: [displayName lowercaseString]];
    [_displayFolderIndex addObject: item forTerm: [displayPath lowercaseString]];
    if ( [kind length] > 0 )
    {
        NSMutableArray *kindItems = [_kindItemsByName objectForKey: kind];
        if ( kindItems == nil )
        {
            kindItems = [[NSMutableArray alloc] init];
            [_kindItemsByName setObject: kindItems forKey: kind];
            [kindItems release];
        }
        [kindItems addObject: item];
    }
}

- (void) addItem: (FSItem*) item
{
    if ( item == nil )
        return;
    FSItemIndexEntry *entry = [FSItemIndexEntry entryWithItem: item
                                                  displayName: [item searchDisplayName]
                                                  displayPath: [item path]
                                                     kindName: [item kindName]];
    [self addEntry: entry];
}

- (void) addItemsFromArray: (NSArray*) items
{
    [self addItemsFromArray: items cancelChecker: nil];
}

- (void) addItemsFromArray: (NSArray*) items cancelChecker: (BOOL (^)(void)) shouldCancel
{
	unsigned int i = (unsigned int)[items count];
	
	NSAutoreleasePool *localPool = (i > 200) ? [[NSAutoreleasePool alloc] init] : nil;
	
	unsigned poolLoopCount = 0;
	
	while ( i-- )
	{
        if ( shouldCancel != nil && (poolLoopCount % 32) == 0 && shouldCancel() )
            break;
		[self addItem: [items objectAtIndex: i]];
		
		poolLoopCount++;
		if ( poolLoopCount > 200 )
		{
			poolLoopCount = 0;
			[localPool release];
			localPool = [[NSAutoreleasePool alloc] init];
		}
	}
	
	[localPool release];
}

- (void) addEntriesFromArray: (NSArray *) entries cancelChecker: (BOOL (^)(void)) shouldCancel
{
    NSUInteger count = [entries count];
    NSAutoreleasePool *localPool = (count > 200) ? [[NSAutoreleasePool alloc] init] : nil;
    unsigned poolLoopCount = 0;
    for ( NSUInteger i = 0; i < count; i++ )
    {
        if ( shouldCancel != nil && (poolLoopCount % 32) == 0 && shouldCancel() )
            break;
        [self addEntry: [entries objectAtIndex: i]];
        poolLoopCount++;
        if ( poolLoopCount > 200 )
        {
            poolLoopCount = 0;
            [localPool release];
            localPool = [[NSAutoreleasePool alloc] init];
        }
    }
    [localPool release];
}

- (NSArray*) searchItems: (NSString*) searchString inIndex: (FSItemIndexType) indexesToSearch
{
	searchString = [searchString lowercaseString];
	
	NSMutableSet *items = [NSMutableSet set];
	NSEnumerator *indexEnum;
	
	//search indexes
	struct _indexTag {
		NSMutableDictionary* index; FSItemIndexType indexType;
	}
	indexes[] = { { _displayNameIndex, FSItemIndexName },
				  { _displayFolderIndex, FSItemIndexPath }
				};
	
	unsigned i;
	for ( i = 0; i < sizeof(indexes)/sizeof(indexes[0]); i++ )
	{
		if ( ( indexes[i].indexType & indexesToSearch ) != 0 )
		{
			indexEnum = [indexes[i].index keyEnumerator];
			NSString *term;	
			while ( (term = [indexEnum nextObject]) != nil )
			{
				if ( [term rangeOfString: searchString].location != NSNotFound )
					[items addObjectsFromArray: [indexes[i].index objectsForTerm: term]];
			}
		}
	}
	
	//search kinds
	if ( ( indexesToSearch & FSItemIndexKind ) != 0 )
	{
        if ( _kindItemsByName != nil && [_kindItemsByName count] > 0 )
        {
            for ( NSString *kind in _kindItemsByName )
            {
                if ( [kind rangeOfString: searchString options: NSCaseInsensitiveSearch].location != NSNotFound )
                    [items addObjectsFromArray: [_kindItemsByName objectForKey: kind]];
            }
        }
        else
        {
            indexEnum = [_kindStatistics objectEnumerator];
            FileKindStatistic *stat;	
            while ( (stat = [indexEnum nextObject]) != nil )
            {
                if ( [[stat kindName] rangeOfString: searchString options: NSCaseInsensitiveSearch].location != NSNotFound )
                {
                    if ( [_itemProvider respondsToSelector: @selector(itemsForKind:)] )
                    {
                        NSSet *kindItems = [_itemProvider itemsForKind: [stat kindName]];
                        if ( kindItems != nil )
                            [items unionSet: kindItems];
                    }
                }
            }
        }
	}

	return [items allObjects];
	
/*	
	//before a search, flush index
	SKIndexFlush( _displayNameIndex );
	SKIndexFlush( _kindNameIndex );
	
	LOG( @"search for '%@' in indexes:", searchString );
	LOG( @"   name index: %i documents, %i terms", SKIndexGetDocumentCount(_displayNameIndex), SKIndexGetMaximumTermID(_displayNameIndex) );
	LOG( @"   kind index: %i documents, %i terms", SKIndexGetDocumentCount(_kindNameIndex), SKIndexGetMaximumTermID(_kindNameIndex) );

	//perform search
	// The function has a problem with a too large value like INT_MAX (or INT_MAX -1) for "inMaxFoundDocuments".
	// You'll get the error "malloc_zone_malloc: argument too large" or your app even crashes (EXC_BAD_ACCESS)
	// (let's see how this will change with Tiger...).

    SKSearchResultsRef searchResults
        = SKSearchResultsCreateWithQuery( _searchGroupAll,	// the search group
										  (CFStringRef) searchString, //our query
										  kSKSearchPrefixRanked,	// the kind of search
										  1000000, //1 million;  the maximum number of results
										  NULL,				// context, may be null
										  NULL);			// callback function for hit testing during searching, may be NULL
	
	//get the number of documents found by the query
	CFIndex resultCount = SKSearchResultsGetCount( searchResults );
	LOG( @"%i items found", resultCount );
	
	//get all documents in one turn
	SKDocumentRef *docArray = malloc( sizeof(SKDocumentRef) * resultCount );
    
	//retrieve document in result set
    resultCount = SKSearchResultsGetInfoInRange(searchResults,	// the search result set
												CFRangeMake(0, resultCount), // which results we're interested in seeing
												docArray,		// an array of SKDocumentRef
												NULL,			// An array of indexes in which the found docouments reside, may be NULL
												NULL);			// an array of scores
	
	
	NSMutableArray *items = [NSMutableArray arrayWithCapacity: resultCount];

    // iterate over the results
    int i;
    for ( i =0 ; i < resultCount; i++)
	{
        SKDocumentRef hit = docArray[i];

		[items addObject: [self itemForDocument: hit]];
    }
	
	free( docArray );
	
    //the search result seems to contain copies of the documents in the indexes as you get unexpected result
	//if the result is released before you access the documents in it
    CFRelease(searchResults);
	
	return items;
 */
}

@end

@implementation FSItemIndex(Privat)
/*
- (SKIndexRef) createIndexWithName: (NSString*) indexName
{
	CFMutableDataRef indexData = CFDataCreateMutable( kCFAllocatorDefault, 0 );
	
	SKIndexRef index = SKIndexCreateWithMutableData( indexData,	// data object where to store the index
													 (CFStringRef) indexName,		// a name for the index (this may be nil)
													 kSKIndexInverted,				// the type of index
													 NULL );						// and our index attributes dictionary (may be NULL)

	CFRelease( indexData );
	
	return index;
}

- (FSItem*) itemForDocument: (SKDocumentRef) document
{
	NSString *name = (NSString*) SKDocumentGetName( document );
	NSAssert( ![NSString isEmptyString: name], @"can't get name of SearchKit document" );
	
	FSItem *item = [_indexedItems objectForKey: name];
	NSAssert1( item != nil, @"FSItem object for name '%@' does not exist in set of indexed items", name );
	
	return item;
}
*/
@end

