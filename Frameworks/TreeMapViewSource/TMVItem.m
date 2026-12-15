//
//  TMVItem.m
//  DiskAccountant
//
//  Created by Tjark Derlien on Tue Sep 30 2003.
//  Copyright (c) 2003 Tjark Derlien. All rights reserved.
//

#import "TMVItem.h"
#import "TreeMapView.h"
#import "NSView-BackingCoordsHelpers.h"

#define  CUSHION_SCALE_FACTOR	 0.9f

static NSColor* _parentGridColor;
static NSColor* _leafGridColor;
static NSColor* _highlightGridColor;
static NSColor* _nameColor;

static NSMutableDictionary *_gridTextAttributes;
static NSMutableDictionary *_cushionTextAttributes;

//============================ interface TMVItem( Private ) =============================================

@interface TMVItem( Private )

- (void) drawCushionInBitmap: (NSBitmapImageRep*) bitmap parentCushion: (TMVCushionRenderer*) parentCushion cushionHeightFactor: (float) heightFactor;

- (void) layoutChilds;
- (void) arrangeWeights: (NSArray *) weights
                    rows: (NSMutableArray *) rows
            childsPerRow: (NSMutableArray *) childsPerRow
             childWidths: (NSMutableArray *) childWidths
            rowsAreHoriz: (BOOL *) horizontal;
- (double) calculateRowForWeights: (NSArray *) weights
                      startAtIndex: (NSUInteger) startChildIndex
                           rowWidth: (double) rowWidth
                         childsUsed: (NSUInteger *) childsUsed
                        childWidths: (NSMutableArray *) childWidths;
@end

//============================ implementation TMVItem =============================================

@implementation TMVItem

+ (void) initialize
{
    if ( _parentGridColor == nil )
        _parentGridColor = [[NSColor textColor] retain];
    if ( _leafGridColor == nil )
        _leafGridColor = [[NSColor disabledControlTextColor] retain];
    if ( _highlightGridColor == nil )
        _highlightGridColor = [[NSColor yellowColor] retain];
    if ( _nameColor == nil )
        _nameColor = [[NSColor disabledControlTextColor] retain];
	
    if ( _gridTextAttributes == nil )
        _gridTextAttributes = [[NSMutableDictionary alloc] init];
    if ( _cushionTextAttributes == nil )
        _cushionTextAttributes = [[NSMutableDictionary alloc] init];
}

- (id) initWithDataSource: (id) dataSource delegate: (id) delegate renderedItem: (id) item treeMapView: (id) view
{
    self = [super init];
    
    _item = item;
    _dataSource = dataSource;
    _delegate = delegate;
    _view = view;
	_rect = NSZeroRect;

    _cushionRenderer = [[TMVCushionRenderer alloc] init];

    return self;
}

- (void) dealloc
{
    [_childRenderers release];
    [_cushionRenderer release];

    [super dealloc];
}

- (void) refreshWithItem: (id) item
{
    _item = item;
	_rect = NSZeroRect;
	
	[_cushionRenderer setRect: NSZeroRect];
	
    [_childRenderers release];
    _childRenderers = nil;
}

- (void) setCushionColor: (NSColor*) color
{
    [_cushionRenderer setColor: color];
}

- (NSColor*) cushionColor
{
    return [_cushionRenderer color];
}

- (void) calcLayout: (NSRect) rect
{
    if ( NSEqualRects( _rect, rect ) )
		return;

    //NSAssert( NSWidth(_rect) == roundf( NSWidth(_rect) ), @"rect width is not an integral value");
    //NSAssert( NSHeight(_rect) == roundf( NSHeight(_rect) ), @"rect height is not an integral value");
    NSAssert( ( rect.origin.x - (CGFloat)(int)rect.origin.x ) == 0.0 , @"rect.origin.x is not an integral value");
    NSAssert( ( rect.origin.y - (CGFloat)(int)rect.origin.y ) == 0.0 , @"rect.origin.y is not an integral value");
    NSAssert( ( rect.size.width - (CGFloat)(int)rect.size.width ) == 0.0 , @"rect.size.width is not an integral value");
    NSAssert( ( rect.size.height - (CGFloat)(int)rect.size.height ) == 0.0 , @"height is not an integral value");

    _rect = rect;
    [_cushionRenderer setRect: rect];
    
    //if the rect is too small, we do nothing
    {
        NSRect rectPoints = [_view convertRectFromBackingRespectingFlipped: _rect];
        if ( NSHeight( rectPoints ) < 1 || NSWidth( rectPoints ) < 1 )
            return;
    }
    
    if ( ![self isLeaf] )
        [self layoutChilds];
}

