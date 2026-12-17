//
//  DIXNodeSnapshot.m
//  Disk Inventory X
//

#import "DIXNodeSnapshot.h"
#import <Cocoa/Cocoa.h>
#import <dispatch/dispatch.h>
#import "NSURL-Extensions.h"
#import "NTFilePasteboardSource.h"

NSString * const DIXNodeSnapshotIconCacheDidUpdateNotification = @"DIXNodeSnapshotIconCacheDidUpdate";

@implementation NSString (DIXFilesystemNameComparison)
- (NSComparisonResult) compareAsFilesystemName: (NSString *) other
{
    return [self compare: other options: (NSNumericSearch | NSCaseInsensitiveSearch)];
}
@end

static NSCache *g_DIXSharedIconCache = nil;

static BOOL DIXSnapshotPathIsWithinRootPath(NSString *path, NSString *rootPath)
{
    if ( [path length] == 0 || [rootPath length] == 0 )
        return NO;
    if ( [rootPath isEqualToString: @"/"] )
        return [path hasPrefix: @"/"] && [path length] > 1;
    if ( [path isEqualToString: rootPath] )
        return YES;
    NSString *prefix = [rootPath hasSuffix: @"/"] ? rootPath : [rootPath stringByAppendingString: @"/"];
    return [path hasPrefix: prefix];
}

static NSString *DIXSnapshotNormalizedPath(NSString *path)
{
    if ( [path length] == 0 )
        return nil;
    NSUInteger length = [path length];
    while ( length > 1 && [path characterAtIndex: length - 1] == '/' )
        length--;
    if ( length == [path length] )
        return path;
    return [path substringToIndex: length];
}

static BOOL DIXSnapshotPathIsStrictDescendant(NSString *path, NSString *ancestorPath)
{
    NSString *normalizedPath = DIXSnapshotNormalizedPath(path);
    NSString *normalizedAncestor = DIXSnapshotNormalizedPath(ancestorPath);
    if ( [normalizedPath length] == 0 || [normalizedAncestor length] == 0 )
        return NO;
    if ( [normalizedPath isEqualToString: normalizedAncestor] )
        return NO;
    if ( [normalizedAncestor isEqualToString: @"/"] )
        return [normalizedPath hasPrefix: @"/"] && [normalizedPath length] > 1;
    NSString *prefix = [normalizedAncestor stringByAppendingString: @"/"];
    return [normalizedPath hasPrefix: prefix];
}

@implementation DIXNodeSnapshot

+ (void) initialize
{
    if ( self == [DIXNodeSnapshot class] )
    {
        g_DIXSharedIconCache = [[NSCache alloc] init];
        [g_DIXSharedIconCache setCountLimit: 512];
        [g_DIXSharedIconCache setName: @"DIXNodeSnapshotStandardIcons"];
    }
}

- (instancetype) initWithNodeID: (DIXNodeID) nodeID
                       parentID: (DIXNodeID) parentID
                           name: (NSString *) name
                           path: (NSString *) path
                       kindName: (NSString *) kindName
                          flags: (DIXNodeFlags) flags
                    logicalSize: (unsigned long long) logicalSize
                   physicalSize: (unsigned long long) physicalSize
                      sizeValue: (unsigned long long) sizeValue
                     childCount: (NSUInteger) childCount
              packageAncestorID: (DIXNodeID) packageAncestorID
                  insidePackage: (BOOL) insidePackage
                           type: (DIXNodeType) type
{
    return [self initWithNodeID: nodeID
                       parentID: parentID
                           name: name
                           path: path
                       kindName: kindName
                          flags: flags
                    logicalSize: logicalSize
                   physicalSize: physicalSize
                      sizeValue: sizeValue
                     childCount: childCount
              packageAncestorID: packageAncestorID
                  insidePackage: insidePackage
                           type: type
                       rootPath: nil];
}

