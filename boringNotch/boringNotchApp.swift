//
//  boringNotchApp.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//

import Defaults
import KeyboardShortcuts
import ServiceManagement
import SwiftUI

@main
struct DynamicNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // SwiftUI needs one scene. This one is never shown, so there is no
        // icon in the menu bar. Settings open from the notch (gear or right-click).
        MenuBarExtra("boring.notch", systemImage: "sparkle", isInserted: .constant(false)) {
            EmptyView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var windows: [String: NSWindow] = [:] // UUID -> NSWindow
    var viewModels: [String: BoringViewModel] = [:] // UUID -> BoringViewModel
    var window: NSWindow?
    let vm: BoringViewModel = .init()
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    var closeNotchTask: Task<Void, Never>?
    private var previousScreens: [NSScreen]?
    private var onboardingWindowController: NSWindowController?
    private var windowScreenDidChangeObserver: Any?
    private var dragDetectors: [String: DragDetector] = [:] // UUID -> DragDetector
    private var appBeforeLaunch: NSRunningApplication?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppVolumeMixer.shared.stopTaps()
        MusicManager.shared.destroy()
        cleanupDragDetectors()
        cleanupWindows()
        XPCHelperClient.shared.stopMonitoringAccessibilityAuthorization()
    }

    @MainActor
    @objc func onScreenLocked(_ notification: Notification) {
        SystemNotificationManager.shared.dismissAll()
        NotificationCardController.shared.hideAtOnce()
        cleanupWindows()
        LockScreenController.shared.screenLocked()
    }

    @MainActor
    @objc func onScreenUnlocked(_ notification: Notification) {
        LockScreenController.shared.screenUnlocked()
        adjustWindowPosition()
        MusicManager.shared.forceUpdate()
        SystemNotificationManager.shared.screenIsBack()
        // The lock screen sent the alerts back to their place, and the session may still read as locked
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            SystemNotificationManager.shared.cardsMayShowAgain()
        }
    }

    private func cleanupWindows(shouldInvert: Bool = false) {
        let shouldCleanupMulti = shouldInvert ? !Defaults[.showOnAllDisplays] : Defaults[.showOnAllDisplays]

        // The single notch only gets a new window, and stays as it is unless the mode changes
        if shouldCleanupMulti || shouldInvert {
            NotchPanelLayout.shared.notchesRemoved()
        }

        if shouldCleanupMulti {
            windows.values.forEach { window in
                window.close()
                NotchSpaceManager.shared.notchSpace.windows.remove(window)
            }
            windows.removeAll()
            viewModels.removeAll()
        } else if let window = window {
            window.close()
            NotchSpaceManager.shared.notchSpace.windows.remove(window)
            if let obs = windowScreenDidChangeObserver {
                NotificationCenter.default.removeObserver(obs)
                windowScreenDidChangeObserver = nil
            }
            self.window = nil
            // The next window starts out not hovered, and an open notch would have nothing to close it
            if vm.notchState == .open {
                vm.close()
                // The window that would have reported it is gone
                NotchPanelLayout.shared.notchChanged(vm, isOpen: false)
            }
        }
    }

    private func cleanupDragDetectors() {
        dragDetectors.values.forEach { detector in
            detector.stopMonitoring()
        }
        dragDetectors.removeAll()
    }

    private func setupDragDetectors() {
        cleanupDragDetectors()

        guard Defaults[.expandedDragDetection] else { return }

        if Defaults[.showOnAllDisplays] {
            for screen in NSScreen.screens {
                setupDragDetectorForScreen(screen)
            }
        } else {
            let preferredScreen: NSScreen? = window?.screen
                ?? NSScreen.screen(withUUID: coordinator.selectedScreenUUID)
                ?? NSScreen.main

            if let screen = preferredScreen {
                setupDragDetectorForScreen(screen)
            }
        }
    }

    private func setupDragDetectorForScreen(_ screen: NSScreen) {
        guard let uuid = screen.displayUUID else { return }
        
        let detector = DragDetector(notchRegion: openNotchRegion(on: screen))
        
        detector.onDragEntersNotchRegion = { [weak self] in
            Task { @MainActor in
                self?.handleDragEntersNotchRegion(onScreen: screen)
            }
        }
        
        detector.onDragEndsOutsideNotchRegion = { [weak self] in
            Task { @MainActor in
                self?.handleDragEndsOutsideNotchRegion(onScreen: screen)
            }
        }
        
        dragDetectors[uuid] = detector
        detector.startMonitoring()
    }

    /// The top-center of the screen, where an open notch sits.
    private func openNotchRegion(on screen: NSScreen) -> CGRect {
        CGRect(
            x: screen.frame.midX - openNotchSize.width / 2,
            y: screen.frame.maxY - openNotchSize.height,
            width: openNotchSize.width,
            height: openNotchSize.height
        )
    }

    private func viewModelUnderPointer() -> BoringViewModel {
        guard Defaults[.showOnAllDisplays] else { return vm }
        let mouseLocation = NSEvent.mouseLocation
        for screen in NSScreen.screens where screen.frame.contains(mouseLocation) {
            if let uuid = screen.displayUUID, let screenViewModel = viewModels[uuid] {
                return screenViewModel
            }
        }
        return vm
    }

    /// Long enough to get there with the pointer, which then keeps it open as usual.
    @objc private func onShowMedia(_ notification: Notification) {
        Task { @MainActor in
            let viewModel = self.viewModelUnderPointer()
            self.closeNotchTask?.cancel()
            self.coordinator.currentView = .sound
            viewModel.open()
            self.closeNotchTask = Task { [weak viewModel] in
                do {
                    try await Task.sleep(for: .seconds(10))
                    guard let viewModel, !self.isPointerInsideOpenNotch(of: viewModel) else { return }
                    viewModel.close()
                } catch { }
            }
        }
    }

    private func isPointerInsideOpenNotch(of viewModel: BoringViewModel) -> Bool {
        guard let screen = viewModel.screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else { return false }
        return NSMouseInRect(NSEvent.mouseLocation, openNotchRegion(on: screen), false)
    }

    private func handleDragEntersNotchRegion(onScreen screen: NSScreen) {
        guard Defaults[.boringShelf], let uuid = screen.displayUUID else { return }
        
        if Defaults[.showOnAllDisplays], let viewModel = viewModels[uuid] {
            viewModel.open()
            coordinator.currentView = .shelf
        } else if !Defaults[.showOnAllDisplays], window?.screen?.displayUUID == uuid {
            vm.open()
            coordinator.currentView = .shelf
        }
    }

    /// A fast drag can pass through without any drop target noticing, and they're what closes the notch again.
    private func handleDragEndsOutsideNotchRegion(onScreen screen: NSScreen) {
        guard Defaults[.boringShelf], let uuid = screen.displayUUID else { return }
        
        if Defaults[.showOnAllDisplays], let viewModel = viewModels[uuid], viewModel.notchState == .open {
            viewModel.close()
        } else if !Defaults[.showOnAllDisplays], window?.screen?.displayUUID == uuid, vm.notchState == .open {
            vm.close()
        }
    }

    private func createBoringNotchWindow(with viewModel: BoringViewModel) -> NSWindow {
        let rect = NSRect(x: 0, y: 0, width: windowSize.width, height: windowSize.height)
        let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow]
        
        let window = BoringNotchWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)

        window.contentView = NSHostingView(
            rootView: ContentView()
                .environmentObject(viewModel)
        )

        window.orderFrontRegardless()
        NotchSpaceManager.shared.notchSpace.windows.insert(window)

        // Observe when the window's screen changes so we can update drag detectors
        windowScreenDidChangeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.setupDragDetectors()
                }
        }
        return window
    }

    @MainActor
    private func positionWindow(_ window: NSWindow, on screen: NSScreen) {
        let screenFrame = screen.frame
        window.setFrameOrigin(
            NSPoint(
                x: screenFrame.origin.x + (screenFrame.width / 2) - window.frame.width / 2,
                y: screenFrame.origin.y + screenFrame.height - window.frame.height
            ))
        window.alphaValue = 1
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before anything starts, so a second copy never gets as far as watching banners
        if !SingleInstance.claim() {
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = StarlaneManager.shared
        SystemNotificationManager.shared.start()
        MicLock.start()
        _ = AppVolumeMixer.shared
        _ = RemoteMediaManager.shared
        // Finding the share services takes a moment, which shouldn't fall into the first drag to the shelf
        _ = QuickShareService.shared

        // Once installed, this build takes over from the upstream app at login. Only once, so the setting stays yours.
        if !Defaults[.didEnableLaunchAtLogin] && Bundle.main.bundlePath.hasPrefix("/Applications/") {
            Defaults[.didEnableLaunchAtLogin] = true
            registerLoginItem()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            forName: Notification.Name.selectedScreenChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.notchHeightChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.automaticallySwitchDisplayChanged, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self = self, let window = self.window else { return }
            Task { @MainActor in
                guard !Defaults[.followMenuBarDisplay] else { return }
                window.alphaValue = self.coordinator.selectedScreenUUID == self.coordinator.preferredScreenUUID ? 1 : 0
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.showOnAllDisplaysChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.cleanupWindows(shouldInvert: true)
                self.adjustWindowPosition()
                self.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.expandedDragDetectionChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.setupDragDetectors()
            }
        }

        // Also while this app isn't active, as macOS holds back the rest once it has been
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onScreenLocked(_:)),
            name: NSNotification.Name(rawValue: "com.apple.screenIsLocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onScreenUnlocked(_:)),
            name: NSNotification.Name(rawValue: "com.apple.screenIsUnlocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        // From the tile in Control Center, which is its own process
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onShowMedia(_:)),
            name: NSNotification.Name(rawValue: "com.nichtege.boringnotch.showMedia"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        KeyboardShortcuts.onKeyDown(for: .toggleSneakPeek) { [weak self] in
            guard let self = self else { return }
            if Defaults[.sneakPeekStyles] == .inline {
                let newStatus = !self.coordinator.expandingView.show
                self.coordinator.toggleExpandingView(status: newStatus, type: .music)
            } else {
                self.coordinator.toggleSneakPeek(
                    status: !self.coordinator.sneakPeek.show,
                    type: .music,
                    duration: 3.0
                )
            }
        }

        KeyboardShortcuts.onKeyDown(for: .askAtlas) {
            Task { @MainActor in
                AtlasPromptController.shared.toggle()
            }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleNotchOpen) { [weak self] in
            Task { [weak self] in
                guard let self = self else { return }

                let viewModel = self.viewModelUnderPointer()

                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil

                switch viewModel.notchState {
                case .closed:
                    await MainActor.run {
                        viewModel.open()
                    }

                    let task = Task { [weak viewModel] in
                        do {
                            try await Task.sleep(for: .seconds(3))
                            await MainActor.run {
                                // With the pointer on it, moving away closes it as usual
                                guard let viewModel, !self.isPointerInsideOpenNotch(of: viewModel) else { return }
                                viewModel.close()
                            }
                        } catch { }
                    }
                    self.closeNotchTask = task
                case .open:
                    await MainActor.run {
                        viewModel.close()
                    }
                }
            }
        }

        if !Defaults[.showOnAllDisplays] {
            window = createBoringNotchWindow(with: vm)
        }
        adjustWindowPosition()

        setupDragDetectors()

        if coordinator.firstLaunch {
            DispatchQueue.main.async {
                self.showOnboardingWindow()
            }
            playWelcomeSound()
        } else {
            armHover()
        }

        previousScreens = NSScreen.screens
    }

    /// Hover doesn't reach the notch until the app has been active once, and a launch at login isn't.
    /// So it's active for a moment, and the app the user is in gets its focus back.
    private func armHover() {
        appBeforeLaunch = NSWorkspace.shared.frontmostApplication
        NotificationCenter.default.addObserver(
            self, selector: #selector(hoverArmed), name: NSApplication.didBecomeActiveNotification, object: nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func hoverArmed() {
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        appBeforeLaunch?.activate(options: [])
        appBeforeLaunch = nil
    }

    func playWelcomeSound() {
        if let url = Bundle.main.url(forResource: "boring", withExtension: "m4a") {
            NSSound(contentsOf: url, byReference: false)?.play()
        }
    }

    @objc func screenConfigurationDidChange() {
        let currentScreens = NSScreen.screens

        let screensChanged =
            currentScreens.count != previousScreens?.count
            || Set(currentScreens.compactMap { $0.displayUUID })
                != Set(previousScreens?.compactMap { $0.displayUUID } ?? [])
            || Set(currentScreens.map { $0.frame }) != Set(previousScreens?.map { $0.frame } ?? [])

        previousScreens = currentScreens

        if screensChanged {
            DispatchQueue.main.async { [weak self] in
                self?.cleanupWindows()
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        }
    }

    func adjustWindowPosition() {
        if Defaults[.showOnAllDisplays] {
            let currentScreenUUIDs = Set(NSScreen.screens.compactMap { $0.displayUUID })

            // Remove windows for screens that no longer exist
            for uuid in windows.keys where !currentScreenUUIDs.contains(uuid) {
                if let window = windows[uuid] {
                    window.close()
                    NotchSpaceManager.shared.notchSpace.windows.remove(window)
                    windows.removeValue(forKey: uuid)
                    viewModels.removeValue(forKey: uuid)
                }
            }

            // Create or update windows for all screens
            for screen in NSScreen.screens {
                guard let uuid = screen.displayUUID else { continue }
                
                if windows[uuid] == nil {
                    let viewModel = BoringViewModel(screenUUID: uuid)
                    let window = createBoringNotchWindow(with: viewModel)

                    windows[uuid] = window
                    viewModels[uuid] = viewModel
                }

                if let window = windows[uuid], let viewModel = viewModels[uuid] {
                    positionWindow(window, on: screen)

                    if viewModel.notchState == .closed {
                        viewModel.close()
                    }
                }
            }
        } else {
            let selectedScreen: NSScreen

            if Defaults[.followMenuBarDisplay], let menuBarScreen = NSScreen.screens.first,
               let menuBarUUID = menuBarScreen.displayUUID {
                coordinator.selectedScreenUUID = menuBarUUID
                selectedScreen = menuBarScreen
            } else if let preferredScreen = NSScreen.screen(withUUID: coordinator.preferredScreenUUID ?? "") {
                coordinator.selectedScreenUUID = coordinator.preferredScreenUUID ?? ""
                selectedScreen = preferredScreen
            } else if Defaults[.automaticallySwitchDisplay], let mainScreen = NSScreen.main,
                      let mainUUID = mainScreen.displayUUID {
                coordinator.selectedScreenUUID = mainUUID
                selectedScreen = mainScreen
            } else {
                if let window = window {
                    window.alphaValue = 0
                }
                return
            }

            vm.screenUUID = selectedScreen.displayUUID
            if vm.notchState == .closed {
                vm.notchSize = getClosedNotchSize(screenUUID: selectedScreen.displayUUID)
            }

            if window == nil {
                window = createBoringNotchWindow(with: vm)
            }

            if let window = window {
                positionWindow(window, on: selectedScreen)

                if vm.notchState == .closed {
                    vm.close()
                }
            }
        }
        // Cards and the Atlas line follow the notch to its new screen
        NotchPanelLayout.shared.notchScreenChanged()
    }

    private func showOnboardingWindow() {
        if onboardingWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.center()
            window.title = "Onboarding"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = NSHostingView(
                rootView: OnboardingView(
                    onFinish: {
                        window.orderOut(nil)
                        window.close()
                        NSApp.deactivate()
                    },
                    onOpenSettings: {
                        window.close()
                        SettingsWindowController.shared.showWindow()
                    }
                ))
            window.isRestorable = false
            window.identifier = NSUserInterfaceItemIdentifier("OnboardingWindow")

            onboardingWindowController = NSWindowController(window: window)
        }

        NSApp.activate(ignoringOtherApps: true)
        onboardingWindowController?.window?.makeKeyAndOrderFront(nil)
        onboardingWindowController?.window?.orderFrontRegardless()
    }
}

/// Starts over if it's already on, as the item may still point at another copy of the app.
private func registerLoginItem() {
    if SMAppService.mainApp.status == .enabled {
        try? SMAppService.mainApp.unregister()
    }
    try? SMAppService.mainApp.register()
}

/// Shows what macOS has made of it, since turning the login item on or off can fail.
struct LaunchAtLoginToggle: View {
    @State private var isEnabled = SMAppService.mainApp.status == .enabled

    var body: some View {
        Toggle("Launch at login", isOn: Binding(
            get: { isEnabled },
            set: { enabled in
                if enabled {
                    registerLoginItem()
                } else {
                    try? SMAppService.mainApp.unregister()
                }
                isEnabled = SMAppService.mainApp.status == .enabled
            }
        ))
        // It can have changed in System Settings since this view was made
        .onAppear {
            isEnabled = SMAppService.mainApp.status == .enabled
        }
    }
}

extension Notification.Name {
    static let selectedScreenChanged = Notification.Name("SelectedScreenChanged")
    static let notchHeightChanged = Notification.Name("NotchHeightChanged")
    static let showOnAllDisplaysChanged = Notification.Name("showOnAllDisplaysChanged")
    static let automaticallySwitchDisplayChanged = Notification.Name("automaticallySwitchDisplayChanged")
    static let expandedDragDetectionChanged = Notification.Name("expandedDragDetectionChanged")
}

/// Only one copy of the app may run. Two copies each have their own notification helper, and both move
/// the same banners: one parks a banner, the other sees a window it didn't park and brings it back on
/// screen. That happened on 2026-12-06 with a test copy started at login next to the installed one.
///
/// Which copy stays: a debug build from Xcode always takes over, since that's the one being tested.
/// Otherwise the one in /Applications, and between equals the one that was there first.
enum SingleInstance {
    /// Returns false if this copy has to go. Copies that have to go are asked to quit.
    @MainActor
    static func claim() -> Bool {
        let current = NSRunningApplication.current
        guard let bundleID = Bundle.main.bundleIdentifier else { return true }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != current.processIdentifier && !$0.isTerminated }
        guard !others.isEmpty else {
            watchForLaterCopies()
            return true
        }

        var stays = true
        for other in others {
            if wins(current, over: other) {
                quit(other)
            } else {
                stays = false
            }
        }
        if stays && isInstalled(current) {
            // The other copy was most likely started by a login item that points at it
            if SMAppService.mainApp.status == .enabled {
                registerLoginItem()
            }
        }
        if stays {
            watchForLaterCopies()
        }
        return stays
    }

    /// An older build doesn't check for this one, so a copy started later is dealt with here too. Watched
    /// through the list of running apps: the launch notification leaves out apps without a Dock icon.
    private static var launchObservation: NSKeyValueObservation?

    @MainActor
    private static func watchForLaterCopies() {
        launchObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { _, change in
            let launched = change.newValue ?? []
            DispatchQueue.main.async {
                for other in launched where other.bundleIdentifier == Bundle.main.bundleIdentifier
                    && other.processIdentifier != NSRunningApplication.current.processIdentifier {
                    // Otherwise the later copy is the one to stay, and it asks this one to quit
                    if wins(NSRunningApplication.current, over: other) {
                        quit(other)
                        if isInstalled(NSRunningApplication.current), SMAppService.mainApp.status == .enabled {
                            registerLoginItem()
                        }
                    }
                }
            }
        }
    }

    /// The sandbox lets neither a quit request nor a signal through to another app, so the helper,
    /// which isn't sandboxed, does it. The banners a quit copy left out of sight are put back by its
    /// own helper or found by their position by this copy's.
    @MainActor
    private static func quit(_ other: NSRunningApplication) {
        other.terminate()
        let processIdentifier = other.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if !other.isTerminated {
                XPCHelperClient.shared.quitOtherCopy(processIdentifier)
            }
        }
    }

    private static func isInstalled(_ app: NSRunningApplication) -> Bool {
        app.bundleURL?.path.hasPrefix("/Applications/") == true
    }

    private static func wins(_ current: NSRunningApplication, over other: NSRunningApplication) -> Bool {
        #if DEBUG
        return true
        #else
        if isInstalled(current) != isInstalled(other) {
            return isInstalled(current)
        }
        let mine = current.launchDate ?? .distantFuture
        let theirs = other.launchDate ?? .distantFuture
        if mine != theirs {
            return mine < theirs
        }
        return current.processIdentifier < other.processIdentifier
        #endif
    }
}
