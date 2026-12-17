//
//  SelectionListController.m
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

#import "SelectionListController.h"
#import "FileSystemDoc.h"
#import "FileKindStatistic.h"
#import "FileKindsPopupController.h"

static const NSUInteger DIXSelectionListPageSize = 256;
static const DIXNodeID DIXSelectionListPlaceholderNodeID = -900001;
static const NSUInteger DIXSelectionListMaxCancelledQueryRetries = 3;

@interface SelectionListController()
{
    NSUInteger _cancelledRetryCount;
}

- (void) ensureQueryStateInitialized;
- (void) commonInit;
- (void) restartQuery;
- (void) windowWillClose: (NSNotification*) notification;
- (void) scheduleQueryAfterDelay: (NSTimeInterval) delay;
- (void) cancelPendingSearchTimer;
- (void) searchTimerFired: (NSTimer *) timer;
- (void) beginNewQuery;
- (void) deferredBeginNewQuery;
- (void) cancelActiveQuery;
- (void) fetchPageAtOffset: (NSUInteger) offset replacingRows: (BOOL) replacingRows;
- (void) clearRowsAndSelection;
- (void) notifyArrangedObjectsChanged;
- (void) documentItemsChanged: (NSNotification *) notification;
- (void) zoomedItemChanged: (NSNotification *) notification;
- (void) viewOptionChanged: (NSNotification *) notification;
- (NSString *) currentKindName;
- (DIXNodeSnapshot *) placeholderRow;
- (BOOL) hasPlaceholderRow;
- (void) removePlaceholderRow;

- (void) startProgressAnimation;
- (void) stopProgressAnimation;
- (BOOL) progressAnimationIsRunning;

@end

@implementation SelectionListController

- (void) ensureQueryStateInitialized
{
    if ( _rows == nil )
        _rows = [[NSMutableArray alloc] init];
    if ( _scopes == 0 )
        _scopes = DIXSearchScopeAll;
}

- (void) commonInit
{
    [self ensureQueryStateInitialized];
    _scopes = DIXSearchScopeAll;
    _nextOffset = 0;
    _hasMore = NO;
    _loading = NO;
    _didAwake = NO;
    _cancelledRetryCount = 0;
}

- (id) init
{
    self = [super init];
    if ( self != nil )
        [self commonInit];
    return self;
}

- (id) initWithCoder: (NSCoder *) coder
{
    self = [super initWithCoder: coder];
    if ( self != nil )
        [self commonInit];
    return self;
}

- (void) awakeFromNib
{
    [self ensureQueryStateInitialized];
    NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];

    [_kindsPopupController addObserver: self forKeyPath: @"arrangedObjects" options: 0 context: nil];

    // register for window close event so we can remove ourself as observer from _kindsPopupController before it gets deallocated
    [notificationCenter addObserver: self
                           selector: @selector(windowWillClose:)
                               name: NSWindowWillCloseNotification
                             object: [_windowController window]];
    FileSystemDoc *doc = [self document];
    if ( doc != nil )
    {
        [notificationCenter addObserver: self
                               selector: @selector(documentItemsChanged:)
                                   name: FSItemsChangedNotification
                                 object: doc];
        [notificationCenter addObserver: self
                               selector: @selector(zoomedItemChanged:)
                                   name: ZoomedItemChangedNotification
                                 object: doc];
        [notificationCenter addObserver: self
                               selector: @selector(viewOptionChanged:)
                                   name: ViewOptionChangedNotification
                                 object: doc];
    }

	//we have to set the template menu propgrammatically so our "validateMenuItem:" method is called
	//(this is a known bug - see http://www.cocoabuilder.com/archive/message/cocoa/2004/4/21/104991)
	[[_searchField cell] setSearchMenuTemplate:[[_searchField cell] searchMenuTemplate]];
    [_searchField setAccessibilityLabel: NSLocalizedString(@"Search selection list", @"")];
    [_searchField setAccessibilityHelp: NSLocalizedString(@"Filter files by name, kind, or path.", @"")];
    [_progressIndicator setAccessibilityLabel: NSLocalizedString(@"Searching files", @"")];

    _didAwake = YES;
    [self restartQuery];
}

