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

#import "FilesOutlineViewController.h"
#import "FSItem.h"
#import "FSItem-Utilities.h"
#import "MainWindowController.h"
#import "Preferences.h"
#import "FSItemChange.h"
#import "DIXTableCellViews.h"
#import "NTFilePasteboardSource.h"

@interface FilesOutlineViewController(Private)

- (void) onDocumentSelectionChanged;
- (void) reloadPackages: (FSItem*) parent;
- (void) reloadData;
- (void) iconCacheDidUpdate: (NSNotification *) notification;
- (void) applyItemChange: (FSItemChange *) change;
- (BOOL) outlineParentForModelParent: (FSItem *) parent outParent: (id *) outParent;
- (void) setOutlineViewFont;
- (void) observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context;

@end

@implementation FilesOutlineViewController

- (void) awakeFromNib
{
	FileSystemDoc *doc = [self document];
	
	NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
	
    [center addObserver: self
			   selector: @selector(zoomedItemChanged:)
				   name: ZoomedItemChangedNotification
				 object: doc];
	
    [center addObserver: self
			   selector: @selector(viewOptionChanged:)
				   name: ViewOptionChangedNotification
				 object: doc];
	
    [center addObserver: self
			   selector: @selector(itemsChanged:)
				   name: FSItemsChangedNotification
				 object: doc];
	
    [center addObserver: self
			   selector: @selector(windowWillClose:)
				   name: NSWindowWillCloseNotification
				 object: [_outlineView window]];
    [center addObserver: self
               selector: @selector(iconCacheDidUpdate:)
                   name: FSItemIconCacheDidUpdateNotification
                 object: nil];
	
	[_outlineView setAllowsMultipleSelection: YES];
    [_outlineView setAccessibilityLabel: NSLocalizedString(@"Files and folders outline", @"")];
    [_outlineView setAccessibilityHelp: NSLocalizedString(@"Lists files and folders in the scanned location. Expand folders to see their contents.", @"")];
	
	//formatter for the view-based size column
	[_sizeFormatter release];
	_sizeFormatter = [[FileSizeFormatter alloc] init];
        
	[[NSUserDefaultsController sharedUserDefaultsController] addObserver: self
															  forKeyPath: [@"values." stringByAppendingString: UseSmallFontInFilesView]
																 options: 0
																 context: UseSmallFontInFilesView];
	
	[doc addObserver: self forKeyPath: DocKeySelectedItem options: 0 context: nil];
	
	//set small font for all for all columns if needed
	[self setOutlineViewFont];
     
    [self reloadData];
}

- (void) dealloc
{
    [_sizeFormatter release];
    [super dealloc];
}

- (FileSystemDoc*) document
{
    if ( _document == nil && _outlineView != nil )
        _document = [MainWindowController documentForView: _outlineView];

    return _document;
}

- (FSItem*) rootItem
{
    return [[self document] zoomedItem];
}

#pragma mark --------NSOutlineView datasource-----------------

- (id) outlineView: (NSOutlineView *) outlineView child: (int) index ofItem: (id) item
{
	FSItem *fsItem = (item == nil) ? [self rootItem] : item;

    return [fsItem childAtIndex: index];
}

- (BOOL) outlineView: (NSOutlineView *) outlineView isItemExpandable: (id) item
{
    return [[self document] itemIsNode: item];
}

- (int) outlineView: (NSOutlineView *) outlineView numberOfChildrenOfItem: (id) item
{
	FSItem *fsItem = (item == nil) ? [self rootItem] : item;
	
    return [fsItem childCount];
}

