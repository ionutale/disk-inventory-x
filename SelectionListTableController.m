//
//  SelectionListTableController.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on 25.03.05.
//
//  Copyright (C) 2005 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import "SelectionListTableController.h"
#import "ImageAndTextCell.h"
#import "DIXTableCellViews.h"

@interface SelectionListTableController(Privat)

- (void) setTableViewFont;
- (void) onDocumentSelectionChanged;
- (void) onSelectionListSelectionChanged;
- (void) syncTableSelectionFromArrayController;
- (void) iconCacheDidUpdate: (NSNotification *) notification;

@end

@implementation SelectionListTableController

- (FileSystemDoc*) document
{
	return [_windowController document];
}

- (void) dealloc
{
	[_sizeFormatter release];
	[super dealloc];
}

- (void) awakeFromNib
{
	FileSystemDoc *doc = [self document];

	NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
    [notificationCenter addObserver: self
						   selector: @selector(windowWillClose:)
							   name: NSWindowWillCloseNotification
							 object: [_windowController window]];
    [notificationCenter addObserver: self
                           selector: @selector(iconCacheDidUpdate:)
                               name: FSItemIconCacheDidUpdateNotification
                             object: nil];
	
	//set up KVO
	[[NSUserDefaultsController sharedUserDefaultsController] addObserver: self
															  forKeyPath: [@"values." stringByAppendingString: UseSmallFontInSelectionList]
																 options: 0
																 context: UseSmallFontInSelectionList];

	[doc addObserver: self forKeyPath: DocKeySelectedItem options: 0 context: nil];
	[_selectionListArrayController addObserver: self forKeyPath: @"selection" options: 0 context: nil];
    [_selectionListArrayController addObserver: self forKeyPath: @"arrangedObjects" options: 0 context: nil];

	_sizeFormatter = [[FileSizeFormatter alloc] init];
	[_tableView setDataSource: self];
	[_tableView setDelegate: self];
    [_tableView setAllowsColumnSelection: NO];
    [_tableView setAccessibilityLabel: NSLocalizedString(@"Selection list table", @"")];
    [_tableView setAccessibilityHelp: NSLocalizedString(@"Lists all files of the selected kind.", @"")];
	for ( NSTableColumn *column in [_tableView tableColumns] )
	{
		if ( [column infoForBinding: NSValueBinding] != nil )
			[column unbind: NSValueBinding];
	}

	//set initial sorting (descendant size)
	NSTableColumn *sizeColumn = [_tableView tableColumnWithIdentifier: @"size"];
	NSArray *initialSortDescriptors = [NSArray arrayWithObject: [[sizeColumn sortDescriptorPrototype] reversedSortDescriptor]];
	[_tableView setSortDescriptors: initialSortDescriptors];
	[_selectionListArrayController setSortDescriptors: initialSortDescriptors];

	//set small font for all for all columns if needed
	[self setTableViewFont];
}

#pragma mark --------NSTableView delegate-----------------

- (void) tableView: (NSTableView *) tableView sortDescriptorsDidChange: (NSArray<NSSortDescriptor *> *) oldDescriptors
{
	[_selectionListArrayController setSortDescriptors: [tableView sortDescriptors]];
}

- (NSInteger) numberOfRowsInTableView: (NSTableView *) tableView
{
	NSArray *items = [_selectionListArrayController arrangedObjects];
	return [items isKindOfClass: [NSArray class]] ? (NSInteger)[items count] : 0;
}

