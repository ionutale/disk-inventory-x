//
//  MainWindowController.m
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

#import "MainWindowController.h"
#import "InfoPanelController.h"
#import "Timing.h"
#import <TreeMapView/TreeMapView.h>
#import "DIXTreeMapSnapshot.h"
#import "DIXSQLiteScanner.h"
#import "FileSizeTransformer.h"
#import "AppsForItem.h"
#import "NSURL-Extensions.h"
#import <dispatch/dispatch.h>
#import "DirectoryDeleter.h"
#import <Quartz/Quartz.h>
#import <objc/runtime.h>

static BOOL DIXSnapshotsEqual(DIXNodeSnapshot *first, DIXNodeSnapshot *second)
{
    if ( first == second )
        return YES;
    if ( first == nil || second == nil )
        return NO;
    return [first isEqual: second];
}

static BOOL DIXSnapshotExists(DIXNodeSnapshot *snapshot)
{
    if ( snapshot == nil || [snapshot isSpecialItem] )
        return NO;
    NSString *path = [snapshot path];
    return [path length] > 0 && [[NSFileManager defaultManager] fileExistsAtPath: path];
}

static id DIXCurrentTreeMapSnapshot(TreeMapView *view)
{
    if ( view == nil )
        return nil;
    id dataSource = [view valueForKey: @"dataSource"];
    if ( dataSource == nil )
        return nil;
    SEL snapshotSelector = NSSelectorFromString(@"currentSnapshot");
    if ( [dataSource respondsToSelector: snapshotSelector] )
        return [dataSource performSelector: snapshotSelector];
    Ivar ivar = class_getInstanceVariable(object_getClass(dataSource), "_currentSnapshot");
    if ( ivar != NULL )
        return object_getIvar(dataSource, ivar);
    return nil;
}

static DIXTreeMapNode *DIXFindTreeMapNodeForSnapshot(id dataSource, TreeMapView *view, id item, DIXNodeSnapshot *target, NSUInteger depth)
{
    if ( depth > 64 )
        return nil;
    if ( [item isKindOfClass: [DIXTreeMapNode class]] )
    {
        DIXTreeMapNode *node = (DIXTreeMapNode *)item;
        if ( DIXSnapshotsEqual([node snapshot], target) )
            return node;
    }
    if ( dataSource == nil || ![dataSource respondsToSelector: @selector(treeMapView:numberOfChildrenOfItem:)] )
        return nil;
    unsigned count = [dataSource treeMapView: view numberOfChildrenOfItem: item];
    for ( unsigned i = 0; i < count; i++ )
    {
        id child = [dataSource treeMapView: view child: i ofItem: item];
        if ( child == nil )
            continue;
        DIXTreeMapNode *found = DIXFindTreeMapNodeForSnapshot(dataSource, view, child, target, depth + 1);
        if ( found != nil )
            return found;
    }
    return nil;
}

@interface DIXTrashOutcome : NSObject
{
    DIXNodeSnapshot *_item;
    BOOL _success;
    NSURL *_newURL;
    NSError *_error;
    unsigned long long _deletedCount;
    BOOL _partialDeletion;
    BOOL _cancelled;
}
@property (nonatomic, retain) DIXNodeSnapshot *item;
@property (nonatomic, assign) BOOL success;
@property (nonatomic, retain) NSURL *newURL;
@property (nonatomic, retain) NSError *error;
@property (nonatomic, assign) unsigned long long deletedCount;
@property (nonatomic, assign) BOOL partialDeletion;
@property (nonatomic, assign) BOOL cancelled;
- (id) initWithItem: (DIXNodeSnapshot *) item success: (BOOL) success newURL: (NSURL *) newURL error: (NSError *) error;
@end

@implementation DIXTrashOutcome
@synthesize item = _item;
@synthesize success = _success;
@synthesize newURL = _newURL;
@synthesize error = _error;
@synthesize deletedCount = _deletedCount;
@synthesize partialDeletion = _partialDeletion;
@synthesize cancelled = _cancelled;

- (id) initWithItem: (DIXNodeSnapshot *) item success: (BOOL) success newURL: (NSURL *) newURL error: (NSError *) error
{
    self = [super init];
    if ( self != nil )
    {
        _item = [item retain];
        _success = success;
        _newURL = [newURL retain];
        _error = [error retain];
    }
    return self;
}

- (void) dealloc
{
    [_item release];
    [_newURL release];
    [_error release];
    [super dealloc];
}
@end

@interface MainWindowController () <QLPreviewPanelDataSource, QLPreviewPanelDelegate>
- (void) setupScanIssuesAccessory;
- (void) updateScanIssuesUI;
- (void) showScanIssues: (id) sender;
- (void) presentScanIssuesWithErrors: (NSArray *) errors skipped: (NSArray *) skipped;
- (void) scanErrorsChanged: (NSNotification *) notification;
- (void) zoomedItemChanged: (NSNotification *) notification;
- (NSArray *) selectedTrashableItemsInDocument: (FileSystemDoc *) doc;
- (BOOL) urlResidesInTrash: (NSURL *) url;
- (void) revealInTrashURL: (NSURL *) url;
- (void) finishBulkMoveToTrashWithOutcomes: (NSArray *) outcomes remainingCount: (NSUInteger) remainingCount cancelled: (BOOL) cancelled inView: (NSView *) view rect: (NSRect) cellRect;
- (void) trashProgressTimerFired: (NSTimer *) timer;
- (void) appsCacheDidUpdate: (NSNotification *) notification;
- (NSArray *) selectedItemsForCopyActions;
- (void) removeTreeMapDoubleClickMonitor;
@end

@interface MainWindowController(Private)
- (void) moveToTrashSheetDidDismiss: (NSWindow*) sheet returnCode: (int) returnCode contextInfo: (void*) contextInfo;
- (NSArray *) treeMapPathForSnapshot: (DIXNodeSnapshot *) target;
- (void) refreshPartialItems: (NSArray *) partialItems atIndex: (NSUInteger) index completion: (void (^)(void)) completion;
- (void) presentBulkMoveToTrashAlertWithFailures: (NSArray *) failures
                                successfulCount: (NSUInteger) successfulCount
                           locallyTrashedCount: (NSUInteger) locallyTrashedCount
                       permanentlyDeletedCount: (NSUInteger) permanentlyDeletedCount
                                    wasCancelled: (BOOL) wasCancelled
                                  remainingTotal: (NSUInteger) remainingTotal
                                       revealURL: (NSURL *) revealURL;

@end

static NSString * const DIXKindsSidebarVisibleKey = @"KindsSidebarVisible";
static NSString * const DIXSelectionListVisibleKey = @"SelectionListVisible";

