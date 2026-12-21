//
//  mglFullscreenCommand.swift
//  mglMetal
//
//  Created by Benjamin Heasly on 1/3/24.
//  Copyright © 2024 GRU. All rights reserved.
//

import Foundation
import MetalKit
import OSLog

class mglFullscreenCommand : mglCommand {
    override func doNondrawingWork(
        logger: mglLogger,
        view: MTKView,
        depthStencilState: mglDepthStencilState,
        colorRenderingState: mglColorRenderingState,
        renderer: mglRenderer2,
        deg2metal: inout simd_float4x4,
        targetPresentationTimestamp: CFTimeInterval?
    ) -> Bool {
        guard let window = view.window else {
            logger.error(component: "mglFullscreenCommand", details: "Could not get window from view, skipping fullscreen command.")
            return false
        }

        if window.styleMask.contains(.fullScreen) {
            logger.info(component: "mglFullscreenCommand", details: " App is already fullscreen, skipping fullscreen command.")
        } else {
            // macOS does not make a window above the normal level fullscreen, so a shielded
            // window goes to the normal level for the transition (shielded again when it ends)
            if mglSetWindowLevelCommand.shielded { window.level = .normal }
            window.toggleFullScreen(nil)
            NSCursor.hide()
            mglDisplayCursorCommand.cursorHidden = true
        }
        return true
    }
}

//++//++//++//++//++//++//++//++//++//++//++//++//++//++//++//++
// command to set the window level. A shielded window is kept at
// the shielding level (the level macOS uses for captured displays),
// above other apps' windows, dialogs, notifications and the Dock, so
// that a pop-up can't cover the stimulus. Unshielded is the normal level.
//++//++//++//++//++//++//++//++//++//++//++//++//++//++//++//++
class mglSetWindowLevelCommand : mglCommand {
    // whether the window is shielded -- for the whole app, so that it
    // stays shielded when going fullscreen or windowed
    static var shielded = false
    // whether the fullscreen transition observers are set up
    private static var observingWindow = false

    // shield (1) or not (0)
    private let shield: UInt32

    init?(commandInterface: mglCommandInterface) {
        guard let shield = commandInterface.readUInt32() else {
            return nil
        }
        self.shield = shield
        super.init()
    }

    override func doNondrawingWork(
        logger: mglLogger,
        view: MTKView,
        depthStencilState: mglDepthStencilState,
        colorRenderingState: mglColorRenderingState,
        renderer: mglRenderer2,
        deg2metal: inout simd_float4x4,
        targetPresentationTimestamp: CFTimeInterval?
    ) -> Bool {
        guard let window = view.window else {
            logger.error(component: "mglSetWindowLevelCommand", details: "Could not get window from view, skipping window level command.")
            return false
        }
        mglSetWindowLevelCommand.shielded = shield != 0
        mglSetWindowLevelCommand.apply(window: window)
        logger.info(component: "mglSetWindowLevelCommand", details: "Window level set to \(mglSetWindowLevelCommand.shielded ? "shielding" : "normal") (\(window.level.rawValue))")
        return true
    }

    // ================================================================
    // Set the window's level from shielded. Fullscreen transitions
    // finish after the fullscreen command returns and can reset the
    // level, so it is set again whenever a transition finishes.
    // ================================================================
    static func apply(window: NSWindow) {
        window.level = shielded ? NSWindow.Level(rawValue: Int(CGShieldingWindowLevel())) : .normal
        if observingWindow { return }
        observingWindow = true
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { notification in
                guard let window = notification.object as? NSWindow else { return }
                window.level = shielded ? NSWindow.Level(rawValue: Int(CGShieldingWindowLevel())) : .normal
            }
        }
    }
}
