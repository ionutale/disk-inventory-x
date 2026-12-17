//
//  FileKindsPopupController.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on 31.03.05.
//
//  Copyright (C) 2005 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

#import "FileKindsPopupController.h"
#import <TreeMapView/TMVCushionRenderer.h>
#import <TreeMapView/NSBitmapImageRep-CreationExtensions.h>


@implementation FileKindStatistic(AllKinds)
- (BOOL) isAllFileKindsItem
{
	return ![self isKindOfClass: [FileKindStatistic class]];
}
@end

@implementation NSDictionary(AllKinds)
- (BOOL) isAllFileKindsItem
{
	return ![self isKindOfClass: [FileKindStatistic class]];
}
@end

@interface FileKindsPopupController(Privat)

- (void) windowWillClose: (NSNotification*) notification;
- (void) setFileKindsImages;

@end

@implementation FileKindsPopupController

- (void) dealloc
{
	[super dealloc];
}

- (void) awakeFromNib
{
    [_kindsPopUpButton setAccessibilityLabel: NSLocalizedString(@"Show all files of kind", @"")];
	NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
	
    [notificationCenter addObserver: self
						   selector: @selector(windowWillClose:)
							   name: NSWindowWillCloseNotification
							 object: [_windowController window]];
	
	NSUserDefaultsController *sharedDefsController = [NSUserDefaultsController sharedUserDefaultsController];
	[sharedDefsController addObserver: self
						   forKeyPath: [@"values." stringByAppendingString: ShareKindColors]
							  options: 0
							  context: ShareKindColors];
	
	NSSortDescriptor *sortDesc = [[NSSortDescriptor alloc] initWithKey: @"kindName" ascending: YES selector: @selector(compareAsFilesystemName:)];
	[self setSortDescriptors: [NSArray arrayWithObject: sortDesc]];
	[sortDesc release];	
}

- (NSArray *)arrangeObjects:(NSArray *)objects
{
	NSMutableArray *arrangedObjects = [NSMutableArray array];
	if ( objects != nil )
	{
		for ( id object in objects )
		{
			if ( [object isKindOfClass: [FileKindStatistic class]] )
				[arrangedObjects addObject: object];
		}
	}

	NSArray *sortDescriptors = [self sortDescriptors];
	if ( [sortDescriptors count] > 0 )
		[arrangedObjects sortUsingDescriptors: sortDescriptors];

	unsigned totalFileCount = 0;
	unsigned i = (unsigned)[arrangedObjects count];
	while ( i-- )
		totalFileCount += [(FileKindStatistic*) [arrangedObjects objectAtIndex: i] fileCount];
			
	NSString *fakedItemTitle = NSLocalizedString( @"(all kinds)", @"" );
	fakedItemTitle = [fakedItemTitle stringByAppendingFormat: @"  (%u)", totalFileCount];

	[arrangedObjects insertObject: [NSDictionary dictionaryWithObject: fakedItemTitle forKey: @"kindName"] atIndex: 0];
	
	return arrangedObjects;
}

- (void) rearrangeObjects
{
	NSUInteger oldSelectionIndex = [self selectionIndex];
	id oldSelection = [self selection];
	NSString *oldKindName = nil;
	if ( oldSelectionIndex != NSNotFound && oldSelection != nil && !NSIsControllerMarker( oldSelection ) &&
         [oldSelection isKindOfClass: [FileKindStatistic class]] )
	{
		oldKindName = [[[(FileKindStatistic *)oldSelection kindName] copy] autorelease];
	}
	
	[super rearrangeObjects];
	
	NSArray *kindStatistics = [self arrangedObjects];
	
	if ( ![kindStatistics isKindOfClass: [NSArray class]] )
		return;
	
	// Preserve the selected kind by name across asynchronous statistics rebuilds.
	NSUInteger desiredIndex = NSNotFound;
	if ( oldSelectionIndex == 0 )
	{
		desiredIndex = 0;
	}
	else if ( oldKindName != nil )
	{
		NSUInteger index;
		for ( index = 0; index < [kindStatistics count]; index++ )
		{
			id object = [kindStatistics objectAtIndex: index];
			if ( [object isKindOfClass: [FileKindStatistic class]] &&
                 [[(FileKindStatistic *)object kindName] isEqualToString: oldKindName] )
			{
				desiredIndex = index;
				break;
			}
		}
	}

	if ( desiredIndex != NSNotFound )
	{
		[self setSelectionIndex: desiredIndex];
	}
	else if ( oldSelectionIndex != 0 && [self selectionIndex] == NSNotFound )
	{
		//we always want a valid selection
		[self setSelectionIndex: ([kindStatistics count] == 0 ? 0 : 1)];
	}
	
	[self setFileKindsImages];
}

