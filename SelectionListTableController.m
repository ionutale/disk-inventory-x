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
#import "SelectionListController.h"
#import "ImageAndTextCell.h"
#import "DIXTableCellViews.h"

static NSString * const DIXSelectionListPlaceholderNameCellID = @"SelectionListPlaceholderName";
static NSString * const DIXSelectionListPlaceholderSizeCellID = @"SelectionListPlaceholderSize";
static NSString * const DIXSelectionListPlaceholderPathCellID = @"SelectionListPlaceholderPath";

static NSUInteger DIXSelectionTableIndexOfItemInArray(id item, NSArray *items)
{
    if ( item == nil || items == nil )
        return NSNotFound;

    NSUInteger index = [items indexOfObjectIdenticalTo: item];
    if ( index != NSNotFound )
    {
        id rowItem = [items objectAtIndex: index];
        if ( [rowItem isKindOfClass: [DIXNodeSnapshot class]] && [(DIXNodeSnapshot *)rowItem isPlaceholder] )
            return NSNotFound;
        return index;
    }

    if ( [item isKindOfClass: [DIXNodeSnapshot class]] )
    {
        DIXNodeSnapshot *target = (DIXNodeSnapshot *)item;
        if ( [target isPlaceholder] )
            return NSNotFound;
        NSUInteger i;
        for ( i = 0; i < [items count]; i++ )
        {
            id rowItem = [items objectAtIndex: i];
            if ( ![rowItem isKindOfClass: [DIXNodeSnapshot class]] )
                continue;
            DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)rowItem;
            if ( ![snapshot isPlaceholder] &&
                 snapshot.nodeID == target.nodeID &&
                 snapshot.type == target.type )
            {
                return i;
            }
        }
    }

    index = [items indexOfObject: item];
    if ( index != NSNotFound )
    {
        id rowItem = [items objectAtIndex: index];
        if ( [rowItem isKindOfClass: [DIXNodeSnapshot class]] && [(DIXNodeSnapshot *)rowItem isPlaceholder] )
            return NSNotFound;
    }
    return index;
}

static BOOL DIXSelectionTableSnapshotsEqual(DIXNodeSnapshot *first, DIXNodeSnapshot *second)
{
    if ( first == second )
        return YES;
    if ( first == nil || second == nil )
        return NO;
    return first.nodeID == second.nodeID && first.type == second.type;
}

@interface SelectionListTableController()

- (void) setTableViewFont;
- (void) onDocumentSelectionChanged;
- (void) onSelectionListSelectionChanged;
- (void) syncTableSelectionFromArrayController;
- (void) iconCacheDidUpdate: (NSNotification *) notification;
- (void) requestMoreRowsIfNeededForRow: (NSInteger) row totalRows: (NSInteger) totalRows placeholder: (BOOL) isPlaceholder;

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
                               name: DIXNodeSnapshotIconCacheDidUpdateNotification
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

- (BOOL)tableView: (NSTableView *)tableView shouldSelectRow: (NSInteger)row
{
    NSArray *items = [_selectionListArrayController arrangedObjects];
    if ( ![items isKindOfClass: [NSArray class]] || row < 0 || (NSUInteger)row >= [items count] )
        return NO;
    id item = [items objectAtIndex: row];
    if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
        return NO;
    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
    return ![snapshot isPlaceholder] && ![snapshot isSpecialItem];
}

- (void) requestMoreRowsIfNeededForRow: (NSInteger) row totalRows: (NSInteger) totalRows placeholder: (BOOL) isPlaceholder
{
    if ( ![_selectionListArrayController isKindOfClass: [SelectionListController class]] )
        return;
    static const NSInteger kPrefetchRowCount = 20;
    if ( isPlaceholder || (totalRows > 0 && row >= totalRows - kPrefetchRowCount) )
        [(SelectionListController *)_selectionListArrayController loadMoreRows];
}

