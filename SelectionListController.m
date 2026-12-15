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
#import "FileKindsPopupController.h"
#import "Timing.h"
#import <sys/stat.h>

@interface SelectionListController(Privat)

- (void) windowWillClose: (NSNotification*) notification;
- (void) scheduleSearchAfterDelay: (NSTimeInterval) delay;
- (void) cancelPendingSearchTimer;
- (void) performPendingSearch;
- (void) cancelAndClearSearch;
- (void) searchTimerFired: (NSTimer *) timer;

- (void) startProgressAnimation;
- (void) stopProgressAnimation;
- (BOOL) progressAnimationIsRunning;

@end

@implementation SelectionListController

- (void) awakeFromNib
{
    NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];

    [_kindsPopupController addObserver: self forKeyPath: @"arrangedObjects" options: 0 context: nil];

    // register for window close event so we can remove ourself as observer from _kindsPopupController before it gets deallocated
    [notificationCenter addObserver: self
                           selector: @selector(windowWillClose:)
                               name: NSWindowWillCloseNotification
                             object: [_windowController window]];

    _searchQueue = [[NSOperationQueue alloc] init];
    [_searchQueue setMaxConcurrentOperationCount: 1];
    [_searchQueue setName: @"com.derlien.DiskInventoryX.search"];
    _searchToken = 0;
    _backgroundIndexVersion = NSNotFound;
	
	_indexToSearch = FSItemIndexAll;
	
	//we have to set the template menu propgrammatically so our "validateMenuItem:" method is called
	//(this is a known bug - see http://www.cocoabuilder.com/archive/message/cocoa/2004/4/21/104991)
	[[_searchField cell] setSearchMenuTemplate:[[_searchField cell] searchMenuTemplate]];
    [_searchField setAccessibilityLabel: NSLocalizedString(@"Search selection list", @"")];
    [_searchField setAccessibilityHelp: NSLocalizedString(@"Filter files by name, kind, or path.", @"")];
    [_progressIndicator setAccessibilityLabel: NSLocalizedString(@"Searching files", @"")];
}

- (void) dealloc
{
    [self cancelPendingSearchTimer];
    __atomic_store_n(&_searchToken, INT64_MAX, __ATOMIC_RELAXED);
    [_searchQueue cancelAllOperations];
    [_searchQueue waitUntilAllOperationsAreFinished];
    [_searchQueue release];
    [_searchResults release];
    [_lastSearchSourceItems release];
    [_lastCollectionModel release];
    [_backgroundIndex release];
	[_serachString release];
	[_indexes release];
	
	[super dealloc];
}

- (FileSystemDoc*) document
{
	return [_windowController document];
}

- (NSArray*) arrangeObjects: (NSArray*) objects
{
	if ( ![NSString isEmptyString: [self searchString]] )
        return _searchResults != nil ? _searchResults : [NSArray array];

	return [super arrangeObjects: objects];
}

- (void) rearrangeObjects
{
    [super rearrangeObjects];
    if ( ![NSString isEmptyString: [self searchString]] )
        [self scheduleSearchAfterDelay: 0.0];
}

- (id) collectionModel
{
	FileKindStatistic *kindStatistic = [super collectionModel];
	
	if ( NSIsControllerMarker( kindStatistic ) )
		return kindStatistic;
	
	if ( [kindStatistic isAllFileKindsItem] )
		return [[self document] allItemsForKindStatistics];
	else
		return [[self document] itemsForKind: [kindStatistic kindName]];
}

- (NSString*) searchString
{
	return _serachString;
}

- (void) setSearchString: (NSString*) newSearchString
{
    if ( _serachString != newSearchString )
	{
        [_serachString autorelease];
        _serachString = [newSearchString copy];
    }
    if ( ![NSString isEmptyString: _serachString] )
        [self scheduleSearchAfterDelay: 0.2];
    else
        [self scheduleSearchAfterDelay: 0.0];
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
		if ( [keyPath isEqualToString: @"arrangedObjects"] )
        {
			[_indexes removeAllObjects];
            [_lastCollectionModel release];
            _lastCollectionModel = nil;
            [_lastSearchSourceItems release];
            _lastSearchSourceItems = nil;
            _searchSourceVersion++;
            if ( ![NSString isEmptyString: [self searchString]] )
                [self scheduleSearchAfterDelay: 0.0];
        }
	}
}

- (IBAction) searchInAll: (id) sender
{
	_indexToSearch = FSItemIndexAll;
	if ( ![NSString isEmptyString: [self searchString]] )
		[self scheduleSearchAfterDelay: 0.0];
}

- (IBAction) searchInNames: (id) sender
{
	_indexToSearch = FSItemIndexName;
	if ( ![NSString isEmptyString: [self searchString]] )
		[self scheduleSearchAfterDelay: 0.0];
}

- (IBAction) searchInKindNames: (id) sender
{
	_indexToSearch = FSItemIndexKind;
	if ( ![NSString isEmptyString: [self searchString]] )
		[self scheduleSearchAfterDelay: 0.0];
}