- (void ) drawGrid
{
    if ( [self isLeaf] )
    {
        NSRect rectPoints = [_view convertRectFromBackingRespectingFlipped:_rect];
        
        [_leafGridColor set];

        NSFrameRectWithWidthUsingOperation(rectPoints, 1, NSCompositingOperationCopy );

/*        if ( NSWidth(_rect) > 60 && NSHeight(_rect) > 20 )
        {
            //            [_gridTextAttributes setObject: [NSFont fontWithName:@"Times" size: 24]
            //                        forKey:NSFontAttributeName];
            [_gridTextAttributes setObject: _leafGridColor forKey:NSForegroundColorAttributeName];
            [[_item displayName] drawInRect: rectPoints withAttributes: _gridTextAttributes];
        }
        */
    }
    else
    {
        NSEnumerator *childEnum = [_childRenderers objectEnumerator];
        TMVItem *childRenderer;
        while ( ( childRenderer = [childEnum nextObject] ) != nil )
        {
            [childRenderer drawGrid];
        }
    }
}

- (void) drawHighlightFrame
{
    NSRect rectPoints = [_view convertRectFromBackingRespectingFlipped: _rect];
    
    //if the rect is too small, we do nothing
    if ( NSHeight( rectPoints) < 1 || NSWidth( rectPoints ) < 1 )
        return;
    
    [_highlightGridColor set];
	
	float oldLineWidth = [NSBezierPath defaultLineWidth];
	[NSBezierPath setDefaultLineWidth: 2];
	
    [NSBezierPath strokeRect: rectPoints];
	
	[NSBezierPath setDefaultLineWidth: oldLineWidth];
}

- (void) drawCushionInBitmap: (NSBitmapImageRep*) bitmap
{
    [self drawCushionInBitmap: bitmap parentCushion: nil cushionHeightFactor: 0.5f];
}

- (BOOL) isLeaf
{
    return ![_dataSource treeMapView: _view isNode: _item];
}

- (id) item
{
    return _item;
}

- (unsigned long long) weight
{
    return [_dataSource treeMapView: _view weightByItem: _item];
}

- (NSRect) rect
{
    return _rect;
}

- (NSEnumerator *) childEnumerator
{
    NSAssert( _childRenderers != nil, @"method 'childEnumerator' can only be invoked for nodes, not for leafs");

    return _childRenderers != nil ? [_childRenderers objectEnumerator] : [[NSArray array] objectEnumerator];
}

- (TMVItem*) childAtIndex: (unsigned) childIndex
{
    return [_childRenderers objectAtIndex: childIndex];
}

- (NSUInteger) childCount
{
    return [_childRenderers count];
}

- (TMVItem *) hitTest: (NSPoint) aPoint
{
    if ( !NSPointInRect( aPoint, _rect ) )
        return nil;
    
    if ( [self isLeaf] )
    {
        return self;
    }
    else
    {
        NSEnumerator *childEnum = [_childRenderers objectEnumerator];
        TMVItem *childRenderer;
        while ( ( childRenderer = [childEnum nextObject] ) != nil )
        {
            TMVItem *hittedChildRenderer = [childRenderer hitTest: aPoint];            
            if ( hittedChildRenderer != nil )
                return hittedChildRenderer;
        }
        return nil;
    }
}

@end

//============================ implementation TMVItem( Private ) =============================================

@implementation TMVItem( Private )

