//
//  TreeMapViewController.m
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
#import "DIXTreeMapSnapshot.h"
#import "DIXNodeSnapshot.h"

static const NSTimeInterval DIXTreeMapResizeReloadDelay = 0.15;
static const NSTimeInterval DIXTreeMapDeferredApplyDelay = 0.15;

@interface TreeMapViewController()
{
    DIXTreeMapSnapshot *_currentSnapshot;
    DIXQueryToken *_snapshotToken; // owned retained (+1) query token
    NSTimer *_reloadTimer;
    NSTimer *_deferredTimer;
    DIXTreeMapSnapshot *_deferredSnapshot;
    NSUInteger _requestSerial;

    DIXNodeSnapshot *_zoomOldSnapshot;
    DIXNodeSnapshot *_zoomNewSnapshot;
    BOOL _pendingZoomAnimation;
    BOOL _deferredFallbackReload;
    BOOL _frameChangedDuringPendingZoom;
    BOOL _updatingSelection;
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context;
- (void) onDocumentSelectionChanged;
- (void) reloadData;
- (BOOL) changeAffectsZoomedItem: (DIXModelChange *) change;
- (void) setupLegendView;
- (void) rebuildLegend;
- (void) repositionLegend;
- (void) legendButtonClicked: (NSButton *) sender;
- (void) highlightKindChanged: (NSNotification *) notification;
- (void) treeMapFrameChanged: (NSNotification *) notification;

- (DIXTreeMapNode *) nodeForItem: (id) item;
- (BOOL) isSelectableNode: (DIXTreeMapNode *) node;
- (void) scheduleSnapshotReloadAfterDelay: (NSTimeInterval) delay;
- (void) cancelPendingSnapshotRequest;
- (void) cancelDeferredSnapshot;
- (void) scheduleDeferredTimerAfterDelay: (NSTimeInterval) delay;
- (void) startSnapshotRequest;
- (void) reloadTimerFired: (NSTimer *) timer;
- (void) deferredTimerFired: (NSTimer *) timer;
- (void) applySnapshot: (DIXTreeMapSnapshot *) snapshot;
- (void) clearPendingZoomAnimation;
- (NSArray *) nodePathInSnapshot: (DIXTreeMapSnapshot *) snapshot toNodeID: (DIXNodeID) nodeID;
- (BOOL) isZoomingInProgress;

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

static DIXNodeSnapshot *DIXTreeMapSnapshotFromUserInfo(NSDictionary *userInfo, NSString *key)
{
    id value = [userInfo objectForKey: key];
    if ( [value isKindOfClass: [DIXNodeSnapshot class]] )
        return (DIXNodeSnapshot *)value;
    return nil;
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

    [self scheduleSnapshotReloadAfterDelay: 0.0];
}

- (void) dealloc
{
    [self cancelPendingSnapshotRequest];
    [self cancelDeferredSnapshot];
    [_reloadTimer invalidate];
    [_reloadTimer release];
    [_deferredTimer invalidate];
    [_deferredTimer release];
    [_currentSnapshot release];
    [_zoomOldSnapshot release];
    [_zoomNewSnapshot release];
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

- (DIXNodeSnapshot*) rootItem
{
    return [[self document] zoomedItem];
}

- (DIXTreeMapSnapshot*) currentSnapshot
{
    return _currentSnapshot;
}

#pragma mark --------TreeMapView data source-----------------

- (id) treeMapView: (TreeMapView*) view child: (NSUInteger) index ofItem: (id) item
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    if ( node == nil )
        return nil;
    NSArray<DIXTreeMapNode *> *children = [node children];
    if ( index >= [children count] )
        return nil;
    return [children objectAtIndex: index];
}

- (BOOL) treeMapView: (TreeMapView*) view isNode: (id) item
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    if ( node == nil || node.isSynthetic || node.isPlaceholder || node.isAggregate )
        return NO;
    DIXNodeSnapshot *snapshot = [node snapshot];
    if ( snapshot == nil || snapshot.type != DIXNodeTypeFile || snapshot.isSpecialItem )
        return NO;
    return [[self document] itemIsNode: snapshot];
}

- (unsigned) treeMapView: (TreeMapView*) view numberOfChildrenOfItem: (id) item
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    if ( node == nil )
        return 0;
    return (unsigned)[[node children] count];
}

