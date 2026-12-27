//
//  MyDocumentController.m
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

#import "MyDocumentController.h"
#import "DrivesPanelController.h"
#import "Preferences.h"
#import "PrefsPanelController.h"
#import "FileSystemDoc.h"
#import "AppController.h"
#import "ScanSettings.h"
#import "RecentLocations.h"
#import "DIXScanStore.h"

//global variable which enables/disables logging
BOOL g_EnableLogging;

//============ implementation MyDocumentController ==========================================================

@implementation MyDocumentController

- (void) dealloc
{
    [[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: EnableLogging]];
    [super dealloc];
}

- (NSInteger) runModalOpenPanel: (NSOpenPanel*) openPanel forTypes: (NSArray*) extensions
{
    //we want the user to choose a directory (including packages)
    [openPanel setCanChooseDirectories: YES];
    [openPanel setCanChooseFiles: NO];
    [openPanel setTreatsFilePackagesAsDirectories: YES];
	
//	if ( ![[DrivesPanelController sharedController] panelIsVisible] )
	{
		//volumes panel isn't (yet) loaded, so show the open panel the normal way (as a modal window)
		return [openPanel runModal];
	}
/*	else
	{
		//the volumes panel is loaded, so display the open panel as a nice sheet
		
		[openPanel beginSheetForDirectory: nil
									 file: nil
						   modalForWindow: [[DrivesPanelController sharedController] panel]
							modalDelegate: self
						   didEndSelector: @selector(openPanelDidEnd:returnCode:contextInfo:)
							  contextInfo: nil];
		
		//we will be called back after the sheet is closed, so return "Cancel" for now
		return NSCancelButton;
	}
	*/
}

- (void) openPanelDidEnd:(NSOpenPanel *)sheet returnCode:(int)returnCode contextInfo:(void *)contextInfo
{
	if ( returnCode == NSModalResponseOK )
	{
		//open selected folders
		for ( NSURL *fileURL in [sheet URLs] )
		{
			//defer it till the next loop cycle to let the sheet closes itself first
			[[NSRunLoop currentRunLoop] performSelector:@selector(openDocumentWithContentsOfFile:)
												 target: self
                                               argument: [fileURL path]
												  order: 1
												  modes: [NSArray arrayWithObject: NSDefaultRunLoopMode]];
		}
	}
}

- (void) openDocumentWithContentsOfFile: (NSString*) fileName
{
	NSURL *fileURL = [NSURL fileURLWithPath: fileName];
    DIXClearCancelledOpenFlag();
	[self openDocumentWithContentsOfURL: fileURL display: YES completionHandler:^(NSDocument *document, BOOL documentWasAlreadyOpen, NSError *error) {
        BOOL cancelled = DIXConsumeCancelledOpenFlag();
		if ( error != nil && !cancelled )
			[self presentError: error];
	}];
}

- (BOOL) applicationShouldOpenUntitledFile: (NSApplication*) sender
{
    //we don't want any untitled document as we need an existing folder
    return NO;
}

- (id)makeDocumentWithContentsOfFile:(NSString *)fileName ofType:(NSString *)docType
{
	//check whether "fileName" is a folder
	BOOL isDir = NO;
	if ( [[NSFileManager defaultManager] fileExistsAtPath: fileName isDirectory: &isDir] && isDir )
		return [super makeDocumentWithContentsOfFile:fileName ofType: @"Folder"];
	
	return nil;
}

//"Open..." menu handler
- (IBAction)openDocument:(id)sender
{
	//we implement this method by ourself, so we can avoid that stupid message "document couldn't be opened"
	//in the case the user canceled the opening
	NSArray<NSURL *> *fileNames = [self URLsFromRunningOpenPanel];
	
	if ( fileNames == nil )
		return; //cancel pressed in open panel
	
	for ( NSURL *dir in fileNames )
	{
		[self openDocumentWithContentsOfFile: [dir path] display: YES];
	}
}

+ (void)restoreWindowWithIdentifier:(NSUserInterfaceItemIdentifier)identifier
                              state:(NSCoder *)state
                  completionHandler:(void (^)(NSWindow *, NSError *))completionHandler
{
    // prevent any window, which was open when quitting the app last time, to be re-opened now at the next lauch
    // (see https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/DocBasedAppProgrammingGuideForOSX/StandardBehaviors/StandardBehaviors.html#//apple_ref/doc/uid/TP40011179-CH5-SW4
    // Document-Based App Programming Guide for Mac/Core App Behaviors/Windows Are Restored Automatically)
    completionHandler(nil, nil);
}

