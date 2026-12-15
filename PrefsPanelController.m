//
//  PrefsPanelController.m
//  Disk Inventory X
//
//  Created by Tjark Derlien on 28.11.04.
//
//  Copyright (C) 2004 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

#import "PrefsPanelController.h"
#import "Preferences.h"
#import "ScanSettings.h"

static NSMutableArray *g_clientRecords = nil;

@interface PrefsPanelController(Private)
- (void) buildPreferencesWindow;
- (NSButton *) addCheckBoxForTitle: (NSString *) title key: (NSString *) key toStack: (NSStackView *) stack;
@end

@implementation PrefsPanelController

+ (PrefsPanelController*) sharedPreferenceController
{
	static PrefsPanelController *sharedPreferenceController = nil;
	
	if (sharedPreferenceController == nil)
		sharedPreferenceController = [[self alloc] init];

	return sharedPreferenceController;
}

+ (void)registerItemName:(NSString *)itemName bundle:(NSBundle *)bundle description:(NSDictionary *)description
{
    if ( g_clientRecords == nil )
        g_clientRecords = [[NSMutableArray alloc] init];
    
    NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary: description];
    [record setObject: itemName forKey: @"itemName"];
    [g_clientRecords addObject: record];
}

+ (NSArray *) allClientRecords
{
    return g_clientRecords ? g_clientRecords : [NSArray array];
}

- (id) init
{
    self = [super init];
    if ( self != nil )
        [self buildPreferencesWindow];
    return self;
}

- (void) buildPreferencesWindow
{
    NSRect frame = NSMakeRect(0, 0, 460, 520);
    NSPanel *panel = [[NSPanel alloc] initWithContentRect: frame
                                                styleMask: (NSTitledWindowMask | NSClosableWindowMask | NSUtilityWindowMask)
                                                  backing: NSBackingStoreBuffered
                                                    defer: NO];
    [panel setTitle: NSLocalizedString(@"Preferences", @"")];
    [panel setReleasedWhenClosed: NO];
    [panel center];
    [panel setAccessibilityLabel: NSLocalizedString(@"Preferences", @"")];
    [panel setAccessibilityHelp: NSLocalizedString(@"Changes take effect immediately for open windows.", @"")];
    [panel setAutorecalculatesKeyViewLoop: YES];
    [self setWindow: panel];
    [panel release];

    NSStackView *stack = [[NSStackView alloc] initWithFrame: NSMakeRect(20, 20, 420, 480)];
    [stack setOrientation: NSUserInterfaceLayoutOrientationVertical];
    [stack setAlignment: NSLayoutAttributeLeading];
    [stack setSpacing: 6.0];
    [stack setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
    [[panel contentView] addSubview: stack];

    NSArray *items = @[
        @[ NSLocalizedString(@"Animate folder zooming", @""), AnimatedZooming ],
        @[ NSLocalizedString(@"Show free space in treemap", @""), ShowFreeSpace ],
        @[ NSLocalizedString(@"Show other space in treemap", @""), ShowOtherSpace ],
        @[ NSLocalizedString(@"Split main window horizontally", @""), SplitWindowHorizontally ],
        @[ NSLocalizedString(@"Show package contents", @""), ShowPackageContents ],
        @[ NSLocalizedString(@"Show physical file sizes", @""), ShowPhysicalFileSize ],
        @[ NSLocalizedString(@"Ignore creator code when determining file kinds", @""), IgnoreCreatorCode ],
        @[ NSLocalizedString(@"Use small font in Files view", @""), UseSmallFontInFilesView ],
        @[ NSLocalizedString(@"Use small font in kind statistics", @""), UseSmallFontInKindStatistic ],
        @[ NSLocalizedString(@"Use small font in selection list", @""), UseSmallFontInSelectionList ],
        @[ NSLocalizedString(@"Share kind colors between documents", @""), ShareKindColors ],
        @[ NSLocalizedString(@"Enable logging", @""), EnableLogging ]
    ];
    for ( NSArray *item in items )
    {
        NSButton *button = [self addCheckBoxForTitle: [item objectAtIndex: 0] key: [item objectAtIndex: 1] toStack: stack];
        if ( _firstPreferenceButton == nil )
            _firstPreferenceButton = button;
    }

    NSButton *exclusionsButton = [[NSButton alloc] initWithFrame: NSMakeRect(0, 0, 200, 28)];
    [exclusionsButton setTitle: NSLocalizedString(@"Edit Scan Exclusions...", @"")];
    [exclusionsButton setBezelStyle: NSBezelStyleRounded];
    [exclusionsButton setTarget: self];
    [exclusionsButton setAction: @selector(editScanExclusions:)];
    [exclusionsButton setAccessibilityLabel: NSLocalizedString(@"Edit scan exclusions", @"")];
    [stack addView: exclusionsButton inGravity: NSStackViewGravityTop];
    [exclusionsButton release];

    NSButton *restoreButton = [[NSButton alloc] initWithFrame: NSMakeRect(0, 0, 200, 28)];
    [restoreButton setTitle: NSLocalizedString(@"Restore Default Preferences", @"")];
    [restoreButton setBezelStyle: NSBezelStyleRounded];
    [restoreButton setTarget: self];
    [restoreButton setAction: @selector(restoreDefaultPreferences:)];
    [restoreButton setAccessibilityLabel: NSLocalizedString(@"Restore default preferences", @"")];
    [stack addView: restoreButton inGravity: NSStackViewGravityTop];
    [restoreButton release];
    [stack release];
    [panel recalculateKeyViewLoop];
}

- (NSButton *) addCheckBoxForTitle: (NSString *) title key: (NSString *) key toStack: (NSStackView *) stack
{
    NSButton *button = [[NSButton alloc] initWithFrame: NSMakeRect(0, 0, 410, 22)];
    [button setButtonType: NSSwitchButton];
    [button setTitle: title];
    [button setFont: [NSFont systemFontOfSize: 12.0]];
    [button setAccessibilityLabel: title];
    [button setAccessibilityHelp: NSLocalizedString(@"Changes take effect immediately for open windows.", @"")];
    NSUserDefaultsController *controller = [NSUserDefaultsController sharedUserDefaultsController];
    [button bind: NSValueBinding
        toObject: controller
     withKeyPath: [@"values." stringByAppendingString: key]
         options: nil];
    [stack addView: button inGravity: NSStackViewGravityTop];
    [button release];
    return button;
}

- (void) showPreferencesPanel
{
    if ( [self window] == nil )
        [self buildPreferencesWindow];
    [self showWindow: nil];
    [[self window] makeKeyAndOrderFront: nil];
    if ( _firstPreferenceButton != nil )
        [[self window] makeFirstResponder: _firstPreferenceButton];
}

- (void) showPreferencesPanel: (id) sender
{
    [self showPreferencesPanel];
}

- (IBAction) restoreDefaultPreferences: (id) sender
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *keys = @[ AnimatedZooming, DontShowDonationMessage, DontShowPrivacyWarningMessage,
                       EnableLogging, IgnoreCreatorCode, ShareKindColors, ShowFreeSpace,
                       ShowOtherSpace, ShowPackageContents, ShowPhysicalFileSize,
                       SplitWindowHorizontally, UseSmallFontInFilesView,
                       UseSmallFontInKindStatistic, UseSmallFontInSelectionList ];
    for ( NSString *key in keys )
        [defaults removeObjectForKey: key];
    DIXRegisterDefaultPreferences();
    [ScanSettings setExcludedPatterns: [ScanSettings defaultExcludedPatterns]];
    [[NSUserDefaultsController sharedUserDefaultsController] revert: nil];
}

