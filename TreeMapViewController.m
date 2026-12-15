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

#import "TreeMapViewController.h"
#import <TreeMapView/TreeMapView.h>
#import "MainWindowController.h"
#import "FileSizeFormatter.h"
#import "FSItem-Utilities.h"
#import "FSItemChange.h"

@interface TreeMapViewController(Private)

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context;
- (void) onDocumentSelectionChanged;
- (void) reloadData;
- (BOOL) changeAffectsZoomedItem: (FSItemChange *) change;
- (void) setupLegendView;
- (void) rebuildLegend;
- (void) repositionLegend;
- (void) legendButtonClicked: (NSButton *) sender;
- (void) highlightKindChanged: (NSNotification *) notification;
- (void) treeMapFrameChanged: (NSNotification *) notification;

@end

NSString * const DIXTreeMapHighlightKindNotification = @"DIXTreeMapHighlightKind";
NSString * const DIXTreeMapHighlightKindKey = @"kindName";

static BOOL DIXTreeMapIsDarkAppearance(NSView *view)
{
    if ( @available(macOS 10.14, *) )
    {
        NSAppearanceName match = [[view effectiveAppearance] bestMatchFromAppearancesWithNames:
                                  @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        return [match isEqualToString: NSAppearanceNameDarkAqua];
    }
    return NO;
}

@implementation TreeMapViewController

- (void) awakeFromNib
{
	FileSystemDoc *doc = [self document];
	
	NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
	
    [notificationCenter addObserver: self
						   selector: @selector(zoomedItemChanged:)
							   name: ZoomedItemChangedNotification
							 object: doc];
	
    [notificationCenter addObserver: self
						   selector: @selector(viewOptionChanged:)
							   name: ViewOptionChangedNotification
							 object: doc];
	
    [notificationCenter addObserver: self
						   selector: @selector(itemsChanged:)
							   name: FSItemsChangedNotification
							 object: doc];
	
    [notificationCenter addObserver: self
						   selector: @selector(windowWillClose:)
							   name: NSWindowWillCloseNotification
							 object: [_treeMapView window]];
	
    [_fileNameTextField setStringValue: @""];
    [_fileSizeTextField setStringValue: @""];
	
	//set up KVO
	[doc addObserver: self forKeyPath: DocKeySelectedItem options: NSKeyValueObservingOptionNew context: nil];
	[[NSUserDefaultsController sharedUserDefaultsController] addObserver: self
															  forKeyPath: [@"values." stringByAppendingString: ShareKindColors]
																 options: 0
																 context: ShareKindColors];
	
	[doc addObserver: self forKeyPath: @"kindStatistics" options: 0 context: NULL];
    [notificationCenter addObserver: self
                           selector: @selector(highlightKindChanged:)
                               name: DIXTreeMapHighlightKindNotification
                             object: doc];
    [notificationCenter addObserver: self
                           selector: @selector(treeMapFrameChanged:)
                               name: NSViewFrameDidChangeNotification
                             object: _treeMapView];
    [self setupLegendView];
    [self rebuildLegend];
    [_treeMapView setAccessibilityLabel: NSLocalizedString(@"Treemap", @"")];
    [_treeMapView setAccessibilityHelp: NSLocalizedString(@"Shows folder and file sizes as rectangles. Use arrow keys to select items and press Return to zoom into folders.", @"")];
    [_treeMapView setAccessibilityRole: NSAccessibilityGroupRole];
    [_fileNameTextField setAccessibilityLabel: NSLocalizedString(@"Selected item", @"")];
    [_fileSizeTextField setAccessibilityLabel: NSLocalizedString(@"Selected item size", @"")];
	
	//create "free space" and "other space" items
	//(don't use [self rootItem] as we want the root, not the zoomed item)
	FSItem *rootItem =  [[self document] rootItem];
	
	_otherSpaceItem = [[FSItem alloc] initAsOtherSpaceItemForParent: rootItem];
	_freeSpaceItem = [[FSItem alloc] initAsFreeSpaceItemForParent: rootItem];
	
	[self reloadData];
}

- (void) dealloc
{
	[_otherSpaceItem release];
	[_freeSpaceItem release];
    [_highlightedKind release];
    [_legendStackView release];
    [_legendBackdrop release];
    
    [super dealloc];
}

- (FileSystemDoc*) document
{
    if ( _document == nil && _treeMapView != nil )
        _document = [MainWindowController documentForView: _treeMapView];

    return _document;
}

- (FSItem*) rootItem
{
    return [[self document] zoomedItem];
}

#pragma mark --------TreeMapView data source-----------------

- (id) treeMapView: (TreeMapView*) view child: (NSUInteger) index ofItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );
	
	if ( fsItem == [self rootItem]
		 && index >= [fsItem childCount] )
	{
		if ( ( index - [fsItem childCount] ) == 0 )
			return [[self document] showOtherSpace] ? _otherSpaceItem : _freeSpaceItem;
		else
			return _freeSpaceItem;
	}
	else
		return [fsItem childAtIndex: index];
}