- (NSView *) tableView: (NSTableView *) tableView
  viewForTableColumn: (NSTableColumn *) tableColumn
                 row: (NSInteger) row
{
	NSArray *items = [_selectionListArrayController arrangedObjects];
	if ( ![items isKindOfClass: [NSArray class]] || row < 0 || (NSUInteger)row >= [items count] )
		return nil;

	id item = [items objectAtIndex: row];
	NSString *columnID = [tableColumn identifier];
	NSString *header = [[tableColumn headerCell] stringValue];
	NSFont *font = [tableView font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];

	if ( [columnID isEqualToString: @"displayName"] )
	{
		NSTableCellView *cell = DIXDequeueImageTextCellView( tableView, columnID, font );
		[[cell imageView] setImage: [item iconWithSize: MAX(1.0, [tableView rowHeight] - 1.0)]];
        NSString *name = [item displayName] ?: @"";
        BOOL inaccessible = [item respondsToSelector: @selector(isInaccessible)] && [item isInaccessible];
        if ( inaccessible && [name length] > 0 )
            name = [NSString stringWithFormat: NSLocalizedString(@"%@ (unreadable)", @""), name];
		[[cell textField] setStringValue: name];
		[[cell textField] setTextColor: inaccessible ? [NSColor systemOrangeColor] : [NSColor labelColor]];
		[[cell textField] setToolTip: [item path]];
        [[cell textField] setAccessibilityLabel: header];
        [[cell textField] setAccessibilityHelp: [item path]];
        [[cell imageView] setAccessibilityLabel: header];
		return cell;
	}

	if ( [columnID isEqualToString: @"size"] )
	{
		NSTableCellView *cell = DIXDequeueTextCellView( tableView, columnID, NSTextAlignmentLeft, font );
		id value = [item valueForKey: @"size"];
		NSString *formatted = value != nil ? [_sizeFormatter stringForObjectValue: value] : nil;
		[[cell textField] setStringValue: formatted ?: @""];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	if ( [columnID isEqualToString: @"displayPath"] )
	{
		NSTableCellView *cell = DIXDequeueTextCellView( tableView, columnID, NSTextAlignmentLeft, font );
		id value = [item valueForKey: @"displayFolderName"];
		if ( value == nil )
			value = [item valueForKey: @"displayPath"];
		[[cell textField] setStringValue: [value description] ?: @""];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	return nil;
}

- (void) tableViewSelectionDidChange: (NSNotification *) notification
{
	NSIndexSet *selectedRows = [_tableView selectedRowIndexes];
	if ( [selectedRows count] > 1 )
		selectedRows = [NSIndexSet indexSetWithIndex: [_tableView selectedRow]];

	id selection = [_selectionListArrayController selection];
	NSInteger currentIndex = NSNotFound;
	if ( selection != nil && !NSIsControllerMarker( selection ) )
	{
		NSArray *items = [_selectionListArrayController arrangedObjects];
		if ( [items isKindOfClass: [NSArray class]] )
		{
			NSUInteger index = [items indexOfObjectIdenticalTo: selection];
			if ( index != NSNotFound )
				currentIndex = (NSInteger)index;
		}
	}
	NSInteger newIndex = [selectedRows count] == 1 ? (NSInteger)[selectedRows firstIndex] : NSNotFound;
	if ( newIndex != currentIndex )
		[_selectionListArrayController setSelectionIndexes: selectedRows];
}

- (NSDragOperation) draggingSourceOperationMaskForLocal:(BOOL)isLocal
{
	//this selector is normally sent to the view itself, but DIXOutlineView forwards this decision to
	//it's delagate (like it should be)
	
	//drag&drop within the application is not supported
	return isLocal ? NSDragOperationNone : (/*NSDragOperationLink |*/ NSDragOperationCopy);
}

#pragma mark --------NSTableView data source-----------------

- (BOOL) tableView: (NSTableView *) tableView
writeRowsWithIndexes:(NSIndexSet *)rowIndexes
	  toPasteboard: (NSPasteboard *)pboard
{
	//currently, we only support single selection
	NSAssert( [rowIndexes count] == 1, @"only first item will be written to the pasteboard" );
	NSUInteger rowIndex = [rowIndexes firstIndex];
	
	NSArray *items = [_selectionListArrayController arrangedObjects];
	FSItem* item = [items objectAtIndex: rowIndex]; 
	
	if ( ![item isSpecialItem] && [item exists] )
	{
		[item writeToPasteboard: pboard];
		
		return YES;
	}
	else
		return NO;
}

#pragma mark --------NSMenuValidation-----------------

- (BOOL) validateMenuItem: (NSMenuItem*) menuItem
{
	
	return YES;
}
#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
	[[self document] removeObserver: self forKeyPath: DocKeySelectedItem];
	
	[[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: UseSmallFontInSelectionList]];
    
	[_selectionListArrayController removeObserver: self forKeyPath: @"selection"];
    [_selectionListArrayController removeObserver: self forKeyPath: @"arrangedObjects"];

	[[NSNotificationCenter defaultCenter] removeObserver: self];

}

#pragma mark --------KVO-----------------

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	if ( context == UseSmallFontInSelectionList )
	{
		[self setTableViewFont];
	}
	else if ( object == [self document] )
	{
		if ( [keyPath isEqualToString: DocKeySelectedItem] )
			[self onDocumentSelectionChanged];
	}
	else if ( object == _selectionListArrayController )
	{
		if ( [keyPath isEqualToString: @"selection"] )
			[self onSelectionListSelectionChanged];
        else if ( [keyPath isEqualToString: @"arrangedObjects"] )
        {
            [_tableView reloadData];
            [self syncTableSelectionFromArrayController];
        }
	}
}