- (void) dealloc
{
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(deferredBeginNewQuery) object: nil];
    [self cancelPendingSearchTimer];
    if ( _queryToken != nil )
    {
        [_queryToken cancel];
        [_queryToken release];
        _queryToken = nil;
    }
    [_rows release];
    [_searchString release];
    [_sortDescriptors release];
	
	[super dealloc];
}

- (FileSystemDoc*) document
{
	return [_windowController document];
}

- (NSArray*) arrangeObjects: (NSArray*) objects
{
	return _rows != nil ? _rows : [NSArray array];
}

- (NSArray*) arrangedObjects
{
	return _rows != nil ? _rows : [NSArray array];
}

- (void) rearrangeObjects
{
    if ( !_didAwake )
        return;
    [self restartQuery];
}

- (void) notifyArrangedObjectsChanged
{
    [self willChangeValueForKey: @"arrangedObjects"];
    [self didChangeValueForKey: @"arrangedObjects"];
}

- (void) setSortDescriptors: (NSArray*) sortDescriptors
{
    if ( sortDescriptors != _sortDescriptors &&
         !(sortDescriptors != nil && _sortDescriptors != nil && [sortDescriptors isEqualToArray: _sortDescriptors]) )
    {
        [_sortDescriptors release];
        _sortDescriptors = [sortDescriptors copy];
        [super setSortDescriptors: sortDescriptors];
    }
}

- (NSIndexSet*) indexesForObjects: (NSArray*) objects
{
    NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];
    if ( objects == nil || _rows == nil )
        return indexes;

    for ( id object in objects )
    {
        NSUInteger index = NSNotFound;
        if ( [object isKindOfClass: [DIXNodeSnapshot class]] )
        {
            DIXNodeSnapshot *target = (DIXNodeSnapshot *)object;
            if ( [target isPlaceholder] )
                continue;
            NSUInteger i;
            for ( i = 0; i < [_rows count]; i++ )
            {
                id row = [_rows objectAtIndex: i];
                if ( ![row isKindOfClass: [DIXNodeSnapshot class]] )
                    continue;
                DIXNodeSnapshot *snapshot = (DIXNodeSnapshot *)row;
                if ( ![snapshot isPlaceholder] &&
                     snapshot.nodeID == target.nodeID &&
                     snapshot.type == target.type )
                {
                    index = i;
                    break;
                }
            }
        }
        if ( index == NSNotFound )
        {
            index = [_rows indexOfObjectIdenticalTo: object];
            if ( index == NSNotFound )
                index = [_rows indexOfObject: object];
            if ( index != NSNotFound )
            {
                id row = [_rows objectAtIndex: index];
                if ( [row isKindOfClass: [DIXNodeSnapshot class]] && [(DIXNodeSnapshot *)row isPlaceholder] )
                    index = NSNotFound;
            }
        }
        if ( index != NSNotFound )
            [indexes addIndex: index];
    }
    return indexes;
}

- (BOOL) setSelectionIndexes: (NSIndexSet*) indexes
{
    if ( indexes == nil )
        indexes = [NSIndexSet indexSet];
    NSMutableIndexSet *validIndexes = [NSMutableIndexSet indexSet];
    NSUInteger index = [indexes firstIndex];
    while ( index != NSNotFound )
    {
        if ( index < [_rows count] )
        {
            id row = [_rows objectAtIndex: index];
            if ( [row isKindOfClass: [DIXNodeSnapshot class]] &&
                 ![(DIXNodeSnapshot *)row isPlaceholder] &&
                 ![(DIXNodeSnapshot *)row isSpecialItem] )
            {
                [validIndexes addIndex: index];
            }
        }
        index = [indexes indexGreaterThanIndex: index];
    }
    return [super setSelectionIndexes: validIndexes];
}

- (BOOL) setSelectionIndex: (NSUInteger) index
{
    if ( index >= [_rows count] )
        return NO;
    id row = [_rows objectAtIndex: index];
    if ( ![row isKindOfClass: [DIXNodeSnapshot class]] ||
         [(DIXNodeSnapshot *)row isPlaceholder] ||
         [(DIXNodeSnapshot *)row isSpecialItem] )
    {
        return NO;
    }
    return [super setSelectionIndex: index];
}

