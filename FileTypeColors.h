//
//  FileTypeColors.h
//  Disk Inventory X
//
//  Created by Tjark Derlien on Sun Oct 05 2003.
//
//  Copyright (C) 2003 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

//

#import <Foundation/Foundation.h>

@class DIXNodeSnapshot;

@interface FileTypeColors : NSObject {
    NSMutableDictionary *_colors;
    NSMutableArray *_predefinedColors;
}

+ (FileTypeColors*) instance;

- (NSColor *) colorForNode: (DIXNodeSnapshot*) node;
// Temporary snapshot-typed alias kept for callers migrated in parallel;
// remove once all controllers use colorForNode:.
- (NSColor *) colorForItem: (DIXNodeSnapshot*) item;
- (NSColor *) colorForKind: (NSString*) kind;

- (void) reset;

@end