static NSViewController *DIXMakePaneViewController(NSView *content, BOOL sidebarStyle, NSString *accessibilityLabel)
{
    NSView *container = [[[NSView alloc] initWithFrame: [content frame]] autorelease];
    [container setAccessibilityLabel: accessibilityLabel];
    NSView *host = container;
    if ( sidebarStyle )
    {
        NSVisualEffectView *effect = [[[NSVisualEffectView alloc] initWithFrame: [container bounds]] autorelease];
        [effect setMaterial: NSVisualEffectMaterialSidebar];
        [effect setBlendingMode: NSVisualEffectBlendingModeBehindWindow];
        [effect setState: NSVisualEffectStateFollowsWindowActiveState];
        [effect setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
        [effect setAccessibilityLabel: accessibilityLabel];
        [container addSubview: effect];
        host = effect;
    }
    [content setFrame: [host bounds]];
    [content setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
    [content setTranslatesAutoresizingMaskIntoConstraints: YES];
    [host addSubview: content];
    NSViewController *controller = [[[NSViewController alloc] init] autorelease];
    [controller setView: container];
    return controller;
}

@implementation MainWindowController

+ (void)initialize
{
    /* Make sure code only gets executed once. */
    static BOOL initialized = NO;
    if ( initialized )
		return;
    initialized = YES;
	
	//initalize support for the service menu
    NSArray *sendTypes = [NSArray arrayWithObjects: NSFilenamesPboardType, nil];
    NSArray *returnTypes = [NSArray array];
	
	[NSApp registerServicesMenuSendTypes: sendTypes returnTypes: returnTypes];
}

- (id) initWithWindowNibName:(NSString *)windowNibName
{
	self = [super initWithWindowNibName: windowNibName];
	
	if ( self != nil )
	{
		//register volume transformers needed by various controls
		[NSValueTransformer setValueTransformer:[FileSizeTransformer transformer] forName: @"fileSizeTransformer"];
	}
	
	return self;
}

+ (FileSystemDoc*) documentForView: (NSView*) view
{
    FileSystemDoc* doc = nil;

    NSWindow *window = [view window];
    
    id delegate = [window delegate];
    NSAssert( delegate != nil, @"expecting to retrieve the document from the window controller, which should be the window's delegate; but the window has no delegte" );
    NSAssert( [delegate respondsToSelector: @selector(document)], @"window's delegate has no method 'document' to retrieve document object" );

	doc = [delegate document];
	NSAssert( [doc isKindOfClass: [FileSystemDoc class]], @"document object is not of expected kind 'FileSystemDoc'" );

    return doc;
}

+ (void) poofEffectInView: (NSView*)view inRect: (NSRect) rect //rect in view coords
{
	//center poof antimation in the rect
	NSPoint poofEffectPoint = NSMakePoint( NSMinX(rect) + NSWidth(rect)/2,
										   NSMinY(rect) + NSHeight(rect)/2);
	
	//coordinates for the poof effect must be in screen coordidates, so...
	//convert view to window coords
	poofEffectPoint = [view convertPoint: poofEffectPoint toView: nil];
	
	//convert window to screen coords
	poofEffectPoint = [[view window] convertPointToScreen: poofEffectPoint];
	
	NSSize size = NSMakeSize(NSWidth(rect), NSHeight(rect));
	
	//make sure the rect is not too small nor too large
	if ( fminf(size.width, size.height) <= 25 || ( size.width + size.height ) <= 80 )
		size = NSZeroSize;	//default size
	
	size.width = fminf( size.width, 200 );
	size.height = fminf( size.height, 200 );
	
	NSShowAnimationEffect(NSAnimationEffectPoof, poofEffectPoint, size, nil, (SEL)0, nil);
}

- (void) awakeFromNib
{
	//split window horizontally?
	if ( [[NSUserDefaults standardUserDefaults] boolForKey: SplitWindowHorizontally] )
	{
		[_splitter setVertical: NO];		
	}
	
	[_splitter setAutosaveName: @"MainWindowSplitter"];
	
    [self installModernSplitLayout];
    [[NSUserDefaultsController sharedUserDefaultsController] addObserver: self
                                                              forKeyPath: [@"values." stringByAppendingString: SplitWindowHorizontally]
                                                                 options: 0
                                                                 context: SplitWindowHorizontally];
}

- (void) installModernSplitLayout
{
    NSWindow *window = [self window];
    if ( window == nil || _splitViewController != nil )
        return;

    NSView *oldContent = [[window contentView] retain];

    // Move the existing main content (outline/treemap split and labels)
    // into a fresh container managed by the split view controller.
    NSView *mainView = [[NSView alloc] initWithFrame: [oldContent bounds]];
    [mainView setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
    NSArray *oldSubviews = [[oldContent subviews] copy];
    for ( NSView *subview in oldSubviews )
    {
        [subview removeFromSuperview];
        [subview setTranslatesAutoresizingMaskIntoConstraints: YES];
        [mainView addSubview: subview];
    }
    [oldSubviews release];
    NSViewController *mainController = [[NSViewController alloc] init];
    [mainController setView: mainView];
    [mainView release];

    // Reuse the existing drawer content views inside a modern split layout.
    NSView *kindsContentView = [[_kindsDrawer contentView] retain];
    NSView *selectionContentView = [[_selectionListDrawer contentView] retain];
    [_kindsDrawer setParentWindow: nil];
    [_kindsDrawer setContentView: nil];
    [_selectionListDrawer setParentWindow: nil];
    [_selectionListDrawer setContentView: nil];

    NSViewController *kindsController = DIXMakePaneViewController( kindsContentView, YES,
        NSLocalizedString(@"File kind statistics sidebar", @"") );
    NSViewController *selectionController = DIXMakePaneViewController( selectionContentView, NO,
        NSLocalizedString(@"Selection list panel", @"") );
    [kindsContentView release];
    [selectionContentView release];

    // Bottom panel: Selection List below the main files/treemap content.
    NSSplitViewController *contentSplitController = [[NSSplitViewController alloc] init];
    [[contentSplitController splitView] setVertical: NO];
    [[contentSplitController splitView] setAutosaveName: @"MainWindowSelectionListSplit"];
    NSSplitViewItem *mainItem = [NSSplitViewItem splitViewItemWithViewController: mainController];
    [mainItem setMinimumThickness: 180.0];
    [mainItem setHoldingPriority: NSLayoutPriorityDefaultLow];
    NSSplitViewItem *selectionItem = [NSSplitViewItem splitViewItemWithViewController: selectionController];
    [selectionItem setCanCollapse: YES];
    [selectionItem setMinimumThickness: 110.0];
    [selectionItem setMaximumThickness: 420.0];
    [selectionItem setCollapseBehavior: NSSplitViewItemCollapseBehaviorPreferResizingSiblingsWithFixedSplitView];
    [contentSplitController addSplitViewItem: mainItem];
    [contentSplitController addSplitViewItem: selectionItem];
    [mainController release];

    // Left sidebar: File Kinds panel.
    NSSplitViewController *rootSplitController = [[NSSplitViewController alloc] init];
    [[rootSplitController splitView] setVertical: YES];
    [[rootSplitController splitView] setAutosaveName: @"MainWindowSidebarSplit"];
    NSSplitViewItem *kindsItem = [NSSplitViewItem sidebarWithViewController: kindsController];
    [kindsItem setCanCollapse: YES];
    [kindsItem setMinimumThickness: 220.0];
    [kindsItem setMaximumThickness: 420.0];
    [kindsItem setCollapseBehavior: NSSplitViewItemCollapseBehaviorPreferResizingSiblingsWithFixedSplitView];
    NSSplitViewItem *contentItem = [NSSplitViewItem splitViewItemWithViewController: contentSplitController];
    [contentItem setMinimumThickness: 360.0];
    [contentItem setHoldingPriority: NSLayoutPriorityDefaultLow];
    [rootSplitController addSplitViewItem: kindsItem];
    [rootSplitController addSplitViewItem: contentItem];
    [contentSplitController release];

    _splitViewController = [rootSplitController retain];
    _kindsSplitViewItem = [kindsItem retain];
    _selectionSplitViewItem = [selectionItem retain];
    [_kindsSplitViewItem addObserver: self forKeyPath: @"collapsed" options: 0 context: NULL];
    [_selectionSplitViewItem addObserver: self forKeyPath: @"collapsed" options: 0 context: NULL];

    [window setContentViewController: rootSplitController];
    [rootSplitController release];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL kindsVisible = [defaults objectForKey: DIXKindsSidebarVisibleKey] == nil
        ? YES
        : [defaults boolForKey: DIXKindsSidebarVisibleKey];
    BOOL selectionVisible = [defaults boolForKey: DIXSelectionListVisibleKey];
    if ( !kindsVisible )
        [_kindsSplitViewItem setCollapsed: YES];
    if ( !selectionVisible )
        [_selectionSplitViewItem setCollapsed: YES];

    [oldContent release];
}

- (void) windowDidLoad
{
    [super windowDidLoad];
    [[self window] setAutorecalculatesKeyViewLoop: YES];
    [self setupScanIssuesAccessory];
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(scanErrorsChanged:)
                                                 name: ScanErrorsChangedNotification
                                               object: nil];
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(appsCacheDidUpdate:)
                                                 name: AppsForItemCacheDidUpdateNotification
                                               object: nil];
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(zoomedItemChanged:)
                                                 name: ZoomedItemChangedNotification
                                               object: nil];
    [self removeTreeMapDoubleClickMonitor];
    __block MainWindowController *weakSelf = self;
    _treeMapDoubleClickMonitor = [[NSEvent addLocalMonitorForEventsMatchingMask: NSEventMaskLeftMouseDown
                                                                        handler: ^NSEvent *(NSEvent *event) {
        MainWindowController *strongSelf = weakSelf;
        if ( strongSelf == nil )
            return event;
        if ( event.window == [strongSelf window] && event.clickCount == 2 )
        {
            NSView *content = [[strongSelf window] contentView];
            NSPoint contentPoint = [content convertPoint: [event locationInWindow] fromView: nil];
            NSView *hitView = [content hitTest: contentPoint];
            if ( hitView == strongSelf->_treeMapView && ![(TreeMapView *)strongSelf->_treeMapView zoomingInProgress] )
            {
                NSPoint point = [strongSelf->_treeMapView convertPoint: [event locationInWindow] fromView: nil];
                if ( NSPointInRect(point, [strongSelf->_treeMapView bounds]) )
                {
                    TMVCellId cell = [strongSelf->_treeMapView cellIdByPoint: point inViewCoords: YES];
                    id rawItem = cell != nil ? [strongSelf->_treeMapView itemByCellId: cell] : nil;
                    DIXTreeMapNode *node = [rawItem isKindOfClass: [DIXTreeMapNode class]] ? (DIXTreeMapNode *)rawItem : nil;
                    DIXNodeSnapshot *item = [node snapshot];
                    DIXTreeMapNode *targetNode = nil;
                    if ( item != nil && ![item isSpecialItem]
                         && node != nil && ![node isSynthetic] && ![node isAggregate] && ![node isPlaceholder] )
                    {
                        targetNode = [item isFolder] ? node : [node parent];
                    }
                    DIXNodeSnapshot *zoomTarget = [targetNode snapshot];
                    BOOL targetIsRealFolder = targetNode != nil
                        && ![targetNode isSynthetic] && ![targetNode isAggregate] && ![targetNode isPlaceholder]
                        && zoomTarget != nil && ![zoomTarget isSpecialItem] && [zoomTarget isFolder];
                    FileSystemDoc *document = [strongSelf document];
                    if ( item != nil && ![item isSpecialItem] && targetIsRealFolder && document != nil
                         && !DIXSnapshotsEqual(zoomTarget, [document zoomedItem])
                         && !DIXSnapshotsEqual(zoomTarget, [document rootItem]) )
                    {
                        [document setSelectedItem: zoomTarget];
                        [document zoomIntoItem: zoomTarget];
                        [strongSelf synchronizeWindowTitleWithDocumentName];
                    }
                }
            }
        }
        return event;
    }] retain];
    [self updateScanIssuesUI];
}