//Application's delegate; called if file from recent list is selected
- (BOOL) application: (NSApplication*) theApp openFile: (NSString*) fileName
{
	//if "fileName" doesn't exist or isn't a folder, return NO so that it is removed from the recent list
	NSDictionary *attribs = [[NSFileManager defaultManager] attributesOfItemAtPath: fileName error:nil];
    if ( attribs == nil || ![[attribs fileType] isEqualToString: NSFileTypeDirectory] )
		return NO;

	[self openDocumentWithContentsOfFile: fileName];
	
	//return TRUE to avoid nasty message if user canceled loading
	return TRUE;
}

- (NSString *)typeFromFileExtension:(NSString *)fileExtensionOrHFSFileType
{
	OSType type = NSHFSTypeCodeFromFileType(fileExtensionOrHFSFileType);
	if ( type == 0 )
		return @"Folder";
	else	
		return [super typeFromFileExtension: fileExtensionOrHFSFileType];
}

- (IBAction) showPreferencesPanel: (id) sender
{
	[[PrefsPanelController sharedPreferenceController] showPreferencesPanel];
	//[[OAPreferenceController sharedPreferenceController] showPreferencesPanel: self];
}

- (IBAction) gotoHomepage: (id) sender
{
	[[NSWorkspace sharedWorkspace] openURL: [NSURL URLWithString: @"http://www.derlien.com"]];
}

- (IBAction) closeDonationPanel: (id) sender;
{
	[_donationPanel close]; //will release itself
	_donationPanel = nil;
}


#pragma mark --------app notifications-----------------

- (void) applicationWillFinishLaunching: (NSNotification*) notification
{
    //verify that our custom DocumentController is in use 
    NSAssert( [[NSDocumentController sharedDocumentController] isKindOfClass: [MyDocumentController class]], @"the shared DocumentController is not our custom class!" );
    
    //@@test
    //[[OAController sharedController] applicationWillFinishLaunching:notification];
	
	DIXRegisterDefaultPreferences();
	g_EnableLogging = [[NSUserDefaults standardUserDefaults] boolForKey: EnableLogging];
    
	//show the drives panel before "applicationDidFinishLaunching" so the panel is visible before the first document is loaded
	//(e.g. through drag&drop)
	[[DrivesPanelController sharedController] showPanel];

    // Ask before deleting stored scan databases. Runs before any launch-time
    // open-document event, so Clean can never hit a scan that is in use.
    [self promptToCleanStoredScanDatabases];
    
    [ScanSettings installPresetsMenuInMainMenu: [NSApp mainMenu] target: self action: @selector(scanPreset:)];
    [RecentLocations installMenuInMainMenu: [NSApp mainMenu] target: self openAction: @selector(scanPreset:) clearAction: @selector(clearRecentLocations:)];
    [self installQuickActionMenuItemsInMainMenu: [NSApp mainMenu]];
    NSNotificationCenter *wsCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
    for ( NSString *name in @[ NSWorkspaceDidMountNotification, NSWorkspaceDidUnmountNotification, NSWorkspaceDidRenameVolumeNotification ] )
        [wsCenter addObserver: self selector: @selector(volumesDidChange:) name: name object: nil];
    [[NSNotificationCenter defaultCenter] addObserver: self selector: @selector(recentLocationsChanged:) name: DIXRecentLocationsChangedNotification object: nil];
    [[NSUserDefaultsController sharedUserDefaultsController] addObserver: self
                                                              forKeyPath: [@"values." stringByAppendingString: EnableLogging]
                                                                 options: 0
                                                                 context: EnableLogging];
}

