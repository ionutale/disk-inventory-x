//
//  FileKindsTableController.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on Mon Sep 29 2003.
//  Copyright (c) 2003 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//
//

#import "FileKindsTableController.h"
#import <TreeMapView/TMVCushionRenderer.h>
#import <TreeMapView/NSBitmapImageRep-CreationExtensions.h>
#import "Preferences.h"
#import "MainWindowController.h"

#import "TreeMapViewController.h"
#import "DIXTableCellViews.h"


//============ interface FileKindsTableController(Private) ==========================================================

@interface FileKindsTableController()

- (NSImage*) colorImageForRow: (int) row column: (NSTableColumn*) column;
- (void) setTableViewFont;
- (void) syncTableSelectionFromArrayController;
- (void) setSelectedKindName: (NSString *) kindName;
- (NSUInteger) indexOfKindName: (NSString *) kindName;
- (FileKindStatistic *) kindStatisticAtRow: (NSInteger) row;
- (void) scheduleSelectionRestoreByKindName;
- (void) restoreSelectionByKindName;

@end

//============ implementation FileKindsTableController ==========================================================

@implementation FileKindsTableController

- (void) awakeFromNib
{
	FileSystemDoc *doc = [self document];
	
	NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
	
    [center addObserver: self
			   selector: @selector(documentSelectionChanged:)
				   name: GlobalSelectionChangedNotification
				 object: doc];
	
    [center addObserver: self
			   selector: @selector(windowWillClose:)
				   name: NSWindowWillCloseNotification
				 object: [_windowController window]];
	
	//set up KVO
	NSUserDefaultsController *sharedDefsController = [NSUserDefaultsController sharedUserDefaultsController];
	[sharedDefsController addObserver: self
						   forKeyPath: [@"values." stringByAppendingString: UseSmallFontInKindStatistic]
							  options: 0
							  context: UseSmallFontInKindStatistic];
	[sharedDefsController addObserver: self
						   forKeyPath: [@"values." stringByAppendingString: ShareKindColors]
							  options: 0
							  context: ShareKindColors];
	
	[_kindsTableArrayController addObserver: self forKeyPath: @"arrangedObjects" options: 0 context: nil];
    [_kindsTableArrayController addObserver: self forKeyPath: @"selection" options: 0 context: nil];

	_sizeFormatter = [[FileSizeFormatter alloc] init];
	[_tableView setDataSource: self];
	[_tableView setDelegate: self];
    [_tableView setAccessibilityLabel: NSLocalizedString(@"File kinds statistics table", @"")];
    [_tableView setAccessibilityHelp: NSLocalizedString(@"Shows the size and file count for each file kind.", @"")];
	for ( NSTableColumn *column in [_tableView tableColumns] )
	{
		if ( [column infoForBinding: NSValueBinding] != nil )
			[column unbind: NSValueBinding];
	}

	//set small font for all for all columns if needed
	[self setTableViewFont];
    
	//set initial sorting (descendant size)
	NSTableColumn *sizeColumn = [_tableView tableColumnWithIdentifier: @"size"];
	NSArray *initialSortDescriptors = [NSArray arrayWithObject: [[sizeColumn sortDescriptorPrototype] reversedSortDescriptor]];
	[_tableView setSortDescriptors: initialSortDescriptors];
	[_kindsTableArrayController setSortDescriptors: initialSortDescriptors];
}

- (void) dealloc
{    
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(restoreSelectionByKindName) object: nil];
    [_selectedKindName release];
    [_cushionImages release];
    [_sizeFormatter release];

    [super dealloc];
}

- (FileSystemDoc*) document
{
	return [_windowController document];
}

- (IBAction) showFilesInSelectionList: (id) sender
{
	[_windowController showSelectionListPanel];
	
	NSInteger selectedRow = [_tableView selectedRow];
	NSArray *objects = [_kindsTableArrayController arrangedObjects];
	if ( selectedRow < 0 || ![objects isKindOfClass: [NSArray class]] || (NSUInteger)selectedRow >= [objects count] )
		return;
	
	FileKindStatistic *kindStat = [self kindStatisticAtRow: selectedRow];
	if ( kindStat == nil )
        return;

    id popupObjects = [_kindsPopupArrayController arrangedObjects];
    if ( [popupObjects isKindOfClass: [NSArray class]] )
    {
        for ( id popupObject in popupObjects )
        {
            if ( ![popupObject isKindOfClass: [FileKindStatistic class]] )
                continue;
            if ( [[(FileKindStatistic *)popupObject kindName] isEqualToString: [kindStat kindName]] )
            {
                [_kindsPopupArrayController setSelectedObjects: [NSArray arrayWithObject: popupObject]];
                break;
            }
        }
    }
}