- (void) observeValueForKeyPath: (NSString *) keyPath ofObject: (id) object change: (NSDictionary *) change context: (void *) context
{
    if ( object == _kindsSplitViewItem && [keyPath isEqualToString: @"collapsed"] )
    {
        [[NSUserDefaults standardUserDefaults] setBool: ![_kindsSplitViewItem isCollapsed]
                                                forKey: DIXKindsSidebarVisibleKey];
        return;
    }
    if ( object == _selectionSplitViewItem && [keyPath isEqualToString: @"collapsed"] )
    {
        [[NSUserDefaults standardUserDefaults] setBool: ![_selectionSplitViewItem isCollapsed]
                                                forKey: DIXSelectionListVisibleKey];
        return;
    }
    if ( context == SplitWindowHorizontally )
    {
        BOOL horizontal = [[NSUserDefaults standardUserDefaults] boolForKey: SplitWindowHorizontally];
        if ( [_splitter isVertical] == horizontal )
        {
            [_splitter setVertical: !horizontal];
            [_splitter adjustSubviews];
        }
        return;
    }
}

- (void) appsCacheDidUpdate: (NSNotification *) notification
{
    if ( _openWithSubMenu != nil )
        [_openWithSubMenu update];
}

- (void) dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver: self];
    if ( _kindsSplitViewItem != nil )
        @try { [_kindsSplitViewItem removeObserver: self forKeyPath: @"collapsed"]; } @catch (NSException *e) {}
    if ( _selectionSplitViewItem != nil )
        @try { [_selectionSplitViewItem removeObserver: self forKeyPath: @"collapsed"]; } @catch (NSException *e) {}
    [_kindsSplitViewItem release];
    [_selectionSplitViewItem release];
    [_splitViewController release];
    [_scanIssuesAccessoryController release];
    [_scanIssuesButton release];
    [_pendingTrashItems release];
    [_pendingTrashURLs release];
    [_pendingTrashLocalFlags release];
    [_quickLookItems release];
    [self removeTreeMapDoubleClickMonitor];
    [[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self
                                                               forKeyPath: [@"values." stringByAppendingString: SplitWindowHorizontally]];
    [_trashProgressTimer invalidate];
    [_trashProgressTimer release];
    [_activeTrashDeleter release];
    [super dealloc];
}

- (void) setupScanIssuesAccessory
{
    NSWindow *window = [self window];
    if ( window == nil || _scanIssuesAccessoryController != nil )
        return;
    
    NSButton *button = [[NSButton alloc] initWithFrame: NSMakeRect(0, 0, 250, 24)];
    [button setBordered: NO];
    [button setBezelStyle: NSBezelStyleRounded];
    [button setFont: [NSFont systemFontOfSize: 11.0]];
    [button setTarget: self];
    [button setAction: @selector(showScanIssues:)];
    [button setHidden: YES];
    [button setAccessibilityLabel: NSLocalizedString(@"Scan issues", @"")];
    _scanIssuesButton = [button retain];
    
    NSView *container = [[NSView alloc] initWithFrame: NSMakeRect(0, 0, 250, 28)];
    [container addSubview: button];
    [button setFrame: NSMakeRect(0, 2, 250, 24)];
    [button release];
    
    NSTitlebarAccessoryViewController *accessory = [[NSTitlebarAccessoryViewController alloc] init];
    [accessory setView: container];
    [accessory setLayoutAttribute: NSLayoutAttributeRight];
    _scanIssuesAccessoryController = [accessory retain];
    [window addTitlebarAccessoryViewController: accessory];
    [accessory release];
    [container release];
}

- (void) updateScanIssuesUI
{
    FileSystemDoc *doc = [self document];
    NSUInteger count = [doc scanErrorCount];
    NSUInteger skipped = [doc scanSkippedCount];
    if ( count == 0 && skipped == 0 )
    {
        [_scanIssuesButton setHidden: YES];
        [_scanIssuesButton setTitle: @""];
        [_scanIssuesButton setToolTip: nil];
        [_scanIssuesButton setAccessibilityLabel: nil];
        [_scanIssuesButton setAccessibilityHelp: nil];
        return;
    }
    
    NSString *title = nil;
    NSString *accessibilityLabel = nil;
    if ( count > 0 && skipped > 0 )
    {
        title = [NSString stringWithFormat: NSLocalizedString(@"\u26A0 %lu unreadable, %lu skipped", @""), (unsigned long)count, (unsigned long)skipped];
        accessibilityLabel = [NSString stringWithFormat: NSLocalizedString(@"%lu folders could not be read, %lu skipped", @""), (unsigned long)count, (unsigned long)skipped];
    }
    else if ( count > 0 )
    {
        title = [NSString stringWithFormat: NSLocalizedString(@"\u26A0 %lu unreadable", @""), (unsigned long)count];
        accessibilityLabel = [NSString stringWithFormat: NSLocalizedString(@"%lu folders could not be read", @""), (unsigned long)count];
    }
    else
    {
        title = [NSString stringWithFormat: NSLocalizedString(@"%lu skipped", @""), (unsigned long)skipped];
        accessibilityLabel = [NSString stringWithFormat: NSLocalizedString(@"%lu items were skipped", @""), (unsigned long)skipped];
    }
    [_scanIssuesButton setTitle: title];
    [_scanIssuesButton setHidden: NO];
    [_scanIssuesButton setToolTip: NSLocalizedString(@"Show folders that could not be read or were skipped", @"")];
    [_scanIssuesButton setAccessibilityHelp: NSLocalizedString(@"Show folders that could not be read or were skipped", @"")];
    [_scanIssuesButton setAccessibilityLabel: accessibilityLabel];
    [_scanIssuesButton sizeToFit];
}

- (void) scanErrorsChanged: (NSNotification *) notification
{
    [self updateScanIssuesUI];
}

- (void) zoomedItemChanged: (NSNotification *) notification
{
    if ( [self window] != nil )
        [self synchronizeWindowTitleWithDocumentName];
}

- (void) showScanIssues: (id) sender
{
    FileSystemDoc *doc = [self document];
    if ( doc == nil )
        return;
    NSUInteger generation = [doc generation];
    [doc fetchScanErrorsWithCompletion: ^(NSArray<DIXScanErrorEntry *> *errors, NSError *error) {
        (void)error;
        if ( generation != [doc generation] )
            return;
        [doc fetchSkippedPathsWithCompletion: ^(NSArray<NSString *> *skipped, NSError *skipError) {
            (void)skipError;
            if ( generation != [doc generation] )
                return;
            [self presentScanIssuesWithErrors: errors ?: @[] skipped: skipped ?: @[]];
        }];
    }];
}

- (void) presentScanIssuesWithErrors: (NSArray *) errors skipped: (NSArray *) skipped
{
    NSWindow *window = [self window];
    if ( window == nil )
        return;
    if ( [errors count] == 0 && [skipped count] == 0 )
        return;
    
    NSAlert *alert = [[[NSAlert alloc] init] autorelease];
    alert.messageText = [NSString stringWithFormat: NSLocalizedString(@"%lu folders or items could not be read, %lu skipped", @""), (unsigned long)[errors count], (unsigned long)[skipped count]];
    NSMutableString *details = [NSMutableString string];
    NSUInteger shown = 0;
    NSUInteger totalIssues = [errors count] + [skipped count];
    BOOL truncated = NO;
    for ( DIXScanErrorEntry *entry in errors )
    {
        if ( shown >= 25 )
        {
            truncated = YES;
            break;
        }
        [details appendFormat: NSLocalizedString(@"%@ — %@\n", @""), [entry path], [entry reason]];
        shown++;
    }
    if ( !truncated )
    {
        for ( NSString *path in skipped )
        {
            if ( shown >= 25 )
            {
                truncated = YES;
                break;
            }
            [details appendFormat: NSLocalizedString(@"%@ — %@\n", @""), path, NSLocalizedString(@"Excluded by pattern", @"")];
            shown++;
        }
    }
    if ( truncated && totalIssues > shown )
        [details appendFormat: NSLocalizedString(@"\n... and %lu more", @""), (unsigned long)(totalIssues - shown)];
    alert.informativeText = details;
    [alert addButtonWithTitle: NSLocalizedString(@"OK", @"")];
    [alert beginSheetModalForWindow: window completionHandler: nil];
}

