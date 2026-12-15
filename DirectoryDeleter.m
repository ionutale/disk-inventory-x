//
//  DirectoryDeleter.m
//  Disk Inventory X
//

#import "DirectoryDeleter.h"
#include <fts.h>
#include <sys/stat.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>
#include <sys/mount.h>

static NSString *DIXDeleteStringFromFSRep(const char *rep)
{
    if ( rep == NULL )
        return @"";
    NSString *string = [[NSString alloc] initWithBytes: rep length: strlen(rep) encoding: NSUTF8StringEncoding];
    if ( string == nil )
        return [[NSFileManager defaultManager] stringWithFileSystemRepresentation: rep length: strlen(rep)];
    return [string autorelease];
}

static NSError *DIXPOSIXError(int err)
{
    if ( err == 0 )
        err = EIO;
    return [NSError errorWithDomain: NSPOSIXErrorDomain
                               code: err
                           userInfo: nil];
}

@implementation DirectoryDeleter

- (id) initWithURL: (NSURL *) url
{
    self = [super init];
    if ( self != nil )
    {
        _url = [url copy];
        _progressCondition = [[NSCondition alloc] init];
        _currentPath = [@"" copy];
        _cancelled = 0;
    }
    return self;
}

- (void) dealloc
{
    [_url release];
    [_progressCondition release];
    [_currentPath release];
    [super dealloc];
}

- (void) requestCancel
{
    __atomic_store_n(&_cancelled, 1, __ATOMIC_RELAXED);
}

- (BOOL) isCancelled
{
    return __atomic_load_n(&_cancelled, __ATOMIC_RELAXED) != 0;
}

- (NSString *) currentPath
{
    [_progressCondition lock];
    NSString *path = [[_currentPath retain] autorelease];
    [_progressCondition unlock];
    return path;
}

- (unsigned long long) deletedCount
{
    [_progressCondition lock];
    unsigned long long count = _deletedCount;
    [_progressCondition unlock];
    return count;
}

- (unsigned long long) deletedBytes
{
    [_progressCondition lock];
    unsigned long long bytes = _deletedBytes;
    [_progressCondition unlock];
    return bytes;
}

- (BOOL) fullyDeleted
{
    [_progressCondition lock];
    BOOL result = _fullyDeleted;
    [_progressCondition unlock];
    return result;
}

- (void) recordDeletedPath: (NSString *) path bytes: (unsigned long long) bytes
{
    [_progressCondition lock];
    _deletedCount++;
    _deletedBytes += bytes;
    NSString *oldPath = _currentPath;
    _currentPath = [path copy];
    [oldPath release];
    [_progressCondition unlock];
}

- (BOOL) deleteItemWithError: (NSError **) error
{
    return [self deleteItemWithError: error progressHandler: nil];
}