@end

@implementation SelectionListTableController(Privat)

- (void) setTableViewFont
{
	float fontSize = 0;
	if ( [[NSUserDefaults standardUserDefaults] boolForKey: UseSmallFontInSelectionList] )
		fontSize = [NSFont smallSystemFontSize];
	else
		fontSize = [NSFont systemFontSize];
	
	NSFont *font = [NSFont systemFontOfSize: fontSize];
	
	[_tableView setFont: font];
	[_tableView setRowHeight: fontSize + 4];
    DIXUpdateVisibleCellFonts( _tableView, font );
    [_tableView setNeedsDisplay: YES];
}

- (void) onDocumentSelectionChanged
{
    FSItem *item = [[self document] selectedItem];

	id selectionListSelection = [_selectionListArrayController selection];
	if ( selectionListSelection == NSNoSelectionMarker )
		selectionListSelection = nil;
	
	//NSNotApplicableMarker or NSMultipleValuesMarker?
	NSAssert( !NSIsControllerMarker( selectionListSelection ), @"unsupported controller marker detected" );
	
	if ( item != selectionListSelection )
	{
		//we have to unregister ourself from the selection list array constroller as we don't want to be notified
		//about this selection change
		//(the selection may be removed which will be propagated back to the document - see "onSelectionListSelectionChanged") 
		[_selectionListArrayController removeObserver: self forKeyPath: @"selection"];
		
		//optimization: if item is a folder or the selection list doesn't show the files of items's kind,
		//remove selection (as it is not in the list)
		if ( item != nil )
		{
			FileKindStatistic *selectedStat = [_kindStatisticsArrayController selection];
			if ( NSIsControllerMarker( selectedStat ) //no current selection
				 || ( ![selectedStat isAllFileKindsItem] && ![[selectedStat kindName] isEqualToString: [item kindName]] )
				 || [[self document] itemIsNode: item] )
				item = nil;
		}
		
		if ( item == nil )
			[_selectionListArrayController setSelectionIndexes: [NSIndexSet indexSet]];
		else
			[_selectionListArrayController setSelectedObjects: [NSArray arrayWithObject: item]];
		
		[_selectionListArrayController addObserver: self forKeyPath: @"selection" options: 0 context: nil];
	}
	[self syncTableSelectionFromArrayController];
}

- (void) onSelectionListSelectionChanged
{
	FileSystemDoc *doc = [self document];
	
	id selectionListSelection = [_selectionListArrayController selection];
	if ( selectionListSelection == NSNoSelectionMarker )
		selectionListSelection = nil;
	
	//NSNotApplicableMarker or NSMultipleValuesMarker?
	NSAssert( !NSIsControllerMarker( selectionListSelection ), @"unsupported controller marker detected" );
	
	if ( selectionListSelection != [doc selectedItem] )
		[doc setSelectedItem: selectionListSelection];
	[self syncTableSelectionFromArrayController];
}

- (void) iconCacheDidUpdate: (NSNotification *) notification
{
    NSRange rowRange = [_tableView rowsInRect: [_tableView visibleRect]];
    if ( rowRange.length == 0 )
        return;
    NSIndexSet *rows = [NSIndexSet indexSetWithIndexesInRange: rowRange];
    NSIndexSet *columns = [NSIndexSet indexSetWithIndexesInRange: NSMakeRange(0, [[_tableView tableColumns] count])];
    [_tableView reloadDataForRowIndexes: rows columnIndexes: columns];
}

- (void) syncTableSelectionFromArrayController
{
	NSArray *items = [_selectionListArrayController arrangedObjects];
	NSInteger desiredRow = NSNotFound;
	id selection = [_selectionListArrayController selection];
	if ( [items isKindOfClass: [NSArray class]] && selection != nil && !NSIsControllerMarker( selection ) )
	{
		NSUInteger index = [items indexOfObjectIdenticalTo: selection];
		if ( index == NSNotFound )
			index = [items indexOfObject: selection];
		if ( index != NSNotFound )
			desiredRow = (NSInteger)index;
	}
	NSIndexSet *desired = desiredRow != NSNotFound ? [NSIndexSet indexSetWithIndex: desiredRow] : [NSIndexSet indexSet];
	if ( ![[_tableView selectedRowIndexes] isEqualToIndexSet: desired] )
		[_tableView selectRowIndexes: desired byExtendingSelection: NO];
}

@end
