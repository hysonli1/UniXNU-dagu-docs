/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/*
 * DLProbeApp.h — DaguLab App-0 application delegate.
 *
 * The header exists so main.m can name the class (UIApplicationMain's principal class) and
 * so the linker cannot drop it: the class is referenced, not looked up by string.
 *
 * No nullability annotations on purpose. This header has exactly one consumer besides its own
 * .m, and the build runs with -Werror, where a missing/mismatched annotation pair is a hard
 * failure for no benefit on a probe app.
 */
#import <UIKit/UIKit.h>

@interface DLProbeApp : UIResponder <UIApplicationDelegate>

@property (nonatomic, strong) UIWindow *window;

@end