- (instancetype) initWithNodeID: (DIXNodeID) nodeID
                       parentID: (DIXNodeID) parentID
                           name: (NSString *) name
                           path: (NSString *) path
                       kindName: (NSString *) kindName
                          flags: (DIXNodeFlags) flags
                    logicalSize: (unsigned long long) logicalSize
                   physicalSize: (unsigned long long) physicalSize
                      sizeValue: (unsigned long long) sizeValue
                     childCount: (NSUInteger) childCount
              packageAncestorID: (DIXNodeID) packageAncestorID
                  insidePackage: (BOOL) insidePackage
                           type: (DIXNodeType) type
                       rootPath: (NSString *) rootPath
{
    self = [super init];
    if ( self == nil )
        return nil;

    _nodeID = nodeID;
    _parentID = parentID;
    _name = [name copy] ?: [@"" retain];
    _path = [path copy] ?: [@"" retain];
    _kindName = [kindName copy] ?: [@"" retain];
    _flags = flags;
    _logicalSize = logicalSize;
    _physicalSize = physicalSize;
    _sizeValue = sizeValue;
    _childCount = childCount;
    _packageAncestorID = packageAncestorID;
    _insidePackage = insidePackage;
    _type = type;
    _rootPath = [rootPath copy];
    return self;
}

- (void) dealloc
{
    [_name release];
    [_path release];
    [_kindName release];
    [_rootPath release];
    [_displayName release];
    [_customIcon release];
    [super dealloc];
}

+ (instancetype) specialItemWithType: (DIXNodeType) type
                            parentID: (DIXNodeID) parentID
                                size: (unsigned long long) size
{
    DIXNodeID nodeID = DIXInvalidNodeID;
    NSString *name = @"";
    if ( type == DIXNodeTypeFreeSpace )
    {
        nodeID = DIXFreeSpaceNodeID;
        name = @"FreeSpaceItem";
    }
    else if ( type == DIXNodeTypeOtherSpace )
    {
        nodeID = DIXOtherSpaceNodeID;
        name = @"OtherSpaceItem";
    }
    DIXNodeSnapshot *snapshot = [[self alloc] initWithNodeID: nodeID
                                                    parentID: parentID
                                                        name: name
                                                        path: @""
                                                    kindName: @""
                                                       flags: 0
                                                 logicalSize: size
                                                physicalSize: size
                                                   sizeValue: size
                                                  childCount: 0
                                           packageAncestorID: DIXInvalidNodeID
                                               insidePackage: NO
                                                        type: type];
    return [snapshot autorelease];
}

+ (instancetype) freeSpaceItemForParentID: (DIXNodeID) parentID
                                    size: (unsigned long long) size
{
    return [self specialItemWithType: DIXNodeTypeFreeSpace parentID: parentID size: size];
}

+ (instancetype) otherSpaceItemForParentID: (DIXNodeID) parentID
                                     size: (unsigned long long) size
{
    return [self specialItemWithType: DIXNodeTypeOtherSpace parentID: parentID size: size];
}

+ (instancetype) placeholderWithNodeID: (DIXNodeID) nodeID
                              parentID: (DIXNodeID) parentID
                                  name: (NSString *) name
{
    DIXNodeSnapshot *snapshot = [[self alloc] initWithNodeID: nodeID
                                                    parentID: parentID
                                                        name: name
                                                        path: @""
                                                    kindName: @""
                                                       flags: 0
                                                 logicalSize: 0
                                                physicalSize: 0
                                                   sizeValue: 0
                                                  childCount: 0
                                           packageAncestorID: DIXInvalidNodeID
                                               insidePackage: NO
                                                        type: DIXNodeTypePlaceholder];
    return [snapshot autorelease];
}