#pragma mark --------NSTableView delegate methods-----------------

- (void) tableView: (NSTableView *) tableView sortDescriptorsDidChange: (NSArray<NSSortDescriptor *> *) oldDescriptors
{
	[_kindsTableArrayController setSortDescriptors: [tableView sortDescriptors]];
}

//NSTableView data source / delegate
- (NSInteger) numberOfRowsInTableView: (NSTableView *) tableView
{
	NSArray *objects = [_kindsTableArrayController arrangedObjects];
	return [objects isKindOfClass: [NSArray class]] ? (NSInteger)[objects count] : 0;
}

- (NSView *) tableView: (NSTableView *) tableView
  viewForTableColumn: (NSTableColumn *) tableColumn
                 row: (NSInteger) row
{
	NSArray *objects = [_kindsTableArrayController arrangedObjects];
	if ( ![objects isKindOfClass: [NSArray class]] || row < 0 || (NSUInteger)row >= [objects count] )
		return nil;

	id object = [objects objectAtIndex: row];
    if ( ![object isKindOfClass: [FileKindStatistic class]] )
        return nil;
	FileKindStatistic *kindStatistic = (FileKindStatistic *)object;
	NSString *columnID = [tableColumn identifier];
	NSFont *font = [tableView font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];

	NSString *header = [[tableColumn headerCell] stringValue];
	if ( [columnID isEqualToString: @"color"] )
	{
		NSTableCellView *cell = DIXDequeueImageCellView( tableView, columnID );
		[[cell imageView] setImage: [self colorImageForRow: (int)row column: tableColumn]];
        [[cell imageView] setAccessibilityLabel: header];
		return cell;
	}

	if ( [columnID isEqualToString: @"kindName"] )
	{
		NSTableCellView *cell = DIXDequeueTextCellView( tableView, columnID, NSTextAlignmentLeft, font );
		[[cell textField] setStringValue: [kindStatistic kindName] ?: @""];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	if ( [columnID isEqualToString: @"size"] )
	{
		NSTableCellView *cell = DIXDequeueTextCellView( tableView, columnID, NSTextAlignmentRight, font );
		id value = [kindStatistic valueForKey: @"size"];
		NSString *formatted = value != nil ? [_sizeFormatter stringForObjectValue: value] : nil;
		[[cell textField] setStringValue: formatted ?: @""];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	if ( [columnID isEqualToString: @"fileCount"] )
	{
		NSTableCellView *cell = DIXDequeueTextCellView( tableView, columnID, NSTextAlignmentRight, font );
		[[cell textField] setStringValue: [NSString stringWithFormat: @"%lu", (unsigned long)[kindStatistic fileCount]]];
        [[cell textField] setAccessibilityLabel: header];
		return cell;
	}

	return nil;
}

- (void) syncTableSelectionFromArrayController
{
	NSArray *objects = [_kindsTableArrayController arrangedObjects];
	NSInteger desiredRow = NSNotFound;
	id selection = [_kindsTableArrayController selection];
	if ( [objects isKindOfClass: [NSArray class]] && selection != nil && !NSIsControllerMarker( selection ) )
	{
		NSUInteger index = [objects indexOfObjectIdenticalTo: selection];
		if ( index == NSNotFound && [selection isKindOfClass: [FileKindStatistic class]] )
			index = [self indexOfKindName: [(FileKindStatistic *)selection kindName]];
		if ( index == NSNotFound )
			index = [objects indexOfObject: selection];
		if ( index != NSNotFound )
			desiredRow = (NSInteger)index;
	}
	NSIndexSet *desired = desiredRow != NSNotFound ? [NSIndexSet indexSetWithIndex: desiredRow] : [NSIndexSet indexSet];
	if ( ![[_tableView selectedRowIndexes] isEqualToIndexSet: desired] )
	{
        _syncingTableSelection = YES;
        [_tableView selectRowIndexes: desired byExtendingSelection: NO];
        _syncingTableSelection = NO;
    }
}

#pragma mark --------NSTableView notifications-----------------

- (void) tableViewSelectionDidChange: (NSNotification *) aNotification
{
    NSInteger row = [_tableView selectedRow];
    NSIndexSet *selectedRows = [_tableView selectedRowIndexes];
    if ( ![[_kindsTableArrayController selectionIndexes] isEqualToIndexSet: selectedRows] )
        [_kindsTableArrayController setSelectionIndexes: selectedRows];
    NSArray *objects = [_kindsTableArrayController arrangedObjects];
    NSString *kind = nil;
    if ( [objects isKindOfClass: [NSArray class]] && row >= 0 && (NSUInteger)row < [objects count] )
    {
        id stat = [objects objectAtIndex: row];
        if ( [stat isKindOfClass: [FileKindStatistic class]] )
            kind = [(FileKindStatistic *)stat kindName];
    }
    if ( _syncingTableSelection )
        return;
    [self setSelectedKindName: kind];
    NSDictionary *info = [NSDictionary dictionaryWithObject: kind ? (id)kind : (id)[NSNull null]
                                                     forKey: DIXTreeMapHighlightKindKey];
    [[NSNotificationCenter defaultCenter] postNotificationName: DIXTreeMapHighlightKindNotification
                                                        object: [self document]
                                                      userInfo: info];
}

#pragma mark --------KVO-----------------

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	LOG( @"FileKindsTableColumn.observeValueForKeyPath: keyPath: %@, change dict:%@", keyPath, change );
	
	if ( context == UseSmallFontInKindStatistic )
		[self setTableViewFont];
	else if ( context == ShareKindColors )
	{
		[_cushionImages release];
		_cushionImages = nil;
		
		[_tableView setNeedsDisplay: YES];
	}
	else if ( object == _kindsTableArrayController )
	{
		if ( [keyPath isEqualToString: @"arrangedObjects"] )
		{
			if ( _cushionImages != nil )
                [_cushionImages removeAllObjects];
            [_tableView reloadData];
            [self syncTableSelectionFromArrayController];
            [self scheduleSelectionRestoreByKindName];
		}
        else if ( [keyPath isEqualToString: @"selection"] )
            [self syncTableSelectionFromArrayController];
	}
}

- (void) setSelectedKindName: (NSString *) kindName
{
    if ( _selectedKindName == kindName )
        return;
    if ( kindName != nil && _selectedKindName != nil && [_selectedKindName isEqualToString: kindName] )
        return;
    [_selectedKindName release];
    _selectedKindName = [kindName copy];
}

- (FileKindStatistic *) kindStatisticAtRow: (NSInteger) row
{
    NSArray *objects = [_kindsTableArrayController arrangedObjects];
    if ( ![objects isKindOfClass: [NSArray class]] || row < 0 || (NSUInteger)row >= [objects count] )
        return nil;
    id object = [objects objectAtIndex: (NSUInteger)row];
    return [object isKindOfClass: [FileKindStatistic class]] ? (FileKindStatistic *)object : nil;
}

- (NSUInteger) indexOfKindName: (NSString *) kindName
{
    if ( kindName == nil )
        return NSNotFound;
    NSArray *objects = [_kindsTableArrayController arrangedObjects];
    if ( ![objects isKindOfClass: [NSArray class]] )
        return NSNotFound;
    NSUInteger i;
    for ( i = 0; i < [objects count]; i++ )
    {
        id object = [objects objectAtIndex: i];
        if ( [object isKindOfClass: [FileKindStatistic class]] &&
             [[(FileKindStatistic *)object kindName] isEqualToString: kindName] )
        {
            return i;
        }
    }
    return NSNotFound;
}

- (void) scheduleSelectionRestoreByKindName
{
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(restoreSelectionByKindName) object: nil];
    [self performSelector: @selector(restoreSelectionByKindName) withObject: nil afterDelay: 0];
}

