//
//  FSItem.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on Mon Sep 29 2003.
//
//  Copyright (C) 2003 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

//

#import "FSItem.h"
#import <dispatch/dispatch.h>
#import "NSURL-Extensions.h"
#import "NTFilePasteboardSource.h"

//for debugging and logging purposes
unsigned g_fileCount;
unsigned g_folderCount;
static unsigned g_packageCheckCount = 0;

//global cache for kind names
NSMutableDictionary *g_kindNameDictionary = nil;
//bounded shared cache for standard icons keyed by kind + icon size
static NSCache *g_sharedIconCache = nil;
NSString * const FSItemIconCacheDidUpdateNotification = @"FSItemIconCacheDidUpdate";

//exceptions
NSString* FSItemLoadingCanceledException = @"FSItemLoadingCanceledException";
NSString* FSItemLoadingFailedException = @"FSItemLoadingFailedException";

enum
{
    FSItemFlagDirectory = 1 << 0,
    FSItemFlagPackage = 1 << 1,
    FSItemFlagInaccessible = 1 << 2
};


@implementation NSString (ComparisonAdditions)
- (NSComparisonResult) compareAsFilesystemName: (NSString*) other
{
	return [self compare: other options: (NSNumericSearch | NSCaseInsensitiveSearch)];
}
@end

//================ interface FSItem(Private) ======================================================

@interface FSItem(Private)

- (id) initWithURL: (NSURL*)url
			 parent: (FSItem*) parent
	  setKindString: (BOOL) setKindString
	usePhysicalSize: (BOOL) usePhysicalSize;

- (void) setParent: (FSItem*) parent;
- (void) onParentDealloc;

- (NSComparisonResult) compareSizeDescendingly: (FSItem*) other; //compares sizes

- (void) loadChildrenAndSetKindStrings: (BOOL) setKindStrings
					   usePhysicalSize: (BOOL) usePhysicalSize;

- (void) setSize: (NSNumber*) size;
- (void) setSizeValue: (unsigned long long) size;

- (void) loadFileSizesFromURL: (NSURL*) url;

- (void) childChanged: (FSItem*) child oldSize: (unsigned long long) oldSize newSize: (unsigned long long) newSize;

@end

@interface FSItem ()
- (void) setKindStringFromUTI: (NSString*) uti fallbackURL: (NSURL*) url;
- (void) setKindNameString: (NSString*) kindName;
- (void) invalidateCachedPathsRecursively;
@end

//================ implementation FSItem ======================================================

@implementation FSItem

+ (void) initialize
{
	//instantiate the dictionaries for global kind names cache
	g_kindNameDictionary = [[NSMutableDictionary alloc] init];
    g_sharedIconCache = [[NSCache alloc] init];
    [g_sharedIconCache setCountLimit: 512];
    [g_sharedIconCache setName: @"FSItemStandardIcons"];
}

- (id) initWithPath: (NSString *) path
{
    self = [super init];
    
    NSURL * url = [[[NSURL alloc] initFileURLWithPath:path] autorelease];
    
    return [self initWithURL:url];
}

- (id) initWithURL: (NSURL *) url
{
    self = [super init];
    
    _type = FileFolderItem;
    
    // for the root item we keep the full path in _name; "path" and "name" derive from it
    NSString *path = [url path];
    _name = [path copy];
    
    BOOL isDirectory = [url isDirectory];
    if ( isDirectory )
    {
        _flags |= FSItemFlagDirectory;
        if ( [url isPackage] )
            _flags |= FSItemFlagPackage;
        _childs = [[NSMutableArray alloc] init];
    }
    else
    {
        [self loadFileSizesFromURL: url];
        _sizeValue = _logicalSize;
    }
    
    _parent = nil; //we are the root item
    
    return self;
}

- (id) initAsOtherSpaceItemForParent: (FSItem*) parent
{
    self = [super init];
	
	_type = OtherSpaceItem;
	
	_parent = parent; //weak reference
	
	//NSString* hashString = [[parent path] stringByAppendingString: @"/OtherSpace"];
	//_hash = [hashString hash];
	
	[self recalculateSize: NO updateParent: NO];
	
	return self;
}

- (id) initAsFreeSpaceItemForParent: (FSItem*) parent
{
    self = [super init];
	
	_type = FreeSpaceItem;
	
	_parent = parent;
	
	//NSString* hashString = [[parent path] stringByAppendingString: @"/FreeSpace"];
	//_hash = [hashString hash];
	
	[self recalculateSize: NO updateParent: NO];
	
	return self;
}

- (id) delegate
{
	return [self root]->_delegate;
}

- (void) setDelegate: (id) delegate
{
	_delegate = delegate; //no retain
}

- (void) dealloc
{
	if ( _childs != nil )
	{
		[_childs makeObjectsPerformSelector: @selector(onParentDealloc)];
		[_childs release];
	}
	
    [_name release];
    [_kindName release];
    [_displayName release];
    [_fileURL release];
	[_size release];
	[_icons release];
	[_customIcon release];
    
    //_parent and _delegate no release!
	
    [super dealloc];
}

- (FSItemType) type
{
	return _type;
}

- (BOOL) isSpecialItem
{
	return _type != FileFolderItem;
}

- (NSURL *) fileURL
{
	if ( ![self isSpecialItem] )
	{
		// the URL is only created when actually needed (e.g. for the selected item or the info panel)
		// to avoid keeping an NSURL (and its resource value cache) for every file and folder in memory
		if ( _fileURL == nil )
			_fileURL = [[NSURL alloc] initFileURLWithPath: [self path]];
		
		return _fileURL;
	}
	else
		return [[self root] fileURL];
}

