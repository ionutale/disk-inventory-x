/* FilesOutlineViewController */

#import <Cocoa/Cocoa.h>
#import "FileSystemDoc.h"
#import "ImageAndTextCell.h"
#import "FileSizeFormatter.h"
#import "DIXOutlineView.h"

@interface FilesOutlineViewController : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate>
{
    IBOutlet FileSystemDoc *_document;
    IBOutlet DIXOutlineView *_outlineView;
    IBOutlet NSMenu *_contextMenu;
    FileSizeFormatter *_sizeFormatter;
}

- (FileSystemDoc*) document;

- (DIXNodeSnapshot*) rootItem;

@end