- (void) restoreSelectionByKindName
{
    NSArray *objects = [_kindsTableArrayController arrangedObjects];
    if ( ![objects isKindOfClass: [NSArray class]] )
        return;

    NSString *kindName = [[_selectedKindName retain] autorelease];
    NSUInteger index = [self indexOfKindName: kindName];
    if ( kindName != nil && index == NSNotFound )
    {
        NSDictionary *statistics = [[self document] kindStatistics];
        BOOL statisticsLoaded = [statistics isKindOfClass: [NSDictionary class]] && [statistics count] > 0;
        if ( statisticsLoaded )
        {
            // the previously selected kind is no longer present in the refreshed statistics
            [self setSelectedKindName: nil];
        }
    }

    NSIndexSet *desired = index != NSNotFound ? [NSIndexSet indexSetWithIndex: index] : [NSIndexSet indexSet];
    if ( ![[_kindsTableArrayController selectionIndexes] isEqualToIndexSet: desired] )
    {
        _syncingTableSelection = YES;
        [_kindsTableArrayController setSelectionIndexes: desired];
        _syncingTableSelection = NO;
    }
    [self syncTableSelectionFromArrayController];
}

//returns a cushion image for a given row in the tableview
- (NSImage*) colorImageForRow: (int) row column: (NSTableColumn*) column
{
    FileKindStatistic *kindStatistic = [self kindStatisticAtRow: row];
    if ( kindStatistic == nil )
        return nil;
    NSString *kindName = [kindStatistic kindName];
    if ( kindName == nil )
        kindName = @"";

	if ( _cushionImages == nil )
		_cushionImages = [[NSMutableDictionary alloc] init];
		
	NSImage *image = [_cushionImages objectForKey: kindName];
	
	NSSize cellSize = NSMakeSize( [column width], [_tableView rowHeight] );
	
	//if we don't have any image for that row yet or the cell size has changed, create a new image
	if ( image == nil || !NSEqualSizes( [image size], cellSize ) )
	{
		//create a bitmap with 24 bit color depth and no alpha component							 
		NSBitmapImageRep* bitmap = [[ NSBitmapImageRep alloc]
										initRGBBitmapWithWidth: cellSize.width height: cellSize.height];
		
		//..and draw a cushion in that bitmap
		TMVCushionRenderer *cushionRenderer = [(TMVCushionRenderer*) [TMVCushionRenderer alloc]
											   initWithRect: NSMakeRect(0, 0, cellSize.width, cellSize.height)];
		
		FileTypeColors *kindColors = [[self document] fileTypeColors];
		[cushionRenderer setColor: [kindColors colorForKind: kindName]];
		
		[cushionRenderer addRidgeByHeightFactor: 0.5];
		[cushionRenderer renderCushionInBitmap: bitmap];
		
		[cushionRenderer release];
		
		//put an image with the cushion in the _cushionImages array for the next time this row is about to be drawn
		image = [bitmap suitableImageForView: _tableView];
		[bitmap release];
		
		if ( image != nil )
            [_cushionImages setObject: image forKey: kindName];
	}

	return image;
}