- (IBAction) searchInPaths: (id) sender
{
	_indexToSearch = FSItemIndexPath;
	if ( ![NSString isEmptyString: [self searchString]] )
		[self scheduleSearchAfterDelay: 0.0];
}

#pragma mark --------NSMenuValidation-----------------

- (BOOL) validateMenuItem: (NSMenuItem*) menuItem
{
    if ( [menuItem action] == @selector(searchInAll:) )
		[menuItem setState: (_indexToSearch == FSItemIndexAll) ? NSOnState : NSOffState];
	else if ( [menuItem action] == @selector(searchInNames:) )
		[menuItem setState: (_indexToSearch == FSItemIndexName) ? NSOnState : NSOffState];
	else if ( [menuItem action] == @selector(searchInKindNames:) )
		[menuItem setState: (_indexToSearch == FSItemIndexKind) ? NSOnState : NSOffState];
	else if ( [menuItem action] == @selector(searchInPaths:) )
		[menuItem setState: (_indexToSearch == FSItemIndexPath) ? NSOnState : NSOffState];
	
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

@end

@implementation SelectionListController(Privat)

- (void) scheduleSearchAfterDelay: (NSTimeInterval) delay
{
    [self cancelPendingSearchTimer];
    if ( delay <= 0.0 )
    {
        [self performPendingSearch];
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
    [self performPendingSearch];
}

- (void) cancelAndClearSearch
{
    __atomic_store_n(&_searchToken, ++_searchToken, __ATOMIC_RELAXED);
    _searchActive = NO;
    _searchPending = NO;
    [_searchResults release];
    _searchResults = nil;
    [self stopProgressAnimation];
    [super rearrangeObjects];
}

- (void) performPendingSearch
{
    [self cancelPendingSearchTimer];
    NSString *query = [[self searchString] copy];
    if ( [query length] == 0 )
    {
        [query release];
        [self cancelAndClearSearch];
        return;
    }
    
    id collection = [self collectionModel];
    if ( collection == nil || NSIsControllerMarker( collection ) )
    {
        [query release];
        [self cancelAndClearSearch];
        return;
    }
    
    if ( collection != _lastCollectionModel )
    {
        [_lastCollectionModel release];
        _lastCollectionModel = [collection retain];
        [_lastSearchSourceItems release];
        if ( [collection isKindOfClass: [NSArray class]] )
            _lastSearchSourceItems = [collection copy];
        else if ( [collection respondsToSelector: @selector(allObjects)] )
            _lastSearchSourceItems = [[collection allObjects] copy];
        else if ( [collection respondsToSelector: @selector(allValues)] )
            _lastSearchSourceItems = [[[collection allValues] allObjects] copy];
        else
            _lastSearchSourceItems = [[[collection objectEnumerator] allObjects] copy];
        _searchSourceVersion++;
    }
    
    NSArray *items = [_lastSearchSourceItems retain];
    NSDictionary *kindStatistics = [[[self document] kindStatistics] retain];
    FSItemIndexType scope = _indexToSearch;
    NSUInteger version = _searchSourceVersion;
    int64_t token = ++_searchToken;
    __atomic_store_n(&_searchToken, token, __ATOMIC_RELAXED);
    _searchPending = YES;
    [self startProgressAnimation];
    
    [_searchQueue addOperationWithBlock: ^{
        @autoreleasepool
        {
            if ( token != __atomic_load_n(&_searchToken, __ATOMIC_RELAXED) )
            {
                [items release];
                [kindStatistics release];
                [query release];
                return;
            }
            
            if ( _backgroundIndex == nil || _backgroundIndexVersion != version )
            {
                [_backgroundIndex release];
                _backgroundIndex = [[FSItemIndex alloc] initWithKindStatistics: kindStatistics itemProvider: nil];
                _backgroundIndexVersion = version;
                [_backgroundIndex addItemsFromArray: items cancelChecker: ^BOOL{
                    return token != __atomic_load_n(&_searchToken, __ATOMIC_RELAXED);
                }];
                if ( token != __atomic_load_n(&_searchToken, __ATOMIC_RELAXED) )
                {
                    [_backgroundIndex release];
                    _backgroundIndex = nil;
                    _backgroundIndexVersion = NSNotFound;
                    [items release];
                    [kindStatistics release];
                    [query release];
                    return;
                }
            }
            
            NSArray *results = [[_backgroundIndex searchItems: query inIndex: scope] retain];
            
            dispatch_async(dispatch_get_main_queue(), ^{
                if ( token == __atomic_load_n(&_searchToken, __ATOMIC_RELAXED) )
                {
                    [_searchResults release];
                    _searchResults = [results retain];
                    _searchActive = YES;
                    _searchPending = NO;
                    [self stopProgressAnimation];
                    [super rearrangeObjects];
                }
                [results release];
            });
            
            [items release];
            [kindStatistics release];
            [query release];
        }
    }];
}

- (void) windowWillClose: (NSNotification*) notification
{
    [self cancelPendingSearchTimer];
    __atomic_store_n(&_searchToken, INT64_MAX, __ATOMIC_RELAXED);
    [_searchQueue cancelAllOperations];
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
