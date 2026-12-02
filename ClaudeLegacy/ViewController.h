//
//  ViewController.h
//  ClaudeLegacy
//
//  Created by user on 3/9/26.
//

#import <UIKit/UIKit.h>

@interface ViewController : UIViewController

/// Runs a Home Screen quick action ("new-chat", "recents" or "tools").
- (void)performShortcut:(NSString *)type;

@end