- (BOOL) treeMapView: (TreeMapView*) view isNode: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

    return ![fsItem isSpecialItem] && [[self document] itemIsNode: fsItem];
}

- (unsigned) treeMapView: (TreeMapView*) view numberOfChildrenOfItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

    unsigned childCount = [fsItem childCount];
	
	//items representing other space and free space
	if ( fsItem == [self rootItem] )
	{
		FileSystemDoc *doc = [self document];
		if ( [doc showFreeSpace] )
			childCount ++;
		if ( [doc showOtherSpace] )
			childCount ++;
	}
	
	return childCount;
}

- (unsigned long long) treeMapView: (TreeMapView*) view weightByItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

	unsigned long long size = [fsItem sizeValue];
	
	//add sizes of items representing other space and free space
	if ( fsItem == [self rootItem] )
	{
		FileSystemDoc *doc = [self document];
		if ( [doc showFreeSpace] )
			size += [_freeSpaceItem sizeValue];
		if ( [doc showOtherSpace] )
			size += [_otherSpaceItem sizeValue];
	}
	
    return size;
}

#pragma mark --------TreeMapView delegates-----------------

- (NSString*) treeMapView: (TreeMapView*) view getToolTipByItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );
    if ( [fsItem isSpecialItem] )
        return [fsItem displayName];
    FileSizeFormatter *formatter = [[[FileSizeFormatter alloc] init] autorelease];
    NSString *size = [formatter stringForObjectValue: [fsItem size]] ?: @"";
    return [NSString stringWithFormat: @"%@\n%@", [fsItem path], size];
}

- (NSString*) treeMapView: (TreeMapView*) view labelForItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );
    if ( [fsItem isSpecialItem] )
        return nil;
    return [fsItem displayName];
}

- (void) treeMapView: (TreeMapView*) view activateItem: (id) item
{
    if ( ![item isKindOfClass: [FSItem class]] )
        return;
    FSItem *fsItem = (FSItem *)item;
    if ( [fsItem isSpecialItem] )
        return;
    FileSystemDoc *doc = [self document];
    [doc setSelectedItem: fsItem];
    if ( [fsItem isFolder] && fsItem != [doc zoomedItem] && ![_treeMapView zoomingInProgress] )
    {
        [doc zoomIntoItem: fsItem];
        for ( NSWindowController *controller in [doc windowControllers] )
            [controller synchronizeWindowTitleWithDocumentName];
    }
}

- (void) treeMapViewZoomOut: (TreeMapView*) view
{
    FileSystemDoc *doc = [self document];
    FSItem *currentZoomedItem = [doc zoomedItem];
    if ( currentZoomedItem == [doc rootItem] || [_treeMapView zoomingInProgress] )
        return;
    [doc zoomOutOneStep];
    [doc setSelectedItem: currentZoomedItem];
    for ( NSWindowController *controller in [doc windowControllers] )
        [controller synchronizeWindowTitleWithDocumentName];
}