- (void) drawCushionInBitmap: (NSBitmapImageRep*) bitmap parentCushion: (TMVCushionRenderer*) parentCushion cushionHeightFactor: (float) heightFactor
{
    //if the rect is too small, we do nothing
    {
        NSRect rectPoints = [_view convertRectFromBackingRespectingFlipped: _rect];
        if ( NSHeight( rectPoints) < 1 || NSWidth( rectPoints ) < 1 )
            return;
    }
    
    if ( parentCushion != NULL )
    {
        [_cushionRenderer setSurface: [parentCushion surface]];
        [_cushionRenderer addRidgeByHeightFactor: heightFactor];
    }

    if ( [self isLeaf] )
    {
        if ( _delegate != nil && [_delegate respondsToSelector: @selector(treeMapView: willDisplayItem: withRenderer:)] )
            [_delegate treeMapView: _view willDisplayItem: _item withRenderer: self];

		[_cushionRenderer renderCushionInBitmap: bitmap];
		//[_cushionRenderer renderCushionInBitmapPPC603: bitmap];

        /*        if ( NSWidth(_rect) > 60 && NSHeight(_rect) > 20 )
        {
            float r, g, b, a;
            [_cushionColor getRed: &r green: &g blue: &b alpha: &a];

            r /= 2;
            g /= 2;
            b /= 2;

            NSColor *color = [NSColor colorWithCalibratedRed: r green: g blue: b alpha: a];

            //            [_cushionTextAttributes setObject: [NSFont fontWithName:@"Times" size: 24]
            //                        forKey:NSFontAttributeName];
            [_cushionTextAttributes setObject: color forKey:NSForegroundColorAttributeName];
            [[_item displayName] drawInRect: _rect withAttributes: _cushionTextAttributes];
        }
        */
    }
    else
    {
        unsigned i;
        for ( i = 0; i < [_childRenderers count]; i++ )
            [[_childRenderers objectAtIndex:i] drawCushionInBitmap: bitmap parentCushion: _cushionRenderer cushionHeightFactor: (heightFactor * CUSHION_SCALE_FACTOR)];
    }
}

- (void) layoutChilds
{
    [_childRenderers release];
    _childRenderers = [[NSMutableArray alloc] init];

    NSUInteger childCount = [_dataSource treeMapView: _view numberOfChildrenOfItem: _item];
    if ( childCount == 0 )
        return;

    NSMutableArray *childItems = [NSMutableArray arrayWithCapacity: childCount];
    NSMutableArray *weights = [NSMutableArray arrayWithCapacity: childCount];
    for ( NSUInteger i = 0; i < childCount; i++ )
    {
        id childItem = [_dataSource treeMapView: _view child: i ofItem: _item];
        NSAssert( childItem != nil, @"data source returned nil as child item" );
        unsigned long long childWeight = [_dataSource treeMapView: _view weightByItem: childItem];
        [childItems addObject: childItem];
        [weights addObject: [NSNumber numberWithUnsignedLongLong: childWeight]];
    }

    NSMutableArray *rows = [[NSMutableArray alloc] init];
    NSMutableArray *childsPerRow = [[NSMutableArray alloc] init];
    NSMutableArray *childWidths = [[NSMutableArray alloc] initWithCapacity: childCount];
    BOOL horizontalRows = YES;

    [self arrangeWeights: weights
                    rows: rows
            childsPerRow: childsPerRow
             childWidths: childWidths
            rowsAreHoriz: &horizontalRows];

    const int parentWidth = (int)( horizontalRows ? NSWidth(_rect) : NSHeight(_rect) );
    const int parentHeight = (int)( horizontalRows ? NSHeight(_rect) : NSWidth(_rect) );
    const int parentBottom = (int)( horizontalRows ? NSMaxY(_rect) : NSMaxX(_rect) );
    const int parentRight = (int)( horizontalRows ? NSMaxX(_rect) : NSMaxY(_rect) );
    const int parentLeft = (int)( horizontalRows ? NSMinX(_rect) : NSMinY(_rect) );

    unsigned childIndex = 0;
    int top = horizontalRows ? NSMinY(_rect) : NSMinX(_rect);
    const NSUInteger maxRenderers = 100000;

    for ( unsigned row = 0; row < [rows count]; row++ )
    {
        int bottom = top + roundf( [[rows objectAtIndex: row] doubleValue] * parentHeight );
        if ( bottom > parentBottom || row == [rows count] - 1 )
            bottom = parentBottom;

        int left = parentLeft;
        unsigned columns = [[childsPerRow objectAtIndex: row] unsignedIntValue];
        for ( unsigned column = 0; column < columns; column++, childIndex++ )
        {
            int right = left + roundf( [[childWidths objectAtIndex: childIndex] doubleValue] * parentWidth );
            if ( right > parentRight || column == columns - 1 )
                right = parentRight;

            NSRect rcChild;
            if (horizontalRows)
            {
                rcChild.origin.x = left;
                rcChild.origin.y = top;
                rcChild.size.width  = right - left;
                rcChild.size.height = bottom - top;
            }
            else
            {
                rcChild.origin.x = top;
                rcChild.origin.y = left;
                rcChild.size.width  = bottom - top;
                rcChild.size.height = right - left;
            }

            // Do not allocate renderers for blocks smaller than one point.
            if ( childIndex < [childItems count]
                 && NSWidth( rcChild ) >= 1.0 && NSHeight( rcChild ) >= 1.0
                 && [_childRenderers count] < maxRenderers )
            {
                TMVItem *childRenderer = [[TMVItem alloc] initWithDataSource: _dataSource
                                                                     delegate: _delegate
                                                                 renderedItem: [childItems objectAtIndex: childIndex]
                                                                  treeMapView: _view];
                [childRenderer calcLayout: rcChild];
                [_childRenderers addObject: childRenderer];
                [childRenderer release];
            }
            left = right;
        }
        top = bottom;
    }

    [rows release];
    [childsPerRow release];
    [childWidths release];
}