- (unsigned long long) treeMapView: (TreeMapView*) view weightByItem: (id) item
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    return node != nil ? [node weight] : 0;
}

#pragma mark --------TreeMapView delegates-----------------

- (NSString*) treeMapView: (TreeMapView*) view getToolTipByItem: (id) item
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    if ( node == nil )
        return nil;
    DIXNodeSnapshot *snapshot = [node snapshot];
    if ( snapshot == nil )
        return nil;

    FileSizeFormatter *formatter = [[[FileSizeFormatter alloc] init] autorelease];
    if ( snapshot.type == DIXNodeTypeAggregate )
    {
        NSString *size = [formatter stringForObjectValue: [NSNumber numberWithUnsignedLongLong: [node weight]]] ?: @"";
        return [NSString stringWithFormat: NSLocalizedString(@"%lu smaller items (%@)", @""),
                                          (unsigned long)snapshot.childCount, size];
    }
    if ( snapshot.isSpecialItem )
        return [snapshot displayName];
    NSString *size = [formatter stringForObjectValue: [snapshot size]] ?: @"";
    return [NSString stringWithFormat: @"%@\n%@", [snapshot path], size];
}

- (NSString*) treeMapView: (TreeMapView*) view labelForItem: (id) item
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    if ( node == nil )
        return nil;
    DIXNodeSnapshot *snapshot = [node snapshot];
    if ( snapshot == nil )
        return nil;
    if ( snapshot.type == DIXNodeTypeAggregate )
    {
        return [NSString stringWithFormat: NSLocalizedString(@"%lu smaller items", @""),
                                          (unsigned long)snapshot.childCount];
    }
    if ( snapshot.isSpecialItem )
        return nil;
    return [snapshot displayName];
}

- (BOOL) treeMapView: (TreeMapView*) view shouldSelectItem: (id) item
{
    if ( ![item isKindOfClass: [DIXTreeMapNode class]] )
        return NO;
    return [self isSelectableNode: (DIXTreeMapNode *)item];
}

- (void) treeMapView: (TreeMapView*) view activateItem: (id) item
{
    if ( ![item isKindOfClass: [DIXTreeMapNode class]] )
        return;
    DIXTreeMapNode *node = (DIXTreeMapNode *)item;
    if ( ![self isSelectableNode: node] )
        return;
    DIXNodeSnapshot *snapshot = [node snapshot];
    FileSystemDoc *doc = [self document];
    [doc setSelectedItem: snapshot];

    DIXNodeSnapshot *zoomedItem = [doc zoomedItem];
    BOOL isZoomed = (zoomedItem != nil && [zoomedItem isEqual: snapshot]);
    if ( [snapshot isFolder] && !isZoomed && ![_treeMapView zoomingInProgress] )
    {
        [doc zoomIntoItem: snapshot];
        for ( NSWindowController *controller in [doc windowControllers] )
            [controller synchronizeWindowTitleWithDocumentName];
    }
}

- (void) treeMapViewZoomOut: (TreeMapView*) view
{
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *currentZoomedItem = [[[doc zoomedItem] retain] autorelease];
    DIXNodeSnapshot *rootItem = [doc rootItem];
    if ( currentZoomedItem == nil || rootItem == nil || [currentZoomedItem isEqual: rootItem]
         || [_treeMapView zoomingInProgress] )
        return;
    [doc zoomOutOneStep];
    [doc setSelectedItem: currentZoomedItem];
    for ( NSWindowController *controller in [doc windowControllers] )
        [controller synchronizeWindowTitleWithDocumentName];
}

