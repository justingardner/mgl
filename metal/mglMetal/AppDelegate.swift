//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
//
//  AppDelegate.swift
//  mglMetal
//
//  Created by justin gardner on 12/28/2019.
//  Copyright © 2019 GRU. All rights reserved.
//
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Include section
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
import Cocoa

// Launched with -mglHidden: the window is invisible and the app stays in the background,
// for offscreen work such as reconstructing a recorded stimulus or grabbing frames.
// The renderer then runs on a timer rather than the display, so a hidden app does not
// show stimuli with display timing.
let mglLaunchedHidden = CommandLine.arguments.contains("-mglHidden")

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Main Application
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate {

    // We want mglMetal to stay responsive and not go on "app nap".
    // https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/PrioritizeWorkAtTheAppLevel.html
    let preventAppNap = ProcessInfo.processInfo.beginActivity(
        options: .userInitiated,
        reason: "Responding to incoming commands")

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A hidden app has no Dock icon or menu bar and does not take focus.
        if mglLaunchedHidden { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Insert code here to initialize your application
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        // Insert code here to tear down your application
    }
}
