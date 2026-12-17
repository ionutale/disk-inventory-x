//
//  FilesOutlineViewController.m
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
#import "MainWindowController.h"
#import "Preferences.h"
#import "DIXTableCellViews.h"
#import "NTFilePasteboardSource.h"

static const NSUInteger DIXOutlinePageSize = 256;
static const NSUInteger DIXOutlineMaxCachedPages = 64;
static const DIXNodeID DIXOutlineFirstPlaceholderNodeID = -1001;
static const NSUInteger DIXOutlineMaxRevealPages = 64;
static const NSUInteger DIXOutlineMaxAncestorDepth = 128;
static NSString * const DIXOutlinePlaceholderNameCellID = @"DIXOutlinePlaceholderNameCell";
static NSString * const DIXOutlinePlaceholderSizeCellID = @"DIXOutlinePlaceholderSizeCell";

static NSString *DIXOutlinePageKey(DIXNodeID parentID, NSUInteger pageIndex)
{
    return [NSString stringWithFormat: @"%lld:%lu", (long long)parentID, (unsigned long)pageIndex];
}

static NSString *DIXOutlinePlaceholderKey(DIXNodeID parentID, NSUInteger index)
{
    return [NSString stringWithFormat: @"%lld:%lu", (long long)parentID, (unsigned long)index];
}

static NSNumber *DIXOutlineIDKey(DIXNodeID nodeID)
{
    return [NSNumber numberWithLongLong: nodeID];
}

static NSInteger DIXOutlineComparePathLength(id left, id right, void *context)
{
    (void)context;
    NSUInteger leftLength = [[(DIXNodeSnapshot *)left path] length];
    NSUInteger rightLength = [[(DIXNodeSnapshot *)right path] length];
    if ( leftLength < rightLength )
        return NSOrderedAscending;
    if ( leftLength > rightLength )
        return NSOrderedDescending;
    return NSOrderedSame;
}

@interface FilesOutlineViewController()
{
    NSMutableDictionary *_pagesByParentID; // parent nodeID -> page index -> rows
    NSMutableArray *_pageLRUKeys; // page key strings, oldest first
    NSMutableDictionary *_pageTokens; // page key -> owned DIXQueryToken (retained)
    NSMutableDictionary *_placeholders; // placeholder key -> placeholder snapshot
    NSMutableDictionary *_snapshotsByID; // cached page snapshot nodeID -> snapshot
    NSMutableSet *_expandedNodeIDs; // expanded parent nodeIDs
    NSMutableDictionary *_expandedSnapshotsByID; // expanded parent nodeID -> last snapshot
    DIXNodeID _nextPlaceholderNodeID;

    BOOL _programmaticSelectionChange;
    BOOL _revealActive;
    BOOL _revealDriving;
    DIXNodeID _revealTargetNodeID;
    NSArray *_revealChain;
    NSMutableSet *_revealAttemptedPageKeys;
    NSUInteger _revealAttemptCount;
    DIXQueryToken *_chainToken;
    DIXQueryToken *_rootSnapshotToken;
    DIXNodeSnapshot *_effectiveRootSnapshot;
}

- (void) ensureStateInitialized;
- (void) onDocumentSelectionChanged;
- (void) reloadDataPreservingState;
- (void) reloadData;
- (void) iconCacheDidUpdate: (NSNotification *) notification;
- (void) setOutlineViewFont;
- (void) observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context;

- (DIXNodeSnapshot *) parentSnapshotForItem: (id) item;
- (NSInteger) rowForSnapshot: (DIXNodeSnapshot *) snapshot;
- (NSArray *) cachedRowsForParentID: (DIXNodeID) parentID pageIndex: (NSUInteger) pageIndex;
- (void) storePage: (DIXNodePage *) page forParentID: (DIXNodeID) parentID pageIndex: (NSUInteger) pageIndex;
- (void) evictPageKey: (NSString *) pageKey;
- (void) clearPlaceholdersForParentID: (DIXNodeID) parentID pageIndex: (NSUInteger) pageIndex;
- (DIXNodeSnapshot *) placeholderForParentID: (DIXNodeID) parentID index: (NSUInteger) index;
- (void) requestPageForParentSnapshot: (DIXNodeSnapshot *) parentSnapshot pageIndex: (NSUInteger) pageIndex;
- (void) cancelAllPageTokens;
- (void) cancelRootSnapshotToken;
- (void) clearEffectiveRootSnapshot;
- (void) requestEffectiveRootSnapshot;
- (void) clearCachedChildrenForParentID: (DIXNodeID) parentID;
- (void) invalidatePagesAndCancelRequests;
- (void) refreshOutlineAfterPageLoadedForParentSnapshot: (DIXNodeSnapshot *) parentSnapshot;
- (void) restoreExpandedState;
- (void) endReveal;
- (void) cancelChainToken;
- (void) startOrContinueRevealForSelectedSnapshot: (DIXNodeSnapshot *) target;
- (void) fetchRevealChainForTarget: (DIXNodeSnapshot *) target;
- (void) fetchRevealAncestorID: (DIXNodeID) currentID
                         upward: (NSMutableArray *) upward
                         target: (DIXNodeSnapshot *) target
                         zoomed: (DIXNodeSnapshot *) zoomed
                          token: (DIXQueryToken *) token
                            doc: (FileSystemDoc *) doc
                     generation: (NSUInteger) generation
                          depth: (NSUInteger) depth;
- (void) finishRevealChainWithUpward: (NSMutableArray *) upward
                              target: (DIXNodeSnapshot *) target
                              zoomed: (DIXNodeSnapshot *) zoomed;
- (void) continueRevealIfActive;
- (BOOL) findCachedSnapshot: (DIXNodeSnapshot **) outSnapshot
                 forNodeID: (DIXNodeID) nodeID
                   parentID: (DIXNodeID) parentID;
- (void) reloadChildrenForParentSnapshot: (DIXNodeSnapshot *) parentSnapshot;

@end

@implementation FilesOutlineViewController

