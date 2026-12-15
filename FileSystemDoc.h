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
#import "FSItem.h"
#import "Preferences.h"
#import "LoadingPanelController.h"
#import "FileTypeColors.h"
#import "FileKindStatistic.h"
#import "FSItemChange.h"

@class DirectoryScanner;

@interface FileSystemDoc : NSDocument
{
    FSItem *_rootItem;
    FSItem *_selectedItem;
    NSMutableArray *_zoomStack;
    NSMutableDictionary *_fileKindStatistics;	//dictionary: kind name -> FileKindStatistic
	NSMutableDictionary *_viewOptions;
	FileTypeColors *_kindColors;
	
	//these variables are used during the initial directory scan
	LoadingPanelController *_progressController;
	NSMutableArray *_directoryStack;
    DirectoryScanner *_activeScanner;
    NSArray *_scanErrors;
    NSArray *_scanSkippedPaths;
    NSMutableDictionary *_lazyKindItems;
    NSMutableDictionary *_lazyKindItemsByKind;
    NSSet *_lazyAllKindItems;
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

- (BOOL) itemIsNode: (FSItem*) item; //helper method; returns YES/NO for packages depending on the showPackageContents-Flag

- (FSItem*) rootItem;

- (BOOL) moveItemToTrash: (FSItem*) item error:(NSError **)error;//will post a "FSItemsChangedNotification"

// Performs only the file system operation; safe to call from a background thread.
// On success, *newFileInTrash is retained (+1) if the item was moved to a trash folder.
+ (BOOL) moveItemAtURLToTrash: (NSURL*) itemURL
                 resultingURL: (NSURL* _Nullable * _Nullable) newFileInTrash
                       error: (NSError* _Nullable * _Nullable) error;

// Updates the data model after a successful file system operation; call on the main thread.
// Will post a "FSItemsChangedNotification".
- (void) itemMovedToTrash: (FSItem*) item
              originalURL: (NSURL*) originalURL
           resultingURL: (NSURL* _Nullable) newFileInTrash;

// Batch variant for successful filesystem operations; newFileURLs contains NSURL or NSNull per item.
- (void) itemsMovedToTrash: (NSArray *) items resultingURLs: (NSArray *) newFileURLs;

- (void) refreshItem: (FSItem*) item;//will post a "FSItemsChangedNotification"

- (FSItem*) zoomedItem;
- (void) zoomIntoItem: (FSItem*) item; //will post a "ZoomedItemChangedNotification"
- (void) zoomOutToItem: (FSItem*) item;
- (void) zoomOutOneStep;
- (NSArray*) zoomStack;

- (FSItem*) selectedItem;
- (void) setSelectedItem: (FSItem*) item; //will post a "GlobalSelectionChangedNotification"

- (FileKindStatistic*) kindStatisticForItem: (FSItem*) item;
- (FileKindStatistic*) kindStatisticForKind: (NSString*) kindName;
- (NSDictionary*) kindStatistics;
- (NSSet *) itemsForKind: (NSString *) kindName;
- (NSSet *) allItemsForKindStatistics;

- (FileTypeColors*) fileTypeColors;

- (void) refreshFileKindStatistics;

- (NSArray *) scanErrors;
- (NSUInteger) scanErrorCount;
- (NSUInteger) scanSkippedCount;
- (NSArray *) scanSkippedPaths;

@end

/* keys for Key Value Observing (KVO) */
extern NSString *DocKeySelectedItem;

/* FileSystemDoc Notifications */
extern NSString *GlobalSelectionChangedNotification; //userInfo contains new and old selection
extern NSString *ZoomedItemChangedNotification; //userInfo contains new and old zoomed item
extern NSString *FSItemsChangedNotification; //some items are modified, deleted or added; userInfo is nil
extern NSString *ViewOptionChangedNotification; //the name of the changed option is stored in userInfo for key ChangedViewOption (see next line)
extern NSString *ChangedViewOption;
extern NSString *NewItem;
extern NSString *OldItem;
extern NSString *ScanErrorsChangedNotification;

// Tracks cancellation of an initial document load so the document controller
// can suppress error alerts for user-requested cancellation.
BOOL DIXConsumeCancelledOpenFlag(void);
void DIXClearCancelledOpenFlag(void);