- (void) treeMapView: (TreeMapView*) view willDisplayItem: (id) item withRenderer: (TMVItem*) renderer
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );
	
	NSColor *color = nil;
    BOOL isDark = DIXTreeMapIsDarkAppearance( _treeMapView );
	
	switch ( [fsItem type] )
	{
		case FileFolderItem:
			color = [[[self document] fileTypeColors] colorForItem: fsItem];
			break;
		case FreeSpaceItem:
            // Free space is intentionally neutral; tone it down in dark appearance
            // so it does not glare against the window background.
            color = isDark
                ? [NSColor colorWithSRGBRed: 0.24 green: 0.24 blue: 0.26 alpha: 1.0]
                : [NSColor colorWithSRGBRed: 0.72 green: 0.72 blue: 0.74 alpha: 1.0];
			break;
		case OtherSpaceItem:
            color = isDark
                ? [NSColor colorWithSRGBRed: 0.13 green: 0.13 blue: 0.14 alpha: 1.0]
                : [NSColor colorWithSRGBRed: 0.22 green: 0.22 blue: 0.23 alpha: 1.0];
			break;
	}
	
    if ( _highlightedKind != nil && [fsItem type] == FileFolderItem
        && ![[fsItem kindName] isEqualToString: _highlightedKind] )
    {
        color = isDark
            ? [NSColor colorWithSRGBRed: 0.16 green: 0.16 blue: 0.18 alpha: 1.0]
            : [NSColor colorWithSRGBRed: 0.76 green: 0.76 blue: 0.78 alpha: 1.0];
    }
    if ( color == nil )
        color = isDark
            ? [NSColor colorWithSRGBRed: 0.24 green: 0.24 blue: 0.26 alpha: 1.0]
            : [NSColor colorWithSRGBRed: 0.72 green: 0.72 blue: 0.74 alpha: 1.0];
	[renderer setCushionColor: color];
}

- (void) treeMapView: (TreeMapView*) view willShowMenuForEvent: (NSEvent*) event
{
    if ( [event type] == NSRightMouseDown )
    {
        //right mouse click -> context menu
        //select the item hit by the click,
        //so the user gets feedback for which item the menu is shown 
        NSPoint point = [event locationInWindow];

        TMVCellId cell = [_treeMapView cellIdByPoint: point inViewCoords: NO];
        NSAssert1( cell != nil, @"No item at %@", NSStringFromPoint(point) );
		
		FSItem *fsItem = [_treeMapView itemByCellId: cell];

		if ( ![fsItem isSpecialItem] )
		{
			FileSystemDoc *document = [self document];
			[document setSelectedItem: fsItem];
		}
		
		[self onDocumentSelectionChanged];
    }
}

#pragma mark --------TreeMapView notifications-----------------

- (void)treeMapViewItemTouched: (NSNotification*) notification
{
    FSItem *fsItem = [[notification userInfo] objectForKey: TMVTouchedItem];

    if ( fsItem == nil )
    {
        [_fileNameTextField setStringValue: @""];
        [_fileSizeTextField setStringValue: @""];
    }
    else
    {
        NSString *displayName = [fsItem displayName];
		FileSizeFormatter *sizeFormatter = [[[FileSizeFormatter alloc] init] autorelease];
		NSString *size = [sizeFormatter stringForObjectValue: [fsItem size]];
		
		if ( ![fsItem isSpecialItem] )
		{
			displayName = [displayName stringByAppendingFormat: @" (%@)", [fsItem displayFolderName]];        			
			
			[_fileSizeTextField setStringValue: [NSString stringWithFormat: @"%@, %@", [fsItem kindName], size]];
		}
		else
		{
			[_fileSizeTextField setStringValue: @""];
			[_fileSizeTextField setStringValue: size];
		}
			
        [_fileNameTextField setStringValue: displayName];
    }
}