- (void) ensureStateInitialized
{
    if ( _pagesByParentID != nil )
        return;
    if ( _sizeFormatter == nil )
        _sizeFormatter = [[FileSizeFormatter alloc] init];
    _pagesByParentID = [[NSMutableDictionary alloc] init];
    _pageLRUKeys = [[NSMutableArray alloc] init];
    _pageTokens = [[NSMutableDictionary alloc] init];
    _placeholders = [[NSMutableDictionary alloc] init];
    _snapshotsByID = [[NSMutableDictionary alloc] init];
    _expandedNodeIDs = [[NSMutableSet alloc] init];
    _expandedSnapshotsByID = [[NSMutableDictionary alloc] init];
    _nextPlaceholderNodeID = DIXOutlineFirstPlaceholderNodeID;
    _revealTargetNodeID = DIXInvalidNodeID;
}

- (void) awakeFromNib
{
    [self ensureStateInitialized];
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
                   name: DIXNodeSnapshotIconCacheDidUpdateNotification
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
    [self cancelAllPageTokens];
    [self cancelChainToken];
    [self cancelRootSnapshotToken];
    [_effectiveRootSnapshot release];
    [_pagesByParentID release];
    [_pageLRUKeys release];
    [_pageTokens release];
    [_placeholders release];
    [_snapshotsByID release];
    [_expandedNodeIDs release];
    [_expandedSnapshotsByID release];
    [_revealChain release];
    [_revealAttemptedPageKeys release];
    [_sizeFormatter release];
    [super dealloc];
}

- (FileSystemDoc*) document
{
    if ( _document == nil && _outlineView != nil )
        _document = [MainWindowController documentForView: _outlineView];

    return _document;
}

- (DIXNodeSnapshot*) rootItem
{
    DIXNodeSnapshot *zoomed = [[self document] zoomedItem];
    if ( zoomed == nil )
        return nil;
    if ( _effectiveRootSnapshot != nil
         && _effectiveRootSnapshot.type == DIXNodeTypeFile
         && _effectiveRootSnapshot.nodeID == zoomed.nodeID
         && [_effectiveRootSnapshot isEqual: zoomed] )
        return _effectiveRootSnapshot;
    return zoomed;
}

#pragma mark --------NSOutlineView datasource-----------------

- (id) outlineView: (NSOutlineView *) outlineView child: (NSInteger) index ofItem: (id) item
{
    [self ensureStateInitialized];
    DIXNodeSnapshot *parent = [self parentSnapshotForItem: item];
    if ( parent == nil )
        return nil;

    NSInteger total = (NSInteger)parent.childCount;
    if ( index < 0 || index >= total )
        return nil;

    DIXNodeID parentID = parent.nodeID;
    if ( parentID <= 0 )
        return nil;

    NSUInteger childIndex = (NSUInteger)index;
    NSUInteger pageIndex = childIndex / DIXOutlinePageSize;
    NSUInteger indexInPage = childIndex % DIXOutlinePageSize;

    NSArray *rows = [self cachedRowsForParentID: parentID pageIndex: pageIndex];
    if ( rows != nil )
    {
        if ( indexInPage < [rows count] )
            return [rows objectAtIndex: indexInPage];
        return [self placeholderForParentID: parentID index: childIndex];
    }

    [self requestPageForParentSnapshot: parent pageIndex: pageIndex];
    return [self placeholderForParentID: parentID index: childIndex];
}

- (BOOL) outlineView: (NSOutlineView *) outlineView isItemExpandable: (id) item
{
    if ( item == nil )
        return NO;
    if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
        return NO;
    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
    if ( snapshot.type != DIXNodeTypeFile || snapshot.isPlaceholder || snapshot.isSpecialItem )
        return NO;
    return [[self document] itemIsNode: snapshot];
}

- (NSInteger) outlineView: (NSOutlineView *) outlineView numberOfChildrenOfItem: (id) item
{
    DIXNodeSnapshot *parent = [self parentSnapshotForItem: item];
    if ( parent == nil )
        return 0;

    return (NSInteger)parent.childCount;
}

