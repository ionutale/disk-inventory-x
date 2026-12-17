/* FileKindsTableController */

#import <Cocoa/Cocoa.h>
#import "FileSystemDoc.h"
#import "FileSizeFormatter.h"
#import "MainWindowController.h"

@interface FileKindsTableController : NSObject <NSTableViewDataSource, NSTableViewDelegate>
{
    IBOutlet NSTableView *_tableView;
    IBOutlet MainWindowController *_windowController;
	IBOutlet NSArrayController *_kindsPopupArrayController;
	IBOutlet NSArrayController *_kindsTableArrayController;

    NSMutableDictionary *_cushionImages;
    FileSizeFormatter *_sizeFormatter;
    BOOL _syncingTableSelection;
    NSString *_selectedKindName;
}

- (FileSystemDoc*) document;

- (IBAction) showFilesInSelectionList: (id) sender;

@end