- (NSView *) outlineView: (NSOutlineView *) outlineView
  viewForTableColumn: (NSTableColumn *) tableColumn
              item: (id) item
{
    NSString *columnID = [tableColumn identifier];
    FSItem *fsItem = item;
    NSFont *font = [outlineView font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];

    if ( [columnID isEqualToString: @"displayName"] )
    {
        NSTableCellView *cell = DIXDequeueImageTextCellView( outlineView, columnID, font );
        NSImage *icon = [fsItem iconWithSize: MAX(1.0, [outlineView rowHeight] - 1.0)];
        [[cell imageView] setImage: icon];

        NSString *name = [fsItem displayName] ?: @"";
        if ( [fsItem isInaccessible] )
            name = [NSString stringWithFormat: NSLocalizedString(@"%@ (unreadable)", @""), name];
        [[cell textField] setStringValue: name];
        [[cell textField] setTextColor: [fsItem isInaccessible] ? [NSColor systemOrangeColor] : [NSColor labelColor]];
        [[cell textField] setToolTip: [fsItem path]];
        [[cell imageView] setToolTip: [fsItem path]];
        NSString *header = [[tableColumn headerCell] stringValue];
        [[cell textField] setAccessibilityLabel: header];
        [[cell textField] setAccessibilityHelp: [fsItem path]];
        [[cell imageView] setAccessibilityLabel: header];
        return cell;
    }

    if ( [columnID isEqualToString: @"size"] )
    {
        NSTableCellView *cell = DIXDequeueTextCellView( outlineView, columnID, NSTextAlignmentRight, font );
        id value = [fsItem valueForKey: columnID];
        NSString *formatted = value != nil ? [_sizeFormatter stringForObjectValue: value] : nil;
        [[cell textField] setStringValue: formatted ?: @""];
        [[cell textField] setTextColor: [NSColor labelColor]];
        [[cell textField] setAccessibilityLabel: [[tableColumn headerCell] stringValue]];
        return cell;
    }

    return nil;
}

- (BOOL) outlineView: (NSOutlineView *) outlineView
          writeItems: (NSArray*) items
        toPasteboard: (NSPasteboard*) pboard
{
	NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSArray *types = nil;
    for ( FSItem *item in items )
    {
        if ( [item isSpecialItem] || ![item exists] )
            continue;
        [urls addObject: [item fileURL]];
        if ( types == nil )
            types = [item supportedPasteboardTypes];
    }
    if ( [urls count] == 0 )
        return NO;
    [NTFilePasteboardSource files: urls toPasteboard: pboard types: types];
    return YES;
}

#pragma mark --------NSOutlineView delegate-----------------

- (NSMenu*) outlineView: (NSOutlineView *) outlineView menuForTableColumn: (NSTableColumn*) column item: (id) item
{	
	return _contextMenu;
}

- (NSDragOperation) draggingSourceOperationMaskForLocal:(BOOL)isLocal
{
	//this selector is normally sent to the view itself, but DIXOutlineView forwards this decision to
	//it's delagate (like it should be)
	
	//drag&drop within the application is not supported
	return isLocal ? NSDragOperationNone : (NSDragOperationLink | NSDragOperationCopy );
}

#pragma mark --------NSOutlineView notifications-----------------

- (void) outlineViewSelectionDidChange: (NSNotification*) notification
{
    FSItem *item = [_outlineView selectedItem];

    FileSystemDoc *doc = [self document];

    //if we are notified about the selection change after we've set the selection by ourself
    //(e.g. in 'onDocumentSelectionChanged') we don't want to post any notification
    if ( item != [doc selectedItem] )
        [doc setSelectedItem: item];
}

#pragma mark --------document notifications-----------------

- (void) zoomedItemChanged: (NSNotification*) notification
{
    [self reloadData];
}

- (void) viewOptionChanged: (NSNotification*) notification
{
	NSString *theOption = [[notification userInfo] objectForKey:ChangedViewOption];
	
	if ( [theOption isEqualToString: ShowPackageContents] )
	{
		//save current selection
		id selectedItem = [_outlineView selectedItem];
		[_outlineView deselectAll: self];
		
		[self reloadPackages: nil];
		
		//try to restore selection
		NSInteger row = [_outlineView rowForItem: selectedItem];
		if ( row >= 0 )
            [_outlineView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection: NO];
		
		//the view doesn't redraw properly, so invalidate it
		[_outlineView setNeedsDisplay: YES];
	}
	else if ( [theOption isEqualToString: ShowPhysicalFileSize] )
		[self reloadData];
}