- (void) treeMapViewSelectionDidChange: (NSNotification*) notification
{
    FSItem *item = [(TreeMapView*)_treeMapView selectedItem];

    FileSystemDoc *doc = [self document];

    //if we are notified about the selection change after we've set the selection by ourself
    //(e.g. in 'onDocumentSelectionChanged') we don't want to post any notification
    if ( [doc selectedItem] != item
		 && ![item isSpecialItem] )
    {
        [doc setSelectedItem: item];
    }
}

#pragma mark --------document notifications-----------------

- (BOOL) changeAffectsZoomedItem: (FSItemChange *) change
{
    if ( change == nil || change.type == FSItemChangeReload )
        return YES;
    if ( change.type == FSItemChangeBatch )
    {
        for ( FSItemChange *subChange in change.changes )
        {
            if ( [self changeAffectsZoomedItem: subChange] )
                return YES;
        }
        return NO;
    }
    FSItem *zoomedItem = [self rootItem];
    if ( zoomedItem == nil )
        return YES;
    if ( change.parent == nil && change.oldItem != nil )
        return YES;
    FSItem *candidates[7] = { change.parent, change.oldParent, change.newParent, change.item, change.oldItem, change.newItem, change.parent };
    for ( int i = 0; i < 6; i++ )
    {
        FSItem *candidate = candidates[i];
        if ( candidate == nil )
            continue;
        if ( candidate == zoomedItem || [candidate isDescendantOf: zoomedItem] )
            return YES;
    }
    return NO;
}

- (void) itemsChanged: (NSNotification*) notification
{
    FSItemChange *change = [[notification userInfo] objectForKey: FSItemChangeKey];
    if ( [self changeAffectsZoomedItem: change] == NO )
        return;

	//create new "free space" and "other space" items
	//(don't use [self rootItem] as we want the root, not the zoomed item)
	FSItem *rootItem =  [[self document] rootItem];
	
	[_otherSpaceItem release];
	_otherSpaceItem = [[FSItem alloc] initAsOtherSpaceItemForParent: rootItem];
	[_freeSpaceItem release];
	_freeSpaceItem = [[FSItem alloc] initAsFreeSpaceItemForParent: rootItem];
	
    [self reloadData];
}

- (void) zoomedItemChanged: (NSNotification*) notification
{
    [self rebuildLegend];
	//just do a reload if animated zooming is turned off
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey: AnimatedZooming] )
	{
		[self reloadData];
	}
	else
	{
		FSItem *oldZoomedItem = [[notification userInfo] objectForKey: OldItem];
		FSItem *newZoomedItem = [[notification userInfo] objectForKey: NewItem];
		NSAssert( newZoomedItem == [self rootItem], @"invalid new zoomed item" );
		
		//did we zoom in or out?
		BOOL didZoomIn = [newZoomedItem isDescendantOf: oldZoomedItem];
		
		if ( didZoomIn )
		{
			NSArray *itemPath = [newZoomedItem fsItemPathFromAncestor: oldZoomedItem];
			[_treeMapView reloadAndPerformZoomIntoItem: itemPath];
		}
		else
		{
			NSArray *itemPath = [oldZoomedItem fsItemPathFromAncestor: newZoomedItem];
			[_treeMapView reloadAndPerformZoomOutofItem: itemPath];
		}
	}
}

- (void) viewOptionChanged: (NSNotification*) notification
{
	NSString *theOption = [[notification userInfo] objectForKey:ChangedViewOption];
	
	if ( [theOption isEqualToString: ShowPackageContents]
		 || [theOption isEqualToString: ShowPhysicalFileSize]
		 || [theOption isEqualToString: IgnoreCreatorCode]
		 || [theOption isEqualToString: ShowOtherSpace]
		 || [theOption isEqualToString: ShowFreeSpace] )
	{
		[self reloadData];
		
		//restore selection
		[self onDocumentSelectionChanged];
	}
}

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
	[[self document] removeObserver: self forKeyPath: DocKeySelectedItem];
    @try { [[self document] removeObserver: self forKeyPath: @"kindStatistics"]; } @catch (NSException *e) {}
	
    [[NSNotificationCenter defaultCenter] removeObserver: self];
	[[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: ShareKindColors]];
}