- (NSView *) outlineView: (NSOutlineView *) outlineView
  viewForTableColumn: (NSTableColumn *) tableColumn
              item: (id) item
{
    [self ensureStateInitialized];
    NSString *columnID = [tableColumn identifier];
    DIXNodeSnapshot *snapshot = [item isKindOfClass: [DIXNodeSnapshot class]] ? (DIXNodeSnapshot *)item : nil;
    NSFont *font = [outlineView font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
    NSString *loadingText = NSLocalizedString(@"Loading…", @"");
    BOOL isPlaceholder = snapshot != nil && snapshot.isPlaceholder;

    if ( [columnID isEqualToString: @"displayName"] )
    {
        NSTableCellView *cell = nil;
        if ( isPlaceholder )
        {
            cell = DIXDequeueTextCellView( outlineView, DIXOutlinePlaceholderNameCellID, NSTextAlignmentLeft, font );
            [[cell textField] setStringValue: loadingText];
            [[cell textField] setTextColor: [NSColor secondaryLabelColor]];
            [[cell textField] setToolTip: loadingText];
            [[cell textField] setAccessibilityLabel: loadingText];
            [[cell textField] setAccessibilityHelp: [[tableColumn headerCell] stringValue]];
            return cell;
        }

        cell = DIXDequeueImageTextCellView( outlineView, columnID, font );
        NSImage *icon = [snapshot iconWithSize: MAX(1.0, [outlineView rowHeight] - 1.0)];
        [[cell imageView] setImage: icon];

        NSString *name = [snapshot displayName] ?: @"";
        if ( [snapshot isInaccessible] )
            name = [NSString stringWithFormat: NSLocalizedString(@"%@ (unreadable)", @""), name];
        [[cell textField] setStringValue: name];
        [[cell textField] setTextColor: [snapshot isInaccessible] ? [NSColor systemOrangeColor] : [NSColor labelColor]];
        [[cell textField] setToolTip: [snapshot path]];
        [[cell imageView] setToolTip: [snapshot path]];
        NSString *header = [[tableColumn headerCell] stringValue];
        [[cell textField] setAccessibilityLabel: header];
        [[cell textField] setAccessibilityHelp: [snapshot path]];
        [[cell imageView] setAccessibilityLabel: header];
        return cell;
    }

    if ( [columnID isEqualToString: @"size"] )
    {
        if ( isPlaceholder || snapshot == nil )
        {
            NSTableCellView *cell = DIXDequeueTextCellView( outlineView, DIXOutlinePlaceholderSizeCellID, NSTextAlignmentRight, font );
            [[cell textField] setStringValue: @""];
            [[cell textField] setTextColor: [NSColor secondaryLabelColor]];
            [[cell textField] setAccessibilityLabel: [[tableColumn headerCell] stringValue]];
            [[cell textField] setAccessibilityHelp: loadingText];
            return cell;
        }
        NSTableCellView *cell = DIXDequeueTextCellView( outlineView, columnID, NSTextAlignmentRight, font );
        NSNumber *value = [snapshot size];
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
    for ( id item in items )
    {
        if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
            continue;
        DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
        if ( snapshot.type != DIXNodeTypeFile || snapshot.isSpecialItem || snapshot.isPlaceholder )
            continue;
        NSURL *url = [snapshot fileURL];
        if ( url == nil || [[snapshot path] length] == 0 )
            continue;
        [urls addObject: url];
        if ( types == nil )
            types = [snapshot supportedPasteboardTypes];
    }
    if ( [urls count] == 0 )
        return NO;
    if ( types == nil )
        types = [NSArray array];
    [NTFilePasteboardSource files: urls toPasteboard: pboard types: types];
    return YES;
}

#pragma mark --------NSOutlineView delegate-----------------

- (NSMenu*) outlineView: (NSOutlineView *) outlineView menuForTableColumn: (NSTableColumn*) column item: (id) item
{
    if ( ![self outlineView: outlineView shouldSelectItem: item] )
        return nil;
	return _contextMenu;
}

- (BOOL) outlineView: (NSOutlineView *) outlineView shouldSelectItem: (id) item
{
    if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
        return NO;
    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
    return snapshot.type == DIXNodeTypeFile && !snapshot.isPlaceholder && !snapshot.isSpecialItem;
}

- (void) outlineViewItemDidExpand: (NSNotification *) notification
{
    [self ensureStateInitialized];
    id item = [[notification userInfo] objectForKey: @"NSObject"];
    if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
        return;
    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
    if ( snapshot.type != DIXNodeTypeFile || snapshot.isPlaceholder || snapshot.isSpecialItem )
        return;
    NSNumber *nodeKey = DIXOutlineIDKey(snapshot.nodeID);
    [_expandedNodeIDs addObject: nodeKey];
    [_expandedSnapshotsByID setObject: snapshot forKey: nodeKey];
}

- (void) outlineViewItemDidCollapse: (NSNotification *) notification
{
    [self ensureStateInitialized];
    id item = [[notification userInfo] objectForKey: @"NSObject"];
    if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
        return;
    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
    if ( snapshot.type != DIXNodeTypeFile || snapshot.isPlaceholder || snapshot.isSpecialItem )
        return;
    NSNumber *nodeKey = DIXOutlineIDKey(snapshot.nodeID);
    [_expandedNodeIDs removeObject: nodeKey];
    [_expandedSnapshotsByID removeObjectForKey: nodeKey];

    // Do not keep descendant expansion state for a collapsed subtree.
    NSMutableArray *descendantKeys = [NSMutableArray array];
    for ( NSNumber *expandedKey in _expandedSnapshotsByID )
    {
        DIXNodeSnapshot *candidate = [_expandedSnapshotsByID objectForKey: expandedKey];
        if ( candidate != nil && [candidate isDescendantOfSnapshot: snapshot] )
            [descendantKeys addObject: expandedKey];
    }
    for ( NSNumber *expandedKey in descendantKeys )
    {
        [_expandedNodeIDs removeObject: expandedKey];
        [_expandedSnapshotsByID removeObjectForKey: expandedKey];
    }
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
    if ( _programmaticSelectionChange )
        return;

    id selected = [_outlineView selectedItem];
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *current = [doc selectedItem];

    if ( ![selected isKindOfClass: [DIXNodeSnapshot class]] )
    {
        if ( current != nil )
            [doc setSelectedItem: nil];
        return;
    }

    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)selected;
    if ( snapshot.type != DIXNodeTypeFile || snapshot.isPlaceholder || snapshot.isSpecialItem )
    {
        // Placeholders and synthetic special items are not selectable; never
        // propagate them to the document selection.
        if ( snapshot.isPlaceholder )
        {
            _programmaticSelectionChange = YES;
            [_outlineView deselectAll: nil];
            _programmaticSelectionChange = NO;
        }
        return;
    }

    if ( current != nil && [current isEqual: snapshot] )
        return;
    [doc setSelectedItem: snapshot];
}

#pragma mark --------document notifications-----------------

- (void) zoomedItemChanged: (NSNotification*) notification
{
    [self invalidatePagesAndCancelRequests];
    [self reloadDataPreservingState];
    [self requestEffectiveRootSnapshot];
}

- (void) viewOptionChanged: (NSNotification*) notification
{
    (void)notification;
    // Every view option setter bumps the document generation and cancels
    // registered query tokens; drop all in-flight outline state regardless of
    // which option changed.
    [self invalidatePagesAndCancelRequests];
    [self reloadDataPreservingState];
    [self requestEffectiveRootSnapshot];
}

- (void) itemsChanged: (NSNotification*) notification
{
    // DIXModelChange may carry changes anywhere; conservatively invalidate
    // cached pages and reload while preserving expanded IDs and selection.
    [self invalidatePagesAndCancelRequests];
    [self reloadDataPreservingState];
    [self requestEffectiveRootSnapshot];
}

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
    [self cancelAllPageTokens];
    [self cancelRootSnapshotToken];
    [self clearEffectiveRootSnapshot];
    [self endReveal];

	[[self document] removeObserver: self forKeyPath: DocKeySelectedItem];
	
	[[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: UseSmallFontInFilesView]];
	
	[[NSNotificationCenter defaultCenter] removeObserver: self];
}

#pragma mark --------private helpers-----------------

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