- (void) treeMapView: (TreeMapView*) view willDisplayItem: (id) item withRenderer: (TMVItem*) renderer
{
    DIXTreeMapNode *node = [self nodeForItem: item];
    DIXNodeSnapshot *snapshot = [node snapshot];
	NSColor *color = nil;
    BOOL isDark = DIXTreeMapIsDarkAppearance( _treeMapView );
    NSColor *neutralFreeColor = isDark
        ? [NSColor colorWithSRGBRed: 0.24 green: 0.24 blue: 0.26 alpha: 1.0]
        : [NSColor colorWithSRGBRed: 0.72 green: 0.72 blue: 0.74 alpha: 1.0];
    NSColor *neutralOtherColor = isDark
        ? [NSColor colorWithSRGBRed: 0.13 green: 0.13 blue: 0.14 alpha: 1.0]
        : [NSColor colorWithSRGBRed: 0.22 green: 0.22 blue: 0.23 alpha: 1.0];

    DIXNodeType type = snapshot != nil ? snapshot.type : DIXNodeTypePlaceholder;
	switch ( type )
	{
		case DIXNodeTypeFile:
			color = [[[self document] fileTypeColors] colorForKind: [snapshot kindName]];
			break;
		case DIXNodeTypeFreeSpace:
            // Free space is intentionally neutral; tone it down in dark appearance
            // so it does not glare against the window background.
            color = neutralFreeColor;
			break;
		case DIXNodeTypeOtherSpace:
		case DIXNodeTypeAggregate:
		case DIXNodeTypePlaceholder:
            color = neutralOtherColor;
			break;
	}
	
    if ( _highlightedKind != nil && snapshot != nil && type == DIXNodeTypeFile
         && ![snapshot isSpecialItem]
         && ![[snapshot kindName] isEqualToString: _highlightedKind] )
    {
        color = isDark
            ? [NSColor colorWithSRGBRed: 0.16 green: 0.16 blue: 0.18 alpha: 1.0]
            : [NSColor colorWithSRGBRed: 0.76 green: 0.76 blue: 0.78 alpha: 1.0];
    }
    if ( color == nil )
        color = neutralFreeColor;
	[renderer setCushionColor: color];
}

- (void) treeMapView: (TreeMapView*) view willShowMenuForEvent: (NSEvent*) event
{
    if ( [event type] == NSEventTypeRightMouseDown )
    {
        //right mouse click -> context menu
        //select the item hit by the click,
        //so the user gets feedback for which item the menu is shown 
        NSPoint point = [event locationInWindow];

        TMVCellId cell = [_treeMapView cellIdByPoint: point inViewCoords: NO];
        id item = cell != nil ? [_treeMapView itemByCellId: cell] : nil;
        if ( [item isKindOfClass: [DIXTreeMapNode class]] )
        {
            DIXTreeMapNode *node = (DIXTreeMapNode *)item;
            if ( [self isSelectableNode: node] )
            {
                FileSystemDoc *document = [self document];
                [document setSelectedItem: [node snapshot]];
            }
        }

        [self onDocumentSelectionChanged];
    }
}

#pragma mark --------TreeMapView notifications-----------------

- (void)treeMapViewItemTouched: (NSNotification*) notification
{
    id item = [[notification userInfo] objectForKey: TMVTouchedItem];
    DIXTreeMapNode *node = [item isKindOfClass: [DIXTreeMapNode class]] ? (DIXTreeMapNode *)item : nil;
    DIXNodeSnapshot *snapshot = [node snapshot];

    if ( snapshot == nil )
    {
        [_fileNameTextField setStringValue: @""];
        [_fileSizeTextField setStringValue: @""];
        return;
    }

    NSString *displayName = [snapshot displayName];
    FileSizeFormatter *sizeFormatter = [[[FileSizeFormatter alloc] init] autorelease];
    NSString *size = [sizeFormatter stringForObjectValue: [snapshot size]] ?: @"";

    if ( snapshot.type == DIXNodeTypeFile && !snapshot.isSpecialItem && !snapshot.isPlaceholder )
    {
        displayName = [displayName stringByAppendingFormat: @" (%@)", [snapshot displayFolderName]];
        [_fileNameTextField setStringValue: displayName];
        [_fileSizeTextField setStringValue: [NSString stringWithFormat: @"%@, %@", [snapshot kindName], size]];
    }
    else
    {
        // Free/other space, synthetic aggregate and placeholder rows show a
        // neutral name plus formatted size without folder/kind decoration.
        [_fileNameTextField setStringValue: displayName ?: @""];
        [_fileSizeTextField setStringValue: size];
    }
}