- (NSView *) tableView: (NSTableView *) tableView
  viewForTableColumn: (NSTableColumn *) tableColumn
                 row: (NSInteger) row
{
	NSArray *items = [_selectionListArrayController arrangedObjects];
	if ( ![items isKindOfClass: [NSArray class]] || row < 0 || (NSUInteger)row >= [items count] )
		return nil;

	id object = [items objectAtIndex: row];
	NSString *columnID = [tableColumn identifier];
	NSString *header = [[tableColumn headerCell] stringValue];
	NSFont *font = [tableView font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];

    if ( ![object isKindOfClass: [DIXNodeSnapshot class]] )
        return nil;
    DIXNodeSnapshot *item = (DIXNodeSnapshot *)object;
    BOOL isPlaceholder = [item isPlaceholder] || item.type == DIXNodeTypePlaceholder;

    [self requestMoreRowsIfNeededForRow: row totalRows: (NSInteger)[items count] placeholder: isPlaceholder];

    if ( isPlaceholder )
    {
        NSString *placeholderCellID = nil;
        if ( [columnID isEqualToString: @"displayName"] )
            placeholderCellID = DIXSelectionListPlaceholderNameCellID;
        else if ( [columnID isEqualToString: @"size"] )
            placeholderCellID = DIXSelectionListPlaceholderSizeCellID;
        else if ( [columnID isEqualToString: @"displayPath"] )
            placeholderCellID = DIXSelectionListPlaceholderPathCellID;
        else
            return nil;

        NSTableCellView *cell = DIXDequeueTextCellView( tableView, placeholderCellID, NSTextAlignmentLeft, font );
        if ( [columnID isEqualToString: @"displayName"] )
        {
            NSString *loading = [item displayName];
            if ( [loading length] == 0 )
                loading = NSLocalizedString(@"Loading…", @"");
            [[cell textField] setStringValue: loading];
            [[cell textField] setToolTip: nil];
            [[cell textField] setAccessibilityHelp: loading];
        }
        else
        {
            [[cell textField] setStringValue: @""];
            [[cell textField] setToolTip: nil];
            [[cell textField] setAccessibilityHelp: nil];
        }
        [[cell textField] setTextColor: [NSColor secondaryLabelColor]];
        [[cell textField] setAccessibilityLabel: header];
        return cell;
    }

	if ( [columnID isEqualToString: @"displayName"] )
	{
		NSTableCellView *cell = DIXDequeueImageTextCellView( tableView, columnID, font );
		[[cell imageView] setImage: [item iconWithSize: MAX(1.0, [tableView rowHeight] - 1.0)]];
        NSString *name = [item displayName] ?: @"";
        BOOL inaccessible = [item isInaccessible];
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
		NSNumber *value = [item size];
		NSString *formatted = value != nil ? [_sizeFormatter stringForObjectValue: value] : nil;
		[[cell textField] setStringValue: formatted ?: @""];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	if ( [columnID isEqualToString: @"displayPath"] )
	{
		NSTableCellView *cell = DIXDequeueTextCellView( tableView, columnID, NSTextAlignmentLeft, font );
		NSString *value = [item displayFolderName];
		if ( [value length] == 0 )
			value = [item displayPath];
		[[cell textField] setStringValue: value ?: @""];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	return nil;
}

- (void) tableViewSelectionDidChange: (NSNotification *) notification
{
    if ( _syncingTableSelection )
        return;

	NSIndexSet *selectedRows = [_tableView selectedRowIndexes];
	if ( [selectedRows count] > 1 )
		selectedRows = [NSIndexSet indexSetWithIndex: [_tableView selectedRow]];

    NSArray *items = [_selectionListArrayController arrangedObjects];
    if ( ![items isKindOfClass: [NSArray class]] )
        return;

    NSInteger newIndex = [selectedRows count] == 1 ? (NSInteger)[selectedRows firstIndex] : NSNotFound;
    if ( newIndex != NSNotFound )
    {
        if ( newIndex < 0 || (NSUInteger)newIndex >= [items count] )
        {
            [self syncTableSelectionFromArrayController];
            return;
        }
        id rowItem = [items objectAtIndex: (NSUInteger)newIndex];
        if ( ![rowItem isKindOfClass: [DIXNodeSnapshot class]] ||
             [(DIXNodeSnapshot *)rowItem isPlaceholder] )
        {
            [self syncTableSelectionFromArrayController];
            return;
        }
    }

    id selection = [_selectionListArrayController selection];
    NSInteger currentIndex = NSNotFound;
    if ( selection != nil && !NSIsControllerMarker( selection ) )
    {
        NSUInteger index = DIXSelectionTableIndexOfItemInArray( selection, items );
        if ( index != NSNotFound )
            currentIndex = (NSInteger)index;
    }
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
    if ( [rowIndexes count] == 0 )
        return NO;
	NSAssert( [rowIndexes count] == 1, @"only first item will be written to the pasteboard" );
	NSUInteger rowIndex = [rowIndexes firstIndex];
	
	NSArray *items = [_selectionListArrayController arrangedObjects];
    if ( ![items isKindOfClass: [NSArray class]] || rowIndex >= [items count] )
        return NO;
	id object = [items objectAtIndex: rowIndex];
    if ( ![object isKindOfClass: [DIXNodeSnapshot class]] )
        return NO;
    DIXNodeSnapshot *item = (DIXNodeSnapshot *)object;
	
	if ( ![item isPlaceholder] && ![item isSpecialItem] && [item fileURL] != nil )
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
            [self onDocumentSelectionChanged];
        }
	}
}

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
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *item = [doc selectedItem];
    if ( item != nil && ([item isPlaceholder] || [item isSpecialItem]) )
        item = nil;

	id selectionListSelection = [_selectionListArrayController selection];
    if ( selectionListSelection != nil && NSIsControllerMarker( selectionListSelection ) )
        selectionListSelection = nil;
	
	BOOL sameSelection = NO;
    if ( item == selectionListSelection )
        sameSelection = YES;
    else if ( item != nil && [selectionListSelection isKindOfClass: [DIXNodeSnapshot class]] )
        sameSelection = DIXSelectionTableSnapshotsEqual( item, (DIXNodeSnapshot *)selectionListSelection );

	if ( !sameSelection )
	{
		//we have to unregister ourself from the selection list array constroller as we don't want to be notified
		//about this selection change
		//(the selection may be removed which will be propagated back to the document - see "onSelectionListSelectionChanged") 
		[_selectionListArrayController removeObserver: self forKeyPath: @"selection"];
		
		//optimization: if item is a folder or the selection list doesn't show the files of items's kind,
		//remove selection (as it is not in the list)
		DIXNodeSnapshot *targetItem = item;
		if ( targetItem != nil )
		{
			id selectedStat = [_kindStatisticsArrayController selection];
            BOOL kindMatches = NO;
            if ( selectedStat != nil && !NSIsControllerMarker( selectedStat ) )
            {
                if ( [selectedStat respondsToSelector: @selector(isAllFileKindsItem)] &&
                     [selectedStat isAllFileKindsItem] )
                    kindMatches = YES;
                else if ( [selectedStat isKindOfClass: [FileKindStatistic class]] )
                {
                    NSString *selectedKindName = [(FileKindStatistic *)selectedStat kindName];
                    kindMatches = (selectedKindName != nil && [selectedKindName isEqualToString: [targetItem kindName]]);
                }
            }
            if ( !kindMatches || [doc itemIsNode: targetItem] )
				targetItem = nil;
		}
		
		if ( targetItem == nil )
			[_selectionListArrayController setSelectionIndexes: [NSIndexSet indexSet]];
		else
			[_selectionListArrayController setSelectedObjects: [NSArray arrayWithObject: targetItem]];
		
		[_selectionListArrayController addObserver: self forKeyPath: @"selection" options: 0 context: nil];
	}
	[self syncTableSelectionFromArrayController];
}