- (void) itemsChanged: (NSNotification*) notification
{
    FSItemChange *change = [[notification userInfo] objectForKey: FSItemChangeKey];
    if ( change == nil || change.type == FSItemChangeReload )
    {
        [self reloadData];
        return;
    }
    [self applyItemChange: change];
    [self onDocumentSelectionChanged];
}

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
	[[self document] removeObserver: self forKeyPath: DocKeySelectedItem];
	
	[[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: UseSmallFontInFilesView]];
	
	[[NSNotificationCenter defaultCenter] removeObserver: self];
}

@end

@implementation FilesOutlineViewController(Private)

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	if ( context == UseSmallFontInFilesView )
	{
		[self setOutlineViewFont];
	}
	else if ( object == [self document] )
	{
		if ( [keyPath isEqualToString: DocKeySelectedItem] )
			[self onDocumentSelectionChanged];
	}
}

- (void) onDocumentSelectionChanged
{
    FSItem *item = [[self document] selectedItem];
	
	if ( item == (FSItem*) [_outlineView selectedItem] )
		return;
	
    if ( item == nil )
        [_outlineView deselectAll: nil];
    else
    {
        NSInteger row = [_outlineView rowForItem: item];
        
        //if the item can't be found in the view, then the user hasn't expanded the parents yet
        if ( row < 0 )
        {
            //get path from the root item to the item to be selected
            NSArray *path = [item fsItemPath];
            
            //expand all nodes in the outlineview till the item
            NSUInteger i = 0;
            for ( i = 1; i < [path count]; i++ )
            {
                row = [_outlineView rowForItem: item];
                if ( row <= 0 )
                {
                    //the item is not exandable, so stop here
                    //(e.g. item is a pckage, but package contents aren't shown)
                    if ( ![[self document] itemIsNode: [path objectAtIndex: i]] )
                        break;
					
                    [_outlineView expandItem: [path objectAtIndex: i]];
                }
            }
            
            //now the item may be found in the outline view, if the expandation wasn't stopped
            row = [_outlineView rowForItem: [[self document] selectedItem]];
        }
        
        if ( row < 0 )
            [_outlineView deselectAll: nil];
        else
        {
            [_outlineView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection: NO];
            [_outlineView scrollRowToVisible: row];
        }
    }
}

- (BOOL) outlineParentForModelParent: (FSItem *) parent outParent: (id *) outParent
{
    if ( parent == nil || parent == [self rootItem] )
    {
        if ( outParent != NULL )
            *outParent = nil;
        return YES;
    }
    NSInteger row = [_outlineView rowForItem: parent];
    if ( row >= 0 && [_outlineView isItemExpanded: parent] )
    {
        if ( outParent != NULL )
            *outParent = parent;
        return YES;
    }
    return NO;
}