- (void) setFileURL: (NSURL*) url
{
	NSAssert( ![self isSpecialItem], @"free and other space items don't habe a NTFileDesc object");
	
	[url retain];
	[_fileURL release];
	_fileURL = url;
	[_displayName release];
	_displayName = nil;
    if ( _name != nil && ![_name isAbsolutePath] && [url path] != nil )
    {
        NSString *newName = [[[url path] lastPathComponent] copy];
        if ( newName != nil )
        {
            [_name release];
            _name = newName;
        }
    }
    @synchronized( self )
    {
        [_customIcon release];
        _customIcon = nil;
        _flags &= ~(1 << 3);
    }
    if ( _childs != nil )
    {
        for ( FSItem *child in _childs )
            [child invalidateCachedPathsRecursively];
    }
}

- (void) invalidateCachedPathsRecursively
{
    [_fileURL release];
    _fileURL = nil;
    [_displayName release];
    _displayName = nil;
    if ( _childs != nil )
    {
        for ( FSItem *child in _childs )
            [child invalidateCachedPathsRecursively];
    }
}

/*- (unsigned) hash
{
	if ( _hash == 0 )
		_hash = [[self path] hash];
	
    return _hash;
}
*/
- (BOOL) isEqual: (id) object
{
	//We don't check real equality here. This method is only intended to support NSSet.
    return object == self;
	//a better (but slower) version is:
	/*
	FSItem *item = object;
    return [item isKindOfClass: [FSItem class]]
			&& [self type] == [item type]
			&& [[self fileDesc] isEqualToDesc: [item fileDesc]];
	*/
}

- (NSString *) description
{
	switch ( [self type] )
	{
		case FileFolderItem:
			return [[self fileURL] description];
		case FreeSpaceItem:
			return @"FreeSpaceItem";
		case OtherSpaceItem:
			return @"OtherSpaceItem";
	}
	
	NSAssert( NO, @"unknown item type" );
	return @"";		
}

- (FSItem*) parent
{
    return _parent;
}

- (FSItem*) root
{
    if ( [self isRoot] )
        return self;
    else
        return [[self parent] root];
}

- (BOOL) isRoot
{
    return _parent == nil;
}

- (BOOL) isFolder
{
	if ( ![self isSpecialItem] )
	{
		return (_flags & FSItemFlagDirectory) != 0;
	}
	else
		return NO;
}

- (BOOL) isPackage
{
	if ( ![self isSpecialItem] )
		return (_flags & FSItemFlagPackage) != 0;
	else
		return NO;
}

- (BOOL)isAlias
{
	if ( ![self isSpecialItem] )
	{
		return [[self fileURL] isAliasOrSymbolicLink];
	}
	else
		return NO;
}

- (BOOL) exists
{
	return [[self fileURL] stillExists];
}

- (BOOL) isInaccessible
{
    return (_flags & FSItemFlagInaccessible) != 0;
}

- (void) setInaccessible: (BOOL) inaccessible
{
    if ( inaccessible )
        _flags |= FSItemFlagInaccessible;
    else
        _flags &= ~FSItemFlagInaccessible;
}

- (NSImage*) iconWithSize: (unsigned) iconSize
{
	//items for free space and other space don't have an icon
	if ( [self isSpecialItem] )
		return nil;

    NSNumber *sizeKey = [NSNumber numberWithUnsignedInt: iconSize];
    @synchronized( self )
    {
        if ( _customIcon != nil )
            return _customIcon;
        if ( (_flags & (1 << 3)) == 0 ) // custom-icon check started
        {
            _flags |= (1 << 3);
            NSString *pathCopy = [[self path] copy];
            dispatch_async( dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool
                {
                    NSURL *url = [NSURL fileURLWithPath: pathCopy];
                    id customIcon = nil;
                    [url getResourceValue: &customIcon forKey: NSURLCustomIconKey error: NULL];
                    BOOL found = [customIcon isKindOfClass: [NSImage class]];
                    if ( found )
                    {
                        @synchronized( self )
                        {
                            if ( _customIcon == nil )
                            {
                                _customIcon = [customIcon retain];
                                if ( _icons == nil )
                                    _icons = [[NSMutableDictionary alloc] init];
                                [_icons setObject: _customIcon forKey: sizeKey];
                            }
                        }
                        dispatch_async( dispatch_get_main_queue(), ^{
                            [[NSNotificationCenter defaultCenter] postNotificationName: FSItemIconCacheDidUpdateNotification
                                                                                object: self];
                        });
                    }
                    [pathCopy release];
                }
            });
        }
    }

    NSString *kind = [self kindName];
    if ( kind == nil )
        kind = [self isFolder] ? @"folder" : @"document";
    NSString *cacheKey = [NSString stringWithFormat: @"%@|%u", kind, iconSize];
    NSImage *icon = [g_sharedIconCache objectForKey: cacheKey];
    if ( icon != nil )
        return icon;

    NSImage *workspaceIcon = [[NSWorkspace sharedWorkspace] iconForFile: [self path]];
    if ( workspaceIcon != nil )
    {
        icon = [[workspaceIcon copy] autorelease];
        [icon setSize: NSMakeSize(iconSize, iconSize)];
        [g_sharedIconCache setObject: icon forKey: cacheKey];
    }
    return icon;
}

#pragma mark -----------------child handlers-----------------------

- (NSEnumerator *) childEnumerator
{
	if ( ![self isSpecialItem] )
		return [_childs objectEnumerator];
	else
		return nil;
}

- (FSItem*) childAtIndex: (unsigned) index
{
	if ( ![self isSpecialItem] )
		return [_childs objectAtIndex: index];
	else
		return nil;
}

- (unsigned) childCount
{
	if ( ![self isSpecialItem] )
		return [_childs count];
	else
		return 0;
}