- (void) onSelectionListSelectionChanged
{
	FileSystemDoc *doc = [self document];
	
	id selectionListSelection = [_selectionListArrayController selection];
    if ( selectionListSelection != nil && NSIsControllerMarker( selectionListSelection ) )
        selectionListSelection = nil;
	
    if ( selectionListSelection != nil && ![selectionListSelection isKindOfClass: [DIXNodeSnapshot class]] )
    {
        [self syncTableSelectionFromArrayController];
        return;
    }
    DIXNodeSnapshot *selectedSnapshot = (DIXNodeSnapshot *)selectionListSelection;
    if ( selectedSnapshot != nil && ([selectedSnapshot isPlaceholder] || [selectedSnapshot isSpecialItem]) )
    {
        [self syncTableSelectionFromArrayController];
        return;
    }
    DIXNodeSnapshot *docSelection = [doc selectedItem];
    if ( docSelection != nil && ([docSelection isPlaceholder] || [docSelection isSpecialItem]) )
        docSelection = nil;

    BOOL same = NO;
    if ( selectedSnapshot == docSelection )
        same = YES;
    else if ( selectedSnapshot != nil && docSelection != nil )
        same = DIXSelectionTableSnapshotsEqual( selectedSnapshot, docSelection );

	if ( !same )
		[doc setSelectedItem: selectedSnapshot];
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
        if ( ![selection isKindOfClass: [DIXNodeSnapshot class]] || ![(DIXNodeSnapshot *)selection isPlaceholder] )
        {
            NSUInteger index = DIXSelectionTableIndexOfItemInArray( selection, items );
            if ( index != NSNotFound )
            {
                id rowItem = [items objectAtIndex: index];
                if ( ![rowItem isKindOfClass: [DIXNodeSnapshot class]] || ![(DIXNodeSnapshot *)rowItem isPlaceholder] )
                    desiredRow = (NSInteger)index;
            }
        }
	}
	NSIndexSet *desired = desiredRow != NSNotFound ? [NSIndexSet indexSetWithIndex: desiredRow] : [NSIndexSet indexSet];
	if ( ![[_tableView selectedRowIndexes] isEqualToIndexSet: desired] )
    {
        _syncingTableSelection = YES;
        [_tableView selectRowIndexes: desired byExtendingSelection: NO];
        _syncingTableSelection = NO;
    }
}

@end