- (void) promptToCleanStoredScanDatabases
{
    if ( DIXIsRunningUnderXCTest() )
        return;
    DIXHandleStartupCleanupPrompt( ^BOOL(DIXScanDataSummary summary, NSString *root) {
        NSByteCountFormatter *fmt = [[[NSByteCountFormatter alloc] init] autorelease];
        fmt.countStyle = NSByteCountFormatterCountStyleFile;
        NSString *size = [fmt stringFromByteCount: (long long)summary.totalBytes];
        NSString *info = [NSString stringWithFormat:
            NSLocalizedString(@"%@ of scan data (%lu scan folders) is stored in %@. Keep it so tools such as AI agents can query the latest scan at latest.sqlite, or clean it now.", @""),
            size, (unsigned long)summary.scanCount, root];
        NSAlert *alert = [[[NSAlert alloc] init] autorelease];
        alert.messageText = NSLocalizedString(@"Clean stored scan databases?", @"");
        alert.informativeText = info;
        [alert addButtonWithTitle: NSLocalizedString(@"Keep", @"")];
        [alert addButtonWithTitle: NSLocalizedString(@"Clean", @"")];
        // Escape must always mean Keep. NSAlert only binds Escape automatically
        // to a button titled "Cancel", so swallow Escape and abort the modal
        // session; anything other than the Clean button returns Keep.
        __block BOOL escapePressed = NO;
        id monitor = [NSEvent addLocalMonitorForEventsMatchingMask: NSEventMaskKeyDown
                                                           handler: ^NSEvent *(NSEvent *event) {
            if ( DIXCleanupPromptEscapeKey( [event keyCode] ) )
            {
                escapePressed = YES;
                [NSApp abortModal];
                return nil;
            }
            return event;
        }];
        NSModalResponse response = [alert runModal];
        [NSEvent removeMonitor: monitor];
        if ( escapePressed )
            return NO;
        return response == NSAlertSecondButtonReturn;
    }, ^{
        DIXCleanScanDatabases();
    });
}

- (void) observeValueForKeyPath: (NSString *) keyPath ofObject: (id) object change: (NSDictionary *) change context: (void *) context
{
    if ( context == EnableLogging )
    {
        g_EnableLogging = [[NSUserDefaults standardUserDefaults] boolForKey: EnableLogging];
        return;
    }
    [super observeValueForKeyPath: keyPath ofObject: object change: change context: context];
}

- (void) volumesDidChange: (NSNotification *) notification
{
    [ScanSettings installPresetsMenuInMainMenu: [NSApp mainMenu] target: self action: @selector(scanPreset:)];
}

- (void) recentLocationsChanged: (NSNotification *) notification
{
    [RecentLocations installMenuInMainMenu: [NSApp mainMenu] target: self openAction: @selector(scanPreset:) clearAction: @selector(clearRecentLocations:)];
}

- (void) installZoomKeyEquivalentsInMenu: (NSMenu *) menu
{
    for ( NSMenuItem *item in [menu itemArray] )
    {
        SEL action = [item action];
        if ( action == @selector(zoomIn:) )
        {
            [item setKeyEquivalent: @"+"];
            [item setKeyEquivalentModifierMask: NSEventModifierFlagCommand];
        }
        else if ( action == @selector(zoomOut:) )
        {
            [item setKeyEquivalent: @"-"];
            [item setKeyEquivalentModifierMask: NSEventModifierFlagCommand];
        }
        else if ( action == @selector(selectParentItem:) )
        {
            [item setKeyEquivalent: [NSString stringWithFormat: @"%C", (unichar)NSUpArrowFunctionKey]];
            [item setKeyEquivalentModifierMask: NSEventModifierFlagCommand];
        }
        if ( [item hasSubmenu] )
            [self installZoomKeyEquivalentsInMenu: [item submenu]];
    }
}

static void DIXHideMenuItemWithAction(NSMenu *menu, SEL action)
{
    for ( NSMenuItem *item in [menu itemArray] )
    {
        if ( [item action] == action )
            [item setHidden: YES];
        if ( [item hasSubmenu] )
            DIXHideMenuItemWithAction( [item submenu], action );
    }
}