- (void) treeMapViewSelectionDidChange: (NSNotification*) notification
{
    if ( _updatingSelection )
        return;

    id item = [(TreeMapView*)_treeMapView selectedItem];
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *current = [doc selectedItem];

    if ( item == nil )
    {
        if ( current != nil )
            [doc setSelectedItem: nil];
        return;
    }
    if ( ![item isKindOfClass: [DIXTreeMapNode class]] )
        return;
    DIXTreeMapNode *node = (DIXTreeMapNode *)item;
    if ( ![self isSelectableNode: node] )
        return;
    DIXNodeSnapshot *snapshot = [node snapshot];
    if ( current != nil && [current isEqual: snapshot] )
        return;
    [doc setSelectedItem: snapshot];
}

#pragma mark --------document notifications-----------------

- (BOOL) changeAffectsZoomedItem: (DIXModelChange *) change
{
    if ( change == nil || change.type == DIXModelChangeReload )
        return YES;
    if ( change.type == DIXModelChangeBatch )
    {
        for ( DIXModelChange *subChange in change.changes )
        {
            if ( [self changeAffectsZoomedItem: subChange] )
                return YES;
        }
        return NO;
    }

    DIXNodeSnapshot *zoomedItem = [self rootItem];
    if ( zoomedItem == nil )
        return YES;

    if ( change.parent == nil && (change.oldItem != nil || change.newItem != nil) )
        return YES;

    DIXNodeSnapshot *candidates[6] = { change.parent, change.oldParent, change.newParent,
                                       change.item, change.oldItem, change.newItem };
    for ( int i = 0; i < 6; i++ )
    {
        DIXNodeSnapshot *candidate = candidates[i];
        if ( candidate == nil )
            continue;
        if ( [candidate isEqual: zoomedItem] || [candidate isDescendantOfSnapshot: zoomedItem] )
            return YES;
    }

    DIXNodeID candidateIDs[6] = { change.parentID, change.oldParentID, change.newParentID,
                                  change.itemID, change.oldItemID, change.newItemID };
    for ( int i = 0; i < 6; i++ )
    {
        if ( candidateIDs[i] != DIXInvalidNodeID && candidateIDs[i] == zoomedItem.nodeID )
            return YES;
    }
    return NO;
}

- (void) itemsChanged: (NSNotification*) notification
{
    DIXModelChange *change = [[notification userInfo] objectForKey: DIXModelChangeKey];
    if ( [self changeAffectsZoomedItem: change] == NO )
        return;

    [self clearPendingZoomAnimation];
    [self scheduleSnapshotReloadAfterDelay: 0.05];
}

- (void) zoomedItemChanged: (NSNotification*) notification
{
    [self rebuildLegend];

    DIXNodeSnapshot *oldZoomedItem = DIXTreeMapSnapshotFromUserInfo([notification userInfo], OldItem);
    DIXNodeSnapshot *newZoomedItem = DIXTreeMapSnapshotFromUserInfo([notification userInfo], NewItem);
    if ( newZoomedItem == nil )
        newZoomedItem = [[self document] zoomedItem];

    [self clearPendingZoomAnimation];
    if ( oldZoomedItem != nil && newZoomedItem != nil
         && [[NSUserDefaults standardUserDefaults] boolForKey: AnimatedZooming]
         && ([newZoomedItem isDescendantOfSnapshot: oldZoomedItem]
             || [oldZoomedItem isDescendantOfSnapshot: newZoomedItem]) )
    {
        _zoomOldSnapshot = [oldZoomedItem retain];
        _zoomNewSnapshot = [newZoomedItem retain];
        _pendingZoomAnimation = YES;
    }

    [self scheduleSnapshotReloadAfterDelay: 0.0];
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
        [self clearPendingZoomAnimation];
        [self scheduleSnapshotReloadAfterDelay: 0.0];
	}
}

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
    [self cancelPendingSnapshotRequest];
    [self cancelDeferredSnapshot];
    [_reloadTimer invalidate];
    [_reloadTimer release];
    _reloadTimer = nil;
    [_deferredTimer invalidate];
    [_deferredTimer release];
    _deferredTimer = nil;

	[[self document] removeObserver: self forKeyPath: DocKeySelectedItem];
    @try { [[self document] removeObserver: self forKeyPath: @"kindStatistics"]; } @catch (NSException *e) {}
	
    [[NSNotificationCenter defaultCenter] removeObserver: self];
	[[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: ShareKindColors]];
}