@end

@implementation TreeMapViewController(Private)

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context
{
	if ( context == ShareKindColors )
	{
		[_treeMapView invalidateCanvasCache];
		[_treeMapView setNeedsDisplay: YES];
	}
	else if ( object == [self document] )
	{
		if ( [keyPath isEqualToString: DocKeySelectedItem] )
			[self onDocumentSelectionChanged];
        else if ( [keyPath isEqualToString: @"kindStatistics"] )
            [self rebuildLegend];
	}
}

- (void) onDocumentSelectionChanged
{
	FSItem *item = [[self document] selectedItem];
    if ( item != nil )
        [_treeMapView setAccessibilityValue: [NSString stringWithFormat: NSLocalizedString(@"Selected: %@", @""), [item displayPath] ?: [item displayName] ?: @""]];
    else
        [_treeMapView setAccessibilityValue: @""];
	
	if ( item == (FSItem*) [_treeMapView selectedItem] )
		return;

	if ( item == nil )
		[_treeMapView selectItemByCellId: nil];
	else
		[_treeMapView selectItemByPathToItem: [item fsItemPathFromAncestor: [self rootItem]]];
}

- (void) reloadData;
{
	[_treeMapView reloadData];
	[self onDocumentSelectionChanged];
}

- (void) setupLegendView
{
    if ( _legendBackdrop != nil )
        return;
    _legendBackdrop = [[NSVisualEffectView alloc] initWithFrame: NSMakeRect(8, 8, 180, 20)];
    [_legendBackdrop setMaterial: NSVisualEffectMaterialPopover];
    [_legendBackdrop setBlendingMode: NSVisualEffectBlendingModeWithinWindow];
    [_legendBackdrop setState: NSVisualEffectStateFollowsWindowActiveState];
    [_legendBackdrop setWantsLayer: YES];
    [[_legendBackdrop layer] setCornerRadius: 6.0];
    [_legendBackdrop setAccessibilityLabel: NSLocalizedString(@"File kind color legend", @"")];
    [_legendBackdrop setAccessibilityRole: NSAccessibilityGroupRole];

    _legendStackView = [[NSView alloc] initWithFrame: NSInsetRect([_legendBackdrop bounds], 6.0, 4.0)];
    [_legendBackdrop addSubview: _legendStackView];
    [_treeMapView addSubview: _legendBackdrop];
}