- (void) arrangeWeights: (NSArray *) weights
                    rows: (NSMutableArray *) rows
            childsPerRow: (NSMutableArray *) childsPerRow
             childWidths: (NSMutableArray *) childWidths
            rowsAreHoriz: (BOOL *) horizontal
{
    NSUInteger childCount = [weights count];
    if ( childCount == 0 )
    {
        *horizontal = YES;
        return;
    }
    double mySize = (double)[self weight];
    if ( mySize == 0 )
    {
        *horizontal = YES;
        [rows addObject: [NSNumber numberWithDouble: 1.0]];
        [childsPerRow addObject: [NSNumber numberWithUnsignedInteger: childCount]];
        NSNumber *standardWidth = [NSNumber numberWithDouble: 1.0 / childCount];
        for ( NSUInteger i = 0; i < childCount; i++ )
            [childWidths addObject: standardWidth];
        return;
    }

    *horizontal = _rect.size.width >= _rect.size.height;
    double width = 1;
    if ( *horizontal )
    {
        if ( _rect.size.height > 0 )
            width = (double)_rect.size.width / _rect.size.height;
    }
    else
    {
        if ( _rect.size.width > 0 )
            width = (double)_rect.size.height / _rect.size.width;
    }

    NSUInteger i = 0;
    while ( i < childCount )
    {
        NSUInteger childsUsed = 0;
        double rowHeight = [self calculateRowForWeights: weights
                                          startAtIndex: i
                                               rowWidth: width
                                             childsUsed: &childsUsed
                                            childWidths: childWidths];
        if ( childsUsed == 0 )
            break;
        [rows addObject: [NSNumber numberWithDouble: rowHeight]];
        [childsPerRow addObject: [NSNumber numberWithUnsignedInteger: childsUsed]];
        i += childsUsed;
    }
}

- (double) calculateRowForWeights: (NSArray *) weights
                      startAtIndex: (NSUInteger) startChildIndex
                           rowWidth: (double) rowWidth
                         childsUsed: (NSUInteger *) childsUsed
                        childWidths: (NSMutableArray *) childWidths
{
    static const double minProportion = 0.4;
    double mySize = (double)[self weight];
    NSUInteger childCount = [weights count];
    NSUInteger i;
    double sizeUsed = 0;
    double rowHeight = 0;
    *childsUsed = 0;

    for ( i = startChildIndex; i < childCount; i++ )
    {
        double childSize = (double)[[weights objectAtIndex: i] unsignedLongLongValue];
        if ( childSize == 0 )
        {
            NSAssert( i > startChildIndex, @"first child must not have size of 0" );
            break;
        }
        sizeUsed += childSize;
        double virtualRowHeight = sizeUsed / mySize;
        NSAssert( virtualRowHeight > 0 && virtualRowHeight <= 1, @"incorrect calculated parent size ( sum(childs) > parent )" );
        double childWidth = childSize / mySize * rowWidth / virtualRowHeight;
        if ( childWidth / virtualRowHeight < minProportion )
        {
            NSAssert( i > startChildIndex, @"" );
            break;
        }
        rowHeight = virtualRowHeight;
    }
    NSAssert( i > startChildIndex, @"row calculation aborted" );
    while ( i < childCount && [[weights objectAtIndex: i] unsignedLongLongValue] == 0 )
        i++;
    *childsUsed = i - startChildIndex;
    double rowSize = mySize * rowHeight;
    for ( i = 0; i < *childsUsed; i++ )
    {
        double childSize = (double)[[weights objectAtIndex: startChildIndex + i] unsignedLongLongValue];
        double cw = childSize / rowSize;
        [childWidths addObject: [NSNumber numberWithDouble: cw]];
    }
    return rowHeight;
}

@end
