//
//  DirectoryScanner.h
//  Disk Inventory X
//

#import <Foundation/Foundation.h>

@class FSItem;

typedef NS_ENUM(NSInteger, ScanPhase)
{
    ScanPhasePreparing = 0,
    ScanPhaseEnumerating,
    ScanPhaseClassifying,
    ScanPhaseFinished,
    ScanPhaseCancelled
};

@interface ScanProgress : NSObject <NSCopying>
{
    ScanPhase _phase;
    NSString *_currentPath;
    unsigned long long _files;
    unsigned long long _folders;
    unsigned long long _bytes;
    unsigned long long _skippedCount;
    unsigned long long _errorCount;
    NSTimeInterval _elapsed;
}
@property (nonatomic, assign) ScanPhase phase;
@property (nonatomic, copy) NSString *currentPath;
@property (nonatomic, assign) unsigned long long files;
@property (nonatomic, assign) unsigned long long folders;
@property (nonatomic, assign) unsigned long long bytes;
@property (nonatomic, assign) unsigned long long skippedCount;
@property (nonatomic, assign) unsigned long long errorCount;
@property (nonatomic, assign) NSTimeInterval elapsed;
@end

@interface ScanErrorEntry : NSObject
{
    NSString *_path;
    NSString *_reason;
}
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *reason;
+ (ScanErrorEntry *) entryWithPath: (NSString *) path reason: (NSString *) reason;
@end

@interface ScanResult : NSObject
{
    FSItem *_rootItem;
    NSMutableDictionary *_kindStatistics;
    NSArray *_errors;
    NSArray *_skippedPaths;
    unsigned long long _files;
    unsigned long long _folders;
    unsigned long long _bytes;
    unsigned long long _skippedCount;
    NSTimeInterval _elapsed;
    BOOL _cancelled;
    BOOL _failed;
    NSString *_failureReason;
}
@property (nonatomic, retain) FSItem *rootItem;
@property (nonatomic, retain) NSMutableDictionary *kindStatistics;
@property (nonatomic, copy) NSArray *errors;
@property (nonatomic, copy) NSArray *skippedPaths;
@property (nonatomic, assign) unsigned long long files;
@property (nonatomic, assign) unsigned long long folders;
@property (nonatomic, assign) unsigned long long bytes;
@property (nonatomic, assign) unsigned long long skippedCount;
@property (nonatomic, assign) NSTimeInterval elapsed;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL failed;
@property (nonatomic, copy) NSString *failureReason;
@end

typedef void (^DirectoryScannerProgressBlock)(ScanProgress *progress);

@interface DirectoryScanner : NSObject
{
    NSURL *_rootURL;
    BOOL _usePhysicalSize;
    BOOL _showPackageContents;
    NSArray *_excludedPatterns;

    int32_t _cancelled;
    NSCondition *_progressCondition;
    ScanProgress *_latestProgress;
    NSTimeInterval _lastProgressTime;
    BOOL _hasEmittedInitialProgress;
    NSMutableDictionary *_utiCache;
}

- (id) initWithRootURL: (NSURL *) rootURL
       usePhysicalSize: (BOOL) usePhysicalSize
    showPackageContents: (BOOL) showPackageContents;

// Exclusion support (ticket 08); patterns are path prefixes or simple wildcard names.
@property (nonatomic, copy) NSArray *excludedPatterns;

- (void) requestCancel;
- (BOOL) isCancelled;

// Thread-safe snapshot of the most recent progress; safe to poll from any thread.
- (ScanProgress *) latestProgress;

// Synchronous scan; call from a background thread. Returns an autoreleased result.
// The progress handler (if non-nil) is called from the scanning thread with
// immutable snapshots, throttled to roughly 10 Hz plus initial/final events.
- (ScanResult *) scanWithProgressHandler: (DirectoryScannerProgressBlock) handler;

@end