- (BOOL) isKindStatisticsPanelVisible
{
    return _kindsSplitViewItem != nil && ![_kindsSplitViewItem isCollapsed];
}

- (BOOL) isSelectionListPanelVisible
{
    return _selectionSplitViewItem != nil && ![_selectionSplitViewItem isCollapsed];
}

- (void) showSelectionListPanel
{
    if ( _selectionSplitViewItem == nil || ![_selectionSplitViewItem isCollapsed] )
        return;
    [[_selectionSplitViewItem animator] setCollapsed: NO];
    [[NSUserDefaults standardUserDefaults] setBool: YES forKey: DIXSelectionListVisibleKey];
}

#pragma mark -----------------menu and toolbar actions-----------------------

- (IBAction)toggleFileKindsDrawer:(id)sender
{
    if ( _kindsSplitViewItem == nil )
        return;
    BOOL visible = ![_kindsSplitViewItem isCollapsed];
    [[_kindsSplitViewItem animator] setCollapsed: visible];
    [[NSUserDefaults standardUserDefaults] setBool: !visible forKey: DIXKindsSidebarVisibleKey];
}

- (IBAction) toggleSelectionListDrawer:(id)sender
{
    if ( _selectionSplitViewItem == nil )
        return;
    BOOL visible = ![_selectionSplitViewItem isCollapsed];
    [[_selectionSplitViewItem animator] setCollapsed: visible];
    [[NSUserDefaults standardUserDefaults] setBool: !visible forKey: DIXSelectionListVisibleKey];
}

- (IBAction) openFile:(id)sender
{
	OBPRECONDITION( [sender isKindOfClass: [NSMenuItem class]] );
	NSMenuItem *menuItem = (NSMenuItem*) sender;
	
	DIXNodeSnapshot *selectedItem = [(FileSystemDoc*)[self document] selectedItem];
	NSURL *appURL = [menuItem representedObject];
	
	if ( appURL == nil )
		appURL = [[AppsForItem appsForItemURL: [selectedItem fileURL] cacheKeyHint: [selectedItem kindName]] defaultAppURL];
	
	[AppsForItem openItemURL: [selectedItem fileURL] withAppURL: appURL];
}

- (IBAction) zoomIn:(id)sender
{
    DIXNodeSnapshot *selectedItem = [(FileSystemDoc*)[self document] selectedItem];

    if ( selectedItem != nil && [selectedItem isFolder] )
    {
        [[self document] zoomIntoItem: selectedItem];

        [self synchronizeWindowTitleWithDocumentName];
    }
}

- (IBAction) zoomOut:(id)sender
{
    FileSystemDoc *doc = [self document];
    
    DIXNodeSnapshot *currentZoomedItem = [doc zoomedItem];

    if ( !DIXSnapshotsEqual(currentZoomedItem, [doc rootItem]) )
    {
        [doc zoomOutOneStep];

        [doc setSelectedItem: currentZoomedItem];

        [self synchronizeWindowTitleWithDocumentName];
    }
}

- (IBAction) zoomOutTo:(id)sender
{
    FileSystemDoc *doc = [self document];
	DIXNodeSnapshot *item = [sender representedObject];
	
	OBPRECONDITION( item == nil
                   || DIXSnapshotsEqual(item, [doc rootItem])
                   || [[doc zoomStack] indexOfObject: item] != NSNotFound );
	
    DIXNodeSnapshot *currentZoomedItem = [doc zoomedItem];
		
	[doc zoomOutToItem: item];
	
	[doc setSelectedItem: currentZoomedItem];
	
	[self synchronizeWindowTitleWithDocumentName];
}

- (IBAction) showInFinder:(id)sender
{
    DIXNodeSnapshot *selectedItem = [(FileSystemDoc*)[self document] selectedItem];

    if ( selectedItem != nil && DIXSnapshotExists(selectedItem) )
        [[NSWorkspace sharedWorkspace] selectFile: [selectedItem path] inFileViewerRootedAtPath: @""];
}

- (IBAction) refresh:(id)sender
{
	FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *selectedItem = [doc selectedItem];
	
	if ( selectedItem == nil )
		return;
	
	[doc refreshItem: selectedItem completion: ^(BOOL changed) {
        (void)changed;
		//the zoomed item might have changed
		[self synchronizeWindowTitleWithDocumentName];
	}];
}	

- (IBAction) refreshAll:(id)sender
{
	FileSystemDoc *doc = [self document];
	[doc refreshItem: nil completion: ^(BOOL changed) {
        (void)changed;
		//the zoomed item might have changed
		[self synchronizeWindowTitleWithDocumentName];
	}];
}	

- (BOOL) urlResidesInTrash: (NSURL *) url
{
    if ( url == nil )
        return NO;
    NSURL *trashURL = [[NSFileManager defaultManager] URLForDirectory: NSTrashDirectory
                                                              inDomain: NSUserDomainMask
                                                     appropriateForURL: url
                                                                create: NO
                                                                 error: nil];
    if ( trashURL == nil )
        return NO;
    NSString *path = [[url path] stringByStandardizingPath];
    NSString *trashPath = [[trashURL path] stringByStandardizingPath];
    return path != nil && trashPath != nil
        && ([path isEqualToString: trashPath] || [url isDescendantOfDirectoryURL: trashURL]);
}

- (NSArray *) selectedTrashableItemsInDocument: (FileSystemDoc *) doc
{
    NSMutableArray *candidates = [NSMutableArray array];
    NSWindow *window = [self window];
    if ( window.firstResponder == _filesOutlineView )
    {
        for ( DIXNodeSnapshot *item in [_filesOutlineView selectedItems] )
            [candidates addObject: item];
    }
    if ( [candidates count] == 0 )
    {
        DIXNodeSnapshot *selected = [doc selectedItem];
        if ( selected != nil )
            [candidates addObject: selected];
    }
    NSMutableArray *valid = [NSMutableArray array];
    for ( DIXNodeSnapshot *item in candidates )
    {
        if ( item == nil || DIXSnapshotsEqual(item, [doc zoomedItem]) || [item isSpecialItem] )
            continue;
        NSURL *url = [item fileURL];
        if ( url == nil )
            continue;
        NSString *path = [url path];
        if ( path == nil || ![path isAbsolutePath] || [path isEqualToString: @"/"] || [url isVolume] )
            continue;
        if ( [self urlResidesInTrash: url] )
            continue;
        BOOL overlaps = NO;
        for ( DIXNodeSnapshot *other in valid )
        {
            if ( DIXSnapshotsEqual(item, other)
                 || [item isDescendantOfSnapshot: other] || [other isDescendantOfSnapshot: item] )
            {
                overlaps = YES;
                break;
            }
        }
        if ( !overlaps )
            [valid addObject: item];
    }
    return valid;
}

- (IBAction) moveToTrash:(id)sender
{
    if ( _trashOperationInProgress )
        return;
	FileSystemDoc *doc = [self document];
    NSArray *items = [self selectedTrashableItemsInDocument: doc];
	if ( [items count] == 0 )
		return;
    
    [_pendingTrashItems release];
    _pendingTrashItems = [items copy];
    [_pendingTrashURLs release];
    [_pendingTrashLocalFlags release];
    NSMutableArray *pendingURLs = [NSMutableArray array];
    NSMutableArray *pendingFlags = [NSMutableArray array];
    NSUInteger nonLocalCount = 0;
    for ( DIXNodeSnapshot *item in items )
    {
        NSURL *url = [item fileURL];
        [pendingURLs addObject: url ?: (id)[NSNull null]];
        BOOL local = url != nil ? [url isLocalVolume] : YES;
        [pendingFlags addObject: [NSNumber numberWithBool: local]];
        if ( !local )
            nonLocalCount++;
    }
    _pendingTrashURLs = [pendingURLs copy];
    _pendingTrashLocalFlags = [pendingFlags copy];
	
	//if file/folder lies on a network volume, it will be deleted!
	//So warn the user and ask to proceed.
	//(only local items can be moved to trash)
	if ( nonLocalCount > 0 )
	{
        NSString *msg = nil;
        NSString *subMsg = nil;
        if ( [items count] == 1 )
        {
            DIXNodeSnapshot *item = [items objectAtIndex: 0];
            msg = [NSString stringWithFormat: NSLocalizedString(@"The item \"%@\" could not be moved to the trash.",@""),
                                             [item displayName]];
            subMsg = NSLocalizedString(@"Would you like to delete it immediately?",@"");
        }
        else
        {
            msg = NSLocalizedString(@"Some selected items cannot be moved to the trash.", @"");
            subMsg = [NSString stringWithFormat: NSLocalizedString(@"%lu item(s) on network volumes will be deleted immediately instead of moved to the trash. Do you want to continue?", @""), (unsigned long)nonLocalCount];
        }

		NSBeginAlertSheet( msg,
                          NSLocalizedString(@"No",@""),
                          NSLocalizedString(@"Yes",@""),
						  nil,
						  [self window],
						  self,
						  nil,
						  @selector(moveToTrashSheetDidDismiss: returnCode: contextInfo:),
						  NULL,
						  @"%@", subMsg);
	}
	else
	{
		[self moveToTrashSheetDidDismiss: nil
							  returnCode: NSAlertAlternateReturn
							 contextInfo: NULL];
	}
}