- (void) applyItemChange: (FSItemChange *) change
{
    if ( change.type == FSItemChangeBatch )
    {
        for ( FSItemChange *subChange in change.changes )
            [self applyItemChange: subChange];
        return;
    }
    if ( change.type == FSItemChangeReplace )
    {
        if ( change.parent == nil && change.oldItem != nil )
        {
            // root item was replaced: the whole visible tree changed
            [self reloadData];
            return;
        }
        id outlineParent = nil;
        if ( [self outlineParentForModelParent: change.parent outParent: &outlineParent] )
            [_outlineView reloadItem: outlineParent reloadChildren: YES];
        return;
    }
    
    if ( change.type == FSItemChangeRemove )
    {
        id outlineParent = nil;
        if ( ![self outlineParentForModelParent: change.parent outParent: &outlineParent] || change.index == NSNotFound )
            return;
        @try
        {
            [_outlineView removeItemsAtIndexes: [NSIndexSet indexSetWithIndex: change.index]
                                      inParent: outlineParent
                                 withAnimation: NSTableViewAnimationEffectFade];
        }
        @catch ( NSException *exception )
        {
            if ( outlineParent != nil )
                [_outlineView reloadItem: outlineParent reloadChildren: YES];
            else
                [self reloadData];
        }
        return;
    }
    
    if ( change.type == FSItemChangeMove )
    {
        id oldOutlineParent = nil;
        if ( change.index != NSNotFound
            && [self outlineParentForModelParent: change.oldParent outParent: &oldOutlineParent] )
        {
            @try
            {
                [_outlineView removeItemsAtIndexes: [NSIndexSet indexSetWithIndex: change.index]
                                          inParent: oldOutlineParent
                                     withAnimation: NSTableViewAnimationEffectFade];
            }
            @catch ( NSException *exception ) {}
        }
        id newOutlineParent = nil;
        if ( change.newIndex != NSNotFound
            && [self outlineParentForModelParent: change.newParent outParent: &newOutlineParent] )
        {
            @try
            {
                [_outlineView insertItemsAtIndexes: [NSIndexSet indexSetWithIndex: change.newIndex]
                                          inParent: newOutlineParent
                                     withAnimation: NSTableViewAnimationEffectFade];
            }
            @catch ( NSException *exception )
            {
                if ( newOutlineParent != nil )
                    [_outlineView reloadItem: newOutlineParent reloadChildren: YES];
                else
                    [self reloadData];
            }
        }
        return;
    }
    
    [self reloadData];
}

- (void) setOutlineViewFont
{
	CGFloat fontSize = 0;
	if ( [[NSUserDefaults standardUserDefaults] boolForKey: UseSmallFontInFilesView] )
		fontSize = [NSFont smallSystemFontSize];
	else
		fontSize = [NSFont systemFontSize];
	
	NSFont *font = [NSFont systemFontOfSize: fontSize];
	
	[_outlineView setFont: font];
	[_outlineView setRowHeight: fontSize + 4];
    DIXUpdateVisibleCellFonts( _outlineView, font );
    [_outlineView setNeedsDisplay: YES];
}

- (void) iconCacheDidUpdate: (NSNotification *) notification
{
    NSRange rowRange = [_outlineView rowsInRect: [_outlineView visibleRect]];
    if ( rowRange.length == 0 )
        return;
    NSIndexSet *rows = [NSIndexSet indexSetWithIndexesInRange: rowRange];
    NSIndexSet *columns = [NSIndexSet indexSetWithIndexesInRange: NSMakeRange(0, [[_outlineView tableColumns] count])];
    [_outlineView reloadDataForRowIndexes: rows columnIndexes: columns];
}

- (void) reloadData
{
    [_outlineView reloadData];
	[self onDocumentSelectionChanged];
}

- (void) reloadPackages: (FSItem*) parent
{
	FileSystemDoc *doc = [self document];
	
    if ( parent == nil )
	{
        parent = [self rootItem];
	}

    unsigned i;
    for ( i = 0; i < [parent childCount]; i++ )
    {
        FSItem *child = [parent childAtIndex: i];

        //if the item is shown in the outline view, reload all package items
        if ( [child isFolder] && [_outlineView rowForItem: child] >= 0 )
        {
			//collapse item if it is no longer expandable
			if ( ![doc itemIsNode: child] && [_outlineView isItemExpanded: child] )
				[_outlineView collapseItem: child collapseChildren: TRUE];
			
            if ( [child isPackage] )
                [_outlineView reloadItem: child];

			//recurse through childs
			if ( [[self document] itemIsNode: child] )
				[self reloadPackages: child];
        }
    }
}

@end
