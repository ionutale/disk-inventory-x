/* MainWindowController */

#import <Cocoa/Cocoa.h>
#import "FileSystemDoc.h"
#import <TreeMapView/TreeMapView.h>
#import "OAToolbarWindowControllerEx.h"
@class DirectoryDeleter;

@interface MainWindowController : OAToolbarWindowControllerEx
{
    IBOutlet NSDrawer *_kindsDrawer;
    IBOutlet NSDrawer *_selectionListDrawer;
	IBOutlet NSSplitView *_splitter;
	IBOutlet NSOutlineView *_filesOutlineView;
	IBOutlet TreeMapView *_treeMapView;
	IBOutlet NSMenu *_openWithSubMenu;
    LoadingPanelController *_trashProgressController;
    BOOL _trashOperationInProgress;
    NSArray *_pendingTrashItems;
    NSArray *_pendingTrashURLs;
    NSArray *_pendingTrashLocalFlags;
    NSArray *_quickLookItems;
    id _treeMapDoubleClickMonitor;
    DirectoryDeleter *_activeTrashDeleter;
    NSTimer *_trashProgressTimer;
    int32_t _trashCancelRequested;
    NSTitlebarAccessoryViewController *_scanIssuesAccessoryController;
    NSButton *_scanIssuesButton;
    NSSplitViewController *_splitViewController;
    NSSplitViewItem *_kindsSplitViewItem;
    NSSplitViewItem *_selectionSplitViewItem;
}

+ (FileSystemDoc*) documentForView: (NSView*) view;

+ (void) poofEffectInView: (NSView*)view inRect: (NSRect) rect; //rect in view coords

- (BOOL) isKindStatisticsPanelVisible;
- (BOOL) isSelectionListPanelVisible;
- (void) showSelectionListPanel;

- (IBAction) openFile:(id)sender;
- (IBAction) toggleFileKindsDrawer:(id)sender;
- (IBAction) toggleSelectionListDrawer:(id)sender;
- (IBAction) zoomIn:(id)sender;
- (IBAction) zoomOut:(id)sender;
- (IBAction) zoomOutTo:(id)sender;
- (IBAction) showInFinder:(id)sender;
- (IBAction) refresh:(id)sender;
- (IBAction) refreshAll:(id)sender;
- (IBAction) moveToTrash:(id)sender;
- (IBAction) showPackageContents:(id)sender;
- (IBAction) showFreeSpace:(id)sender;
- (IBAction) showOtherSpace:(id)sender;
- (IBAction) selectParentItem:(id)sender;
- (IBAction) changeSplitting:(id)sender;
- (IBAction) showInformationPanel:(id)sender;
- (IBAction) showPhysicalSizes:(id) sender;
- (IBAction) ignoreCreatorCode:(id) sender;

- (IBAction) performRenderBenchmark:(id)sender;
- (IBAction) performLayoutBenchmark:(id)sender;
@end