- (void) installQuickActionMenuItemsInMainMenu: (NSMenu *) mainMenu
{
    [self installZoomKeyEquivalentsInMenu: mainMenu];
    DIXHideMenuItemWithAction( mainMenu, @selector(ignoreCreatorCode:) );
    NSMenu *editMenu = nil;
    NSMenu *fileMenu = nil;
    for ( NSMenuItem *item in [mainMenu itemArray] )
    {
        NSMenu *submenu = [item submenu];
        for ( NSMenuItem *candidate in [submenu itemArray] )
        {
            if ( [candidate action] == @selector(copy:) )
                editMenu = submenu;
            if ( [candidate action] == @selector(openDocument:) )
                fileMenu = submenu;
        }
    }
    if ( editMenu != nil && [editMenu itemWithTitle: NSLocalizedString(@"Copy Path", @"")] == nil )
    {
        [editMenu addItem: [NSMenuItem separatorItem]];
        NSMenuItem *copyPath = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Copy Path", @"") action: @selector(copyPath:) keyEquivalent: @""];
        [copyPath setTarget: nil];
        [editMenu addItem: copyPath];
        [copyPath release];
        NSMenuItem *copyInfo = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Copy File Info", @"") action: @selector(copyFileInfo:) keyEquivalent: @""];
        [copyInfo setTarget: nil];
        [editMenu addItem: copyInfo];
        [copyInfo release];
    }
    if ( fileMenu != nil && [fileMenu itemWithTitle: NSLocalizedString(@"Quick Look", @"")] == nil )
    {
        NSMenuItem *quickLook = [[NSMenuItem alloc] initWithTitle: NSLocalizedString(@"Quick Look", @"") action: @selector(quickLookSelectedItem:) keyEquivalent: @"y"];
        [quickLook setTarget: nil];
        NSInteger insertIndex = [fileMenu numberOfItems];
        NSMenuItem *recent = [fileMenu itemWithTitle: NSLocalizedString(@"Recent Locations", @"")];
        if ( recent != nil )
            insertIndex = [fileMenu indexOfItem: recent];
        [fileMenu insertItem: quickLook atIndex: insertIndex];
        [quickLook release];
    }
}

- (IBAction) clearRecentLocations: (id) sender
{
    [RecentLocations clearRecentLocations];
}

- (IBAction) scanPreset: (id) sender
{
    NSString *path = [sender representedObject];
    if ( [path length] == 0 )
        return;
    BOOL isDirectory = NO;
    if ( ![[NSFileManager defaultManager] fileExistsAtPath: path isDirectory: &isDirectory] || !isDirectory )
    {
        NSAlert *alert = [[[NSAlert alloc] init] autorelease];
        alert.messageText = [NSString stringWithFormat: NSLocalizedString(@"\"%@\" cannot be scanned.", @""), path];
        alert.informativeText = NSLocalizedString(@"The folder or volume does not exist or is not a folder.", @"");
        [alert addButtonWithTitle: NSLocalizedString(@"OK", @"")];
        [alert runModal];
        return;
    }
    [self openDocumentWithContentsOfFile: path display: YES];
}

- (IBAction) editScanExclusions: (id) sender
{
    [PrefsPanelController presentScanExclusionsEditor];
}

- (void) applicationDidFinishLaunching:(NSNotification *)notification
{
    //@@test
    //[[OAController sharedController] applicationDidFinishLaunching:notification];

    //show donate message
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey: DontShowDonationMessage] )
	{
		[NSBundle loadNibNamed: @"DonationPanel" owner:self];
		[_donationPanel setWorksWhenModal: YES];
	}
	
//	DIXFinderCMInstaller *installer = [DIXFinderCMInstaller installer];
//	if ( ![installer isInstalled] )
//		[installer installToDomain: kUserDomain];
}

#pragma mark -----------------NSMenu delegates-----------------------

- (void) menuNeedsUpdate: (NSMenu*) zoomStackMenu
{
	OBPRECONDITION( _zoomStackMenu == zoomStackMenu );
	
	FileSystemDoc *doc = [self currentDocument];
	NSArray *zoomStack = [doc zoomStack];
	
	//thanks to ObjC, [zoomStack count] will evaluate to 0 if there is no current doc
	unsigned i;
	for ( i = 0; i < [zoomStack count]; i++ )
	{
		DIXNodeSnapshot *snapshot = nil;
		if ( i == 0 )
			snapshot = [doc rootItem];
		else
			snapshot = [zoomStack objectAtIndex: i-1];
		
		if ( i >= ((unsigned) [zoomStackMenu numberOfItems]) )
			[zoomStackMenu addItem: [[[NSMenuItem alloc] init] autorelease]];
		
		NSMenuItem *menuItem = [zoomStackMenu itemAtIndex: i];
		
		[menuItem setTitle: [snapshot displayName]];
		if ( i > 0 ) //no tooltip for first item as the tooltip is the same as the title
			[menuItem setToolTip: [snapshot displayPath]];
		[menuItem setImage: [snapshot iconWithSize: 16]];
		[menuItem setRepresentedObject: snapshot];
		[menuItem setTarget: nil];
		[menuItem setAction: @selector(zoomOutTo:)];
	}
	
	//remove any supernumerary menu items
	while ( ((unsigned) [zoomStackMenu numberOfItems]) > [zoomStack count] )
		[zoomStackMenu removeItemAtIndex: [zoomStackMenu numberOfItems] -1];
}

@end