- (NSArray *) selectedItemsForCopyActions
{
    NSMutableArray *items = [NSMutableArray array];
    if ( [[self window] firstResponder] == _filesOutlineView )
    {
        for ( DIXNodeSnapshot *item in [_filesOutlineView selectedItems] )
            if ( item != nil && ![item isSpecialItem] )
                [items addObject: item];
    }
    if ( [items count] == 0 )
    {
        DIXNodeSnapshot *item = [[self document] selectedItem];
        if ( item != nil && ![item isSpecialItem] )
            [items addObject: item];
    }
    return items;
}

- (IBAction) copyPath: (id) sender
{
    NSArray *items = [self selectedItemsForCopyActions];
    if ( [items count] == 0 )
        return;
    NSMutableArray *paths = [NSMutableArray array];
    for ( DIXNodeSnapshot *item in items )
        [paths addObject: [item path] ?: @""];
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString: [paths componentsJoinedByString: @"\n"] forType: NSStringPboardType];
}

- (IBAction) copyFileInfo: (id) sender
{
    NSArray *items = [self selectedItemsForCopyActions];
    if ( [items count] == 0 )
        return;
    DIXNodeSnapshot *item = [items objectAtIndex: 0];
    FileSizeFormatter *formatter = [[[FileSizeFormatter alloc] init] autorelease];
    NSString *size = [formatter stringForObjectValue: [NSNumber numberWithUnsignedLongLong: [item sizeValue]]] ?: @"";
    NSString *info = [NSString stringWithFormat: @"%@\n%@\n%@\n%@",
                      [item displayPath],
                      [item displayName],
                      [item kindName] ?: @"",
                      size];
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString: info forType: NSStringPboardType];
}

- (IBAction) quickLookSelectedItem: (id) sender
{
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *item = [doc selectedItem];
    if ( item == nil || [item isSpecialItem] )
        return;
    QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
    if ( [panel isVisible] )
    {
        [panel orderOut: nil];
        return;
    }
    [_quickLookItems release];
    _quickLookItems = [[NSArray arrayWithObject: item] retain];
    [panel setDataSource: self];
    [panel setDelegate: self];
    [panel reloadData];
    [panel makeKeyAndOrderFront: nil];
}

- (NSInteger) numberOfPreviewItemsInPreviewPanel: (QLPreviewPanel *) panel
{
    return (NSInteger)[_quickLookItems count];
}

- (id <QLPreviewItem>) previewPanel: (QLPreviewPanel *) panel previewItemAtIndex: (NSInteger) index
{
    if ( index < 0 || (NSUInteger)index >= [_quickLookItems count] )
        return nil;
    DIXNodeSnapshot *item = [_quickLookItems objectAtIndex: index];
    return [item fileURL];
}

- (IBAction) showPackageContents:(id)sender
{
    FileSystemDoc *doc = [self document];
    [doc setShowPackageContents: ![doc showPackageContents]];
    [[NSUserDefaults standardUserDefaults] setBool: [doc showPackageContents] forKey: ShowPackageContents];
}

- (IBAction) showFreeSpace:(id)sender
{
    FileSystemDoc *doc = [self document];
    [doc setShowFreeSpace: ![doc showFreeSpace]];
    [[NSUserDefaults standardUserDefaults] setBool: [doc showFreeSpace] forKey: ShowFreeSpace];
}

- (IBAction) showOtherSpace:(id)sender
{
    FileSystemDoc *doc = [self document];
    [doc setShowOtherSpace: ![doc showOtherSpace]];
    [[NSUserDefaults standardUserDefaults] setBool: [doc showOtherSpace] forKey: ShowOtherSpace];
}

- (IBAction) selectParentItem:(id)sender
{
    FileSystemDoc *doc = [self document];
    
    DIXNodeSnapshot *selectedItem = [doc selectedItem];
    if ( selectedItem == nil )
        return;

	//don't set selection to parent if selected item is zoomed item or one of it's direct childs
    DIXNodeSnapshot *zoomedItem = [doc zoomedItem];
    if ( DIXSnapshotsEqual(selectedItem, zoomedItem) )
        return;
    DIXNodeID parentID = [selectedItem parentID];
    if ( parentID == DIXInvalidNodeID || (zoomedItem != nil && parentID == zoomedItem.nodeID) )
        return;
    if ( DIXSnapshotsEqual(selectedItem, [doc rootItem]) )
        return;

    NSUInteger generation = [doc generation];
    DIXQueryToken *token = [doc newQueryToken];
    [doc fetchNodeWithID: parentID token: token completion: ^(DIXNodeSnapshot *snapshot, NSError *error) {
        if ( generation != [doc generation] || [token isCancelled] )
            return;
        if ( error != nil || snapshot == nil )
            return;
        if ( !DIXSnapshotsEqual([doc selectedItem], selectedItem) )
            return;
        if ( DIXSnapshotsEqual(snapshot, [doc zoomedItem]) )
            return;
        [doc setSelectedItem: snapshot];
    }];
    [token release];
}

- (IBAction) changeSplitting:(id)sender
{
	[_splitter setVertical: ![_splitter isVertical]];
	[_splitter adjustSubviews];
    [[NSUserDefaults standardUserDefaults] setBool: ![_splitter isVertical] forKey: SplitWindowHorizontally];
	[[[self window] contentView] setNeedsDisplay: YES];
	[[[self window] contentView] setNeedsLayout: YES];
}

- (IBAction) showInformationPanel:(id)sender
{
	InfoPanelController *infoController = [InfoPanelController sharedController];
	
	if ( [infoController panelIsVisible] )
		[infoController hidePanel];
	else
	{
		DIXNodeSnapshot *item = [(FileSystemDoc*)[self document] selectedItem];
		[infoController showPanelWithNode: item];
	}
}

- (IBAction) showPhysicalSizes:(id) sender
{
	FileSystemDoc *doc = [self document];
	[doc setShowPhysicalFileSize: ![doc showPhysicalFileSize]];
    [[NSUserDefaults standardUserDefaults] setBool: [doc showPhysicalFileSize] forKey: ShowPhysicalFileSize];
	[self synchronizeWindowTitleWithDocumentName];
}

- (IBAction) ignoreCreatorCode:(id) sender
{
	FileSystemDoc *doc = [self document];
	[doc setIgnoreCreatorCode: ![doc ignoreCreatorCode]];
    [[NSUserDefaults standardUserDefaults] setBool: [doc ignoreCreatorCode] forKey: IgnoreCreatorCode];
}

- (IBAction) performRenderBenchmark:(id)sender
{
	uint64_t startTime = getTime();
	
	unsigned count = 20;
	
	[_treeMapView benchmarkRenderingWithImageSize: NSMakeSize( 1024, 768 ) count: count];
	
	uint64_t doneTime = getTime();
	
	NSString *msg = [NSString stringWithFormat: @"rendering %u times took %.2f seconds", count, subtractTime(doneTime, startTime)];
	NSBeginInformationalAlertSheet( msg, nil, nil, nil, [_splitter window], nil, nil, nil, nil, @"" );
}

- (IBAction) performLayoutBenchmark:(id)sender
{
	uint64_t startTime = getTime();
	
	unsigned count = 100;
	
	[_treeMapView benchmarkLayoutCalculationWithImageSize: NSMakeSize( 1024, 768 ) count: count];
	
	uint64_t doneTime = getTime();
	
	NSString *msg = [NSString stringWithFormat: @"layout calculation %u times took %.2f seconds", count, subtractTime(doneTime, startTime)];
	NSBeginInformationalAlertSheet( msg, nil, nil, nil, [_splitter window], nil, nil, nil, nil, @"" );
}

#pragma mark -----------------UI elment validation-----------------------

