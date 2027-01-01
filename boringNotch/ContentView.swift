//
//  ContentView.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan Goswami  on 02/08/24
//  Modified by Richard Kunkli on 24/08/2024.
//

import Combine
import Defaults
import SwiftUI

@MainActor
struct ContentView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @State private var hoverTask: Task<Void, Never>?
    @State private var isHovering: Bool = false
    @ObservedObject var starlane = StarlaneManager.shared
    @ObservedObject var focusTimer = FocusTimer.shared
    @State private var anyDropDebounceTask: Task<Void, Never>?
    @Default(.hideIdleNotchWithoutNotch) private var hideIdleNotchWithoutNotch
    @State private var idlePointerMonitors: [Any] = []
    @State private var pointerOverIdleNotch: Bool = false

    @State private var gestureProgress: CGFloat = .zero

    @State private var haptics: Bool = false

    @Namespace var albumArtNamespace



    // Shared interactive spring for movement/resizing to avoid conflicting animations
    private let animationSpring = Animation.interactiveSpring(response: 0.38, dampingFraction: 0.8, blendDuration: 0)
    private let openAnimation = Animation.spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
    private let closeAnimation = Animation.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)

    private var topCornerRadius: CGFloat {
       ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.top
                : cornerRadiusInsets.closed.top
    }

    private var currentNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.bottom
                : cornerRadiusInsets.closed.bottom
        )
    }

    private let starlaneBannerSideWidth: CGFloat = 190

    private var musicTakesNotch: Bool {
        (musicManager.isPlaying || !musicManager.isPlayerIdle) && coordinator.musicLiveActivityEnabled
    }

    private var showsBatteryBanner: Bool {
        coordinator.expandingView.type == .battery && coordinator.expandingView.show
            && vm.notchState == .closed && Defaults[.showPowerStatusNotifications]
    }

    private var showsMusicLiveActivity: Bool {
        (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
            && vm.notchState == .closed && musicTakesNotch && !vm.hideOnClosed
    }

    private var isBareClosedNotch: Bool {
        !coordinator.expandingView.show && vm.notchState == .closed && !musicTakesNotch && !vm.hideOnClosed
    }

    /// One thing keeps the notch; the next one goes into the ball beside it.
    private var sideBallActivity: NotchSideActivity? {
        guard !coordinator.expandingView.show, vm.notchState == .closed, !vm.hideOnClosed else { return nil }
        let hasWaitingTerminals = (starlane.summary?.needs ?? 0) > 0
        if musicTakesNotch {
            return focusTimer.isRunning ? .focus : hasWaitingTerminals ? .starlane : nil
        }
        return focusTimer.isRunning && hasWaitingTerminals ? .starlane : nil
    }

    /// On a display without a real notch an empty black notch is only a spot in the way, so it fades out
    /// until music, a banner, a HUD, a drag or the pointer brings it back.
    private var hidesIdleNotch: Bool {
        isIdleOnNotchlessScreen && !isHovering
    }

    /// Idle on a display without a notch, whether or not the pointer is over it
    private var isIdleOnNotchlessScreen: Bool {
        guard hideIdleNotchWithoutNotch, vm.notchState == .closed else { return false }
        let screen = vm.screenUUID.flatMap { NSScreen.screen(withUUID: $0) }
        guard (screen?.safeAreaInsets.top ?? 0) <= 0 else { return false }
        return !coordinator.expandingView.show && !musicTakesNotch && !coordinator.sneakPeek.show
            && !coordinator.helloAnimationRunning && !focusTimer.isRunning
            && (starlane.summary?.needs ?? 0) == 0
            && !vm.anyDropZoneTargeting
    }

    /// A clear window lets the pointer through, so SwiftUI's hover never fires on the hidden notch.
    /// While it is hidden, the pointer's position is watched instead and counts as hovering.
    private func watchPointerOverIdleNotch(_ watch: Bool) {
        idlePointerMonitors.forEach { NSEvent.removeMonitor($0) }
        idlePointerMonitors = []
        pointerOverIdleNotch = false
        guard watch else { return }

        let check: () -> Void = {
            guard let screen = vm.screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else { return }
            let width = vm.closedNotchSize.width
            let height = max(vm.closedNotchSize.height, 10)
            let area = NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - height,
                              width: width, height: height)
            let inside = area.contains(NSEvent.mouseLocation)
            guard inside != pointerOverIdleNotch else { return }
            pointerOverIdleNotch = inside
            if inside != isHovering { handleHover(inside) }
        }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { _ in check() }) {
            idlePointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in check(); return event }) {
            idlePointerMonitors.append(local)
        }
        check()
    }

    private var sideBallDiameter: CGFloat {
        max(0, vm.effectiveClosedNotchHeight - 6)
    }

    private var showsFocusLiveActivity: Bool {
        isBareClosedNotch && focusTimer.isRunning
    }

    private var showsStarlaneLiveActivity: Bool {
        isBareClosedNotch && (starlane.summary?.needs ?? 0) > 0
    }

    private var isShowingWideBanner: Bool {
        (coordinator.expandingView.type == .starlane || coordinator.expandingView.type == .focus)
            && coordinator.expandingView.show && vm.notchState == .closed && !vm.hideOnClosed
    }

    /// The banner is the only sign that a focus session is over, so it waits until it can be seen.
    private var focusEndCanShow: Bool {
        focusTimer.endBannerPending && vm.notchState == .closed && !vm.hideOnClosed && !coordinator.expandingView.show
    }

    private var isSneakPeekFixedSize: Bool {
        (coordinator.sneakPeek.show && (coordinator.sneakPeek.type == .music) && vm.notchState == .closed && !vm.hideOnClosed && Defaults[.sneakPeekStyles] == .standard) || (coordinator.sneakPeek.show && (coordinator.sneakPeek.type != .music) && (vm.notchState == .closed))
    }

    private var computedChinWidth: CGFloat {
        var chinWidth: CGFloat = vm.closedNotchSize.width

        if showsBatteryBanner {
            chinWidth = 640
        } else if isShowingWideBanner {
            chinWidth += 2 * starlaneBannerSideWidth + 10
        } else if showsMusicLiveActivity || showsFocusLiveActivity || showsStarlaneLiveActivity
        {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
        }

        return chinWidth
    }

    var body: some View {
        // Calculate scale based on gesture progress only
        let gestureScale: CGFloat = {
            guard gestureProgress != 0 else { return 1.0 }
            let scaleFactor = 1.0 + gestureProgress * 0.01
            return max(0.6, scaleFactor)
        }()
        
        ZStack(alignment: .top) {
            // Before the notch, so a ball comes out from behind it
            if let activity = sideBallActivity, sideBallDiameter > 16 {
                NotchSideBall(activity: activity, diameter: sideBallDiameter) {
                    coordinator.currentView = activity == .focus ? .focus : .starlane
                    doOpen()
                }
                .transition(.modifier(
                    active: NotchSideBallEmergence(progress: 0, diameter: sideBallDiameter),
                    identity: NotchSideBallEmergence(progress: 1, diameter: sideBallDiameter)
                ))
                .offset(
                    x: computedChinWidth / 2 + NotchSideBall.gapToNotch + sideBallDiameter / 2,
                    y: (vm.effectiveClosedNotchHeight - sideBallDiameter) / 2
                )
            }

            VStack(spacing: 0) {
                let mainLayout = NotchLayout()
                    .padding(
                        .horizontal,
                        vm.notchState == .open
                        ? Defaults[.cornerRadiusScaling]
                        ? (cornerRadiusInsets.opened.top) : (cornerRadiusInsets.opened.bottom)
                        // With an activity the art is as far from the side as from the bottom
                        : computedChinWidth > vm.closedNotchSize.width
                        ? cornerRadiusInsets.closed.bottom - 2 : cornerRadiusInsets.closed.bottom
                    )
                    .padding([.horizontal, .bottom], vm.notchState == .open ? 12 : 0)
                    .background(.black)
                    .clipShape(currentNotchShape)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(.black)
                            .frame(height: 1)
                            .padding(.horizontal, topCornerRadius)
                    }
                    .shadow(
                        color: ((vm.notchState == .open || isHovering) && Defaults[.enableShadow])
                            ? .black.opacity(0.7) : .clear, radius: Defaults[.cornerRadiusScaling] ? 6 : 4
                    )
                    .padding(
                        .bottom,
                        vm.effectiveClosedNotchHeight == 0 ? 10 : 0
                    )
                
                mainLayout
                    .frame(height: vm.notchState == .open ? vm.notchSize.height : nil)
                    .animation(vm.notchState == .open ? openAnimation : closeAnimation, value: vm.notchState)
                    .animation(.smooth, value: gestureProgress)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        handleHover(hovering)
                    }
                    .onTapGesture {
                        doOpen()
                    }
                    .conditionalModifier(Defaults[.enableGestures]) { view in
                        view
                            .panGesture(direction: .down) { translation, phase in
                                handleDownGesture(translation: translation, phase: phase)
                            }
                    }
                    .conditionalModifier(Defaults[.closeGestureEnabled] && Defaults[.enableGestures]) { view in
                        view
                            .panGesture(direction: .up) { translation, phase in
                                handleUpGesture(translation: translation, phase: phase)
                            }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .sharingDidFinish)) { _ in
                        closeSoonIfIdle()
                    }
                    .onChange(of: vm.notchState) { _, newState in
                        NotchPanelLayout.shared.notchChanged(vm, isOpen: newState == .open)
                        if newState == .closed && isHovering {
                            withAnimation {
                                isHovering = false
                            }
                        }
                    }
                    .onChange(of: vm.isBatteryPopoverActive) {
                        if !SharingStateManager.shared.preventNotchClose {
                            closeSoonIfIdle()
                        }
                    }
                    .sensoryFeedback(.alignment, trigger: haptics)
                    .contextMenu {
                        Button("Settings") {
                            DispatchQueue.main.async {
                                SettingsWindowController.shared.showWindow()
                            }
                        }
                        .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
                        LockProfileMenu()
                    }
                if vm.chinHeight > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.01))
                        .frame(width: computedChinWidth, height: vm.chinHeight)
                }
            }
        }
        .animation(NotchSideBall.animation, value: sideBallActivity == nil)
        .padding(.bottom, 8)
        .frame(maxWidth: windowSize.width, maxHeight: windowSize.height, alignment: .top)
        .compositingGroup()
        .opacity(hidesIdleNotch ? 0 : 1)
        .animation(.smooth(duration: 0.3), value: hidesIdleNotch)
        .onChange(of: isIdleOnNotchlessScreen, initial: true) { _, idle in
            watchPointerOverIdleNotch(idle)
        }
        .onDisappear { watchPointerOverIdleNotch(false) }
        .scaleEffect(
            x: gestureScale,
            y: gestureScale,
            anchor: .top
        )
        .animation(.smooth, value: gestureProgress)
        .background(dragDetector)
        .preferredColorScheme(.dark)
        .onChange(of: focusEndCanShow, initial: true) { _, canShow in
            if canShow {
                focusTimer.endBannerPending = false
                coordinator.toggleExpandingView(status: true, type: .focus)
            }
        }
        .onChange(of: vm.anyDropZoneTargeting) { _, isTargeted in
            anyDropDebounceTask?.cancel()

            if isTargeted {
                guard Defaults[.boringShelf] else { return }
                // Also when it's open on another tab already, as passing over it on the way can open it first
                withAnimation(.smooth) {
                    coordinator.currentView = .shelf
                }
                if vm.notchState == .closed {
                    doOpen()
                }
                return
            }

            anyDropDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }

                if vm.dropEvent {
                    vm.dropEvent = false
                    return
                }

                vm.dropEvent = false
                if !SharingStateManager.shared.preventNotchClose {
                    vm.close()
                }
            }
        }
    }

    @ViewBuilder
    func NotchLayout() -> some View {
        VStack(alignment: .leading) {
            VStack(alignment: .leading) {
                if coordinator.helloAnimationRunning {
                    Spacer()
                    HelloAnimation(onFinish: {
                        vm.closeHello()
                    }).frame(
                        width: getClosedNotchSize().width,
                        height: 80
                    )
                    .padding(.top, 40)
                    Spacer()
                } else {
                    if showsBatteryBanner {
                        HStack(spacing: 0) {
                            HStack {
                                Text(batteryModel.statusText)
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                            }

                            Rectangle()
                                .fill(.black)
                                .frame(width: vm.closedNotchSize.width + 10)

                            HStack {
                                BoringBatteryView(
                                    batteryWidth: 30,
                                    isCharging: batteryModel.isCharging,
                                    isInLowPowerMode: batteryModel.isInLowPowerMode,
                                    isPluggedIn: batteryModel.isPluggedIn,
                                    levelBattery: batteryModel.levelBattery,
                                    isForNotification: true
                                )
                            }
                            .frame(width: 76, alignment: .trailing)
                        }
                        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
                    } else if isShowingWideBanner {
                        HStack(spacing: 0) {
                            HStack {
                                Text(coordinator.expandingView.type == .focus ? "Focus session over" : "\(starlane.newlyNeedingName) needs you")
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(width: starlaneBannerSideWidth, alignment: .trailing)

                            Rectangle()
                                .fill(.black)
                                .frame(width: vm.closedNotchSize.width + 10)

                            HStack {
                                Image(systemName: coordinator.expandingView.type == .focus ? "timer" : "exclamationmark.bubble.fill")
                                    .foregroundStyle(coordinator.expandingView.type == .focus ? NotchStyle.focus : NotchStyle.attention)
                            }
                            .frame(width: starlaneBannerSideWidth, alignment: .leading)
                        }
                        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
                      } else if coordinator.sneakPeek.show && Defaults[.inlineHUD] && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && vm.notchState == .closed {
                          InlineHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon, hoverAnimation: $isHovering, gestureProgress: $gestureProgress)
                              .transition(.opacity)
                      } else if showsMusicLiveActivity {
                          MusicLiveActivity()
                      } else if showsFocusLiveActivity {
                          FocusLiveActivity()
                      } else if showsStarlaneLiveActivity {
                          StarlaneLiveActivity(needs: starlane.summary?.needs ?? 0)
                       } else if vm.notchState == .open {
                           BoringHeader()
                               .frame(height: max(24, vm.effectiveClosedNotchHeight))
                               .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
                       } else {
                           Rectangle().fill(.clear).frame(width: vm.closedNotchSize.width - 20, height: vm.effectiveClosedNotchHeight)
                       }

                      if coordinator.sneakPeek.show {
                          if (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && !Defaults[.inlineHUD] && vm.notchState == .closed {
                              SystemEventIndicatorModifier(
                                  eventType: $coordinator.sneakPeek.type,
                                  value: $coordinator.sneakPeek.value,
                                  icon: $coordinator.sneakPeek.icon,
                                  sendEventBack: { newVal in
                                      switch coordinator.sneakPeek.type {
                                      case .volume:
                                          VolumeManager.shared.setAbsolute(Float32(newVal))
                                      case .brightness:
                                          BrightnessManager.shared.setAbsolute(value: Float32(newVal))
                                      default:
                                          break
                                      }
                                  }
                              )
                              .padding(.bottom, 10)
                              .padding(.leading, 4)
                              .padding(.trailing, 8)
                          }
                          // Old sneak peek music
                          else if coordinator.sneakPeek.type == .music {
                              if vm.notchState == .closed && !vm.hideOnClosed && Defaults[.sneakPeekStyles] == .standard {
                                  HStack(alignment: .center) {
                                      Image(systemName: "music.note")
                                      GeometryReader { geo in
                                          MarqueeText(.constant(musicManager.songTitle + " - " + musicManager.artistName),  textColor: Defaults[.playerColorTinting] ? Color(nsColor: musicManager.avgColor).ensureMinimumBrightness(factor: 0.6) : .gray, minDuration: 1, frameWidth: geo.size.width)
                                      }
                                  }
                                  .foregroundStyle(.gray)
                                  .padding(.bottom, 10)
                              }
                          }
                      }
                  }
              }
              // Not through conditionalModifier: a new identity would rebuild the live activity and restart its bars
              .fixedSize(horizontal: isSneakPeekFixedSize, vertical: isSneakPeekFixedSize)
              .zIndex(2)
            if vm.notchState == .open {
                VStack {
                    switch coordinator.currentView {
                    case .home:
                        NotchHomeView(albumArtNamespace: albumArtNamespace)
                    case .sound:
                        SoundView()
                    case .shelf:
                        ShelfView()
                    case .starlane:
                        StarlaneView()
                    case .focus:
                        FocusView()
                    }
                }
                .transition(
                    .scale(scale: 0.8, anchor: .top)
                    .combined(with: .opacity)
                    .animation(.smooth(duration: 0.35))
                )
                .zIndex(1)
                .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
            }
        }
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], delegate: GeneralDropTargetDelegate(isTargeted: $vm.generalDropTargeting))
    }

    @ViewBuilder
    func MusicLiveActivity() -> some View {
        HStack {
            Image(nsImage: musicManager.albumArt)
                .resizable()
                .clipped()
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: MusicPlayerImageSizes.cornerRadiusInset.closed)
                )
                .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                .overlay(alignment: .topTrailing) {
                    if (starlane.summary?.needs ?? 0) > 0 && sideBallActivity != .starlane {
                        Circle()
                            .fill(NotchStyle.attention)
                            .frame(width: 7, height: 7)
                            .offset(x: 2, y: -2)
                    }
                }
                .frame(
                    width: max(0, vm.effectiveClosedNotchHeight - 12),
                    height: max(0, vm.effectiveClosedNotchHeight - 12)
                )

            Rectangle()
                .fill(.black)
                .overlay(
                    HStack(alignment: .top) {
                        if coordinator.expandingView.show
                            && coordinator.expandingView.type == .music
                        {
                            MarqueeText(
                                .constant(musicManager.songTitle),
                                textColor: Defaults[.coloredSpectrogram]
                                    ? Color(nsColor: musicManager.avgColor) : Color.gray,
                                minDuration: 0.4,
                                frameWidth: 100
                            )
                            .opacity(Defaults[.sneakPeekStyles] == .inline ? 1 : 0)
                            Spacer(minLength: vm.closedNotchSize.width)
                            // Song Artist
                            Text(musicManager.artistName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(
                                    Defaults[.coloredSpectrogram]
                                        ? Color(nsColor: musicManager.avgColor)
                                        : Color.gray
                                )
                                .opacity(Defaults[.sneakPeekStyles] == .inline ? 1 : 0)
                        }
                    }
                )
                .frame(
                    width: (coordinator.expandingView.show
                        && coordinator.expandingView.type == .music
                        && Defaults[.sneakPeekStyles] == .inline)
                        ? 380
                        : vm.closedNotchSize.width
                            + -cornerRadiusInsets.closed.top
                )

            HStack {
                Rectangle()
                    .fill(
                        Defaults[.coloredSpectrogram]
                            ? Color(nsColor: musicManager.avgColor).gradient
                            : Color.gray.gradient
                    )
                    .frame(width: 50, alignment: .center)
                    .matchedGeometryEffect(id: "spectrum", in: albumArtNamespace)
                    .mask {
                        AudioSpectrumView(isPlaying: $musicManager.isPlaying)
                            .frame(width: AudioSpectrum.width, height: 12)
                    }
            }
            .frame(
                width: max(
                    0,
                    vm.effectiveClosedNotchHeight - 12
                        + gestureProgress / 2
                ),
                height: max(
                    0,
                    vm.effectiveClosedNotchHeight - 12
                ),
                alignment: .center
            )
        }
        .frame(
            height: vm.effectiveClosedNotchHeight,
            alignment: .center
        )
    }

    @ViewBuilder
    var dragDetector: some View {
        if Defaults[.boringShelf] && vm.notchState == .closed {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], isTargeted: $vm.dragDetectorTargeting) { providers in
            vm.dropEvent = true
            ShelfStateViewModel.shared.load(providers)
            return true
        }
        } else {
            EmptyView()
        }
    }

    private func doOpen() {
        // Empty until onboarding is over, as hovering knows too
        guard !coordinator.firstLaunch else { return }
        withAnimation(animationSpring) {
            vm.open()
        }
    }

    // MARK: - Hover Management

    /// Closes the notch shortly after whatever kept it open has let go.
    private func closeSoonIfIdle() {
        guard vm.notchState == .open && !isHovering && !vm.isBatteryPopoverActive else { return }
        hoverTask?.cancel()
        hoverTask = Task {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            if vm.notchState == .open && !isHovering && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose {
                vm.close()
            }
        }
    }

    private func handleHover(_ hovering: Bool) {
        if coordinator.firstLaunch { return }
        hoverTask?.cancel()
        
        if hovering {
            withAnimation(animationSpring) {
                isHovering = true
            }
            
            if vm.notchState == .closed && Defaults[.enableHaptics] {
                haptics.toggle()
            }
            
            guard vm.notchState == .closed,
                  !coordinator.sneakPeek.show,
                  Defaults[.openNotchOnHover] else { return }
            
            hoverTask = Task {
                try? await Task.sleep(for: .seconds(Defaults[.minimumHoverDuration]))
                guard !Task.isCancelled else { return }
                
                guard vm.notchState == .closed,
                      isHovering,
                      !coordinator.sneakPeek.show else { return }
                
                doOpen()
            }
        } else {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                
                withAnimation(animationSpring) {
                    isHovering = false
                }
                
                if vm.notchState == .open && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose {
                    vm.close()
                }
            }
        }
    }

    // MARK: - Gesture Handling

    private func handleDownGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .closed else { return }

        if phase == .ended {
            withAnimation(animationSpring) { gestureProgress = .zero }
            return
        }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * 20
        }

        if translation > Defaults[.gestureSensitivity] {
            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
            doOpen()
        }
    }

    private func handleUpGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .open else { return }
        if coordinator.currentView == .sound && (AppVolumeMixer.shared.scrolls || RemoteMediaManager.shared.scrolls) { return }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * -20
        }

        if phase == .ended {
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
        }

        if translation > Defaults[.gestureSensitivity] {
            withAnimation(animationSpring) {
                isHovering = false
            }
            if !SharingStateManager.shared.preventNotchClose { 
                gestureProgress = .zero
                vm.close()
            }

            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
        }
    }
}

struct GeneralDropTargetDelegate: DropDelegate {
    @Binding var isTargeted: Bool

    func dropEntered(info: DropInfo) {
        isTargeted = true
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        return false
    }
}

#Preview {
    let vm = BoringViewModel()
    vm.open()
    return ContentView()
        .environmentObject(vm)
        .frame(width: vm.notchSize.width, height: vm.notchSize.height)
}
