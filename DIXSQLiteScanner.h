//
//  DIXSQLiteScanner.h
//  Disk Inventory X
//
//  Streaming FTS -> SQLite scan writer. Synchronous scanWithProgressHandler:
//  must be called from a background thread. Writes rows to a temporary
//  per-document SQLite database; never retains a per-item object tree.
//

#import <Foundation/Foundation.h>
#import "DIXNodeSnapshot.h"

typedef NS_ENUM(NSInteger, DIXScanPhase)
{
    DIXScanPhasePreparing = 0,
    DIXScanPhaseEnumerating,
    DIXScanPhaseClassifying,
    DIXScanPhaseFinished,
    DIXScanPhaseCancelled
};

@interface DIXScanProgress : NSObject <NSCopying>
{
    DIXScanPhase _phase;
    NSString *_currentPath;
    unsigned long long _files;
    unsigned long long _folders;
    unsigned long long _bytes;
    unsigned long long _skippedCount;
    unsigned long long _errorCount;
    NSTimeInterval _elapsed;
}
@property (nonatomic, assign) DIXScanPhase phase;
@property (nonatomic, copy) NSString *currentPath;
// Alias for currentPath ("path" in the task interface).
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) unsigned long long files;
@property (nonatomic, assign) unsigned long long folders;
@property (nonatomic, assign) unsigned long long bytes;
@property (nonatomic, assign) unsigned long long skippedCount;
@property (nonatomic, assign) unsigned long long errorCount;
// Aliases for skippedCount/errorCount.
@property (nonatomic, assign) unsigned long long skipped;
@property (nonatomic, assign) unsigned long long error;
@property (nonatomic, assign) NSTimeInterval elapsed;
@end

@interface DIXScanErrorEntry : NSObject
{
    NSString *_path;
    NSString *_reason;
}
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *reason;
+ (DIXScanErrorEntry *) entryWithPath: (NSString *) path reason: (NSString *) reason;
@end

@interface DIXScanResult : NSObject
{
    NSURL *_databaseURL;
    DIXNodeSnapshot *_rootSnapshot;
    unsigned long long _files;
    unsigned long long _folders;
    unsigned long long _bytes;
    unsigned long long _skippedCount;
    unsigned long long _errorCount;
    NSTimeInterval _elapsed;
    BOOL _cancelled;
    BOOL _failed;
    NSString *_failureReason;
}
@property (nonatomic, copy) NSURL *databaseURL;
@property (nonatomic, retain) DIXNodeSnapshot *rootSnapshot;
@property (nonatomic, assign) unsigned long long files;
@property (nonatomic, assign) unsigned long long folders;
@property (nonatomic, assign) unsigned long long bytes;
@property (nonatomic, assign) unsigned long long skippedCount;
@property (nonatomic, assign) unsigned long long errorCount;
@property (nonatomic, assign) NSTimeInterval elapsed;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL failed;
@property (nonatomic, copy) NSString *failureReason;
@end

typedef void (^DIXSQLiteScannerProgressBlock)(DIXScanProgress *progress);

@interface DIXSQLiteScanner : NSObject
{
    NSURL *_rootURL;
    BOOL _usePhysicalSize;
    BOOL _showPackageContents;
    NSURL *_databaseURL;
    NSArray *_excludedPatterns;

    int32_t _cancelled;
    NSCondition *_progressCondition;
    DIXScanProgress *_latestProgress;
    NSTimeInterval _lastProgressTime;
    BOOL _hasEmittedInitialProgress;

    NSMutableDictionary *_utiCache;
    NSMutableDictionary *_kindNameByUTI;
    NSMutableDictionary *_kindIDByUTI;
    NSMutableDictionary *_kindIDByName;
}

- (id) initWithRootURL: (NSURL *) rootURL
       usePhysicalSize: (BOOL) usePhysicalSize
    showPackageContents: (BOOL) showPackageContents
           databaseURL: (NSURL *) databaseURL;

@property (nonatomic, copy) NSArray *excludedPatterns;

- (void) requestCancel;
- (BOOL) isCancelled;
- (DIXScanProgress *) latestProgress;

// Synchronous scan; call from a background thread. Returns an autoreleased
// result. On success the database remains at databaseURL; on cancel/failure
// the database and its temporary scan directory are removed and the result has
// cancelled/failed set with rootSnapshot (and databaseURL) nil.
- (DIXScanResult *) scanWithProgressHandler: (DIXSQLiteScannerProgressBlock) handler;

@end
