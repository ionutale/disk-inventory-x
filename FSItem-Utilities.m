//
//  FSItem-Utilities.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on 19.11.04.
//
//  Copyright (C) 2004 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import "FSItem.h"
#import "FSItem-Utilities.h"

@implementation FSItem(Utilities)

- (unsigned) deepFileCountIncludingPackages: (BOOL) lookInPackages
{
	if ( [self isSpecialItem] )
		return 0;
	
	unsigned deepChildCount = 0;
	NSMutableArray *stack = [NSMutableArray arrayWithObject: self];
	
	while ( [stack count] > 0 )
	{
		FSItem *item = [stack lastObject];
		[stack removeLastObject];
		
		for ( unsigned i = 0; i < [item childCount]; i++ )
		{
			FSItem *child = [item childAtIndex: i];
			
			if ( [child isFolder] )
			{
				if ( lookInPackages || ![item isPackage] )
					[stack addObject: child];
			}
			else
				deepChildCount++;
		}
	}
	
	return deepChildCount;
}

- (FSItem*) findItemByAbsolutePath: (NSString*) path allowAncestors: (BOOL) allowAncestors
{
	NSString *myPath = [self path];
	
	if ( [path isEqualToString: myPath] )
		return self;

	NSString *relativePath = nil;
	if ( [myPath isEqualToString: NSOpenStepRootDirectory()] )
	{
		if ( ![path hasPrefix: @"/"] )
			return nil;
		if ( [path isEqualToString: @"/"] )
			return self;
		relativePath = [path substringFromIndex: 1];
	}
	else
	{
		// compare path components, not raw string prefixes: /foo/bar must not match /foo/barbaz
		if ( [path length] <= [myPath length] || ![path hasPrefix: myPath] )
			return nil;
		if ( [path characterAtIndex: [myPath length]] != '/' )
			return nil;
		relativePath = [path substringFromIndex: [myPath length] + 1];
	}
	
	if ( [relativePath length] == 0 )
		return self;
	
	return [self findItemByRelativePath: relativePath allowAncestors: allowAncestors];
}

- (FSItem*) findItemByRelativePath: (NSString*) path allowAncestors: (BOOL) allowAncestors
{
	if ( [path length] == 0 )
		return self;
	else
		return [self findChildByRelativePathComponents: [path pathComponents] allowAncestors: allowAncestors];
}

- (FSItem*) findChildByRelativePathComponents: (NSArray*) pathComponents allowAncestors: (BOOL) allowAncestors
{
	NSAssert( [pathComponents count] > 0, @"path must contain at least 1 component" );
	
	FSItem *parent = self;
	FSItem *child = nil;
	NSEnumerator *pathEnum = [pathComponents objectEnumerator];
	NSString *name;
	while( (name = [pathEnum nextObject]) != nil )
	{
		NSEnumerator *childEnum = [parent childEnumerator];
		//find child by name
		while ( (child = [childEnum nextObject]) != nil && ![[child name] isEqualToString: name] );
		
		if ( child == nil )
		{	//not found
			return allowAncestors ? parent : nil;
		}

		parent = child;
	}
	
	return child;
}

- (NSArray*) fsItemPath	//path from root to self
{
	return [self fsItemPathFromAncestor: nil];
}

//path from a specific ancestor to self as FSItems: <ancestor><child1><child2><self>
- (NSArray*) fsItemPathFromAncestor: (FSItem*) ancestor
{
	NSMutableArray *pathToSelf = [NSMutableArray array];
	
	FSItem *item = self;
	do
	{
		[pathToSelf insertObject: item atIndex: 0];
		
		item = [item parent];
	}
	while ( item != nil && item != ancestor );
	
	NSAssert( item == ancestor, @"the given item is no ancestor of self" );

	//finally add the ancestor to the array
	if ( item != nil )
		[pathToSelf insertObject: item atIndex: 0];
	
	return pathToSelf;
}

//return YES if receiver is a descendant of ancestor
- (BOOL) isDescendantOf: (FSItem*) ancestor
{
	FSItem *aParent = self;
	
	do
	{
		aParent = [aParent parent];
	}
	while ( aParent != nil && aParent != ancestor );
	
	return aParent != nil;
}

@end
