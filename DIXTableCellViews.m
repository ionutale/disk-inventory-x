//
//  DIXTableCellViews.m
//  Disk Inventory X
//

#import "DIXTableCellViews.h"

static NSTextField *DIXMakeLabelField(void)
{
    NSTextField *textField = [NSTextField labelWithString: @""];
    [textField setTranslatesAutoresizingMaskIntoConstraints: NO];
    [textField setLineBreakMode: NSLineBreakByTruncatingTail];
    [textField setMaximumNumberOfLines: 1];
    [textField setSelectable: NO];
    [textField setEditable: NO];
    [textField setBordered: NO];
    [textField setDrawsBackground: NO];
    [textField setContentCompressionResistancePriority: NSLayoutPriorityDefaultLow
                                         forOrientation: NSLayoutConstraintOrientationHorizontal];
    [textField setContentHuggingPriority: NSLayoutPriorityDefaultLow
                          forOrientation: NSLayoutConstraintOrientationHorizontal];
    return textField;
}

NSTableCellView *DIXDequeueTextCellView(NSTableView *tableView,
                                        NSUserInterfaceItemIdentifier identifier,
                                        NSTextAlignment alignment,
                                        NSFont *font)
{
    NSTableCellView *cell = [tableView makeViewWithIdentifier: identifier owner: nil];
    if ( cell == nil )
    {
        cell = [[[NSTableCellView alloc] initWithFrame: NSZeroRect] autorelease];
        [cell setIdentifier: identifier];

        NSTextField *textField = DIXMakeLabelField();
        [cell addSubview: textField];
        [cell setTextField: textField];
        [NSLayoutConstraint activateConstraints: @[
            [[textField leadingAnchor] constraintEqualToAnchor: [cell leadingAnchor] constant: 2.0],
            [[textField trailingAnchor] constraintEqualToAnchor: [cell trailingAnchor] constant: -2.0],
            [[textField centerYAnchor] constraintEqualToAnchor: [cell centerYAnchor]]
        ]];
    }

    [[cell textField] setAlignment: alignment];
    [[cell textField] setFont: font];
    [[cell textField] setTextColor: [NSColor labelColor]];
    return cell;
}

NSTableCellView *DIXDequeueImageTextCellView(NSTableView *tableView,
                                             NSUserInterfaceItemIdentifier identifier,
                                             NSFont *font)
{
    NSTableCellView *cell = [tableView makeViewWithIdentifier: identifier owner: nil];
    if ( cell == nil )
    {
        cell = [[[NSTableCellView alloc] initWithFrame: NSZeroRect] autorelease];
        [cell setIdentifier: identifier];

        NSImageView *imageView = [[[NSImageView alloc] initWithFrame: NSZeroRect] autorelease];
        [imageView setTranslatesAutoresizingMaskIntoConstraints: NO];
        [imageView setImageScaling: NSImageScaleProportionallyDown];
        [imageView setImageAlignment: NSImageAlignCenter];
        [imageView setContentHuggingPriority: NSLayoutPriorityRequired
                              forOrientation: NSLayoutConstraintOrientationHorizontal];
        [imageView setContentCompressionResistancePriority: NSLayoutPriorityRequired
                                            forOrientation: NSLayoutConstraintOrientationHorizontal];
        [cell addSubview: imageView];
        [cell setImageView: imageView];

        NSTextField *textField = DIXMakeLabelField();
        [cell addSubview: textField];
        [cell setTextField: textField];

        [NSLayoutConstraint activateConstraints: @[
            [[imageView leadingAnchor] constraintEqualToAnchor: [cell leadingAnchor] constant: 3.0],
            [[imageView centerYAnchor] constraintEqualToAnchor: [cell centerYAnchor]],
            [[imageView widthAnchor] constraintEqualToConstant: 16.0],
            [[imageView heightAnchor] constraintEqualToConstant: 16.0],
            [[textField leadingAnchor] constraintEqualToAnchor: [imageView trailingAnchor] constant: 4.0],
            [[textField trailingAnchor] constraintEqualToAnchor: [cell trailingAnchor] constant: -2.0],
            [[textField centerYAnchor] constraintEqualToAnchor: [cell centerYAnchor]]
        ]];
    }

    [[cell textField] setAlignment: NSTextAlignmentLeft];
    [[cell textField] setFont: font];
    [[cell textField] setTextColor: [NSColor labelColor]];
    return cell;
}

NSTableCellView *DIXDequeueImageCellView(NSTableView *tableView,
                                         NSUserInterfaceItemIdentifier identifier)
{
    NSTableCellView *cell = [tableView makeViewWithIdentifier: identifier owner: nil];
    if ( cell == nil )
    {
        cell = [[[NSTableCellView alloc] initWithFrame: NSZeroRect] autorelease];
        [cell setIdentifier: identifier];

        NSImageView *imageView = [[[NSImageView alloc] initWithFrame: NSZeroRect] autorelease];
        [imageView setTranslatesAutoresizingMaskIntoConstraints: NO];
        [imageView setImageScaling: NSImageScaleProportionallyDown];
        [imageView setImageAlignment: NSImageAlignCenter];
        [cell addSubview: imageView];
        [cell setImageView: imageView];

        [NSLayoutConstraint activateConstraints: @[
            [[imageView leadingAnchor] constraintEqualToAnchor: [cell leadingAnchor] constant: 2.0],
            [[imageView trailingAnchor] constraintEqualToAnchor: [cell trailingAnchor] constant: -2.0],
            [[imageView centerYAnchor] constraintEqualToAnchor: [cell centerYAnchor]]
        ]];
    }
    return cell;
}

void DIXUpdateVisibleCellFonts(NSTableView *tableView, NSFont *font)
{
    if ( tableView == nil || font == nil )
        return;

    NSInteger rows = [tableView numberOfRows];
    NSInteger columns = [[tableView tableColumns] count];
    for ( NSInteger row = 0; row < rows; row++ )
    {
        for ( NSInteger column = 0; column < columns; column++ )
        {
            NSView *view = [tableView viewAtColumn: column row: row makeIfNecessary: NO];
            if ( [view isKindOfClass: [NSTableCellView class]] )
            {
                NSTextField *textField = [(NSTableCellView *)view textField];
                if ( textField != nil )
                    [textField setFont: font];
            }
        }
    }
}
