//
//  FSItemIndex.h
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

#import <Cocoa/Cocoa.h>
#import "FSItem.h"
#import "FileSystemDoc.h"

typedef enum
{
	FSItemIndexName = 1,
	FSItemIndexKind = 2,
	FSItemIndexPath = 4,
	FSItemIndexAll = 0xffff
} FSItemIndexType;

@class FSItemIndexEntry;
// Immutable search record built on the main thread so background indexing never
// touches live FSItem lazy caches or weak parent chains.
@interface FSItemIndexEntry : NSObject
{
    FSItem *_item;
    NSString *_displayName;
    NSString *_displayPath;
    NSString *_kindName;
}
@property (nonatomic, retain) FSItem *item;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *displayPath;
@property (nonatomic, copy) NSString *kindName;
+ (id) entryWithItem: (FSItem *) item
         displayName: (NSString *) displayName
         displayPath: (NSString *) displayPath
            kindName: (NSString *) kindName;
@end

//this class let search FSItems by their display names, kinds and path
//(I implemented this with SearchKit, but it is so damn slow that I replaced it with
//a stupid simple but still faster implementation)
@interface FSItemIndex : NSObject
{
	NSMutableDictionary *_displayNameIndex;
	NSMutableDictionary *_displayFolderIndex;
	NSDictionary *_kindStatistics;
    NSMutableDictionary *_kindItemsByName;
    id _itemProvider;
	
/*	NSMutableDictionary *_indexedItems;
	
	SKIndexRef _kindNameIndex;
	SKIndexRef _displayNameIndex;
	SKSearchGroupRef _searchGroupAll;
	*/
}

- (id) initWithKindStatistics: (NSDictionary*) kindStatistics;
- (id) initWithKindStatistics: (NSDictionary*) kindStatistics itemProvider: (id) itemProvider;

- (void) addItem: (FSItem*) item;
- (void) addEntry: (FSItemIndexEntry *) entry;
- (void) addItemsFromArray: (NSArray*) items;
- (void) addItemsFromArray: (NSArray*) items cancelChecker: (BOOL (^)(void)) shouldCancel;
- (void) addEntriesFromArray: (NSArray *) entries cancelChecker: (BOOL (^)(void)) shouldCancel;

- (NSArray*) searchItems: (NSString*) searchString inIndex: (FSItemIndexType) indexesToSearch;

@end
