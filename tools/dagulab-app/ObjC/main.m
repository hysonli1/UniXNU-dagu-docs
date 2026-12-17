/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/*
 * DaguLab App-0 — one-shot native iPadOS 17 UIKit probe (arm64, ad-hoc, 4 KiB pages).
 *
 * This app exists to answer four questions on a real iPad, and nothing else:
 *   1. does a signed MH_EXECUTE bundle in the owner trust cache get a home-screen icon and
 *      launch without crashing (arm64 + 4 KiB code pages + no-container entitlement)?
 *   2. is sysctlbyname("kern.hw_mon_read") allowed for that process, and when it is not,
 *      what is the exact errno (shown verbatim) and does the HTTP :8766 fallback work?
 *   3. do the native CoreMotion frameworks (CMMotionManager / CMAltimeter) deliver samples?
 *   4. does UIScreen.brightness read and write?
 *
 * main.m is only the entry point: the delegate and the whole UI live in DLProbeApp.m.
 * Build: scripts/dagu/userland/dagulab-app-userland.py -- the only writer of this product.
 */
#import <UIKit/UIKit.h>

#import "DLProbeApp.h"

int main(int argc, char *argv[])
{
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([DLProbeApp class]));
    }
}