#pragma mark --------private helpers-----------------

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

- (DIXTreeMapNode *) nodeForItem: (id) item
{
    if ( item == nil )
        return [_currentSnapshot rootNode];
    if ( [item isKindOfClass: [DIXTreeMapNode class]] )
        return (DIXTreeMapNode *)item;
    return nil;
}

- (BOOL) isSelectableNode: (DIXTreeMapNode *) node
{
    if ( node == nil || node.isSynthetic || node.isAggregate || node.isPlaceholder )
        return NO;
    DIXNodeSnapshot *snapshot = [node snapshot];
    if ( snapshot == nil || snapshot.type != DIXNodeTypeFile || snapshot.isSpecialItem )
        return NO;
    return YES;
}

- (BOOL) isZoomingInProgress
{
    return [_treeMapView respondsToSelector: @selector(zoomingInProgress)] && [_treeMapView zoomingInProgress];
}

- (void) cancelPendingSnapshotRequest
{
    _requestSerial += 1;
    if ( _snapshotToken != nil )
    {
        [_snapshotToken cancel];
        [_snapshotToken release];
        _snapshotToken = nil;
    }
}

- (void) cancelDeferredSnapshot
{
    [_deferredTimer invalidate];
    [_deferredTimer release];
    _deferredTimer = nil;
    [_deferredSnapshot release];
    _deferredSnapshot = nil;
    _deferredFallbackReload = NO;
}

- (void) scheduleDeferredTimerAfterDelay: (NSTimeInterval) delay
{
    [_deferredTimer invalidate];
    [_deferredTimer release];
    _deferredTimer = [[NSTimer timerWithTimeInterval: delay
                                              target: self
                                            selector: @selector(deferredTimerFired:)
                                            userInfo: nil
                                             repeats: NO] retain];
    [[NSRunLoop mainRunLoop] addTimer: _deferredTimer forMode: NSRunLoopCommonModes];
}

- (void) scheduleSnapshotReloadAfterDelay: (NSTimeInterval) delay
{
    [self cancelPendingSnapshotRequest];
    [self cancelDeferredSnapshot];
    [_reloadTimer invalidate];
    [_reloadTimer release];
    _reloadTimer = [[NSTimer timerWithTimeInterval: delay
                                            target: self
                                          selector: @selector(reloadTimerFired:)
                                          userInfo: nil
                                           repeats: NO] retain];
    [[NSRunLoop mainRunLoop] addTimer: _reloadTimer forMode: NSRunLoopCommonModes];
}

- (void) reloadTimerFired: (NSTimer *) timer
{
    if ( _reloadTimer == timer )
    {
        [_reloadTimer invalidate];
        [_reloadTimer release];
        _reloadTimer = nil;
    }
    [self startSnapshotRequest];
}

- (void) deferredTimerFired: (NSTimer *) timer
{
    if ( _deferredTimer == timer )
    {
        [_deferredTimer invalidate];
        [_deferredTimer release];
        _deferredTimer = nil;
    }
    if ( _deferredSnapshot == nil && !_deferredFallbackReload )
        return;
    if ( [self isZoomingInProgress] )
    {
        [self scheduleDeferredTimerAfterDelay: DIXTreeMapDeferredApplyDelay];
        return;
    }
    if ( _deferredSnapshot != nil )
    {
        DIXTreeMapSnapshot *snapshot = [[_deferredSnapshot retain] autorelease];
        [_deferredSnapshot release];
        _deferredSnapshot = nil;
        _deferredFallbackReload = NO;
        [self applySnapshot: snapshot];
    }
    else if ( _deferredFallbackReload )
    {
        _deferredFallbackReload = NO;
        if ( _currentSnapshot != nil && _treeMapView != nil )
            [self reloadData];
    }
}

