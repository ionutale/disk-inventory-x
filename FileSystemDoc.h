//
//  FileSystemDoc.h
//  Disk Accountant
//
//  Created by Tjark Derlien on Wed Oct 08 2003.
//
//  Copyright (C) 2003 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

//

#import <Cocoa/Cocoa.h>
#import "Preferences.h"
#import "LoadingPanelController.h"
#import "FileTypeColors.h"
#import "FileKindStatistic.h"
#import "DIXScanStore.h"
#import "DIXNodeSnapshot.h"
#import "DIXModelChange.h"

@class DIXNodePage;
@class DIXTreeMapSnapshot;
@class DIXSQLiteScanner;
@class DIXScanErrorEntry;

@interface FileSystemDoc : NSDocument
{
    DIXScanStore *_scanStore;
    DIXNodeSnapshot *_rootItem;
    DIXNodeSnapshot *_selectedItem;
    NSMutableArray *_zoomStack;
    NSMutableDictionary *_fileKindStatistics; // dictionary: kind name -> FileKindStatistic
    NSMutableDictionary *_viewOptions;
    FileTypeColors *_kindColors;

    //these variables are used during the initial directory scan / refresh
    LoadingPanelController *_progressController;
    DIXSQLiteScanner *_activeScanner;
    NSMutableArray *_scanErrors;
    NSMutableArray *_scanSkippedPaths;
    NSUInteger _scanErrorCount;
    NSUInteger _scanSkippedCount;

    NSUInteger _generation;
    NSHashTable *_registeredTokens;
    DIXQueryToken *_kindStatisticsToken;
    BOOL _mutationInProgress;
    NSMutableArray *_pendingMutationBlocks;
    BOOL _closed;
}

- (BOOL) showPhysicalFileSize;
- (void) setShowPhysicalFileSize: (BOOL) show;
- (BOOL) showPackageContents;
- (void) setShowPackageContents: (BOOL) show;
- (BOOL) showFreeSpace;
- (void) setShowFreeSpace: (BOOL) show;
- (BOOL) showOtherSpace;
- (void) setShowOtherSpace: (BOOL) show;
- (BOOL) ignoreCreatorCode;
- (void) setIgnoreCreatorCode: (BOOL) ignoreIt;

- (DIXScanStore *) scanStore;

// Returns a retained (+1) query token registered with the document.
// Bumping the document generation (zoom/view-option/refresh/delete/close)
// cancels all issued tokens. The caller must release the returned token.
- (DIXQueryToken *) newQueryToken;
- (NSUInteger) generation;

- (BOOL) itemIsNode: (DIXNodeSnapshot *) item; //helper method; returns YES/NO for packages depending on the showPackageContents-Flag

- (DIXNodeSnapshot *) rootItem;
- (DIXNodeSnapshot *) zoomedItem;
- (void) zoomIntoItem: (DIXNodeSnapshot *) item; //will post a "ZoomedItemChangedNotification"
- (void) zoomOutToItem: (DIXNodeSnapshot *) item;
- (void) zoomOutOneStep;
- (NSArray *) zoomStack;

- (DIXNodeSnapshot *) selectedItem;
- (void) setSelectedItem: (DIXNodeSnapshot *) item; //will post a "GlobalSelectionChangedNotification"

// Query completions are delivered on the main thread. When a query is
// invalidated by a generation bump or token cancellation, the completion is
// still delivered with DIXScanStoreErrorCancelled and an empty/nil result.
- (void)fetchNodeWithID: (DIXNodeID) nodeID
                  token: (DIXQueryToken *) token
             completion: (void (^)(DIXNodeSnapshot *snapshot, NSError *error)) completion;

- (void)fetchChildrenOfNodeID: (DIXNodeID) parentID
                       offset: (NSUInteger) offset
                        limit: (NSUInteger) limit
                        token: (DIXQueryToken *) token
                   completion: (void (^)(DIXNodePage *page, NSError *error)) completion;

- (void)fetchSelectionPageForKindName: (NSString *) kindName
                           searchText: (NSString *) searchText
                               scopes: (DIXSearchScope) scopes
                      sortDescriptors: (NSArray *) sortDescriptors
                               offset: (NSUInteger) offset
                                limit: (NSUInteger) limit
                                token: (DIXQueryToken *) token
                           completion: (void (^)(DIXNodePage *page, NSError *error)) completion;

- (void)fetchKindStatisticsWithCompletion: (void (^)(void)) completion;
- (void)fetchKindStatisticsWithToken: (DIXQueryToken *) token
                          completion: (void (^)(void)) completion;

- (void)fetchTreeMapSnapshotForBoundsSize: (NSSize) size
                                    token: (DIXQueryToken *) token
                               completion: (void (^)(DIXTreeMapSnapshot *snapshot, NSError *error)) completion;

- (void)refreshItem: (DIXNodeSnapshot *) item
         completion: (void (^)(BOOL changed)) completion;

// Performs only the file system operation; safe to call from a background thread.
// On success, *newFileInTrash is retained (+1) if the item was moved to a trash folder.
+ (BOOL) moveItemAtURLToTrash: (NSURL *) itemURL
                 resultingURL: (NSURL * _Nullable * _Nullable) newFileInTrash
                       error: (NSError * _Nullable * _Nullable) error;

// Batch variant for successful filesystem operations; newFileURLs contains NSURL or NSNull per item.
// Updates the data model on the main thread and posts a "FSItemsChangedNotification"
// carrying a DIXModelChange batch under DIXModelChangeKey.
- (void) itemsMovedToTrash: (NSArray *) items
            resultingURLs: (NSArray *) newFileURLs
               completion: (void (^)(void)) completion;

- (FileKindStatistic *) kindStatisticForItem: (DIXNodeSnapshot *) item;
- (FileKindStatistic *) kindStatisticForKind: (NSString *) kindName;
- (NSDictionary *) kindStatistics;

- (FileTypeColors *) fileTypeColors;

- (NSArray *) scanErrors;
- (NSUInteger) scanErrorCount;
- (NSUInteger) scanSkippedCount;
- (NSArray *) scanSkippedPaths;
- (void)fetchScanErrorsWithCompletion: (void (^)(NSArray<DIXScanErrorEntry *> *errors, NSError *error)) completion;
- (void)fetchSkippedPathsWithCompletion: (void (^)(NSArray<NSString *> *paths, NSError *error)) completion;

- (void)closeDocumentStoreWithCompletion: (void (^)(void)) completion;

@end

/* keys for Key Value Observing (KVO) */
extern NSString *DocKeySelectedItem;

/* FileSystemDoc Notifications */
extern NSString *GlobalSelectionChangedNotification; //userInfo contains new and old selection
extern NSString *ZoomedItemChangedNotification; //userInfo contains new and old zoomed item
extern NSString *FSItemsChangedNotification; //userInfo contains DIXModelChange under DIXModelChangeKey
extern NSString *ViewOptionChangedNotification; //the name of the changed option is stored in userInfo for key ChangedViewOption (see next line)
extern NSString *ChangedViewOption;
extern NSString *NewItem;
extern NSString *OldItem;
extern NSString *ScanErrorsChangedNotification;

// Tracks cancellation of an initial document load so the document controller
// can suppress error alerts for user-requested cancellation.
BOOL DIXConsumeCancelledOpenFlag(void);
void DIXClearCancelledOpenFlag(void);
