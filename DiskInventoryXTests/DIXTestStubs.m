#import <Cocoa/Cocoa.h>
#import "DIXNodeSnapshot.h"
#import "FileTypeColors.h"
#import "InfoPanelController.h"
#import "LoadingPanelController.h"

BOOL g_EnableLogging = NO;
BOOL g_testCancelLoadingPanel = NO;

// Minimal non-UI stand-ins for classes referenced by the model layer but not needed by tests.

@implementation InfoPanelController
+ (InfoPanelController *) sharedController { return nil; }
- (BOOL) panelIsVisible { return NO; }
- (void) showPanel {}
- (void) hidePanel {}
- (void) showPanelWithNode: (DIXNodeSnapshot *) node {}
- (NSWindow *) panel { return nil; }
@end

@implementation LoadingPanelController
- (id) init { return [super init]; }
- (id) initAsSheetForWindow: (NSWindow *) window { return [super init]; }
- (void) close {}
- (void) setOperationMode: (LoadingPanelOperationMode) mode {}
- (void) closeNoModalEnd {}
- (void) enableCancelButton: (BOOL) enable {}
- (BOOL) cancelPressed { return g_testCancelLoadingPanel; }
- (void) startAnimation {}
- (void) stopAnimation {}
- (void) setMessageText: (NSString *) msg {}
- (void) setMessageTextImmediately: (NSString *) msg {}
- (void) hideCancelButton {}
- (void) runEventLoop {}
- (void) processEvents {}
- (IBAction) cancel: (id) sender {}
@end

@implementation FileTypeColors
+ (FileTypeColors *) instance
{
    static FileTypeColors *shared = nil;
    if ( shared == nil )
        shared = [[self alloc] init];
    return shared;
}
- (NSColor *) colorForNode: (DIXNodeSnapshot *) node { return [self colorForKind: [node kindName]]; }
- (NSColor *) colorForItem: (DIXNodeSnapshot *) item { return [self colorForKind: [item kindName]]; }
- (NSColor *) colorForKind: (NSString *) kind { return [NSColor blackColor]; }
- (void) reset {}
@end

@interface NTFilePasteboardSource : NSObject
+ (void) file: (NSURL *) url toPasteboard: (NSPasteboard *) pasteboard types: (NSArray *) types;
@end
@implementation NTFilePasteboardSource
+ (void) file: (NSURL *) url toPasteboard: (NSPasteboard *) pasteboard types: (NSArray *) types {}
@end

@interface MainWindowController : NSObject
- (id) initWithWindowNibName: (NSString *) name;
@end
@implementation MainWindowController
- (id) initWithWindowNibName: (NSString *) name { return [super init]; }
@end