- (BOOL) deleteItemWithError: (NSError **) error progressHandler: (DirectoryDeleterProgressBlock) handler
{
    NSString *rootPath = [[_url path] stringByStandardizingPath];
    if ( ![_url isFileURL] || rootPath.length == 0 || ![rootPath isAbsolutePath]
         || [rootPath isEqualToString: @"/"] )
    {
        if ( error != NULL )
            *error = DIXPOSIXError(EPERM);
        return NO;
    }

    const char *rootCString = [rootPath fileSystemRepresentation];
    struct stat rootStat;
    if ( rootCString == NULL || lstat(rootCString, &rootStat) != 0 )
    {
        int err = errno;
        if ( err == 0 )
            err = ENOENT;
        if ( error != NULL )
            *error = DIXPOSIXError(err);
        return NO;
    }

    struct statfs rootFS;
    if ( statfs(rootCString, &rootFS) == 0 )
    {
        NSString *mountPoint = [[NSString stringWithFileSystemRepresentation: rootFS.f_mntonname
                                                                     length: strlen(rootFS.f_mntonname)] stringByStandardizingPath];
        if ( mountPoint.length > 0 && [rootPath isEqualToString: mountPoint] )
        {
            if ( error != NULL )
                *error = DIXPOSIXError(EPERM);
            return NO;
        }
    }

    char *pathCopy = strdup(rootCString);
    char *paths[2] = { pathCopy, NULL };
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if ( fts == NULL )
    {
        int err = errno;
        free(pathCopy);
        if ( error != NULL )
            *error = DIXPOSIXError(err);
        return NO;
    }

    BOOL success = YES;
    NSError *firstError = nil;
    FTSENT *entry = NULL;
    while ( (entry = fts_read(fts)) != NULL )
    {
        if ( [self isCancelled] )
        {
            success = NO;
            break;
        }

        if ( entry->fts_level > 0 && entry->fts_statp != NULL
             && entry->fts_statp->st_dev != rootStat.st_dev )
        {
            firstError = DIXPOSIXError(EXDEV);
            success = NO;
            break;
        }

        int info = entry->fts_info;
        BOOL shouldRemove = NO;
        BOOL isDirectory = NO;
        unsigned long long bytes = 0;

        if ( info == FTS_DP )
        {
            shouldRemove = YES;
            isDirectory = YES;
        }
        else if ( info == FTS_F || info == FTS_SL || info == FTS_SLNONE || info == FTS_DEFAULT )
        {
            shouldRemove = YES;
            if ( info == FTS_F && entry->fts_statp != NULL && entry->fts_statp->st_size > 0 )
                bytes = (unsigned long long)entry->fts_statp->st_size;
        }
        else if ( info == FTS_D )
        {
            // pre-order directory entry; deletion happens on FTS_DP
            continue;
        }
        else if ( info == FTS_DNR || info == FTS_ERR || info == FTS_NS )
        {
            int err = (info == FTS_DNR) ? EACCES : entry->fts_errno;
            if ( err == 0 )
                err = EIO;
            firstError = DIXPOSIXError(err);
            success = NO;
            break;
        }
        else
        {
            continue;
        }

        if ( !shouldRemove )
            continue;

        int result = isDirectory ? rmdir(entry->fts_accpath) : unlink(entry->fts_accpath);
        if ( result != 0 )
        {
            int err = errno;
            if ( err != ENOENT )
            {
                firstError = DIXPOSIXError(err);
                success = NO;
                break;
            }
        }
        else
        {
            NSString *path = DIXDeleteStringFromFSRep(entry->fts_accpath);
            if ( !isDirectory )
            {
                [self recordDeletedPath: path bytes: bytes];
            }
            else
            {
                [_progressCondition lock];
                _deletedCount++;
                NSString *oldPath = _currentPath;
                _currentPath = [path copy];
                [oldPath release];
                [_progressCondition unlock];
            }
            if ( handler != nil )
                handler(path, [self deletedCount]);
        }
    }

    fts_close(fts);

    if ( success )
    {
        struct stat afterStat;
        if ( lstat(rootCString, &afterStat) == 0 )
        {
            // something remains (e.g. a directory that could not be removed)
            success = NO;
            if ( firstError == nil )
                firstError = DIXPOSIXError(EIO);
        }
        else if ( errno != ENOENT && errno != ENOTDIR )
        {
            success = NO;
            if ( firstError == nil )
                firstError = DIXPOSIXError(errno);
        }
    }

    if ( success )
    {
        [_progressCondition lock];
        _fullyDeleted = YES;
        [_progressCondition unlock];
        if ( error != NULL )
            *error = nil;
    }
    else if ( error != NULL )
    {
        if ( firstError != nil )
            *error = firstError;
        else if ( [self isCancelled] )
            *error = [NSError errorWithDomain: NSCocoaErrorDomain code: NSUserCancelledError userInfo: nil];
        else
            *error = DIXPOSIXError(EIO);
    }

    free(pathCopy);
    return success;
}

@end