- (void) startSnapshotRequest
{
    FileSystemDoc *doc = [self document];
    if ( doc == nil || _treeMapView == nil )
        return;

    [self cancelPendingSnapshotRequest];
    NSUInteger serial = _requestSerial;
    NSUInteger generation = [doc generation];
    NSSize boundsSize = [_treeMapView bounds].size;
    DIXQueryToken *token = [doc newQueryToken]; // retained (+1)
    _snapshotToken = token;

    [doc fetchTreeMapSnapshotForBoundsSize: boundsSize
                                    token: token
                               completion: ^(DIXTreeMapSnapshot *snapshot, NSError *error) {
        FileSystemDoc *currentDoc = [self document];
        BOOL currentToken = (_snapshotToken == token);
        BOOL cancelled = [token isCancelled];
        BOOL stale = (serial != _requestSerial) || (currentDoc != doc) || (currentDoc == nil)
            || ([currentDoc generation] != generation);
        if ( currentToken )
        {
            _snapshotToken = nil;
            [token release];
        }
        if ( !currentToken )
            return;
        if ( cancelled || stale || error != nil || snapshot == nil )
        {
            BOOL pendingFrameReload = _frameChangedDuringPendingZoom;
            [self clearPendingZoomAnimation];
            [self cancelDeferredSnapshot];
            if ( pendingFrameReload && currentDoc == doc )
            {
                [self scheduleSnapshotReloadAfterDelay: DIXTreeMapResizeReloadDelay];
            }
            else if ( currentDoc == doc && _currentSnapshot != nil && _treeMapView != nil )
            {
                if ( [self isZoomingInProgress] )
                {
                    _deferredFallbackReload = YES;
                    [self scheduleDeferredTimerAfterDelay: DIXTreeMapDeferredApplyDelay];
                }
                else
                {
                    [self reloadData];
                }
            }
            return;
        }

        if ( [self isZoomingInProgress] )
        {
            [_deferredSnapshot release];
            _deferredSnapshot = [snapshot retain];
            _deferredFallbackReload = NO;
            [self scheduleDeferredTimerAfterDelay: DIXTreeMapDeferredApplyDelay];
            return;
        }

        [self applySnapshot: snapshot];
    }];
}

- (void) clearPendingZoomAnimation
{
    [_zoomOldSnapshot release];
    _zoomOldSnapshot = nil;
    [_zoomNewSnapshot release];
    _zoomNewSnapshot = nil;
    _pendingZoomAnimation = NO;
    _frameChangedDuringPendingZoom = NO;
}

- (NSArray *) nodePathInSnapshot: (DIXTreeMapSnapshot *) snapshot toNodeID: (DIXNodeID) nodeID
{
    if ( snapshot == nil )
        return nil;
    DIXTreeMapNode *node = [snapshot nodeForNodeID: nodeID];
    if ( node == nil )
        return nil;
    NSArray *path = [node pathFromRoot];
    if ( [path count] == 0 || [path objectAtIndex: 0] != [snapshot rootNode] )
        return nil;
    return path;
}

- (void) applySnapshot: (DIXTreeMapSnapshot *) snapshot
{
    if ( snapshot == nil )
        return;

    // Take ownership of the previous snapshot reference so it stays alive while
    // the view/renderer tree may still reference its DIXTreeMapNode pointers
    // (especially during zoom animation).
    DIXTreeMapSnapshot *oldSnapshot = _currentSnapshot;
    _currentSnapshot = [snapshot retain];

    BOOL didAnimate = NO;
    if ( _pendingZoomAnimation && _zoomOldSnapshot != nil && _zoomNewSnapshot != nil
         && oldSnapshot != nil && [oldSnapshot rootID] == [_zoomOldSnapshot nodeID] )
    {
        if ( [_zoomNewSnapshot isDescendantOfSnapshot: _zoomOldSnapshot] )
        {
            NSArray *path = [self nodePathInSnapshot: oldSnapshot toNodeID: [_zoomNewSnapshot nodeID]];
            if ( path != nil && [path count] > 0 )
            {
                [_treeMapView reloadAndPerformZoomIntoItem: path];
                didAnimate = YES;
            }
        }
        else if ( [_zoomOldSnapshot isDescendantOfSnapshot: _zoomNewSnapshot] )
        {
            NSArray *path = [self nodePathInSnapshot: snapshot toNodeID: [_zoomOldSnapshot nodeID]];
            if ( path != nil && [path count] > 0 )
            {
                [_treeMapView reloadAndPerformZoomOutofItem: path];
                didAnimate = YES;
            }
        }
    }

    if ( !didAnimate )
        [_treeMapView reloadData];

    BOOL pendingFrameReload = _frameChangedDuringPendingZoom;
    [self clearPendingZoomAnimation];
    [self onDocumentSelectionChanged];
    [oldSnapshot release];
    if ( pendingFrameReload )
        [self scheduleSnapshotReloadAfterDelay: DIXTreeMapResizeReloadDelay];
}