- (NSUInteger) indexOfChild: (FSItem*) child
{
    if ( [self isSpecialItem] || child == nil )
        return NSNotFound;
    return [_childs indexOfObjectIdenticalTo: child];
}

- (void) removeChild: (FSItem*) child updateParent: (BOOL) updateParent
{
	NSAssert( ![self isSpecialItem], @"removeChild is illegal call for special item" );
	
	NSUInteger index = [_childs indexOfObjectIdenticalTo: child];
	if ( index != NSNotFound )
	{
		unsigned long long myOldSize = [self sizeValue];
		unsigned long long myNewSize = myOldSize - [child sizeValue];
		
		[self setSizeValue: myNewSize];
		
		[_childs removeObjectAtIndex: index];
        child->_parent = nil;
        child->_delegate = nil;
		
		if ( updateParent && ![self isRoot] )
			[[self parent] childChanged: self oldSize: myOldSize newSize: myNewSize];
	}
}

- (void) insertChild: (FSItem*) newChild updateParent: (BOOL) updateParent
{
	unsigned long long myOldSize = [self sizeValue];
	
	[newChild setParent: self];
	
	//insert child sorted by size
	[_childs insertObject: newChild inArraySortedUsingSelector: @selector(compareSizeDescendingly:)];
	
	[self setSizeValue: [self sizeValue] + [newChild sizeValue]];
	
	if ( updateParent && ![self isRoot] )
		[[self parent] childChanged: self oldSize: myOldSize newSize: [self sizeValue]];
}

- (void) replaceChild: (FSItem*) oldChild
			 withItem: (FSItem*) newChild
		 updateParent: (BOOL) updateParent
{
	if ( oldChild != newChild )
	{
		unsigned long long myOldSize = [self sizeValue];
		
		[self removeChild: oldChild updateParent: NO];
		[self insertChild: newChild updateParent: NO];
		
		if ( updateParent && ![self isRoot] )
			[[self parent] childChanged: self oldSize: myOldSize newSize: [self sizeValue]];
	}
}

//if this is a folder, load all containing files
- (void) loadChildren
{
	BOOL usePhysicalSize = NO;
	
	id delegate = [self delegate];
	if ( [delegate respondsToSelector: @selector(fsItemShouldUsePhysicalFileSize:)] )
		usePhysicalSize = [delegate fsItemShouldUsePhysicalFileSize: self];
	
	//use new optimized version of loadChilds
	[self loadChildrenAndSetKindStrings: YES
						usePhysicalSize: usePhysicalSize];
	
	LOG (@"package check count: %d", g_packageCheckCount);
}

#pragma mark -----------------sizes-----------------------

- (NSNumber*) size
{
	if ( _size == nil )
		//_size = [[NSNumber alloc] initWithUnsignedLongLong: [[self fileDesc] size]];
		_size = [[NSNumber alloc] initWithUnsignedLongLong: _sizeValue];
	
    return _size;
}

- (unsigned long long) sizeValue
{
	return _sizeValue;
}

- (void) recalculateOwnSize: (BOOL) usePhysicalSize
{
	UInt64 size = 0;
	
	switch ( [self type] )
	{
		case FileFolderItem:
			if ( [self isFolder] )
			{
				unsigned i = (unsigned)[_childs count];
				while ( i-- )
					size += [[_childs objectAtIndex: i] sizeValue];
				
				[_childs sortUsingSelector: @selector(compareSizeDescendingly:)];
			}
			else
			{
				//File
				size = usePhysicalSize ? _physicalSize : _logicalSize;
			}
			break;
			
		case FreeSpaceItem:
            {
                NSNumber *freeSpace = [[self fileURL] getCachedNumberValue: NSURLVolumeAvailableCapacityKey];
                size = freeSpace == nil ? 0 : [freeSpace unsignedLongLongValue];
            }
			break;
			
		case OtherSpaceItem:
            {
                NSNumber *totalSpace = [[self fileURL] getCachedNumberValue: NSURLVolumeTotalCapacityKey];
                NSNumber *freeSpace = [[self fileURL] getCachedNumberValue: NSURLVolumeAvailableCapacityKey];

                UInt64 totalSpaceVal = totalSpace == nil ? 0 : [totalSpace unsignedLongLongValue];
                UInt64 freeSpaceVal = freeSpace == nil ? 0 : [freeSpace unsignedLongLongValue];

                //the root item must has finished calculating it's size, otherwise this doesn't work
                size = totalSpaceVal
                        - [[self root] sizeValue]
                        - freeSpaceVal;
            }
			break;
	}
	
	[self setSizeValue: size];
}

- (void) recalculateSize: (BOOL) usePhysicalSize updateParent: (BOOL) updateParent
{
	unsigned long long oldSize = [self sizeValue];
	
	if ( [self isSpecialItem] || ![self isFolder] )
	{
		[self recalculateOwnSize: usePhysicalSize];
	}
	else
	{
		// iterative post-order walk so very deep trees cannot overflow the stack
		NSMutableArray *stack = [NSMutableArray arrayWithObject: self];
		NSMutableArray *preOrder = [NSMutableArray array];
		
		while ( [stack count] > 0 )
		{
			FSItem *node = [stack lastObject];
			[stack removeLastObject];
			[preOrder addObject: node];
			
			if ( ![node isSpecialItem] && [node isFolder] )
			{
				for ( unsigned i = 0; i < [node->_childs count]; i++ )
					[stack addObject: [node->_childs objectAtIndex: i]];
			}
		}
		
		// reverse pre-order visits every child before its parent
		for ( FSItem *node in [preOrder reverseObjectEnumerator] )
			[node recalculateOwnSize: usePhysicalSize];
	}
	
	if ( updateParent && ![self isRoot])
		[[self parent] childChanged: self oldSize: oldSize newSize: [self sizeValue]];
}