- (DIXNodeSnapshot *) parentSnapshotForItem: (id) item
{
    if ( item == nil )
        return [self rootItem];
    if ( ![item isKindOfClass: [DIXNodeSnapshot class]] )
        return nil;
    DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)item;
    if ( snapshot.type != DIXNodeTypeFile || snapshot.isPlaceholder || snapshot.isSpecialItem )
        return nil;
    return snapshot;
}

- (NSInteger) rowForSnapshot: (DIXNodeSnapshot *) snapshot
{
    if ( snapshot == nil || _outlineView == nil )
        return -1;
    NSInteger row = [_outlineView rowForItem: snapshot];
    if ( row >= 0 )
        return row;
    NSInteger rowCount = [_outlineView numberOfRows];
    for ( NSInteger i = 0; i < rowCount; i++ )
    {
        id item = [_outlineView itemAtRow: i];
        if ( [item isKindOfClass: [DIXNodeSnapshot class]] )
        {
            DIXNodeSnapshot *other = (DIXNodeSnapshot *)item;
            if ( other.type == snapshot.type && other.nodeID == snapshot.nodeID )
                return i;
        }
    }
    return -1;
}

- (NSArray *) cachedRowsForParentID: (DIXNodeID) parentID pageIndex: (NSUInteger) pageIndex
{
    NSDictionary *pages = [_pagesByParentID objectForKey: DIXOutlineIDKey(parentID)];
    return [pages objectForKey: [NSNumber numberWithUnsignedInteger: pageIndex]];
}

- (void) storePage: (DIXNodePage *) page forParentID: (DIXNodeID) parentID pageIndex: (NSUInteger) pageIndex
{
    if ( page == nil )
        return;
    NSArray *rows = page.rows != nil ? page.rows : [NSArray array];
    NSNumber *parentKey = DIXOutlineIDKey(parentID);
    NSMutableDictionary *pages = [_pagesByParentID objectForKey: parentKey];
    if ( pages == nil )
    {
        pages = [NSMutableDictionary dictionary];
        [_pagesByParentID setObject: pages forKey: parentKey];
    }
    NSNumber *pageKeyNumber = [NSNumber numberWithUnsignedInteger: pageIndex];
    if ( [pages objectForKey: pageKeyNumber] == nil )
    {
        for ( DIXNodeSnapshot *snapshot in rows )
        {
            if ( snapshot.nodeID > 0 )
                [_snapshotsByID setObject: snapshot forKey: DIXOutlineIDKey(snapshot.nodeID)];
        }
    }
    [pages setObject: rows forKey: pageKeyNumber];

    NSString *lruKey = DIXOutlinePageKey(parentID, pageIndex);
    [_pageLRUKeys removeObject: lruKey];
    [_pageLRUKeys addObject: lruKey];

    while ( [_pageLRUKeys count] > DIXOutlineMaxCachedPages )
    {
        NSString *oldKey = [[[_pageLRUKeys objectAtIndex: 0] retain] autorelease];
        [self evictPageKey: oldKey];
        [_pageLRUKeys removeObjectAtIndex: 0];
    }
}

- (void) evictPageKey: (NSString *) pageKey
{
    NSArray *parts = [pageKey componentsSeparatedByString: @":"];
    if ( [parts count] != 2 )
        return;
    DIXNodeID parentID = (DIXNodeID)[[parts objectAtIndex: 0] longLongValue];
    NSUInteger pageIndex = (NSUInteger)[[parts objectAtIndex: 1] unsignedLongValue];
    NSNumber *parentKey = DIXOutlineIDKey(parentID);
    NSMutableDictionary *pages = [_pagesByParentID objectForKey: parentKey];
    if ( pages == nil )
        return;
    NSNumber *pageKeyNumber = [NSNumber numberWithUnsignedInteger: pageIndex];
    NSArray *rows = [[[pages objectForKey: pageKeyNumber] retain] autorelease];
    for ( DIXNodeSnapshot *snapshot in rows )
    {
        if ( snapshot.nodeID > 0 )
            [_snapshotsByID removeObjectForKey: DIXOutlineIDKey(snapshot.nodeID)];
    }
    [pages removeObjectForKey: pageKeyNumber];
    if ( [pages count] == 0 )
        [_pagesByParentID removeObjectForKey: parentKey];
}

- (void) clearPlaceholdersForParentID: (DIXNodeID) parentID pageIndex: (NSUInteger) pageIndex
{
    NSUInteger start = pageIndex * DIXOutlinePageSize;
    NSUInteger end = start + DIXOutlinePageSize;
    for ( NSUInteger index = start; index < end; index++ )
        [_placeholders removeObjectForKey: DIXOutlinePlaceholderKey(parentID, index)];
}

- (DIXNodeSnapshot *) placeholderForParentID: (DIXNodeID) parentID index: (NSUInteger) index
{
    NSString *key = DIXOutlinePlaceholderKey(parentID, index);
    DIXNodeSnapshot *placeholder = [_placeholders objectForKey: key];
    if ( placeholder != nil )
        return placeholder;

    DIXNodeID placeholderID = _nextPlaceholderNodeID;
    _nextPlaceholderNodeID -= 1;
    placeholder = [DIXNodeSnapshot placeholderWithNodeID: placeholderID
                                                parentID: parentID
                                                    name: NSLocalizedString(@"Loading…", @"")];
    [_placeholders setObject: placeholder forKey: key];
    return placeholder;
}

- (void) cancelAllPageTokens
{
    NSArray *tokens = [[_pageTokens allValues] retain];
    for ( DIXQueryToken *token in tokens )
        [token cancel];
    [tokens release];
    [_pageTokens removeAllObjects];
}

- (void) cancelRootSnapshotToken
{
    if ( _rootSnapshotToken != nil )
    {
        [_rootSnapshotToken cancel];
        [_rootSnapshotToken release];
        _rootSnapshotToken = nil;
    }
}

- (void) clearEffectiveRootSnapshot
{
    [_effectiveRootSnapshot release];
    _effectiveRootSnapshot = nil;
}

- (void) invalidatePagesAndCancelRequests
{
    [self cancelAllPageTokens];
    [self cancelRootSnapshotToken];
    [self clearEffectiveRootSnapshot];
    [self endReveal];
    [_pagesByParentID removeAllObjects];
    [_pageLRUKeys removeAllObjects];
    [_placeholders removeAllObjects];
    [_snapshotsByID removeAllObjects];
}

