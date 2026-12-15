/* TreeMapViewController */

#import <Cocoa/Cocoa.h>
#import "FileSystemDoc.h"

extern NSString * const DIXTreeMapHighlightKindNotification;
extern NSString * const DIXTreeMapHighlightKindKey;

@interface TreeMapViewController : NSObject
{
    IBOutlet id _fileNameTextField;
    IBOutlet id _fileSizeTextField;
    IBOutlet id _treeMapView;
    IBOutlet FileSystemDoc *_document;
	
	FSItem *_otherSpaceItem;
	FSItem *_freeSpaceItem;
    NSString *_highlightedKind;
    NSView *_legendStackView;
    NSVisualEffectView *_legendBackdrop;
}

- (FileSystemDoc*) document;

- (FSItem*) rootItem;

@end