+ (instancetype) aggregateWithNodeID: (DIXNodeID) nodeID
                            parentID: (DIXNodeID) parentID
                                name: (NSString *) name
                                size: (unsigned long long) size
                          childCount: (NSUInteger) childCount
{
    DIXNodeSnapshot *snapshot = [[self alloc] initWithNodeID: nodeID
                                                    parentID: parentID
                                                        name: name
                                                        path: @""
                                                    kindName: @""
                                                       flags: 0
                                                 logicalSize: size
                                                physicalSize: size
                                                   sizeValue: size
                                                  childCount: childCount
                                           packageAncestorID: DIXInvalidNodeID
                                               insidePackage: NO
                                                        type: DIXNodeTypeAggregate];
    return [snapshot autorelease];
}

- (id) copyWithZone: (NSZone *) zone
{
    return [self retain];
}

- (BOOL) isEqual: (id) object
{
    if ( object == self )
        return YES;
    if ( ![object isKindOfClass: [DIXNodeSnapshot class]] )
        return NO;
    DIXNodeSnapshot *other = (DIXNodeSnapshot *)object;
    if ( _type != other->_type )
        return NO;
    return _nodeID == other->_nodeID;
}

- (NSUInteger) hash
{
    return (NSUInteger)((uint64_t)_nodeID * 31u + (uint64_t)_type);
}

- (NSString *) description
{
    return [NSString stringWithFormat: @"<DIXNodeSnapshot id=%lld type=%ld path=%@>",
            (long long)_nodeID, (long)_type, _path];
}

- (BOOL) isFolder
{
    return _type == DIXNodeTypeFile && (_flags & DIXNodeFlagDirectory) != 0;
}

- (BOOL) isPackage
{
    return _type == DIXNodeTypeFile && (_flags & DIXNodeFlagPackage) != 0;
}

- (BOOL) isAlias
{
    return _type == DIXNodeTypeFile && (_flags & DIXNodeFlagAlias) != 0;
}

- (BOOL) isSpecialItem
{
    return _type != DIXNodeTypeFile;
}

- (BOOL) isInaccessible
{
    return _type == DIXNodeTypeFile && (_flags & DIXNodeFlagInaccessible) != 0;
}

- (BOOL) isPlaceholder
{
    return _type == DIXNodeTypePlaceholder;
}

- (BOOL) isDescendantOfSnapshot: (DIXNodeSnapshot *) ancestor
{
    if ( ancestor == nil )
        return NO;
    return [self isDescendantOfPath: ancestor.path];
}

- (BOOL) isDescendantOfPath: (NSString *) ancestorPath
{
    return DIXSnapshotPathIsStrictDescendant(_path, ancestorPath);
}

- (NSString *) displayName
{
    if ( _type == DIXNodeTypeFreeSpace )
        return NSLocalizedString( @"free space on drive", @"" );
    if ( _type == DIXNodeTypeOtherSpace )
        return NSLocalizedString( @"space occupied by other files and folders", @"" );
    if ( _type == DIXNodeTypePlaceholder || _type == DIXNodeTypeAggregate )
        return _name ?: @"";

    @synchronized( self )
    {
        if ( _displayName == nil )
        {
            NSURL *url = [NSURL fileURLWithPath: _path];
            NSString *name = [url getStringValue: NSURLLocalizedNameKey];
            if ( [name length] == 0 )
                name = _name;
            if ( name == nil )
                name = @"";
            _displayName = [name copy];
        }
        return [[_displayName retain] autorelease];
    }
}