- (void) clearCachedChildrenForParentID: (DIXNodeID) parentID
{
    NSString *prefix = [NSString stringWithFormat: @"%lld:", (long long)parentID];
    NSArray *tokenKeys = [[_pageTokens allKeys] retain];
    for ( NSString *key in tokenKeys )
    {
        if ( ![key hasPrefix: prefix] )
            continue;
        DIXQueryToken *token = [_pageTokens objectForKey: key];
        [token cancel];
        [_pageTokens removeObjectForKey: key];
    }
    [tokenKeys release];

    NSNumber *parentKey = DIXOutlineIDKey(parentID);
    NSDictionary *pages = [[_pagesByParentID objectForKey: parentKey] retain];
    for ( NSNumber *pageNumber in pages )
    {
        NSArray *rows = [pages objectForKey: pageNumber];
        for ( DIXNodeSnapshot *snapshot in rows )
        {
            if ( snapshot.nodeID > 0 )
                [_snapshotsByID removeObjectForKey: DIXOutlineIDKey(snapshot.nodeID)];
        }
    }
    [pages release];
    [_pagesByParentID removeObjectForKey: parentKey];

    NSArray *lruKeys = [[_pageLRUKeys copy] autorelease];
    for ( NSString *key in lruKeys )
    {
        if ( [key hasPrefix: prefix] )
            [_pageLRUKeys removeObject: key];
    }
    NSArray *placeholderKeys = [[_placeholders allKeys] retain];
    for ( NSString *key in placeholderKeys )
    {
        if ( [key hasPrefix: prefix] )
            [_placeholders removeObjectForKey: key];
    }
    [placeholderKeys release];
}

- (void) requestEffectiveRootSnapshot
{
    [self cancelRootSnapshotToken];

    FileSystemDoc *doc = [self document];
    if ( doc == nil )
        return;
    DIXNodeSnapshot *zoomed = [doc zoomedItem];
    if ( zoomed == nil || zoomed.type != DIXNodeTypeFile
         || zoomed.isPlaceholder || zoomed.isSpecialItem || zoomed.nodeID <= 0 )
        return;

    DIXNodeID targetID = zoomed.nodeID;
    DIXNodeType targetType = zoomed.type;
    NSUInteger generation = [doc generation];
    DIXQueryToken *token = [doc newQueryToken]; // retained (+1)
    _rootSnapshotToken = token;

    [doc fetchNodeWithID: targetID
                   token: token
              completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        if ( _rootSnapshotToken != token )
            return;

        FileSystemDoc *currentDoc = [self document];
        BOOL cancelled = [token isCancelled];
        BOOL docChanged = (currentDoc != doc) || currentDoc == nil;
        BOOL generationChanged = !docChanged && ([doc generation] != generation);
        BOOL cancelledError = (error != nil
            && [[error domain] isEqualToString: DIXScanStoreErrorDomain]
            && [error code] == DIXScanStoreErrorCancelled);

        _rootSnapshotToken = nil;
        [token release];

        BOOL failed = cancelled || docChanged || generationChanged
            || error != nil || snapshot == nil
            || snapshot.type != DIXNodeTypeFile || snapshot.isPlaceholder
            || snapshot.isSpecialItem || snapshot.nodeID != targetID
            || snapshot.type != targetType;
        if ( failed )
        {
            BOOL retryable = !docChanged && (generationChanged || cancelled || cancelledError);
            if ( retryable )
            {
                DIXNodeSnapshot *stillZoomed = [currentDoc zoomedItem];
                if ( stillZoomed != nil && stillZoomed.type == targetType
                     && stillZoomed.nodeID == targetID )
                    [self requestEffectiveRootSnapshot];
            }
            return;
        }

        DIXNodeSnapshot *currentZoomed = [currentDoc zoomedItem];
        if ( currentZoomed == nil || currentZoomed.nodeID != snapshot.nodeID
             || currentZoomed.type != snapshot.type )
            return;

        DIXNodeSnapshot *previousEffective = [_effectiveRootSnapshot retain];
        NSUInteger previousCount = previousEffective != nil
            ? previousEffective.childCount : currentZoomed.childCount;
        [_effectiveRootSnapshot release];
        _effectiveRootSnapshot = [snapshot retain];
        [previousEffective release];

        if ( previousCount != snapshot.childCount )
        {
            [self clearCachedChildrenForParentID: targetID];
            [self reloadDataPreservingState];
        }
    }];
}

- (void) requestPageForParentSnapshot: (DIXNodeSnapshot *) parentSnapshot pageIndex: (NSUInteger) pageIndex
{
    [self ensureStateInitialized];
    if ( parentSnapshot == nil )
        return;
    FileSystemDoc *doc = [self document];
    if ( doc == nil )
        return;
    DIXNodeID parentID = parentSnapshot.nodeID;
    if ( parentID <= 0 )
        return;
    NSUInteger total = parentSnapshot.childCount;
    NSUInteger offset = pageIndex * DIXOutlinePageSize;
    if ( offset >= total )
        return;

    NSNumber *parentKey = DIXOutlineIDKey(parentID);
    NSDictionary *pages = [_pagesByParentID objectForKey: parentKey];
    if ( [pages objectForKey: [NSNumber numberWithUnsignedInteger: pageIndex]] != nil )
        return;

    NSString *key = DIXOutlinePageKey(parentID, pageIndex);
    DIXQueryToken *existingToken = [_pageTokens objectForKey: key];
    if ( existingToken != nil )
    {
        if ( [existingToken isCancelled] || existingToken.generation != [doc generation] )
        {
            [existingToken cancel];
            [_pageTokens removeObjectForKey: key];
        }
        else
        {
            return;
        }
    }

    NSUInteger generation = [doc generation];
    DIXQueryToken *token = [doc newQueryToken]; // retained (+1)
    [_pageTokens setObject: token forKey: key]; // dictionary retains (+1)
    [token release]; // dictionary owns the retained token

    [doc fetchChildrenOfNodeID: parentID
                        offset: offset
                         limit: DIXOutlinePageSize
                         token: token
                    completion: ^(DIXNodePage *page, NSError *error) {
        DIXQueryToken *currentToken = [_pageTokens objectForKey: key];
        if ( currentToken != token )
            return;

        FileSystemDoc *currentDoc = [self document];
        BOOL cancelled = [token isCancelled];
        BOOL docChanged = (currentDoc != doc) || currentDoc == nil;
        BOOL generationChanged = !docChanged && ([doc generation] != generation);
        BOOL cancelledError = (error != nil
            && [[error domain] isEqualToString: DIXScanStoreErrorDomain]
            && [error code] == DIXScanStoreErrorCancelled);
        [_pageTokens removeObjectForKey: key]; // releases the owned token

        BOOL failed = (error != nil) || (page == nil)
            || cancelled || docChanged || generationChanged;
        if ( failed )
        {
            BOOL retryable = !docChanged && (generationChanged || cancelled || cancelledError);
            if ( retryable )
                [self refreshOutlineAfterPageLoadedForParentSnapshot: parentSnapshot];
            else
                [self continueRevealIfActive];
            return;
        }

        [self storePage: page forParentID: parentID pageIndex: pageIndex];
        [self clearPlaceholdersForParentID: parentID pageIndex: pageIndex];
        [self refreshOutlineAfterPageLoadedForParentSnapshot: parentSnapshot];
    }];
}