//get display string for kind ("Application", "Simple Text Document", ...)
- (NSString *) kindName
{
	if ( ![self isSpecialItem] )
	{
	    if ( _kindName == nil )
			[self setKindString];
		
		return _kindName;
	}
	else
		return @"";
}

- (void) setKindNameString: (NSString*) kindName
{
    if ( _kindName != kindName )
    {
        [kindName retain];
        [_kindName release];
        _kindName = kindName;
    }
}

- (void) setKindStringFromUTI: (NSString*) uti fallbackURL: (NSURL*) url
{
    if ( uti != nil )
    {
        NSString *cachedKindName = nil;
        @synchronized( g_kindNameDictionary )
        {
            cachedKindName = [[g_kindNameDictionary objectForKey: uti] retain];
        }
        if ( cachedKindName != nil )
        {
            [self setKindNameString: cachedKindName];
            [cachedKindName release];
            return;
        }
        
        NSString *kindName = (NSString*) UTTypeCopyDescription((CFStringRef)uti); // retained (+1)
        if ( kindName != nil )
        {
            @synchronized( g_kindNameDictionary )
            {
                [g_kindNameDictionary setObject: kindName forKey: uti];
            }
            [self setKindNameString: kindName];
            [kindName release];
            return;
        }
    }
    
    // fall back to the localized type description provided by the file system
    NSString *kindName = url != nil ? [url getStringValue: NSURLLocalizedTypeDescriptionKey] : nil;
    if ( kindName == nil )
        kindName = [[self fileURL] getStringValue: NSURLLocalizedTypeDescriptionKey];
    
    [self setKindNameString: kindName];
}

- (void) setKindString
{
	BOOL ignoreCreatorCode = NO;
	
	id delegate = [self delegate];
	if ( [delegate respondsToSelector: @selector(fsItemShouldIgnoreCreatorCode:)] )
		ignoreCreatorCode = [delegate fsItemShouldIgnoreCreatorCode: self];
	
	NSURL *url = [self fileURL];
	[self setKindStringFromUTI: [url UTI] fallbackURL: url];
}

//determines the kind of the file/folder as it is shown in the Finder's get info dialog.
//This routine tries to associate certain file criteria (type, creator, extension, ..)
//with the kind names so it can determine the kind name for similar files without asking
//the finder again and again.
- (void) setKindStringIncludingChildren: (BOOL) includingChildren
{
/*
    BOOL askLSCopyKindStringForTypeInfo = NO; //will be set to YES if file has type, creator or extension
	
	if ( [fileDesc isVolume] )
		kindNameKey = @".Volume";
	else if ( [self isAlias] )
		kindNameKey = @".Alias";
	else if (type != kLSUnknownType || creator != kLSUnknownCreator)
	{
		askLSCopyKindStringForTypeInfo = YES;
		kindNameKey = [[NSMutableString alloc] init];
		
		if (type != kLSUnknownType)
		{
			NSString *typeString = [[NSString alloc] initWithBytes:&type length:sizeof(OSType) encoding:NSMacOSRomanStringEncoding];
			[kindNameKey appendFormat:@"T:%@ ", typeString];
			[typeString release];
		}
		if (creator != kLSUnknownCreator)
		{
			NSString *creatorString = [[NSString alloc] initWithBytes:&creator length:sizeof(OSType) encoding:NSMacOSRomanStringEncoding];
			[kindNameKey appendFormat:@"C:%@ ", creatorString];
			[creatorString release];
		}
		
		if (extension)
			[kindNameKey appendString: extension];
	}
	else if ( [fileDesc isDirectory] && ( extension == nil || ![fileDesc isPackage] ) ) //regular folder (no package)
		kindNameKey = @".Folder";
	else if ( extension != nil )
	{
		askLSCopyKindStringForTypeInfo = YES;
		kindNameKey = [extension retain];
	}
	else if ( [fileDesc isExecutableBitSet] )
		kindNameKey = @".UnixExecutable";
	else
		kindNameKey = @".unknown";
	
	if ( g_kindNameDictionary == nil )
		g_kindNameDictionary = [[NSMutableDictionary alloc] init];
	
	NSString *kindName = [g_kindNameDictionary objectForKey: kindNameKey];
	
	if ( kindName != nil )
		[[self fileDesc] setKindString: kindName];
	else
	{
		if ( askLSCopyKindStringForTypeInfo )
			LSCopyKindStringForTypeInfo( type, creator, (CFStringRef)extension, (CFStringRef*) &kindName);	// kindName is retained
		
		if ( kindName == nil )
			kindName = [[fileDesc kindString] retain];
		
		if ( kindName != nil )
		{
			//remember kind name for similar files
			[g_kindNameDictionary setObject: kindName forKey: kindNameKey];Re: DiskInventory X is not compatible with MacOS Catalina (10.15)
			
			[fileDesc setKindString: kindName];
			[kindName release];
		}
		else
			LOG( @"couldn't get kind name for '%@'; will use default kind", [self path]);
	}
	
	[kindNameKey release];
 */
    NSURL *url = [self fileURL];
    [self setKindStringFromUTI: [url UTI] fallbackURL: url];
    
    //let our childs do the same
	if ( includingChildren && [self isFolder] )
	{
		unsigned i = [self childCount];
		while ( i-- )
			[[self childAtIndex: i] setKindStringIncludingChildren: YES];
	}
}

