//
//  AppsForItem.m
//  Disk Inventory X new
//
//  Created by Tjark Derlien on 20.01.06.
//
//  Copyright (C) 2006,2019 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

#import "AppsForItem.h"
#import "NSURL-Extensions.h"
#import <dispatch/dispatch.h>

NSString * const AppsForItemCacheDidUpdateNotification = @"AppsForItemCacheDidUpdate";

static NSCache *gAppsInstanceCache = nil;
static NSCache *gAppsResultCache = nil;
static NSOperationQueue *gAppsLookupQueue = nil;
static NSMutableSet *gAppsPendingKeys = nil;

@interface AppsForItem ()

+ (NSString *) cacheKeyForURL: (NSURL *) url;
+ (NSDictionary *) performLookupForURL: (NSURL *) url;
+ (void) scheduleLookupForURL: (NSURL *) url key: (NSString *) key;
+ (BOOL) appURLIsUsable: (NSURL *) appURL;
+ (NSArray<NSURL*>*) applicationURLsForItemURL: (NSURL*) inItemURL;

@end

@implementation AppsForItem

+ (void) initialize
{
    if ( self == [AppsForItem class] )
    {
        gAppsInstanceCache = [[NSCache alloc] init];
        [gAppsInstanceCache setCountLimit: 256];
        gAppsResultCache = [[NSCache alloc] init];
        [gAppsResultCache setCountLimit: 256];
        gAppsLookupQueue = [[NSOperationQueue alloc] init];
        [gAppsLookupQueue setMaxConcurrentOperationCount: 2];
        [gAppsLookupQueue setName: @"com.derlien.DiskInventoryX.apps-lookup"];
        gAppsPendingKeys = [[NSMutableSet alloc] init];
    }
}

+ (void) resetCacheForTesting
{
    [gAppsInstanceCache removeAllObjects];
    [gAppsResultCache removeAllObjects];
    @synchronized( gAppsPendingKeys )
    {
        [gAppsPendingKeys removeAllObjects];
    }
}

+ (id) appsForItemURL: (NSURL*) url
{
    return [self appsForItemURL: url cacheKeyHint: nil];
}

+ (id) appsForItemURL: (NSURL*) url cacheKeyHint: (NSString*) hint
{
    if ( url == nil )
        return nil;
    NSString *key = [hint length] > 0 ? [hint copy] : [[self cacheKeyForURL: url] copy];
    if ( key != nil )
    {
        AppsForItem *cached = [gAppsInstanceCache objectForKey: key];
        if ( cached != nil )
        {
            [key release];
            return cached;
        }
    }
    AppsForItem *appsForFile = [[[self alloc] initWithItemURL: url] autorelease];
    if ( key != nil )
    {
        [appsForFile->_cacheKey release];
        appsForFile->_cacheKey = key;
        [gAppsInstanceCache setObject: appsForFile forKey: key];
    }
    return appsForFile;
}

- (id) initWithItemURL: (NSURL*) url
{
	self = [super init];
	if ( self != nil )
	{
		_itemURL = [url retain];
        _cacheKey = [[AppsForItem cacheKeyForURL: url] copy];
	}
	return self;
}

- (void) dealloc
{
    [_cacheKey release];
	[_itemURL release];
	[super dealloc];
}

- (NSDictionary *) cachedResult
{
    if ( _cacheKey == nil )
        return nil;
    return [gAppsResultCache objectForKey: _cacheKey];
}

- (void) ensureLookupStarted
{
    NSDictionary *result = [self cachedResult];
    if ( result == nil && _cacheKey != nil )
        [AppsForItem scheduleLookupForURL: _itemURL key: _cacheKey];
}

- (NSURL*) defaultAppURL //may return nil
{
    [self ensureLookupStarted];
    NSDictionary *result = [self cachedResult];
    if ( result == nil )
        return nil;
    id value = [result objectForKey: @"default"];
    return (value == [NSNull null]) ? nil : value;
}

- (NSArray<NSURL*>*) additionalAppURLs //may return empty array (but never nil)
{
    [self ensureLookupStarted];
    NSDictionary *result = [self cachedResult];
    if ( result == nil )
        return @[];
    NSArray *apps = [result objectForKey: @"additional"];
    return apps != nil ? apps : @[];
}

- (NSURL*) itemURL
{
	return _itemURL;
}

- (void) openItemWithAppURL: (NSURL*) appURL
{
	[[self class] openItemURL: [self itemURL] withAppURL: appURL];
}

+ (void) openItemURL: (NSURL*) itemURL withAppURL: (NSURL*) appURL
{
    if ( itemURL == nil || appURL == nil )
        return;
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    [[NSWorkspace sharedWorkspace] openURLs: @[ itemURL ]
                      withApplicationAtURL: appURL
                             configuration: configuration
                         completionHandler: nil];
}

