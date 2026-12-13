//
//  sizeMatters.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 05/08/24.
//

import Defaults
import Foundation
import SwiftUI

let shadowPadding: CGFloat = 20
let openNotchSize: CGSize = .init(width: 640, height: 190)
let windowSize: CGSize = .init(width: openNotchSize.width, height: openNotchSize.height + shadowPadding)
let cornerRadiusInsets: (opened: (top: CGFloat, bottom: CGFloat), closed: (top: CGFloat, bottom: CGFloat)) = (opened: (top: 19, bottom: 24), closed: (top: 6, bottom: 14))

enum MusicPlayerImageSizes {
    static let cornerRadiusInset: (opened: CGFloat, closed: CGFloat) = (opened: 13.0, closed: 4.0)
}

/// The real notch of the Mac's own screen, if it has one and it's connected (lid open).
@MainActor private func builtInNotchSize() -> CGSize? {
    guard let screen = NSScreen.screens.first(where: { screen in
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return false }
        return CGDisplayIsBuiltin(CGDirectDisplayID(number.uint32Value)) != 0
    }), screen.safeAreaInsets.top > 0,
        let left = screen.auxiliaryTopLeftArea?.width, let right = screen.auxiliaryTopRightArea?.width
    else { return nil }
    return CGSize(width: screen.frame.width - left - right + 4, height: screen.safeAreaInsets.top)
}

@MainActor func getClosedNotchSize(screenUUID: String? = nil) -> CGSize {
    // Default notch size, to avoid using optionals
    var notchHeight: CGFloat = Defaults[.nonNotchHeight]
    var notchWidth: CGFloat = 185

    var selectedScreen = NSScreen.main

    if let uuid = screenUUID {
        selectedScreen = NSScreen.screen(withUUID: uuid)
    }

    // Check if the screen is available
    if let screen = selectedScreen {
        // Calculate and set the exact width of the notch
        if let topLeftNotchpadding: CGFloat = screen.auxiliaryTopLeftArea?.width,
           let topRightNotchpadding: CGFloat = screen.auxiliaryTopRightArea?.width
        {
            notchWidth = screen.frame.width - topLeftNotchpadding - topRightNotchpadding + 4
        }

        // Check if the Mac has a notch
        if screen.safeAreaInsets.top > 0 {
            // This is a display WITH a notch - use notch height settings
            notchHeight = Defaults[.notchHeight]
            if Defaults[.notchHeightMode] == .matchRealNotchSize {
                notchHeight = screen.safeAreaInsets.top
            } else if Defaults[.notchHeightMode] == .matchMenuBar {
                notchHeight = screen.frame.maxY - screen.visibleFrame.maxY
            }
        } else {
            // This is a display WITHOUT a notch - use non-notch height settings
            notchHeight = Defaults[.nonNotchHeight]
            if Defaults[.nonNotchHeightMode] != .custom, let realNotch = builtInNotchSize() {
                // An external monitor gets the MacBook's own notch, so it looks and holds the same there
                notchWidth = realNotch.width
                notchHeight = realNotch.height
            } else if Defaults[.nonNotchHeightMode] == .matchMenuBar {
                // A menu bar that hides itself takes no room, and the notch would vanish with it
                let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
                notchHeight = menuBarHeight > 0 ? menuBarHeight : NSStatusBar.system.thickness
            }
        }
    }

    return .init(width: notchWidth, height: notchHeight)
}