- (id) collectionModel
{
    return [super collectionModel];
}

- (NSString *) currentKindName
{
    id selection = [self collectionModel];
    if ( selection == nil || NSIsControllerMarker( selection ) )
        selection = [_kindsPopupController selection];
    if ( selection == nil || NSIsControllerMarker( selection ) )
        return nil;
    if ( [selection respondsToSelector: @selector(isAllFileKindsItem)] &&
         [selection isAllFileKindsItem] )
    {
        return nil;
    }
    if ( [selection isKindOfClass: [FileKindStatistic class]] )
        return [(FileKindStatistic *)selection kindName];
    return nil;
}

- (NSString*) searchString
{
	return _searchString;
}

- (void) setSearchString: (NSString*) newSearchString
{
    BOOL changed = ( _searchString != newSearchString )
        && !( _searchString != nil && newSearchString != nil && [_searchString isEqualToString: newSearchString] );
    if ( changed )
	{
        [_searchString autorelease];
        _searchString = [newSearchString copy];
    }

    [self cancelPendingSearchTimer];

    if ( ![NSString isEmptyString: _searchString] )
    {
        if ( changed )
        {
            [self cancelActiveQuery];
            [self clearRowsAndSelection];
            _nextOffset = 0;
            _hasMore = NO;
        }
        [self scheduleQueryAfterDelay: 0.2];
    }
    else if ( changed )
    {
        [self restartQuery];
    }
}

- (IBAction) search: (id) sender
{
    [self setSearchString: [sender stringValue]];
}

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	[super observeValueForKeyPath: keyPath ofObject: object change: change context: context];
	
	if ( object == _kindsPopupController )
	{
		if ( [keyPath isEqualToString: @"arrangedObjects"] && _didAwake )
		{
            [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(deferredBeginNewQuery) object: nil];
            [self performSelector: @selector(deferredBeginNewQuery) withObject: nil afterDelay: 0];
        }
	}
}

- (IBAction) searchInAll: (id) sender
{
	_scopes = DIXSearchScopeAll;
    if ( ![NSString isEmptyString: [self searchString]] )
        [self restartQuery];
}

- (IBAction) searchInNames: (id) sender
{
	_scopes = DIXSearchScopeName;
    if ( ![NSString isEmptyString: [self searchString]] )
        [self restartQuery];
}

- (IBAction) searchInKindNames: (id) sender
{
	_scopes = DIXSearchScopeKind;
    if ( ![NSString isEmptyString: [self searchString]] )
        [self restartQuery];
}

- (IBAction) searchInPaths: (id) sender
{
	_scopes = DIXSearchScopePath;
    if ( ![NSString isEmptyString: [self searchString]] )
        [self restartQuery];
}

#pragma mark --------NSMenuValidation-----------------

- (BOOL) validateMenuItem: (NSMenuItem*) menuItem
{
    if ( [menuItem action] == @selector(searchInAll:) )
		[menuItem setState: (_scopes == DIXSearchScopeAll) ? NSControlStateValueOn : NSControlStateValueOff];
	else if ( [menuItem action] == @selector(searchInNames:) )
		[menuItem setState: (_scopes == DIXSearchScopeName) ? NSControlStateValueOn : NSControlStateValueOff];
	else if ( [menuItem action] == @selector(searchInKindNames:) )
		[menuItem setState: (_scopes == DIXSearchScopeKind) ? NSControlStateValueOn : NSControlStateValueOff];
	else if ( [menuItem action] == @selector(searchInPaths:) )
		[menuItem setState: (_scopes == DIXSearchScopePath) ? NSControlStateValueOn : NSControlStateValueOff];
	
	return YES;
}


#pragma mark --------NSOutlineView delegate-----------------

- (NSDragOperation) draggingSourceOperationMaskForLocal:(BOOL)isLocal
{
	//this selector is normally sent to the view itself, but DIXTableView forwards this decision to
	//it's delagate (like it should be)
	
	//drag&drop within the application is not supported
	return isLocal ? NSDragOperationNone : (/*NSDragOperationLink |*/ NSDragOperationCopy);
}

