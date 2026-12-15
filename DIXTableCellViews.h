//
//  DIXTableCellViews.h
//  Disk Inventory X
//
//  Reusable view-based cell helpers for the Files outline, kinds table,
//  and Selection List tables.
//

#import <Cocoa/Cocoa.h>

// Returns a reused (or newly created) single-label cell view.
NSTableCellView *DIXDequeueTextCellView(NSTableView *tableView,
                                        NSUserInterfaceItemIdentifier identifier,
                                        NSTextAlignment alignment,
                                        NSFont *font);

// Returns a reused (or newly created) cell view with a leading icon and label.
NSTableCellView *DIXDequeueImageTextCellView(NSTableView *tableView,
                                             NSUserInterfaceItemIdentifier identifier,
                                             NSFont *font);

// Returns a reused (or newly created) cell view with a single image view.
NSTableCellView *DIXDequeueImageCellView(NSTableView *tableView,
                                         NSUserInterfaceItemIdentifier identifier);

// Updates the font of the text fields in currently visible cell views.
void DIXUpdateVisibleCellFonts(NSTableView *tableView, NSFont *font);