- (void) setTableViewFont
{
	float fontSize = 0;
	if ( [[NSUserDefaults standardUserDefaults] boolForKey: UseSmallFontInKindStatistic] )
		fontSize = [NSFont smallSystemFontSize];
	else
		fontSize = [NSFont systemFontSize];
	
	NSFont *font = [NSFont systemFontOfSize: fontSize];

	[_tableView setFont: font];
	[_tableView setRowHeight: fontSize + 4];
    DIXUpdateVisibleCellFonts( _tableView, font );
    [_tableView setNeedsDisplay: YES];
}

#pragma mark --------document notifications-----------------

- (void) documentSelectionChanged: (NSNotification*) notification
{
	FileSystemDoc *doc = [self document];
	
    DIXNodeSnapshot *item = [doc selectedItem];
    NSString *desiredKindName = nil;
    if ( item != nil && item.type == DIXNodeTypeFile && ![item isPlaceholder] )
    {
        if ( ![doc itemIsNode: item] )
        {
            //optimization: if item is a folder, remove selection (as it is not in the list anyway)
            FileKindStatistic *stat = [doc kindStatisticForItem: item];
            desiredKindName = stat != nil ? [stat kindName] : [item kindName];
        }
    }
    [self setSelectedKindName: desiredKindName];

    NSUInteger desiredIndex = [self indexOfKindName: desiredKindName];
    NSIndexSet *desired = desiredIndex != NSNotFound ? [NSIndexSet indexSetWithIndex: desiredIndex] : [NSIndexSet indexSet];
    if ( ![[_kindsTableArrayController selectionIndexes] isEqualToIndexSet: desired] )
    {
        _syncingTableSelection = YES;
        [_kindsTableArrayController setSelectionIndexes: desired];
        _syncingTableSelection = NO;
    }
	[self syncTableSelectionFromArrayController];
}

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(restoreSelectionByKindName) object: nil];
	NSUserDefaultsController *sharedDefsController = [NSUserDefaultsController sharedUserDefaultsController];
	[sharedDefsController removeObserver: self forKeyPath: [@"values." stringByAppendingString: UseSmallFontInKindStatistic]];
	[sharedDefsController removeObserver: self forKeyPath: [@"values." stringByAppendingString: ShareKindColors]];
    
	[_kindsTableArrayController removeObserver: self forKeyPath: @"arrangedObjects"];
    [_kindsTableArrayController removeObserver: self forKeyPath: @"selection"];
	
    [[NSNotificationCenter defaultCenter] removeObserver: self];
}

@end