- (void) reloadChildrenForParentSnapshot: (DIXNodeSnapshot *) parentSnapshot
{
    if ( parentSnapshot == nil || _outlineView == nil )
        return;
    DIXNodeSnapshot *root = [self rootItem];
    if ( root == nil )
        return;

    BOOL oldProgrammatic = _programmaticSelectionChange;
    _programmaticSelectionChange = YES;
    if ( parentSnapshot.nodeID == root.nodeID )
        [_outlineView reloadData];
    else
    {
        NSInteger row = [self rowForSnapshot: parentSnapshot];
        if ( row >= 0 && [_outlineView isItemExpanded: parentSnapshot] )
            [_outlineView reloadItem: parentSnapshot reloadChildren: YES];
    }
    _programmaticSelectionChange = oldProgrammatic;
}

- (void) refreshOutlineAfterPageLoadedForParentSnapshot: (DIXNodeSnapshot *) parentSnapshot
{
    if ( _outlineView == nil )
        return;
    [self reloadChildrenForParentSnapshot: parentSnapshot];
    [self restoreExpandedState];
    [self onDocumentSelectionChanged];
    [self continueRevealIfActive];
}

- (void) restoreExpandedState
{
    if ( _outlineView == nil || [_expandedNodeIDs count] == 0 )
        return;
    FileSystemDoc *doc = [self document];
    if ( doc == nil )
        return;

    NSMutableArray *candidates = [NSMutableArray array];
    for ( NSNumber *nodeKey in _expandedNodeIDs )
    {
        DIXNodeSnapshot *snapshot = [_snapshotsByID objectForKey: nodeKey];
        if ( snapshot == nil )
            snapshot = [_expandedSnapshotsByID objectForKey: nodeKey];
        if ( snapshot != nil && snapshot.type == DIXNodeTypeFile
             && !snapshot.isPlaceholder && !snapshot.isSpecialItem
             && [doc itemIsNode: snapshot] )
        {
            [candidates addObject: snapshot];
        }
    }
    if ( [candidates count] == 0 )
        return;

    NSArray *sorted = [candidates sortedArrayUsingFunction: DIXOutlineComparePathLength context: NULL];
    BOOL oldProgrammatic = _programmaticSelectionChange;
    _programmaticSelectionChange = YES;
    for ( DIXNodeSnapshot *snapshot in sorted )
    {
        if ( [self rowForSnapshot: snapshot] < 0 )
            continue;
        if ( ![_outlineView isItemExpanded: snapshot] )
            [_outlineView expandItem: snapshot];
    }
    _programmaticSelectionChange = oldProgrammatic;
}

- (void) onDocumentSelectionChanged
{
    DIXNodeSnapshot *item = [[self document] selectedItem];

    if ( item == nil || item.isPlaceholder || item.isSpecialItem )
    {
        if ( item == nil )
        {
            [self endReveal];
            if ( [_outlineView selectedItem] != nil )
            {
                BOOL oldProgrammatic = _programmaticSelectionChange;
                _programmaticSelectionChange = YES;
                [_outlineView deselectAll: nil];
                _programmaticSelectionChange = oldProgrammatic;
            }
        }
        return;
    }

    id selected = [_outlineView selectedItem];
    if ( [selected isKindOfClass: [DIXNodeSnapshot class]] )
    {
        DIXNodeSnapshot *selectedSnapshot = (DIXNodeSnapshot *)selected;
        if ( selectedSnapshot.type == item.type && selectedSnapshot.nodeID == item.nodeID )
        {
            [self endReveal];
            return;
        }
    }

    NSInteger row = [self rowForSnapshot: item];
    if ( row >= 0 )
    {
        [self endReveal];
        BOOL oldProgrammatic = _programmaticSelectionChange;
        _programmaticSelectionChange = YES;
        [_outlineView selectRowIndexes: [NSIndexSet indexSetWithIndex: row] byExtendingSelection: NO];
        [_outlineView scrollRowToVisible: row];
        _programmaticSelectionChange = oldProgrammatic;
        return;
    }

    [self startOrContinueRevealForSelectedSnapshot: item];
}

- (void) reloadData
{
    [_outlineView reloadData];
	[self onDocumentSelectionChanged];
}