- (BOOL) validateMenuItem: (NSMenuItem*) menuItem
{
    FileSystemDoc *doc = [self document];
    DIXNodeSnapshot *selectedItem = [doc selectedItem];
	SEL menuAction = [menuItem action];

#define SET_TITLE( condition, string1, string2 ) \
	[menuItem setTitle: NSLocalizedString( (condition) ? string1 : string2, @"")]
		
#define SET_TITLE_AND_IMAGE( condition, string1, string2 )	\
	SET_TITLE( (condition), string1, string2 );				\
	if ( [menuItem isKindOfClass: [NSToolbarItemValidationAdapter class]] )\
		 [menuItem setState: (condition) ? NSOffState : NSOnState];
	
    if ( menuAction == @selector(openFile:)
		 || menuAction == @selector(openFileWith:) )
    {
        if ( selectedItem == nil )
			return NO;
		
		AppsForItem *apps = [AppsForItem appsForItemURL: [selectedItem fileURL] cacheKeyHint: [selectedItem kindName]];
		return [apps defaultAppURL] != nil;
    }
    else if ( menuAction == @selector(zoomIn:) )
    {
        return selectedItem != nil && [selectedItem isFolder] && ![_treeMapView zoomingInProgress];
    }
    else if ( menuAction == @selector(zoomOut:) )
    {
        return !DIXSnapshotsEqual([doc rootItem], [doc zoomedItem]) && ![_treeMapView zoomingInProgress];
    }
    else if ( menuAction == @selector(showInFinder:)
			  || menuAction == @selector(refresh:))
    {
        return selectedItem != nil;
    }
    else if ( menuAction == @selector(quickLookSelectedItem:)
              || menuAction == @selector(copyFileInfo:) )
    {
        return selectedItem != nil && ![selectedItem isSpecialItem];
    }
    else if ( menuAction == @selector(copyPath:) )
    {
        return [[self selectedItemsForCopyActions] count] > 0;
    }
    else if ( menuAction == @selector(moveToTrash:) )
    {
        return [[self selectedTrashableItemsInDocument: doc] count] > 0;
    }
    else if ( menuAction == @selector(showPackageContents:) )
    {
        SET_TITLE_AND_IMAGE( [doc showPackageContents], @"Hide Package Contents", @"Show Package Contents" );
    }
    else if ( menuAction == @selector(showFreeSpace:) )
    {
        SET_TITLE_AND_IMAGE( [doc showFreeSpace], @"Hide Free Space", @"Show Free Space" );
    }
    else if ( menuAction == @selector(showOtherSpace:) )
    {
        SET_TITLE_AND_IMAGE( [doc showOtherSpace], @"Hide Other Space", @"Show Other Space" );
		if ( [[[doc zoomedItem] fileURL] isVolume] )
			return NO;
    }
    else if ( menuAction == @selector(showPhysicalSizes:) )
    {
        SET_TITLE_AND_IMAGE( [doc showPhysicalFileSize], @"Show Logical File Size", @"Show Physical File Size" );
    }
    else if ( menuAction == @selector(ignoreCreatorCode:) )
    {
        SET_TITLE_AND_IMAGE( [doc ignoreCreatorCode], @"Respect Creator Code", @"Ignore Creator Code" );
    }
    else if ( menuAction == @selector(toggleFileKindsDrawer:) )
    {
        SET_TITLE_AND_IMAGE( ![self isKindStatisticsPanelVisible],
							 @"Show File Kind Statistics", @"Hide File Kind Statistics" );
    }
    else if ( menuAction == @selector(toggleSelectionListDrawer:) )
    {
        SET_TITLE_AND_IMAGE( ![self isSelectionListPanelVisible],
							 @"Show Selection List", @"Hide Selection List" );
    }
    else if ( menuAction == @selector(selectParentItem:) )
    {
        return selectedItem != nil && !DIXSnapshotsEqual(selectedItem, [doc zoomedItem]);
    }   
    else if ( menuAction == @selector(showInformationPanel:) )
    {
        SET_TITLE_AND_IMAGE( [[InfoPanelController sharedController] panelIsVisible],
							 @"Hide Information", @"Show Information" );
    }   
    else if ( menuAction == @selector(changeSplitting:) )
    {
        SET_TITLE( [_splitter isVertical], @"Split Horizontally", @"Split Vertically" );
    }   
    
#undef SET_TITLE
#undef SET_TITLE_AND_IMAGE
	
    return YES;
}

#pragma mark -----------------Toolbar support---------------------

//used by OAToolbarWindowController to load the toolbar configuration file (.toolbar)
- (NSString *)toolbarConfigurationName;
{
    return @"MainWindowToolbar";
}

#pragma mark -----------------NSWindow delegates-----------------------

- (void)windowDidBecomeMain:(NSNotification *)aNotification
{
	if ( [[InfoPanelController sharedController] panelIsVisible] )
	{
		DIXNodeSnapshot *item = [(FileSystemDoc*)[self document] selectedItem];
		[[InfoPanelController sharedController] showPanelWithNode: item];
	}
}

- (void)windowDidResignMain:(NSNotification *)notification;
{
}

- (void)windowWillClose:(NSNotification *)aNotification
{
    [self removeTreeMapDoubleClickMonitor];
	[[NSNotificationCenter defaultCenter] removeObserver: self
	                                                name: ScanErrorsChangedNotification
	                                              object: nil];
	[[NSNotificationCenter defaultCenter] removeObserver: self
	                                                name: AppsForItemCacheDidUpdateNotification
	                                              object: nil];
	[[NSNotificationCenter defaultCenter] removeObserver: self
	                                                name: ZoomedItemChangedNotification
	                                              object: nil];
	if ( [[aNotification object] isMainWindow]
		&& [[InfoPanelController sharedController] panelIsVisible] )
	{
		[[InfoPanelController sharedController] showPanelWithNode: nil];
	}
}

#pragma mark -----------------NSMenu delegates-----------------------

//populates the "Open With" sub menu which the default and additional applications which can open the selected file
- (void) menuNeedsUpdate: (NSMenu*) menu
{	
	OBPRECONDITION( _openWithSubMenu == menu );
	
    DIXNodeSnapshot *selectedItem = [(FileSystemDoc*)[self document] selectedItem];
	if ( selectedItem == nil )
		return;
	
	AppsForItem *apps = [AppsForItem appsForItemURL: [selectedItem fileURL] cacheKeyHint: [selectedItem kindName]];
	
	NSMenuItem *menuItem = nil;
	NSURL *appURL = [apps defaultAppURL];
	
	if ( appURL != nil )
	{
		//the first and second menu item is the default app and a serperator item
		if ( [_openWithSubMenu numberOfItems] == 0 )
		{
			[_openWithSubMenu addItem: [[[NSMenuItem alloc] init] autorelease]];
			[_openWithSubMenu addItem: [NSMenuItem separatorItem]];
		}

		menuItem = [_openWithSubMenu itemAtIndex: 0];
		
		[menuItem setTitle:             [appURL displayName]];
		[menuItem setToolTip:           [appURL displayPath]];
		[menuItem setRepresentedObject: appURL];
		[menuItem setTarget:            self];
		[menuItem setAction:            @selector(openFile:)];
        // set icon
        {
            NSImage *icon = [appURL icon];
            [icon setSize:NSMakeSize(16,16)];
            [menuItem setImage: icon];
        }
        
		NSArray<NSURL*> *appURLs = [apps additionalAppURLs];
		for ( unsigned i = 0; i < [appURLs count]; i++ )
		{
			unsigned menuItemIndex = i+2;
			if ( menuItemIndex >= ((unsigned) [_openWithSubMenu numberOfItems]) )
				[_openWithSubMenu addItem: [[[NSMenuItem alloc] init] autorelease]];
			
			menuItem = [_openWithSubMenu itemAtIndex: menuItemIndex];
			appURL = [appURLs objectAtIndex: i];
			
			[menuItem setTitle:             [appURL displayName]];
			[menuItem setToolTip:           [appURL displayPath]];
			[menuItem setRepresentedObject: appURL];
			[menuItem setTarget:            self];
			[menuItem setAction:            @selector(openFile:)];
            
            NSImage *icon = [appURL icon];
            [icon setSize:NSMakeSize(16,16)];
            [menuItem setImage: icon];
		}
	}
	
	//remove any supernumerary menu items (removed all items if is there is no app which can open this file)
	unsigned removeMenuItemsFromIndex = ([apps defaultAppURL] != nil) ? [[apps additionalAppURLs] count] +2 : 0;
	
	while ( ((unsigned) [_openWithSubMenu numberOfItems]) > removeMenuItemsFromIndex )
		[_openWithSubMenu removeItemAtIndex: [_openWithSubMenu numberOfItems] -1];
}

#pragma mark -----------------service menu support-----------------------

- (id)validRequestorForSendType: (NSString *) sendType
					 returnType: (NSString *) returnType
{
	DIXNodeSnapshot *selectedItem = [(FileSystemDoc*)[self document] selectedItem];
	
    if ( selectedItem != nil
		 && ![selectedItem isSpecialItem]
		 && [NSString isEmptyString: returnType] //we don't accept any input, so returnType must be emty
		 && DIXSnapshotExists(selectedItem)
		 && [selectedItem supportsPasteboardType: sendType] )
	{
		return self;
    }
	
    return [super validRequestorForSendType: sendType returnType: returnType];
}

- (BOOL)writeSelectionToPasteboard:(NSPasteboard *)pboard
							 types:(NSArray *)types
{
	DIXNodeSnapshot *item = [(FileSystemDoc*)[self document] selectedItem];
	
	if ( item != nil && ![item isSpecialItem] )
	{
		[item writeToPasteboard: pboard withTypes: types];
		return YES;
	}
	else
		return NO;
}