- (NSString *) name
{
	switch ( [self type] )
	{
		case FileFolderItem:
			if ( [self isRoot] )
				return [[self fileURL] cachedName];
			return _name;
		case FreeSpaceItem:
			return @"FreeSpaceItem";
		case OtherSpaceItem:
			return @"OtherSpaceItem";
	}
	
	NSAssert( NO, @"unknown item type" );
	return @"";
}

- (NSString *) path
{
	if ( ![self isSpecialItem] )
	{
		if ( [self isRoot] ) 
			return _name;
		else
		{
			//parent path + "/" + name
			return [[[self parent] path] stringByAppendingPathComponent: [self name]];
		}
	}
	else
		return [self name];
}

- (NSString *) folderName
{
	if ( ![self isSpecialItem] )
	{
		FSItem *parent = [self parent];
		if ( parent == nil )
			return [[self path] stringByDeletingLastPathComponent];
		else
			return [parent path];
	}
	else
		return @"";
}

//display string for name (with or without extension; localized file names)
- (NSString *) searchDisplayName
{
    if ( _displayName != nil )
        return _displayName;
    return _name != nil ? _name : @"";
}

- (NSString *) displayName
{
	switch ( [self type] )
	{
		case FileFolderItem:
        {
            if ( _displayName == nil )
            {
                NSURL *url = [NSURL fileURLWithPath: [self path]];
                NSString *name = [url getStringValue: NSURLLocalizedNameKey];
                if ( name == nil )
                    name = [self name];
                if ( name == nil )
                    name = @"";
                _displayName = [name copy];
            }
			return _displayName;
        }
		case FreeSpaceItem:
			return NSLocalizedString( @"free space on drive", @"" );
		case OtherSpaceItem:
			return NSLocalizedString( @"space occupied by other files and folders", @"" );
	}
	
	NSAssert( NO, @"unknown item type" );
	return @"";
}

- (NSString *) displayFolderName
{
	if ( ![self isSpecialItem] )
	{
		FSItem *parent = [self parent];
		if ( parent != nil )
			return [[parent displayFolderName] stringByAppendingPathComponent: [parent displayName]];
		else
			return @"";
	}
	else
		return @"";
}

- (NSString *) displayPath
{
	if ( ![self isSpecialItem] )
		return [[self displayFolderName] stringByAppendingPathComponent: [self displayName]];
	else
		return [self displayName];
}

#pragma mark -----------------comparison helpers-----------------------

- (NSComparisonResult) compareSize: (FSItem*) other
{
	//if just one of the 2 FSItems (self xor other) is a special item, then the special item is considered to be
	//smaller (so the special items are at the end of the child array)
	if ( [self isSpecialItem] ^ [other isSpecialItem] )
		return NSOrderedDescending;
	
	UInt64 mySize = [self sizeValue];
	UInt64 otherSize = [other sizeValue];
	
	if ( mySize > otherSize )
		return NSOrderedDescending;
	if ( mySize < otherSize )
		return NSOrderedAscending;
	
	//if both FSItems have the same size, order by their names
	//(we don't use displayName here as this may result in a call to "LSCopyDisplayNameForRef")
	return [[self name] compareAsFilesystemName: [other name]];
}

- (NSComparisonResult) compareDisplayName: (FSItem*) other
{
	return [[self displayName] compareAsFilesystemName: [other displayName]];
}

#pragma mark -----------------pasteboard support-----------------------

- (NSArray<NSPasteboardType>*) supportedPasteboardTypes
{
	NSMutableArray<NSPasteboardType> *types = [NSMutableArray arrayWithObjects: NSFilenamesPboardType,
                                                                                NSStringPboardType,
                                                                                NSFileContentsPboardType,
                                                                                nil ];

    NSString * uti = [[self fileURL] cachedUTI];

#define TESTTYPE( test, type ) if ( [uti isEqualToString:(NSString*)test] ) [types addObject: type]

	TESTTYPE( kUTTypeRTF, NSRTFPboardType );
	TESTTYPE( kUTTypeRTFD, NSRTFDPboardType );
	TESTTYPE( kUTTypeHTML, NSHTMLPboardType );
	TESTTYPE( kUTTypePDF, NSPDFPboardType );

#undef TESTTYPE
    
    // add TIFF is this is an image
    if ( UTTypeConformsTo((__bridge CFStringRef)uti, kUTTypeImage) )
        [types addObject: NSTIFFPboardType];

	return types;
}

- (BOOL) supportsPasteboardType: (NSString*) type
{
	NSString * uti = [[self fileURL] cachedUTI];
	
	//this if clause is derived from the code in NTFilePasteboardSource's "- (NSArray*)pasteboardTypes:(NSArray *)types"
	return [type isEqualToString: NSFilenamesPboardType]
			|| [type isEqualToString: NSStringPboardType]
			|| [type isEqualToString: NSFileContentsPboardType]
			|| ([type isEqualToString: NSTIFFPboardType] && UTTypeConformsTo((__bridge CFStringRef)uti, kUTTypeImage))
			|| ([type isEqualToString: NSRTFPboardType] && [uti isEqualToString:(__bridge NSString*)kUTTypeRTF])
			|| ([type isEqualToString: NSRTFDPboardType] && [uti isEqualToString:(__bridge NSString*)kUTTypeFlatRTFD])
			|| ([type isEqualToString: NSHTMLPboardType] && [uti isEqualToString:(__bridge NSString*)NSHTMLPboardType])
			|| ([type isEqualToString: NSPDFPboardType] && [uti isEqualToString:(__bridge NSString*)NSPDFPboardType]);
}