- (void) reloadDataPreservingState
{
    if ( _outlineView == nil )
        return;
    BOOL oldProgrammatic = _programmaticSelectionChange;
    _programmaticSelectionChange = YES;
    [_outlineView reloadData];
    _programmaticSelectionChange = oldProgrammatic;
    [self restoreExpandedState];
    [self onDocumentSelectionChanged];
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

#pragma mark --------selection gossip / reveal-----------------

- (void) cancelChainToken
{
    if ( _chainToken != nil )
    {
        [_chainToken cancel];
        [_chainToken release];
        _chainToken = nil;
    }
}

- (void) endReveal
{
    [self cancelChainToken];
    [_revealChain release];
    _revealChain = nil;
    [_revealAttemptedPageKeys release];
    _revealAttemptedPageKeys = nil;
    _revealActive = NO;
    _revealDriving = NO;
    _revealTargetNodeID = DIXInvalidNodeID;
    _revealAttemptCount = 0;
}

- (void) startOrContinueRevealForSelectedSnapshot: (DIXNodeSnapshot *) target
{
    if ( target == nil || target.isPlaceholder || target.isSpecialItem )
        return;
    if ( _revealActive && _chainToken != nil )
    {
        FileSystemDoc *doc = [self document];
        if ( doc == nil || [_chainToken isCancelled] || _chainToken.generation != [doc generation] )
            [self endReveal];
    }
    if ( _revealActive && _revealTargetNodeID == target.nodeID )
    {
        if ( !_revealDriving )
            [self continueRevealIfActive];
        return;
    }
    [self endReveal];
    _revealActive = YES;
    _revealTargetNodeID = target.nodeID;
    _revealAttemptedPageKeys = [[NSMutableSet alloc] init];
    _revealAttemptCount = 0;
    [self fetchRevealChainForTarget: target];
}

- (void) fetchRevealChainForTarget: (DIXNodeSnapshot *) target
{
    FileSystemDoc *doc = [self document];
    if ( doc == nil )
    {
        [self endReveal];
        return;
    }
    DIXNodeSnapshot *zoomed = [self rootItem];
    if ( zoomed == nil || target == nil || target.nodeID == zoomed.nodeID
         || ![target isDescendantOfSnapshot: zoomed] )
    {
        [self endReveal];
        return;
    }

    DIXNodeID parentID = target.parentID;
    if ( parentID <= 0 )
    {
        [self endReveal];
        return;
    }
    if ( parentID == zoomed.nodeID )
    {
        NSArray *chain = [NSArray arrayWithObjects: zoomed, target, nil];
        [_revealChain release];
        _revealChain = [chain copy];
        [self continueRevealIfActive];
        return;
    }

    DIXQueryToken *token = [doc newQueryToken]; // retained (+1)
    _chainToken = token;
    NSUInteger generation = [doc generation];
    NSMutableArray *upward = [NSMutableArray array];
    [self fetchRevealAncestorID: parentID
                         upward: upward
                         target: target
                         zoomed: zoomed
                          token: token
                            doc: doc
                     generation: generation
                          depth: 0];
}

- (void) fetchRevealAncestorID: (DIXNodeID) currentID
                         upward: (NSMutableArray *) upward
                         target: (DIXNodeSnapshot *) target
                         zoomed: (DIXNodeSnapshot *) zoomed
                          token: (DIXQueryToken *) token
                            doc: (FileSystemDoc *) doc
                     generation: (NSUInteger) generation
                          depth: (NSUInteger) depth
{
    if ( _chainToken != token || _revealTargetNodeID != target.nodeID || depth > DIXOutlineMaxAncestorDepth )
        return;

    if ( currentID <= 0 || currentID == zoomed.nodeID )
    {
        [self finishRevealChainWithUpward: upward target: target zoomed: zoomed];
        return;
    }

    [doc fetchNodeWithID: currentID
                   token: token
              completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        if ( _chainToken != token || _revealTargetNodeID != target.nodeID )
            return;

        FileSystemDoc *currentDoc = [self document];
        BOOL cancelled = [token isCancelled];
        BOOL docChanged = (currentDoc != doc) || currentDoc == nil;
        BOOL generationChanged = !docChanged && ([doc generation] != generation);
        BOOL cancelledError = (error != nil
            && [[error domain] isEqualToString: DIXScanStoreErrorDomain]
            && [error code] == DIXScanStoreErrorCancelled);

        if ( error != nil || snapshot == nil || snapshot.type != DIXNodeTypeFile
             || snapshot.isPlaceholder || snapshot.isSpecialItem
             || cancelled || docChanged || generationChanged )
        {
            BOOL retryable = !docChanged && (generationChanged || cancelled || cancelledError);
            DIXNodeSnapshot *selected = currentDoc != nil ? [currentDoc selectedItem] : nil;
            BOOL stillSelected = selected != nil
                && selected.type == target.type && selected.nodeID == target.nodeID
                && !selected.isPlaceholder && !selected.isSpecialItem;
            [self endReveal];
            if ( retryable && stillSelected )
                [self onDocumentSelectionChanged];
            return;
        }
        if ( snapshot.nodeID == zoomed.nodeID )
        {
            [self finishRevealChainWithUpward: upward target: target zoomed: zoomed];
            return;
        }
        if ( ![snapshot isDescendantOfSnapshot: zoomed] || ![doc itemIsNode: snapshot] )
        {
            [self endReveal];
            return;
        }
        [upward addObject: snapshot];
        if ( snapshot.parentID == zoomed.nodeID || snapshot.parentID <= 0 )
        {
            [self finishRevealChainWithUpward: upward target: target zoomed: zoomed];
            return;
        }
        [self fetchRevealAncestorID: snapshot.parentID
                             upward: upward
                             target: target
                             zoomed: zoomed
                              token: token
                                doc: doc
                         generation: generation
                              depth: depth + 1];
    }];
}

- (void) finishRevealChainWithUpward: (NSMutableArray *) upward
                              target: (DIXNodeSnapshot *) target
                              zoomed: (DIXNodeSnapshot *) zoomed
{
    if ( !_revealActive || _revealTargetNodeID != target.nodeID )
        return;

    if ( _chainToken != nil )
    {
        // The chain query has completed; release the owned chain token.
        [_chainToken release];
        _chainToken = nil;
    }

    NSMutableArray *chain = [NSMutableArray arrayWithCapacity: [upward count] + 2];
    [chain addObject: zoomed];
    for ( NSInteger i = (NSInteger)[upward count] - 1; i >= 0; i-- )
        [chain addObject: [upward objectAtIndex: (NSUInteger)i]];
    [chain addObject: target];
    [_revealChain release];
    _revealChain = [chain copy];
    [self continueRevealIfActive];
}