+ (NSString *) cacheKeyForURL: (NSURL *) url
{
    if ( url == nil )
        return nil;
    // Avoid resource-value I/O on the main thread: extension is a cheap stable key.
    NSString *ext = [[url pathExtension] lowercaseString];
    if ( [ext length] == 0 )
        ext = @"__no_extension__";
    return ext;
}

+ (BOOL) appURLIsUsable: (NSURL *) appURL
{
    if ( appURL == nil )
        return NO;
    NSString *name = [appURL getStringValue: NSURLNameKey];
    if ( [name length] == 0 )
        name = [[appURL path] lastPathComponent];
    if ( [name isEqualToString: @"Disk Inventory X.app"] || [name isEqualToString: @"Finder.app"] )
        return NO;
    return [appURL isFile] || [appURL isPackage];
}

+ (NSDictionary *) performLookupForURL: (NSURL *) url
{
    LSRolesMask roleMask = kLSRolesViewer | kLSRolesEditor;
    NSURL *copiedDefaultURL = (NSURL *)LSCopyDefaultApplicationURLForURL( (CFURLRef)url, roleMask, NULL );
    NSURL *defaultURL = nil;
    if ( copiedDefaultURL != nil )
    {
        if ( [self appURLIsUsable: copiedDefaultURL] )
            defaultURL = copiedDefaultURL;
        else
            [copiedDefaultURL release];
    }

    NSArray<NSURL *> *appURLs = [self applicationURLsForItemURL: url];
    NSMutableArray<NSURL *> *additional = [NSMutableArray array];
    for ( NSURL *appURL in appURLs )
    {
        if ( ![appURL isFileURL] )
            continue;
        if ( defaultURL != nil && [appURL isEqualToURL: defaultURL] )
            continue;
        if ( [self appURLIsUsable: appURL] )
            [additional addObject: appURL];
    }
    [additional sortUsingComparator: ^NSComparisonResult(NSURL *a, NSURL *b) {
        NSString *nameA = [a getStringValue: NSURLNameKey];
        if ( [nameA length] == 0 )
            nameA = [[a path] lastPathComponent];
        NSString *nameB = [b getStringValue: NSURLNameKey];
        if ( [nameB length] == 0 )
            nameB = [[b path] lastPathComponent];
        return [nameA caseInsensitiveCompare: nameB];
    }];

    NSDictionary *result = [NSDictionary dictionaryWithObjectsAndKeys:
                            defaultURL != nil ? (id)defaultURL : (id)[NSNull null], @"default",
                            additional, @"additional",
                            nil];
    [defaultURL release];
    return result;
}

+ (void) scheduleLookupForURL: (NSURL *) url key: (NSString *) key
{
    if ( url == nil || key == nil )
        return;
    @synchronized( gAppsPendingKeys )
    {
        if ( [gAppsPendingKeys containsObject: key] )
            return;
        if ( [gAppsPendingKeys count] >= 64 )
            return;
        [gAppsPendingKeys addObject: key];
    }
    NSURL *urlCopy = [url retain];
    NSString *keyCopy = [key copy];
    [gAppsLookupQueue addOperationWithBlock: ^{
        @autoreleasepool
        {
            NSDictionary *result = [[self performLookupForURL: urlCopy] retain];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ( result != nil )
                    [gAppsResultCache setObject: result forKey: keyCopy];
                @synchronized( gAppsPendingKeys )
                {
                    [gAppsPendingKeys removeObject: keyCopy];
                }
                [[NSNotificationCenter defaultCenter] postNotificationName: AppsForItemCacheDidUpdateNotification object: nil];
                [result release];
            });
        }
    }];
    [urlCopy release];
    [keyCopy release];
}

// get a list of apps that can open a document
// NOTE: this searches network volumes!!
+ (NSArray<NSURL*>*) applicationURLsForItemURL:(NSURL*)inItemURL;
{
    CFArrayRef outURLs = LSCopyApplicationURLsForURL( (CFURLRef) inItemURL, kLSRolesViewer | kLSRolesEditor );
    NSMutableArray *result = nil;
    if ( outURLs )
    {
        if ( [(id)outURLs isKindOfClass: [NSArray class]] )
        {
            result = [NSMutableArray arrayWithArray: (NSArray *)outURLs];
            for ( int i = (int)[result count] - 1; i >= 0; i-- )
            {
                NSURL *url = [result objectAtIndex: i];
                if ( [[[url path] pathExtension] caseInsensitiveCompare: @"exe"] == NSOrderedSame )
                    [result removeObjectAtIndex: i];
            }
        }
        CFRelease(outURLs);
    }
    return result;
}

@end