- (void) onSelectionChanged
{
	[super onSelectionChanged];
	
	//if the selection is not changed through the popup button our images
	//are gone, so set them again
	[self setFileKindsImages];
}

- (FileSystemDoc*) document
{
	return [_windowController document];
}

#pragma mark --------KVO-----------------

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	[super observeValueForKeyPath: keyPath ofObject: object change: change context: context];
	
	if ( context == ShareKindColors )
	{
		[self setFileKindsImages];
	}
}
@end

@implementation FileKindsPopupController(Privat)

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
	NSUserDefaultsController *sharedDefsController = [NSUserDefaultsController sharedUserDefaultsController];
	[sharedDefsController removeObserver: self forKeyPath: [@"values." stringByAppendingString: ShareKindColors]];
	
    [[NSNotificationCenter defaultCenter] removeObserver: self];
}

- (void) setFileKindsImages
{
	//It's really a pity that NSPopUpButton doesn't support to set an image via bindings (or I didn't get it).
	//So we have to do it manually here.
	
	FileSystemDoc *doc = [self document];
	if ( doc == nil || _kindsPopUpButton == nil )
		return;
	NSArray *kindStatistics = [self arrangedObjects];
	if ( ![kindStatistics isKindOfClass: [NSArray class]] )
		return;
	FileTypeColors *kindColors = [doc fileTypeColors];
	if ( kindColors == nil )
		return;

	int imageHeight = [[[_kindsPopUpButton cell] font] pointSize];
	int imageWidth = (float)imageHeight * 1.5 ;
		
	TMVCushionRenderer *cushionRenderer = [(TMVCushionRenderer*)[TMVCushionRenderer alloc]
										   initWithRect: NSMakeRect(0, 0, imageWidth, imageHeight)];
	[cushionRenderer autorelease];
	
	[cushionRenderer addRidgeByHeightFactor: 0.6];
	
	NSArray *popupItems = [_kindsPopUpButton itemArray];
	
	unsigned i;
	for ( i = 0; i < [popupItems count]; i++ )
	{
		NSMenuItem* menuItem = [popupItems objectAtIndex: i];
		//the menu item's represented object is a NSNumber giving an array index of our arranged objects
		NSNumber *index = [menuItem representedObject];
		if ( ![index isKindOfClass: [NSNumber class]] )
			continue;
		NSUInteger statIndex = [index unsignedIntegerValue];
		if ( statIndex >= [kindStatistics count] )
			continue;
		id stat = [kindStatistics objectAtIndex: statIndex];
		
		if ( [stat isKindOfClass: [FileKindStatistic class]] )
		{
			FileKindStatistic *kindStat = (FileKindStatistic *)stat;
			NSString *kindName = [kindStat kindName];
			if ( kindName == nil )
				kindName = @"";
			//create a Bitmap with 24 bit color depth and no alpha component							 
			NSBitmapImageRep* bitmap = [[NSBitmapImageRep alloc]
										initRGBBitmapWithWidth: imageWidth height: imageHeight];
			
			//..and draw a cushion in that bitmap
			[cushionRenderer setColor: [kindColors colorForKind: kindName]];
			[cushionRenderer renderCushionInBitmap: bitmap];
			
			//create an an image with this bitmap
			NSImage *image = [bitmap suitableImageForView: _kindsPopUpButton];
			[bitmap release];
			
			//set image in menu item
			[menuItem setImage: image];
			
			NSString *title = [kindName stringByAppendingFormat: @"  (%u)", [kindStat fileCount]];
			[menuItem setTitle: title];
		}
	}
}

@end