- (void) writeToPasteboard: (NSPasteboard*) pboard
{
	//[NTFilePasteboardSource file: [self fileDesc] toPasteboard: pboard types: [NTFilePasteboardSource defaultTypes]];
	//[NTFilePasteboardSource file: [self fileDesc] toPasteboard: pboard types: [self supportedPasteboardTypes]];
	
	[pboard declareTypes:[self supportedPasteboardTypes] owner:self];
	
	//NSString *path = [[self fileURL] path];
	//NSAssert( [pboard setPropertyList:[NSArray arrayWithObject: path] forType:NSFilenamesPboardType], @"can't set pasteboard data (NSFilenamesPboardType)" );
	//NSAssert( [pboard setString:path forType:NSStringPboardType], @"can't set pasteboard data (NSStringPboardType)" );
}

- (void) writeToPasteboard: (NSPasteboard*) pasteboard withTypes: (NSArray*) types
{
	[NTFilePasteboardSource file: [self fileURL] toPasteboard: pasteboard types: types];
}

- (void)pasteboard:(NSPasteboard *)pboard provideDataForType:(NSString *)type
{
	LOG( @"entering FSItem.pasteboard:provideDataForType: %@", type )
	
    NSURL *url = [self fileURL];
    NSString *path = [url cachedPath];
    NSString * uti = [url cachedUTI];

	if ([type isEqualToString:NSFilenamesPboardType])
	{
		NSArray* pathsArray = [NSArray arrayWithObject: path];
		
		[pboard setPropertyList:pathsArray forType:NSFilenamesPboardType];
	}
	else if ([type isEqualToString:NSStringPboardType])
	{
		// set the path
		[pboard setString:path forType:NSStringPboardType];
	}
	else if ([type isEqualToString:NSFileContentsPboardType])
	{
		// write the contents
		[pboard writeFileContents:path];
	}
    else if ([type isEqualToString:NSTIFFPboardType])
    {
        if ([uti isEqualToString: (__bridge NSString *)kUTTypeTIFF])
            [pboard setData:[NSData dataWithContentsOfFile:[url path]] forType:NSTIFFPboardType];
        else if ( UTTypeConformsTo((__bridge CFStringRef)uti, kUTTypeImage) )
        {
            // open the image and return TIFFRepresentation
            NSImage *image = [[[NSImage alloc] initWithContentsOfFile:[url path]] autorelease];

            if (image)
            {
                NSData* data = [image TIFFRepresentation];

                if (data)
                    [pboard setData:data forType:NSTIFFPboardType];
            }
        }
    }
	else if ([type isEqualToString:NSRTFPboardType])
	{
		if ([uti isEqualToString:(__bridge NSString*)kUTTypeRTF])
			[pboard setData:[NSData dataWithContentsOfFile:path] forType:NSRTFPboardType];
	}
	else if ([type isEqualToString:NSRTFDPboardType])
	{
		if ([uti isEqualToString:(__bridge NSString*)kUTTypeFlatRTFD])
		{
			NSFileWrapper *tempRTFDData = [[[NSFileWrapper alloc] initWithPath:path] autorelease];
			[pboard setData:[tempRTFDData serializedRepresentation] forType:NSRTFDPboardType];
		}
	}
	else if ([type isEqualToString:NSHTMLPboardType])
	{
		if ([uti isEqualToString:(__bridge NSString*)kUTTypeHTML])
			[pboard setData:[NSData dataWithContentsOfFile:path] forType:NSHTMLPboardType];
	}
	else if ([type isEqualToString:NSPDFPboardType])
	{
		if ([uti isEqualToString:(__bridge NSString*)kUTTypePDF])
			[pboard setData:[NSData dataWithContentsOfFile:path] forType:NSPDFPboardType];
	}
	
	LOG( @"    exiting FSItem.pasteboard:provideDataForType: %@", type )
}

@end

//================ implementation FSItem(Private) ======================================================

@implementation FSItem(Private)

- (void) loadFileSizesFromURL: (NSURL*) url
{
    NSNumber *totalFileSize = [url getNumberValue: NSURLTotalFileSizeKey];
    NSNumber *fileSize = totalFileSize == nil ? [url getNumberValue: NSURLFileSizeKey] : nil;
    NSNumber *allocatedSize = [url getNumberValue: NSURLTotalFileAllocatedSizeKey];
    
    _logicalSize = totalFileSize != nil ? [totalFileSize unsignedLongLongValue]
                                       : (fileSize != nil ? [fileSize unsignedLongLongValue] : 0);
    
    NSNumber *physicalSize = allocatedSize != nil ? allocatedSize : totalFileSize;
    _physicalSize = physicalSize != nil ? [physicalSize unsignedLongLongValue] : _logicalSize;
}

- (id) initWithName: (NSString *) name
             parent: (FSItem *) parent
           isFolder: (BOOL) isFolder
          isPackage: (BOOL) isPackage
        logicalSize: (UInt64) logicalSize
       physicalSize: (UInt64) physicalSize
                uti: (NSString *) uti
     usePhysicalSize: (BOOL) usePhysicalSize
      setKindString: (BOOL) setKindString
{
    self = [super init];
    if ( self == nil )
        return nil;
    
    _type = FileFolderItem;
    _parent = parent;
    if ( parent != nil )
        [parent->_childs addObject: self];
    
    _name = [name copy];
    if ( isFolder )
    {
        _flags |= FSItemFlagDirectory;
        if ( isPackage )
            _flags |= FSItemFlagPackage;
        _childs = [[NSMutableArray<FSItem*> alloc] init];
    }
    else
    {
        _logicalSize = logicalSize;
        _physicalSize = physicalSize;
        _sizeValue = usePhysicalSize ? physicalSize : logicalSize;
    }
    
    if ( setKindString && uti != nil )
        [self setKindStringFromUTI: uti fallbackURL: nil];
    
    if ( isFolder )
        __atomic_add_fetch( &g_folderCount, 1, __ATOMIC_RELAXED );
    else
        __atomic_add_fetch( &g_fileCount, 1, __ATOMIC_RELAXED );
    
    return self;
}

