//
//  DIXScanStore.m
//  Disk Inventory X
//

#import "DIXScanStore.h"

const NSInteger DIXScanSchemaVersion = 1;

NSString * const DIXScanSchemaV1SQL =
    @"PRAGMA foreign_keys = ON;\n"
    @"\n"
    @"CREATE TABLE meta (\n"
    @"    key TEXT PRIMARY KEY,\n"
    @"    value TEXT NOT NULL\n"
    @");\n"
    @"-- keys: root_path, root_id (1), total_files, total_folders, total_bytes,\n"
    @"--       elapsed, scan_physical_size, scan_show_packages, schema_version, next_id\n"
    @"\n"
    @"CREATE TABLE kinds (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    name TEXT NOT NULL UNIQUE\n"
    @");\n"
    @"\n"
    @"CREATE TABLE nodes (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    parent_id INTEGER REFERENCES nodes(id) ON DELETE CASCADE,\n"
    @"    name TEXT NOT NULL,             -- raw filename (filesystem bytes converted UTF-8)\n"
    @"    path TEXT NOT NULL,             -- full absolute path, denormalized for display/search/selection\n"
    @"    kind_id INTEGER NOT NULL REFERENCES kinds(id),\n"
    @"    flags INTEGER NOT NULL,         -- folder/package/symlink-alias/inaccessible bits\n"
    @"    logical_size INTEGER NOT NULL,  -- file st_size for files; sum of children for folders/packages\n"
    @"    physical_size INTEGER NOT NULL, -- file st_blocks*512; sum of children for folders/packages\n"
    @"    child_count INTEGER NOT NULL DEFAULT 0, -- raw immediate child count\n"
    @"    package_ancestor_id INTEGER,    -- nearest ancestor package id (NULL if none)\n"
    @"    inside_package INTEGER NOT NULL DEFAULT 0 -- 1 if any ancestor is a package\n"
    @");\n"
    @"\n"
    @"CREATE UNIQUE INDEX idx_nodes_path ON nodes(path);\n"
    @"CREATE INDEX idx_nodes_parent ON nodes(parent_id);\n"
    @"CREATE INDEX idx_nodes_kind ON nodes(kind_id);\n"
    @"\n"
    @"CREATE TABLE kind_stats (\n"
    @"    kind_id INTEGER PRIMARY KEY REFERENCES kinds(id),\n"
    @"    -- Precomputed whole-root aggregates for both package-visibility and size modes.\n"
    @"    count_all INTEGER NOT NULL DEFAULT 0,\n"
    @"    logical_all INTEGER NOT NULL DEFAULT 0,\n"
    @"    physical_all INTEGER NOT NULL DEFAULT 0,\n"
    @"    count_no_pkg INTEGER NOT NULL DEFAULT 0,\n"
    @"    logical_no_pkg INTEGER NOT NULL DEFAULT 0,\n"
    @"    physical_no_pkg INTEGER NOT NULL DEFAULT 0\n"
    @");\n"
    @"\n"
    @"CREATE TABLE scan_errors (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    path TEXT NOT NULL,\n"
    @"    reason TEXT NOT NULL\n"
    @");\n"
    @"\n"
    @"CREATE TABLE skipped_paths (\n"
    @"    id INTEGER PRIMARY KEY,\n"
    @"    path TEXT NOT NULL\n"
    @");\n";

NSString *DIXTempScanRootPath(void)
{
    NSString *tmp = NSTemporaryDirectory();
    if ( [tmp length] == 0 )
        tmp = @"/tmp";
    return [[tmp stringByAppendingPathComponent: @"com.derlien.DiskInventoryX"] stringByStandardizingPath];
}

static BOOL DIXPathIsInsideTempScanRoot(NSString *path)
{
    if ( [path length] == 0 )
        return NO;
    NSString *root = DIXTempScanRootPath();
    NSString *standardized = [path stringByStandardizingPath];
    NSString *prefix = [root stringByAppendingString: @"/"];
    if ( [standardized length] <= [prefix length] )
        return NO;
    return [standardized hasPrefix: prefix];
}

NSURL *DIXCreateTemporaryScanDirectoryURL(NSError **error)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = DIXTempScanRootPath();
    if ( ![[NSFileManager defaultManager] fileExistsAtPath: root] )
    {
        if ( ![fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: error] )
            return nil;
    }
    NSString *directoryPath = [root stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
    if ( ![fm createDirectoryAtPath: directoryPath withIntermediateDirectories: YES attributes: nil error: error] )
        return nil;
    return [NSURL fileURLWithPath: directoryPath isDirectory: YES];
}

void DIXRemoveTempScanDirectory(NSURL *url)
{
    if ( url == nil || ![url isFileURL] )
        return;
    NSString *path = [[url path] stringByStandardizingPath];
    if ( !DIXPathIsInsideTempScanRoot(path) )
        return;
    [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
}

NSUInteger DIXCleanupStaleTempScanDirectories(NSTimeInterval maximumAge)
{
    if ( maximumAge <= 0.0 )
        return 0;
    NSString *root = DIXTempScanRootPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath: root error: NULL];
    NSUInteger removed = 0;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow: -maximumAge];
    for ( NSString *name in names )
    {
        NSString *path = [root stringByAppendingPathComponent: name];
        NSDictionary *attributes = [fm attributesOfItemAtPath: path error: NULL];
        if ( ![[attributes fileType] isEqualToString: NSFileTypeDirectory] )
            continue;
        NSDate *modificationDate = [attributes fileModificationDate];
        if ( modificationDate != nil && [modificationDate compare: cutoff] == NSOrderedAscending )
        {
            NSURL *url = [NSURL fileURLWithPath: path isDirectory: YES];
            DIXRemoveTempScanDirectory(url);
            if ( ![fm fileExistsAtPath: path] )
                removed++;
        }
    }
    return removed;
}