- (void) loadMoreRows
{
    if ( !_didAwake )
        return;
    if ( _loading || !_hasMore )
        return;
    [self fetchPageAtOffset: _nextOffset replacingRows: NO];
}

- (void) scheduleQueryAfterDelay: (NSTimeInterval) delay
{
    [self cancelPendingSearchTimer];
    if ( delay <= 0.0 )
    {
        [self restartQuery];
        return;
    }
    _searchTimer = [[NSTimer scheduledTimerWithTimeInterval: delay
                                                     target: self
                                                   selector: @selector(searchTimerFired:)
                                                   userInfo: nil
                                                    repeats: NO] retain];
}

- (void) cancelPendingSearchTimer
{
    [_searchTimer invalidate];
    [_searchTimer release];
    _searchTimer = nil;
}

- (void) searchTimerFired: (NSTimer *) timer
{
    [self cancelPendingSearchTimer];
    [self restartQuery];
}

- (void) cancelActiveQuery
{
    if ( _queryToken != nil )
    {
        [_queryToken cancel];
        [_queryToken release];
        _queryToken = nil;
    }
    _loading = NO;
    [self stopProgressAnimation];
}

- (void) clearRowsAndSelection
{
    _cancelledRetryCount = 0;
    BOOL changed = NO;
    if ( [_rows count] > 0 )
    {
        [_rows removeAllObjects];
        changed = YES;
    }
    if ( _mySelectionIndexes != nil && [_mySelectionIndexes count] > 0 )
    {
        [_mySelectionIndexes removeAllIndexes];
    }
    if ( changed )
        [self notifyArrangedObjectsChanged];
}

- (DIXNodeSnapshot *) placeholderRow
{
    return [DIXNodeSnapshot placeholderWithNodeID: DIXSelectionListPlaceholderNodeID
                                          parentID: DIXInvalidNodeID
                                              name: NSLocalizedString(@"Loading…", @"")];
}

- (BOOL) hasPlaceholderRow
{
    id lastObject = [_rows lastObject];
    return [lastObject isKindOfClass: [DIXNodeSnapshot class]] && [(DIXNodeSnapshot *)lastObject isPlaceholder];
}

- (void) removePlaceholderRow
{
    if ( [self hasPlaceholderRow] )
        [_rows removeLastObject];
}

- (void) deferredBeginNewQuery
{
    if ( !_didAwake )
        return;
    [self restartQuery];
}

- (void) restartQuery
{
    _cancelledRetryCount = 0;
    [self beginNewQuery];
}

- (void) beginNewQuery
{
    if ( !_didAwake )
        return;
    [self ensureQueryStateInitialized];
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(deferredBeginNewQuery) object: nil];
    [self cancelPendingSearchTimer];
    [self cancelActiveQuery];
    if ( _mySelectionIndexes != nil )
        [_mySelectionIndexes removeAllIndexes];
    _nextOffset = 0;
    _hasMore = YES;
    _loading = NO;
    [self fetchPageAtOffset: 0 replacingRows: YES];
}