- (BOOL) findCachedSnapshot: (DIXNodeSnapshot **) outSnapshot
                 forNodeID: (DIXNodeID) nodeID
                   parentID: (DIXNodeID) parentID
{
    NSDictionary *pages = [_pagesByParentID objectForKey: DIXOutlineIDKey(parentID)];
    for ( NSNumber *pageKey in pages )
    {
        NSArray *rows = [pages objectForKey: pageKey];
        for ( DIXNodeSnapshot *row in rows )
        {
            if ( row.nodeID == nodeID )
            {
                if ( outSnapshot != NULL )
                    *outSnapshot = row;
                return YES;
            }
        }
    }
    if ( outSnapshot != NULL )
        *outSnapshot = nil;
    return NO;
}

- (void) continueRevealIfActive
{
    if ( !_revealActive || _revealDriving )
        return;
    FileSystemDoc *doc = [self document];
    if ( doc == nil )
    {
        [self endReveal];
        return;
    }
    if ( _chainToken != nil
         && ([_chainToken isCancelled] || _chainToken.generation != [doc generation]) )
    {
        DIXNodeSnapshot *selected = [doc selectedItem];
        [self endReveal];
        if ( selected != nil && !selected.isPlaceholder && !selected.isSpecialItem )
            [self onDocumentSelectionChanged];
        return;
    }
    if ( _revealChain == nil )
        return;
    DIXNodeSnapshot *target = [doc selectedItem];
    if ( target == nil || target.isPlaceholder || target.isSpecialItem
         || target.nodeID != _revealTargetNodeID )
    {
        [self endReveal];
        return;
    }

    _revealDriving = YES;
    BOOL failed = NO;
    BOOL completed = NO;

    NSUInteger chainCount = [_revealChain count];
    for ( NSUInteger i = 0; i + 1 < chainCount; i++ )
    {
        DIXNodeSnapshot *parent = [_revealChain objectAtIndex: i];
        DIXNodeSnapshot *child = [_revealChain objectAtIndex: i + 1];
        BOOL isLast = (i + 2 == chainCount);

        if ( i > 0 )
        {
            if ( ![doc itemIsNode: parent] || [self rowForSnapshot: parent] < 0 )
            {
                failed = YES;
                break;
            }
            if ( ![_outlineView isItemExpanded: parent] )
            {
                [_expandedNodeIDs addObject: DIXOutlineIDKey(parent.nodeID)];
                BOOL oldProgrammatic = _programmaticSelectionChange;
                _programmaticSelectionChange = YES;
                [_outlineView expandItem: parent];
                _programmaticSelectionChange = oldProgrammatic;
            }
        }

        DIXNodeSnapshot *cachedChild = nil;
        if ( ![self findCachedSnapshot: &cachedChild forNodeID: child.nodeID parentID: parent.nodeID] )
        {
            NSUInteger total = parent.childCount;
            NSUInteger pageCount = (total + DIXOutlinePageSize - 1) / DIXOutlinePageSize;
            if ( pageCount == 0 )
            {
                failed = YES;
                break;
            }
            BOOL requested = NO;
            for ( NSUInteger pageIndex = 0; pageIndex < pageCount; pageIndex++ )
            {
                NSNumber *pageNumber = [NSNumber numberWithUnsignedInteger: pageIndex];
                NSDictionary *pages = [_pagesByParentID objectForKey: DIXOutlineIDKey(parent.nodeID)];
                if ( [pages objectForKey: pageNumber] != nil )
                    continue;
                NSString *pageKey = DIXOutlinePageKey(parent.nodeID, pageIndex);
                if ( [_pageTokens objectForKey: pageKey] != nil )
                {
                    requested = YES;
                    break;
                }
                if ( [_revealAttemptedPageKeys containsObject: pageKey] )
                    continue;
                if ( _revealAttemptCount >= DIXOutlineMaxRevealPages )
                {
                    failed = YES;
                    break;
                }
                [_revealAttemptedPageKeys addObject: pageKey];
                _revealAttemptCount += 1;
                [self requestPageForParentSnapshot: parent pageIndex: pageIndex];
                requested = YES;
                break;
            }
            if ( failed )
                break;
            if ( requested )
                break;
            failed = YES;
            break;
        }

        if ( cachedChild == nil )
            cachedChild = child;

        if ( isLast )
        {
            NSInteger childRow = [self rowForSnapshot: cachedChild];
            if ( childRow < 0 && i > 0 )
            {
                [self reloadChildrenForParentSnapshot: parent];
                childRow = [self rowForSnapshot: cachedChild];
            }
            if ( childRow < 0 )
            {
                failed = YES;
                break;
            }
            childRow = [self rowForSnapshot: target];
            if ( childRow < 0 )
            {
                failed = YES;
                break;
            }
            BOOL oldProgrammatic = _programmaticSelectionChange;
            _programmaticSelectionChange = YES;
            [_outlineView selectRowIndexes: [NSIndexSet indexSetWithIndex: childRow] byExtendingSelection: NO];
            [_outlineView scrollRowToVisible: childRow];
            _programmaticSelectionChange = oldProgrammatic;
            completed = YES;
            break;
        }
        else
        {
            if ( ![doc itemIsNode: cachedChild] )
            {
                failed = YES;
                break;
            }
            NSInteger childRow = [self rowForSnapshot: cachedChild];
            if ( childRow < 0 && i > 0 )
            {
                [self reloadChildrenForParentSnapshot: parent];
                childRow = [self rowForSnapshot: cachedChild];
            }
            if ( childRow < 0 )
            {
                failed = YES;
                break;
            }
            if ( ![_outlineView isItemExpanded: cachedChild] )
            {
                [_expandedNodeIDs addObject: DIXOutlineIDKey(cachedChild.nodeID)];
                BOOL oldProgrammatic = _programmaticSelectionChange;
                _programmaticSelectionChange = YES;
                [_outlineView expandItem: cachedChild];
                _programmaticSelectionChange = oldProgrammatic;
            }
        }
    }

    _revealDriving = NO;

    if ( completed || failed )
        [self endReveal];
}

@end