- (IBAction) editScanExclusions: (id) sender
{
    NSAlert *alert = [[[NSAlert alloc] init] autorelease];
    alert.messageText = NSLocalizedString(@"Scan Exclusions", @"");
    alert.informativeText = NSLocalizedString(@"One pattern per line. Use absolute paths, tilde paths, names, or wildcards such as *.log.", @"");
    [alert addButtonWithTitle: NSLocalizedString(@"Save", @"")];
    [alert addButtonWithTitle: NSLocalizedString(@"Cancel", @"")];
    [alert addButtonWithTitle: NSLocalizedString(@"Reset Defaults", @"")];

    NSScrollView *scrollView = [[NSScrollView alloc] initWithFrame: NSMakeRect(0, 0, 380, 150)];
    [scrollView setHasVerticalScroller: YES];
    NSTextView *textView = [[NSTextView alloc] initWithFrame: NSMakeRect(0, 0, 380, 150)];
    [textView setFont: [NSFont systemFontOfSize: 12.0]];
    [textView setString: [[ScanSettings excludedPatterns] componentsJoinedByString: @"\n"]];
    [textView setAccessibilityLabel: NSLocalizedString(@"Scan Exclusions", @"")];
    [textView setAccessibilityHelp: NSLocalizedString(@"One pattern per line. Use absolute paths, tilde paths, names, or wildcards such as *.log.", @"")];
    [scrollView setDocumentView: textView];
    [alert setAccessoryView: scrollView];
    [scrollView release];
    NSString *editedText = [[textView string] copy];
    [textView release];
    NSModalResponse response = [alert runModal];
    if ( response == NSAlertFirstButtonReturn )
        [ScanSettings setExcludedPatterns: [editedText componentsSeparatedByCharactersInSet: [NSCharacterSet newlineCharacterSet]]];
    else if ( response == NSAlertThirdButtonReturn )
        [ScanSettings setExcludedPatterns: [ScanSettings defaultExcludedPatterns]];
    [editedText release];
}

@end
