//
//  SceneDelegate.m
//  ClaudeLegacy
//
//  Created by user on 3/9/26.
//

#import "SceneDelegate.h"
#import "ViewController.h"

@implementation SceneDelegate

- (BOOL)handleShortcut:(UIApplicationShortcutItem *)item {
    UIViewController *root = self.window.rootViewController;
    if (item == nil || ![root isKindOfClass:ViewController.class]) {
        return NO;
    }
    [(ViewController *)root performShortcut:item.type];
    return YES;
}

- (void)scene:(UIScene *)scene
willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    [self handleShortcut:connectionOptions.shortcutItem];
}

- (void)windowScene:(UIWindowScene *)windowScene
performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem
  completionHandler:(void (^)(BOOL))completionHandler {
    completionHandler([self handleShortcut:shortcutItem]);
}

@end