- (void) onDocumentSelectionChanged
{
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *item = [doc selectedItem];
    if ( item != nil )
        [_treeMapView setAccessibilityValue: [NSString stringWithFormat: NSLocalizedString(@"Selected: %@", @""),
                                               [item displayPath] ?: [item displayName] ?: @""]];
    else
        [_treeMapView setAccessibilityValue: @""];

    if ( _treeMapView == nil )
        return;

    if ( item == nil || item.isPlaceholder || item.isSpecialItem || _currentSnapshot == nil )
    {
        id selected = [_treeMapView selectedItem];
        if ( selected != nil )
        {
            _updatingSelection = YES;
            [_treeMapView selectItemByCellId: nil];
            _updatingSelection = NO;
        }
        return;
    }

    id selectedItem = [_treeMapView selectedItem];
    if ( [selectedItem isKindOfClass: [DIXTreeMapNode class]] )
    {
        DIXNodeSnapshot *selectedSnapshot = [(DIXTreeMapNode *)selectedItem snapshot];
        if ( selectedSnapshot != nil && selectedSnapshot.type == item.type
             && selectedSnapshot.nodeID == item.nodeID )
            return;
    }

    DIXTreeMapNode *node = [_currentSnapshot nodeForNodeID: item.nodeID];
    if ( node == nil || node == [_currentSnapshot rootNode]
         || node.snapshot.type != item.type || ![self isSelectableNode: node] )
    {
        id selected = [_treeMapView selectedItem];
        if ( selected != nil )
        {
            _updatingSelection = YES;
            [_treeMapView selectItemByCellId: nil];
            _updatingSelection = NO;
        }
        return;
    }

    NSArray *path = [node pathFromRoot];
    if ( [path count] == 0 || [path objectAtIndex: 0] != [_currentSnapshot rootNode] )
    {
        id selected = [_treeMapView selectedItem];
        if ( selected != nil )
        {
            _updatingSelection = YES;
            [_treeMapView selectItemByCellId: nil];
            _updatingSelection = NO;
        }
        return;
    }

    _updatingSelection = YES;
    [_treeMapView selectItemByPathToItem: path];
    _updatingSelection = NO;
}

- (void) reloadData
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
    NSDictionary *statistics = [doc kindStatistics];
    NSArray *allStats = statistics != nil ? [statistics allValues] : [NSArray array];
    NSArray *stats = [[allStats sortedArrayUsingSelector: @selector(compareSizeDescendingly:)] retain];
    NSUInteger count = 0;
    CGFloat maxWidth = 120.0;
    FileTypeColors *colors = [doc fileTypeColors];
    NSFont *font = [NSFont systemFontOfSize: 10.0];
    NSMutableParagraphStyle *paragraphStyle = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [paragraphStyle setLineBreakMode: NSLineBreakByTruncatingTail];
    NSMutableArray *buttons = [NSMutableArray array];
    for ( FileKindStatistic *stat in stats )
    {
        if ( ![stat isKindOfClass: [FileKindStatistic class]] )
            continue;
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
        [button setAlignment: NSTextAlignmentLeft];
        [button setAttributedTitle: title];
        [button setTarget: self];
        [button setAction: @selector(legendButtonClicked:)];
        [[button cell] setRepresentedObject: kind];
        [button setState: (_highlightedKind != nil && [_highlightedKind isEqualToString: kind]) ? NSControlStateValueOn : NSControlStateValueOff];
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
    if ( _pendingZoomAnimation )
    {
        _frameChangedDuringPendingZoom = YES;
        return;
    }
    [self scheduleSnapshotReloadAfterDelay: DIXTreeMapResizeReloadDelay];
}

- (void) legendButtonClicked: (NSButton *) sender
{
    id represented = [[sender cell] representedObject];
    NSString *kind = [represented isKindOfClass: [NSString class]] ? (NSString *)represented : nil;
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