- (void) fetchPageAtOffset: (NSUInteger) offset replacingRows: (BOOL) replacingRows
{
    if ( !_didAwake || _loading )
        return;
    [self ensureQueryStateInitialized];

    FileSystemDoc *doc = [self document];
    if ( doc == nil )
    {
        [self cancelActiveQuery];
        _hasMore = NO;
        if ( replacingRows )
        {
            [_rows removeAllObjects];
            _nextOffset = 0;
        }
        else
        {
            [self removePlaceholderRow];
        }
        [self notifyArrangedObjectsChanged];
        return;
    }

    _loading = YES;
    if ( replacingRows )
    {
        [_rows removeAllObjects];
        _nextOffset = 0;
    }
    [self removePlaceholderRow];
    [_rows addObject: [self placeholderRow]];
    [self notifyArrangedObjectsChanged];
    [self startProgressAnimation];

    NSString *kindName = [[self currentKindName] copy];
    NSString *searchText = [_searchString copy];
    NSArray *sortDescriptors = [_sortDescriptors copy];
    DIXSearchScope scopes = _scopes;
    NSUInteger limit = DIXSelectionListPageSize;
    NSUInteger generation = [doc generation];
    DIXQueryToken *token = [doc newQueryToken]; // retained (+1) and owned by us
    _queryToken = token;

    [doc fetchSelectionPageForKindName: kindName
                            searchText: searchText
                                scopes: scopes
                       sortDescriptors: sortDescriptors
                                offset: offset
                                 limit: limit
                                 token: token
                            completion: ^(DIXNodePage *page, NSError *error) {
        if ( _queryToken != token )
            return;

        BOOL cancelled = (generation != [doc generation]) ||
                         [token isCancelled] ||
                         (error != nil && [[error domain] isEqualToString: DIXScanStoreErrorDomain] &&
                          [error code] == DIXScanStoreErrorCancelled);
        if ( cancelled )
        {
            // The current operation was invalidated (for example by a generation
            // bump that posts no items-changed notification). A replacing query
            // can retry immediately while still current and active (bounded to
            // avoid retry loops); otherwise clear the loading state/placeholder
            // and keep any rows loaded by earlier pages.
            BOOL generationChanged = (generation != [doc generation]);
            BOOL canRetryReplacingQuery = replacingRows &&
                                          _didAwake &&
                                          generationChanged &&
                                          _cancelledRetryCount < DIXSelectionListMaxCancelledQueryRetries &&
                                          [doc scanStore] != nil;
            if ( canRetryReplacingQuery )
            {
                _cancelledRetryCount++;
                [self beginNewQuery];
                return;
            }
            _cancelledRetryCount = 0;
            [self cancelActiveQuery];
            _hasMore = NO;
            [self removePlaceholderRow];
            [self notifyArrangedObjectsChanged];
            return;
        }

        _cancelledRetryCount = 0;
        [_queryToken release];
        _queryToken = nil;
        _loading = NO;
        [self stopProgressAnimation];

        if ( error != nil || page == nil )
        {
            _hasMore = NO;
            [self removePlaceholderRow];
            [self notifyArrangedObjectsChanged];
            return;
        }

        NSArray *newRows = [page rows] != nil ? [page rows] : [NSArray array];
        if ( offset == 0 )
            [_rows removeAllObjects];
        else
            [self removePlaceholderRow];

        [_rows addObjectsFromArray: newRows];
        _nextOffset = offset + [newRows count];
        _hasMore = [page hasMore] && [newRows count] > 0;
        if ( _hasMore )
            [_rows addObject: [self placeholderRow]];
        [self notifyArrangedObjectsChanged];
    }];

    [kindName release];
    [searchText release];
    [sortDescriptors release];
}

- (void) documentItemsChanged: (NSNotification *) notification
{
    if ( !_didAwake )
        return;
    [self restartQuery];
}

- (void) zoomedItemChanged: (NSNotification *) notification
{
    if ( !_didAwake )
        return;
    [self restartQuery];
}

- (void) viewOptionChanged: (NSNotification *) notification
{
    if ( !_didAwake )
        return;
    [self restartQuery];
}

- (void) windowWillClose: (NSNotification*) notification
{
    _didAwake = NO;
    _cancelledRetryCount = 0;
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(deferredBeginNewQuery) object: nil];
    [self cancelPendingSearchTimer];
    [self cancelActiveQuery];
    [self stopProgressAnimation];
    [_kindsPopupController removeObserver: self forKeyPath: @"arrangedObjects"];

    [[NSNotificationCenter defaultCenter] removeObserver: self];
}

- (void) startProgressAnimation
{
	[_progressIndicator setUsesThreadedAnimation: YES];
	[_progressIndicator setHidden: NO];
	[_progressIndicator startAnimation: self];
}

- (void) stopProgressAnimation
{
	[_progressIndicator stopAnimation: self];
	[_progressIndicator setHidden: YES];
	[_progressIndicator setUsesThreadedAnimation: NO];
}

- (BOOL) progressAnimationIsRunning
{
	return ![_progressIndicator isHidden];
}

@end