@end

@implementation MainWindowController(Private)

- (void) moveToTrashSheetDidDismiss: (NSWindow *) sheet
						 returnCode: (int) returnCode
						contextInfo: (void*) contextInfo
{
    NSArray *items = [_pendingTrashItems autorelease];
    _pendingTrashItems = nil;
    NSArray *urls = [_pendingTrashURLs autorelease];
    _pendingTrashURLs = nil;
    NSArray *localFlags = [_pendingTrashLocalFlags autorelease];
    _pendingTrashLocalFlags = nil;
	if ( returnCode != NSAlertAlternateReturn )
		return;
	
	if ( _trashOperationInProgress )
		return;
	
	FileSystemDoc *doc = [self document];
    if ( [items count] == 0 || [urls count] != [items count] || [localFlags count] != [items count] )
        return;
    for ( DIXNodeSnapshot *item in items )
        NSParameterAssert( item != nil && !DIXSnapshotsEqual(item, [doc zoomedItem]) && ![item isSpecialItem] );
	
	NSWindow *window = [self window];
	if ( window == nil )
		return;
	
	//before we move the files/folders to trash, we need to calculate the position of the poof effect
	NSRect cellRect = NSZeroRect;
	NSView *view = nil;
	if ( window.firstResponder == _filesOutlineView )
	{
		view = _filesOutlineView;
        NSInteger row = [_filesOutlineView selectedRow];
        if ( row >= 0 )
            cellRect = [_filesOutlineView frameOfCellAtColumn: 0 row: row];
	}
	else
	{
		view = _treeMapView;
        DIXNodeSnapshot *primary = [doc selectedItem];
        if ( primary == nil || [items indexOfObject: primary] == NSNotFound )
            primary = [items objectAtIndex: 0];
        if ( !DIXSnapshotsEqual(primary, [doc zoomedItem]) )
        {
            NSArray *path = [self treeMapPathForSnapshot: primary];
            if ( [path count] > 0 )
                cellRect = [_treeMapView itemRectByPathToItem: path];
        }
	}
	
	_trashOperationInProgress = YES;
    __atomic_store_n(&_trashCancelRequested, 0, __ATOMIC_RELAXED);
	
	// the file system operation may take a long time (e.g. deleting on a network volume),
	// so run it on a background thread and keep the UI responsive
	_trashProgressController = [[LoadingPanelController alloc] initAsSheetForWindow: window];
    BOOL anyNonLocal = NO;
    for ( NSNumber *flag in localFlags )
    {
        if ( ![flag boolValue] )
            anyNonLocal = YES;
    }
    [_trashProgressController setOperationMode: LoadingPanelOperationModeDelete];
    if ( !anyNonLocal )
        [_trashProgressController hideCancelButton];
    else
    {
        _trashProgressTimer = [[NSTimer timerWithTimeInterval: 0.1
                                                       target: self
                                                     selector: @selector(trashProgressTimerFired:)
                                                     userInfo: nil
                                                      repeats: YES] retain];
        [[NSRunLoop mainRunLoop] addTimer: _trashProgressTimer forMode: NSRunLoopCommonModes];
    }
    NSString *message = [items count] == 1
        ? NSLocalizedString(@"Moving to Trash...", @"")
        : [NSString stringWithFormat: NSLocalizedString(@"Moving %lu items to Trash...", @""), (unsigned long)[items count]];
    if ( anyNonLocal )
        message = NSLocalizedString(@"Deleting...", @"");
	[_trashProgressController setMessageTextImmediately: message];
	
	dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
		@autoreleasepool
		{
            NSMutableArray *outcomes = [[NSMutableArray alloc] init];
            NSUInteger processed = 0;
            BOOL cancelled = NO;
            for ( NSUInteger i = 0; i < [items count]; i++ )
            {
                if ( __atomic_load_n(&_trashCancelRequested, __ATOMIC_RELAXED) != 0 )
                {
                    cancelled = YES;
                    break;
                }
                DIXNodeSnapshot *item = [items objectAtIndex: i];
                id urlValue = [urls objectAtIndex: i];
                NSURL *itemURL = (urlValue == [NSNull null]) ? nil : urlValue;
                BOOL isLocal = [[localFlags objectAtIndex: i] boolValue];
                NSURL *newFileInTrash = nil;
                NSError *error = nil;
                BOOL success = NO;
                unsigned long long deletedCount = 0;
                BOOL partialDeletion = NO;
                BOOL itemCancelled = NO;
                if ( itemURL == nil )
                {
                    error = [NSError errorWithDomain: NSCocoaErrorDomain code: NSFileNoSuchFileError userInfo: nil];
                }
                else if ( isLocal )
                {
                    success = [FileSystemDoc moveItemAtURLToTrash: itemURL
                                                   resultingURL: &newFileInTrash
                                                         error: &error];
                }
                else
                {
                    DirectoryDeleter *deleter = [[DirectoryDeleter alloc] initWithURL: itemURL];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [_activeTrashDeleter release];
                        _activeTrashDeleter = [deleter retain];
                    });
                    success = [deleter deleteItemWithError: &error];
                    deletedCount = [deleter deletedCount];
                    partialDeletion = !success && deletedCount > 0;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [_activeTrashDeleter release];
                        _activeTrashDeleter = nil;
                    });
                    [deleter release];
                }
                if ( !success && error != nil && [error.domain isEqualToString: NSCocoaErrorDomain]
                     && [error code] == NSUserCancelledError )
                    itemCancelled = YES;
                DIXTrashOutcome *outcome = [[DIXTrashOutcome alloc] initWithItem: item
                                                                         success: success
                                                                          newURL: newFileInTrash
                                                                           error: error];
                outcome.deletedCount = deletedCount;
                outcome.partialDeletion = partialDeletion;
                outcome.cancelled = itemCancelled;
                [outcomes addObject: outcome];
                [outcome release];
                [newFileInTrash release];
                processed++;
            }
            NSUInteger remaining = [items count] - processed;
			dispatch_async(dispatch_get_main_queue(), ^{
				[self finishBulkMoveToTrashWithOutcomes: outcomes remainingCount: remaining cancelled: cancelled inView: view rect: cellRect];
			});
            [outcomes release];
		}
	});
}

- (void) trashProgressTimerFired: (NSTimer *) timer
{
    if ( !_trashOperationInProgress || _trashProgressController == nil )
    {
        [timer invalidate];
        return;
    }
    DirectoryDeleter *deleter = _activeTrashDeleter;
    if ( deleter != nil )
    {
        NSString *path = [deleter currentPath];
        if ( [path length] > 0 )
        {
            NSString *message = [NSString stringWithFormat: NSLocalizedString(@"Deleting %llu items...\n%@", @""),
                                 [deleter deletedCount],
                                 [path lastPathComponent]];
            [_trashProgressController setMessageTextImmediately: message];
        }
    }
    if ( [_trashProgressController cancelPressed] )
    {
        __atomic_store_n(&_trashCancelRequested, 1, __ATOMIC_RELAXED);
        [deleter requestCancel];
    }
}

- (void) removeTreeMapDoubleClickMonitor
{
    if ( _treeMapDoubleClickMonitor != nil )
    {
        [NSEvent removeMonitor: _treeMapDoubleClickMonitor];
        [_treeMapDoubleClickMonitor release];
        _treeMapDoubleClickMonitor = nil;
    }
}

- (void) revealInTrashURL: (NSURL *) url
{
    if ( url != nil )
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs: @[ url ]];
    else
    {
        NSURL *trashURL = [[NSFileManager defaultManager] URLForDirectory: NSTrashDirectory
                                                                 inDomain: NSUserDomainMask
                                                        appropriateForURL: nil
                                                                   create: NO
                                                                    error: nil];
        if ( trashURL != nil )
            [[NSWorkspace sharedWorkspace] openURL: trashURL];
    }
}

- (NSArray *) treeMapPathForSnapshot: (DIXNodeSnapshot *) target
{
    if ( target == nil || _treeMapView == nil )
        return nil;
    id dataSource = [_treeMapView valueForKey: @"dataSource"];
    DIXTreeMapSnapshot *snapshot = DIXCurrentTreeMapSnapshot(_treeMapView);
    DIXTreeMapNode *node = snapshot != nil ? [snapshot nodeForNodeID: target.nodeID] : nil;
    if ( node != nil && !DIXSnapshotsEqual([node snapshot], target) )
        node = nil;
    if ( node == nil )
    {
        id selected = [_treeMapView selectedItem];
        if ( [selected isKindOfClass: [DIXTreeMapNode class]]
             && DIXSnapshotsEqual([(DIXTreeMapNode *)selected snapshot], target) )
            node = (DIXTreeMapNode *)selected;
    }
    if ( node == nil && dataSource != nil )
        node = DIXFindTreeMapNodeForSnapshot(dataSource, _treeMapView, nil, target, 0);
    if ( node == nil || [node isSynthetic] || [node isAggregate] || [node isPlaceholder] )
        return nil;
    NSArray *path = [node pathFromRoot];
    return [path count] > 0 ? path : nil;
}