- (NSString *) displayFolderName
{
    if ( _type != DIXNodeTypeFile )
        return @"";
    if ( _nodeID == DIXRootNodeID )
        return @"";

    NSString *parentPath = [_path stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *parentComponents = [fm componentsToDisplayForPath: parentPath];
    if ( _rootPath != nil && DIXSnapshotPathIsWithinRootPath(_path, _rootPath) )
    {
        NSArray *rootComponents = [fm componentsToDisplayForPath: _rootPath];
        if ( [rootComponents count] > 0 && [parentComponents count] >= [rootComponents count] )
        {
            NSUInteger start = [rootComponents count] - 1;
            NSRange range = NSMakeRange( start, [parentComponents count] - start );
            return [NSString pathWithComponents: [parentComponents subarrayWithRange: range]];
        }
    }
    return [NSString pathWithComponents: parentComponents] ?: @"";
}

- (NSString *) displayPath
{
    if ( _type != DIXNodeTypeFile )
        return [self displayName];
    return [[self displayFolderName] stringByAppendingPathComponent: [self displayName]];
}

- (NSURL *) fileURL
{
    if ( _type != DIXNodeTypeFile )
        return nil;
    return [NSURL fileURLWithPath: _path];
}

- (NSNumber *) size
{
    return [NSNumber numberWithUnsignedLongLong: _sizeValue];
}

- (NSImage *) iconWithSize: (unsigned) iconSize
{
    if ( _type != DIXNodeTypeFile )
        return nil;

    @synchronized( self )
    {
        if ( _customIcon != nil )
            return [[_customIcon retain] autorelease];
        if ( !_customIconCheckStarted )
        {
            _customIconCheckStarted = YES;
            NSString *pathCopy = [_path copy];
            dispatch_async( dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool
                {
                    NSURL *url = [NSURL fileURLWithPath: pathCopy];
                    id customIcon = nil;
                    [url getResourceValue: &customIcon forKey: NSURLCustomIconKey error: NULL];
                    if ( [customIcon isKindOfClass: [NSImage class]] )
                    {
                        @synchronized( self )
                        {
                            if ( _customIcon == nil )
                                _customIcon = [customIcon retain];
                        }
                        dispatch_async( dispatch_get_main_queue(), ^{
                            [[NSNotificationCenter defaultCenter] postNotificationName: DIXNodeSnapshotIconCacheDidUpdateNotification
                                                                                object: self];
                        });
                    }
                    [pathCopy release];
                }
            });
        }
    }

    NSString *kind = [_kindName length] > 0 ? _kindName : ([self isFolder] ? @"folder" : @"document");
    NSString *cacheKey = [NSString stringWithFormat: @"%@|%u", kind, iconSize];
    NSImage *icon = [g_DIXSharedIconCache objectForKey: cacheKey];
    if ( icon != nil )
        return icon;

    NSImage *workspaceIcon = [[NSWorkspace sharedWorkspace] iconForFile: _path];
    if ( workspaceIcon != nil )
    {
        icon = [[workspaceIcon copy] autorelease];
        [icon setSize: NSMakeSize(iconSize, iconSize)];
        [g_DIXSharedIconCache setObject: icon forKey: cacheKey];
    }
    return icon;
}

#pragma mark -----------------pasteboard support-----------------------

- (NSArray<NSPasteboardType> *) supportedPasteboardTypes
{
    NSMutableArray<NSPasteboardType> *types = [NSMutableArray arrayWithObjects: NSFilenamesPboardType,
                                                                                NSStringPboardType,
                                                                                NSFileContentsPboardType,
                                                                                nil];
    NSURL *url = [self fileURL];
    if ( url == nil )
        return types;

    NSString *uti = [url cachedUTI];
#define DIX_TESTTYPE( test, type ) if ( [uti isEqualToString: (NSString *)(test)] ) [types addObject: (type)]
    DIX_TESTTYPE( kUTTypeRTF, NSRTFPboardType );
    DIX_TESTTYPE( kUTTypeRTFD, NSRTFDPboardType );
    DIX_TESTTYPE( kUTTypeHTML, NSHTMLPboardType );
    DIX_TESTTYPE( kUTTypePDF, NSPDFPboardType );
#undef DIX_TESTTYPE
    if ( uti != nil && UTTypeConformsTo( (__bridge CFStringRef)uti, kUTTypeImage ) )
        [types addObject: NSTIFFPboardType];
    return types;
}