- (id) initWithURL: (NSURL*)url
            parent: (FSItem*) parent
     setKindString: (BOOL) setKindString
   usePhysicalSize: (BOOL) usePhysicalSize
{
    self = [super init];
	
	_type = FileFolderItem;
    _parent = parent;	//no retain
    
    if ( parent != nil )
        [parent->_childs addObject: self];
    
    //_hash = 0;	//will be generated on demand (see FSItem.hash)
	
    // Only keep the data actually needed by the model; the URL itself is dropped after this
    // initializer so no per-item NSURL and resource value cache stays in memory.
    NSString *name = [url getStringValue: NSURLNameKey];
    if ( name == nil )
        name = [url lastPathComponent];
    _name = [name copy];
	
	BOOL isFolder = [url isDirectory];
    if ( isFolder )
    {
        _flags |= FSItemFlagDirectory;
        if ( [url isPackage] )
            _flags |= FSItemFlagPackage;
        _childs = [[NSMutableArray<FSItem*> alloc] init];
    }
    else
    {
        [self loadFileSizesFromURL: url];
        _sizeValue = usePhysicalSize ? _physicalSize : _logicalSize;
    }
	
	if ( setKindString )
		[self setKindStringFromUTI: [url UTI] fallbackURL: url];
	
    if ( isFolder )
		g_folderCount++;
    else
        g_fileCount++;
	
    return self;
}

- (void) setParent: (FSItem*) parent
{
    // A standalone root item stores its full path in _name. If it is being
    // inserted below a parent (e.g. after refreshing a subfolder), convert
    // that to the item's own name so path/name calculations remain correct.
    if ( parent != nil && _parent == nil && _name != nil && [_name isAbsolutePath] )
    {
        NSString *newName = [[_name lastPathComponent] copy];
        [_name release];
        _name = newName;
        [_displayName release];
        _displayName = nil;
        [_fileURL release];
        _fileURL = nil;
    }
    
	_parent = parent; //weak reference (parents owns us)
	
	_delegate = nil; //we use our parent's delegate
	
	//_hash = 0; //our hash is now invalid as it depends on the path
}

- (void) onParentDealloc
{
	_parent = nil;
}