- (void) rebuildLegend
{
    if ( _legendStackView == nil )
        return;
    [[_legendStackView subviews] makeObjectsPerformSelector: @selector(removeFromSuperview)];

    FileSystemDoc *doc = [self document];
    if ( doc == nil )
        return;
    NSArray *stats = [[[[doc kindStatistics] allValues] sortedArrayUsingSelector: @selector(compareSizeDescendingly:)] retain];
    NSUInteger count = 0;
    CGFloat maxWidth = 120.0;
    FileTypeColors *colors = [doc fileTypeColors];
    NSFont *font = [NSFont systemFontOfSize: 10.0];
    NSMutableParagraphStyle *paragraphStyle = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [paragraphStyle setLineBreakMode: NSLineBreakByTruncatingTail];
    NSMutableArray *buttons = [NSMutableArray array];
    for ( FileKindStatistic *stat in stats )
    {
        if ( count >= 10 )
            break;
        NSString *kind = [stat kindName];
        if ( [kind length] == 0 )
            continue;
        NSColor *color = [colors colorForKind: kind] ?: [NSColor systemBlueColor];
        NSDictionary *textAttributes = [NSDictionary dictionaryWithObjectsAndKeys:
                                        font, NSFontAttributeName,
                                        [NSColor labelColor], NSForegroundColorAttributeName,
                                        paragraphStyle, NSParagraphStyleAttributeName,
                                        nil];
        NSMutableAttributedString *title = [[[NSMutableAttributedString alloc] initWithString: @"\u25A0 "
                                                                                   attributes: textAttributes] autorelease];
        [title addAttribute: NSForegroundColorAttributeName value: color range: NSMakeRange(0, 1)];
        NSString *label = [NSString stringWithFormat: @" %@", [NSString stringWithFormat: NSLocalizedString(@"%@ (%lu)", @""), kind, (unsigned long)[stat fileCount]]];
        [title appendAttributedString: [[[NSAttributedString alloc] initWithString: label
                                                                         attributes: textAttributes] autorelease]];
        maxWidth = MAX(maxWidth, ceil([title size].width) + 6.0);

        NSButton *button = [[NSButton alloc] initWithFrame: NSMakeRect(0, 0, maxWidth, 18.0)];
        [button setBordered: NO];
        [button setAlignment: NSLeftTextAlignment];
        [button setAttributedTitle: title];
        [button setTarget: self];
        [button setAction: @selector(legendButtonClicked:)];
        [button setRepresentedObject: kind];
        [button setState: (_highlightedKind != nil && [_highlightedKind isEqualToString: kind]) ? NSOnState : NSOffState];
        [button setAccessibilityLabel: [NSString stringWithFormat: NSLocalizedString(@"Highlight %@ blocks", @""), kind]];
        [button setAccessibilityHelp: NSLocalizedString(@"Activate to highlight blocks of this kind.", @"")];
        [_legendStackView addSubview: button];
        [buttons addObject: button];
        [button release];
        count++;
    }
    [stats release];

    CGFloat rowHeight = 18.0;
    CGFloat spacing = 1.0;
    CGFloat stackHeight = count > 0 ? count * rowHeight + (count - 1) * spacing : 0.0;
    [_legendStackView setFrame: NSMakeRect(6.0, 4.0, maxWidth, stackHeight)];
    NSUInteger index = 0;
    for ( NSButton *button in buttons )
    {
        CGFloat y = stackHeight - (index + 1) * rowHeight - index * spacing;
        [button setFrame: NSMakeRect(0.0, y, maxWidth, rowHeight)];
        index++;
    }
    [_legendBackdrop setHidden: count == 0];
    [self repositionLegend];
}

- (void) repositionLegend
{
    if ( _legendBackdrop == nil || [_legendBackdrop isHidden] )
        return;
    NSSize stackSize = [_legendStackView frame].size;
    NSSize backdropSize = NSMakeSize(stackSize.width + 12.0, stackSize.height + 8.0);
    NSRect bounds = [_treeMapView bounds];
    NSRect frame = NSMakeRect(8.0, MAX(8.0, NSHeight(bounds) - backdropSize.height - 8.0),
                              backdropSize.width, backdropSize.height);
    [_legendBackdrop setFrame: frame];
}

- (void) treeMapFrameChanged: (NSNotification *) notification
{
    [self repositionLegend];
}

- (void) legendButtonClicked: (NSButton *) sender
{
    NSString *kind = [sender representedObject];
    NSString *newKind = nil;
    if ( _highlightedKind == nil || ![kind isEqualToString: _highlightedKind] )
        newKind = kind;
    NSDictionary *info = [NSDictionary dictionaryWithObject: newKind ? (id)newKind : (id)[NSNull null]
                                                     forKey: DIXTreeMapHighlightKindKey];
    [[NSNotificationCenter defaultCenter] postNotificationName: DIXTreeMapHighlightKindNotification
                                                        object: [self document]
                                                      userInfo: info];
}

- (void) highlightKindChanged: (NSNotification *) notification
{
    id value = [[notification userInfo] objectForKey: DIXTreeMapHighlightKindKey];
    NSString *kind = (value == nil || value == [NSNull null]) ? nil : value;
    if ( kind == _highlightedKind || [kind isEqualToString: _highlightedKind] )
        return;
    [_highlightedKind release];
    _highlightedKind = [kind copy];
    [self rebuildLegend];
    [_treeMapView invalidateCanvasCache];
    [_treeMapView setNeedsDisplay: YES];
}

@end