- (BOOL) supportsPasteboardType: (NSString *) type
{
    NSURL *url = [self fileURL];
    NSString *uti = [url cachedUTI];
    return [type isEqualToString: NSFilenamesPboardType]
        || [type isEqualToString: NSStringPboardType]
        || [type isEqualToString: NSFileContentsPboardType]
        || ([type isEqualToString: NSTIFFPboardType] && uti != nil && UTTypeConformsTo( (__bridge CFStringRef)uti, kUTTypeImage ))
        || ([type isEqualToString: NSRTFPboardType] && [uti isEqualToString: (__bridge NSString *)kUTTypeRTF])
        || ([type isEqualToString: NSRTFDPboardType] && [uti isEqualToString: (__bridge NSString *)kUTTypeFlatRTFD])
        || ([type isEqualToString: NSHTMLPboardType] && [uti isEqualToString: (__bridge NSString *)kUTTypeHTML])
        || ([type isEqualToString: NSPDFPboardType] && [uti isEqualToString: (__bridge NSString *)kUTTypePDF]);
}

- (void) writeToPasteboard: (NSPasteboard *) pasteboard
{
    if ( _type != DIXNodeTypeFile )
        return;
    [pasteboard declareTypes: [self supportedPasteboardTypes] owner: self];
}

- (void) writeToPasteboard: (NSPasteboard *) pasteboard withTypes: (NSArray *) types
{
    NSURL *url = [self fileURL];
    if ( url != nil )
        [NTFilePasteboardSource file: url toPasteboard: pasteboard types: types];
}

- (void) pasteboard: (NSPasteboard *) pboard provideDataForType: (NSString *) type
{
    if ( _type != DIXNodeTypeFile )
        return;
    NSURL *url = [self fileURL];
    if ( url == nil )
        return;
    NSString *path = [url cachedPath];
    NSString *uti = [url cachedUTI];

    if ( [type isEqualToString: NSFilenamesPboardType] )
    {
        [pboard setPropertyList: [NSArray arrayWithObject: path] forType: NSFilenamesPboardType];
    }
    else if ( [type isEqualToString: NSStringPboardType] )
    {
        [pboard setString: path forType: NSStringPboardType];
    }
    else if ( [type isEqualToString: NSFileContentsPboardType] )
    {
        [pboard writeFileContents: path];
    }
    else if ( [type isEqualToString: NSTIFFPboardType] )
    {
        if ( [uti isEqualToString: (__bridge NSString *)kUTTypeTIFF] )
            [pboard setData: [NSData dataWithContentsOfFile: path] forType: NSTIFFPboardType];
        else if ( uti != nil && UTTypeConformsTo( (__bridge CFStringRef)uti, kUTTypeImage ) )
        {
            NSImage *image = [[[NSImage alloc] initWithContentsOfFile: path] autorelease];
            NSData *data = [image TIFFRepresentation];
            if ( data != nil )
                [pboard setData: data forType: NSTIFFPboardType];
        }
    }
    else if ( [type isEqualToString: NSRTFPboardType] )
    {
        if ( [uti isEqualToString: (__bridge NSString *)kUTTypeRTF] )
            [pboard setData: [NSData dataWithContentsOfFile: path] forType: NSRTFPboardType];
    }
    else if ( [type isEqualToString: NSRTFDPboardType] )
    {
        if ( [uti isEqualToString: (__bridge NSString *)kUTTypeFlatRTFD] )
        {
            NSFileWrapper *wrapper = [[[NSFileWrapper alloc] initWithPath: path] autorelease];
            [pboard setData: [wrapper serializedRepresentation] forType: NSRTFDPboardType];
        }
    }
    else if ( [type isEqualToString: NSHTMLPboardType] )
    {
        if ( [uti isEqualToString: (__bridge NSString *)kUTTypeHTML] )
            [pboard setData: [NSData dataWithContentsOfFile: path] forType: NSHTMLPboardType];
    }
    else if ( [type isEqualToString: NSPDFPboardType] )
    {
        if ( [uti isEqualToString: (__bridge NSString *)kUTTypePDF] )
            [pboard setData: [NSData dataWithContentsOfFile: path] forType: NSPDFPboardType];
    }
}

@end