- (void) refreshPartialItems: (NSArray *) partialItems atIndex: (NSUInteger) index completion: (void (^)(void)) completion
{
    if ( index >= [partialItems count] )
    {
        if ( completion != nil )
            completion();
        return;
    }
    FileSystemDoc *doc = [self document];
    if ( doc == nil )
    {
        [self refreshPartialItems: partialItems atIndex: index + 1 completion: completion];
        return;
    }
    DIXNodeSnapshot *partialItem = [partialItems objectAtIndex: index];
    [doc refreshItem: partialItem completion: ^(BOOL changed) {
        (void)changed;
        [self refreshPartialItems: partialItems atIndex: index + 1 completion: completion];
    }];
}

- (void) presentBulkMoveToTrashAlertWithFailures: (NSArray *) failures
                                successfulCount: (NSUInteger) successfulCount
                           locallyTrashedCount: (NSUInteger) locallyTrashedCount
                       permanentlyDeletedCount: (NSUInteger) permanentlyDeletedCount
                                    wasCancelled: (BOOL) wasCancelled
                                  remainingTotal: (NSUInteger) remainingTotal
                                       revealURL: (NSURL *) revealURL
{
    NSWindow *window = [self window];
    if ( window == nil )
    {
        _trashOperationInProgress = NO;
        return;
    }

    NSAlert *alert = [[[NSAlert alloc] init] autorelease];
    if ( [failures count] > 0 )
    {
        alert.messageText = [NSString stringWithFormat: NSLocalizedString(@"%lu item(s) could not be moved to the trash.", @""), (unsigned long)[failures count]];
        NSMutableString *details = [NSMutableString string];
        for ( DIXTrashOutcome *failure in failures )
        {
            NSString *reason = [failure.error localizedFailureReason];
            if ( [reason length] == 0 )
                reason = [failure.error localizedDescription];
            if ( [reason length] == 0 )
                reason = NSLocalizedString(@"Unknown error", @"");
            if ( failure.partialDeletion )
                [details appendFormat: NSLocalizedString(@"%@ — %lu item(s) deleted before stopping (%@)\n", @""), [failure.item displayName], failure.deletedCount, reason];
            else
                [details appendFormat: NSLocalizedString(@"%@ — %@\n", @""), [failure.item displayName], reason];
        }
        if ( successfulCount > 0 )
            [details appendFormat: NSLocalizedString(@"%lu item(s) succeeded.", @""), (unsigned long)successfulCount];
        if ( wasCancelled )
        {
            if ( [details length] > 0 && ![details hasSuffix: @"\n"] )
                [details appendString: @"\n"];
            [details appendFormat: NSLocalizedString(@"%lu moved to the Trash, %lu permanently deleted, %lu remaining.", @""),
             (unsigned long)locallyTrashedCount, (unsigned long)permanentlyDeletedCount, (unsigned long)remainingTotal];
        }
        alert.informativeText = details;
        alert.alertStyle = NSAlertStyleWarning;
    }
    else if ( wasCancelled )
    {
        alert.messageText = NSLocalizedString(@"Move to Trash cancelled.", @"");
        alert.informativeText = [NSString stringWithFormat: NSLocalizedString(@"%lu moved to the Trash, %lu permanently deleted, %lu remaining.", @""),
                                 (unsigned long)locallyTrashedCount,
                                 (unsigned long)permanentlyDeletedCount,
                                 (unsigned long)remainingTotal];
    }
    else if ( locallyTrashedCount > 0 && permanentlyDeletedCount > 0 )
    {
        alert.messageText = [NSString stringWithFormat: NSLocalizedString(@"%lu item(s) moved to the Trash, %lu permanently deleted.", @""),
                             (unsigned long)locallyTrashedCount, (unsigned long)permanentlyDeletedCount];
        alert.informativeText = NSLocalizedString(@"You can restore the Trash items. Items on network volumes are deleted immediately.", @"");
    }
    else if ( locallyTrashedCount > 0 )
    {
        alert.messageText = [NSString stringWithFormat: NSLocalizedString(@"Moved %lu item(s) to the Trash.", @""), (unsigned long)locallyTrashedCount];
        alert.informativeText = NSLocalizedString(@"You can restore the items from the Trash.", @"");
    }
    else if ( permanentlyDeletedCount > 0 )
    {
        alert.messageText = [NSString stringWithFormat: NSLocalizedString(@"Deleted %lu item(s).", @""), (unsigned long)permanentlyDeletedCount];
        alert.informativeText = NSLocalizedString(@"Items on network volumes are deleted immediately.", @"");
    }
    else
    {
        _trashOperationInProgress = NO;
        return;
    }
    [alert addButtonWithTitle: NSLocalizedString(@"OK", @"")];
    BOOL canReveal = (locallyTrashedCount > 0 && revealURL != nil);
    if ( canReveal )
        [alert addButtonWithTitle: NSLocalizedString(@"Reveal in Trash", @"")];

    [alert beginSheetModalForWindow: window completionHandler: ^(NSModalResponse response) {
        _trashOperationInProgress = NO;
        if ( canReveal && response == NSAlertSecondButtonReturn )
            [self revealInTrashURL: revealURL];
    }];
}

- (void) finishBulkMoveToTrashWithOutcomes: (NSArray *) outcomes remainingCount: (NSUInteger) remainingCount cancelled: (BOOL) cancelled inView: (NSView *) view rect: (NSRect) cellRect
{
    [_trashProgressTimer invalidate];
    [_trashProgressTimer release];
    _trashProgressTimer = nil;
    [_activeTrashDeleter release];
    _activeTrashDeleter = nil;
    __atomic_store_n(&_trashCancelRequested, 0, __ATOMIC_RELAXED);
    [_trashProgressController close];
    [_trashProgressController release];
    _trashProgressController = nil;

    FileSystemDoc *doc = [self document];
    NSMutableArray *successfulItems = [NSMutableArray array];
    NSMutableArray *resultingURLs = [NSMutableArray array];
    NSMutableArray *locallyTrashed = [NSMutableArray array];
    NSMutableArray *permanentlyDeleted = [NSMutableArray array];
    NSMutableArray *failures = [NSMutableArray array];
    NSMutableArray *cancelledOutcomes = [NSMutableArray array];
    NSURL *revealURL = nil;
    NSMutableArray *partialItems = [NSMutableArray array];
    for ( DIXTrashOutcome *outcome in outcomes )
    {
        if ( outcome.success )
        {
            [successfulItems addObject: outcome.item];
            [resultingURLs addObject: outcome.newURL ? (id)outcome.newURL : (id)[NSNull null]];
            if ( outcome.newURL != nil )
            {
                [locallyTrashed addObject: outcome];
                if ( revealURL == nil )
                    revealURL = outcome.newURL;
            }
            else
                [permanentlyDeleted addObject: outcome];
        }
        else if ( outcome.cancelled )
        {
            [cancelledOutcomes addObject: outcome];
            if ( outcome.partialDeletion && outcome.item != nil )
                [partialItems addObject: outcome.item];
        }
        else
        {
            [failures addObject: outcome];
            if ( outcome.partialDeletion && outcome.item != nil )
                [partialItems addObject: outcome.item];
        }
    }

    NSUInteger successfulCount = [successfulItems count];
    NSUInteger locallyTrashedCount = [locallyTrashed count];
    NSUInteger permanentlyDeletedCount = [permanentlyDeleted count];
    NSUInteger remainingTotal = remainingCount + [cancelledOutcomes count];
    BOOL wasCancelled = cancelled || [cancelledOutcomes count] > 0 || remainingCount > 0;

    void (^presentAlert)(void) = ^{
        [self presentBulkMoveToTrashAlertWithFailures: failures
                                     successfulCount: successfulCount
                                locallyTrashedCount: locallyTrashedCount
                            permanentlyDeletedCount: permanentlyDeletedCount
                                         wasCancelled: wasCancelled
                                       remainingTotal: remainingTotal
                                            revealURL: revealURL];
    };

    void (^afterSuccessfulMoves)(void) = ^{
        if ( successfulCount > 0 )
        {
            if ( view != nil && successfulCount == 1 )
                [[self class] poofEffectInView: view inRect: cellRect];
            [self synchronizeWindowTitleWithDocumentName];
        }
        [self refreshPartialItems: partialItems atIndex: 0 completion: ^{
            if ( successfulCount > 0 )
                [self synchronizeWindowTitleWithDocumentName];
            presentAlert();
        }];
    };

    if ( successfulCount > 0 && doc != nil )
    {
        [doc itemsMovedToTrash: successfulItems resultingURLs: resultingURLs completion: ^{
            afterSuccessfulMoves();
        }];
    }
    else
    {
        afterSuccessfulMoves();
    }
}

@end