- (void) loadChildrenAndSetKindStrings: (BOOL) setKindStrings
					   usePhysicalSize: (BOOL) usePhysicalSize
{
    if ( ![self isFolder] )
        return;
	
	id delegate = [self delegate];
	
    //should we cancel the loading?
    if ( [delegate respondsToSelector: @selector(fsItemEnteringFolder:)]
        && ![delegate fsItemEnteringFolder: self] )
    {
        [NSException raise: FSItemLoadingCanceledException format: @""];
    }

    [_childs release];
    _childs = [[NSMutableArray alloc] init];

    //should the kind strings of our childs should be set initially?
	//this an optimization
	if ( setKindStrings && ![self isRoot] )
	{
		if ( ![delegate respondsToSelector:@selector(fsItemShouldLookIntoPackages:)]
			|| ![delegate fsItemShouldLookIntoPackages: self] )
		{
			setKindStrings = ![self isPackage];
		}
	}
    
    NSArray<NSString*> *urlProperties = [NSArray<NSString*> arrayWithObjects:
                                        //NSURLLocalizedNameKey,
                                        NSURLNameKey,
                                        NSURLIsVolumeKey,
                                        NSURLIsPackageKey,
                                        NSURLIsDirectoryKey,
                                        //NSURLIsSymbolicLinkKey,
                                        NSURLTypeIdentifierKey,
                                        //NSURLLocalizedTypeDescriptionKey,
                                        NSURLTotalFileSizeKey,
                                        NSURLFileSizeKey,
                                        NSURLTotalFileAllocatedSizeKey,
                                        nil];

    // stack of directories (Path to directory currently beeing canned)
    NSMutableArray<FSItem*> *itemStack = [[NSMutableArray alloc] init];
    
    [itemStack addObject:self];
    
    NSURL *enumeratedURL = [self fileURL];
    NSDirectoryEnumerator *dirEnum = [[NSFileManager defaultManager] enumeratorAtURL: enumeratedURL
                                                          includingPropertiesForKeys: urlProperties
                                                                             options: 0//NSDirectoryEnumerationSkipsSubdirectoryDescendants
                                                                        errorHandler: ^(NSURL *url, NSError *error)
                                      {
                                          // Handle the error.
                                          // Return YES if the enumeration should continue after the error.
                                          LOG(@"error listing '%@': %@", [url path], error);
                                          // stop if there is a problem with the directory itself
                                          if ( [url isEqualToURL: enumeratedURL])
                                              return NO;
                                          else
                                              return YES;
                                      }
                                      ];
    NSUInteger lastEnumLevel = 1;
    BOOL lastItemWasDir = NO;
    FSItem *lastDirItem = nil;
    
    for ( NSURL *currentUrl in dirEnum)
    {
        if ( [dirEnum level] > lastEnumLevel )
        {
#ifdef DEBUG
            // we have entered a sub directory
            // we expect NSDirectoryEnumerator do do a "deep first" search, so:
            
            NSAssert(lastItemWasDir, @"if we are now one level deeper, the last item must have been a directory");
            NSAssert(lastDirItem == [[itemStack lastObject]->_childs lastObject], @"lastDirItem is supposed to be last item added as last child\n   last dir:            '%@'\n    last child:  '%@'",
                     [[lastDirItem fileURL] path], [[[[itemStack lastObject]->_childs lastObject] fileURL] path]);
            // level must be one deeper
            NSAssert( (lastEnumLevel +1) == [dirEnum level], @"not dived into dir?? current level: %lu, last level: %lu", lastEnumLevel, [dirEnum level]);
            
            NSURL *lastDirUrl = [lastDirItem fileURL];
            
            // "item" must be immediate child of "lastDir"
            NSAssert([currentUrl residesInDirectoryURL: lastDirUrl], @"current item is not child of last dir\n    current path: '%@'\n    current dir:  '%@'\n   last dir:            '%@'",
                     [currentUrl path],
                     [[currentUrl path] stringByDeletingLastPathComponent],
                     [lastDirUrl path]);
#endif
            [itemStack addObject: lastDirItem];
            
            //should we cancel the loading?
            if ( [delegate respondsToSelector: @selector(fsItemEnteringFolder:)]
                && ![delegate fsItemEnteringFolder: lastDirItem] )
            {
                [NSException raise: FSItemLoadingCanceledException format: @""];
            }
        }
        else if ([dirEnum level] < lastEnumLevel )
        {
            // level can be one or more steps higher
            NSUInteger levelsWalkedUp = lastEnumLevel - [dirEnum level];
            
            // walk n levels up
            for ( NSUInteger i = 0; i < levelsWalkedUp; i++ )
            {
                //should we cancel the loading?
                if ( [delegate respondsToSelector: @selector(fsItemExittingFolder:)]
                    && ![delegate fsItemExittingFolder: [itemStack lastObject]] )
                {
                    [NSException raise: FSItemLoadingCanceledException format: @""];
                }

                [itemStack removeLastObject];
            }
            
#ifdef DEBUG
            // .. and check whether the current url resides in that directory
            NSURL *directoryURLExpected = [[itemStack lastObject] fileURL];
            
            // "currentUrl" must be immediate child of "directoryURLExpected"
            NSAssert([currentUrl residesInDirectoryURL: directoryURLExpected], @"current item is not child of last dir\n    current path: '%@'\n    current dir:  '%@'\n   dir expected:            '%@'",
                     [currentUrl path],
                     [[currentUrl path] stringByDeletingLastPathComponent],
                     [directoryURLExpected path]);
#endif
        }
        else
        {
#ifdef DEBUG
            // "item" must be immediate child of current directory
            NSAssert([currentUrl residesInDirectoryURL: [[itemStack lastObject] fileURL]], @"current item is not child of last dir\n    current path: '%@'\n    current dir:  '%@'\n   last dir:            '%@'",
                     [currentUrl path],
                     [[currentUrl path] stringByDeletingLastPathComponent],
                     [[[itemStack lastObject] fileURL] path]);
#endif
        }
        
        FSItem *currentItem = [[FSItem alloc] initWithURL: currentUrl
                                                   parent: [itemStack lastObject]
                                            setKindString: setKindStrings
                                          usePhysicalSize: usePhysicalSize];
        
        if ( [currentUrl isFirmlink] )
        {
            // tests show that firmlinks are not followed by NSDirectoryEnumerator, but
            // Apple tends to change thinks so we tell the enumerator to not enter the directory
            [dirEnum skipDescendants];
            [currentItem loadChildrenAndSetKindStrings: setKindStrings
                                       usePhysicalSize: usePhysicalSize];
        }
        else if ( [currentUrl isVolume] )
        {
            // on 10.15 Beta 7 the mount point /System/Volume/data is followed,
            // although this should not be the case according to the docs
            [dirEnum skipDescendants];
        }
        
        lastItemWasDir = [currentItem isFolder];
        
        lastDirItem = lastItemWasDir ? currentItem : nil;
        
        lastEnumLevel = [dirEnum level];
        
        [currentItem release];
    }
 
    // signal exiting of remaining folders
    for ( FSItem * stackItem in [itemStack reverseObjectEnumerator] )
    {
        //should we cancel the loading?
        if ( [delegate respondsToSelector: @selector(fsItemExittingFolder:)]
            && ![delegate fsItemExittingFolder: stackItem] )
        {
            [NSException raise: FSItemLoadingCanceledException format: @""];
        }
     }
    
    [itemStack release];
    
	[self recalculateSize:usePhysicalSize updateParent:NO];
}

//compare the size of 2 FSItems
- (NSComparisonResult) compareSizeDescendingly: (FSItem*) other
{
	//flip result of compareSize:
	switch( [self compareSize: other] )
	{
		case NSOrderedDescending:
			return NSOrderedAscending;
		case NSOrderedAscending:
			return NSOrderedDescending;
		default:
			return NSOrderedSame;
	}
}

- (void) setSize: (NSNumber*) newSize
{
	NSParameterAssert( newSize != nil );
	
	if ( _size != newSize )
	{
		[_size release];
		_size = [newSize retain];
		
		_sizeValue = [_size unsignedLongLongValue];
	}
}

- (void) setSizeValue: (unsigned long long) newSize
{
	_sizeValue = newSize;
	[_size release];
	_size = nil;
}

- (void) childChanged: (FSItem*) child
			  oldSize: (unsigned long long) oldSize
			  newSize: (unsigned long long) newSize
{
	if ( oldSize == newSize )
		return;
	
	unsigned long long myOldSize = [self sizeValue];
	unsigned long long myNewSize = myOldSize - oldSize + newSize;
	
	//child will be released by "removeChild", so prevent it from beeing freed
	[[child retain] autorelease];
	
	//keep childs array sorted
	[self removeChild: child updateParent: NO];
	[self insertChild: child updateParent: NO];
	
	[self setSizeValue: myNewSize];
	
	if ( ![self isRoot] )
		[[self parent] childChanged: self oldSize: myOldSize newSize: myNewSize];
}

@end

