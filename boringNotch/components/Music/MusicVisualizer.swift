//
//  MusicVisualizer.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//
import AppKit
import Cocoa
import Defaults
import SwiftUI

class AudioSpectrum: NSView {
    private var barLayers: [CAShapeLayer] = []
    private var barScales: [CGFloat] = []
    private var isPlaying: Bool = true
    private var animationTimer: Timer?
    private var isListening = false
    private var isLive = false
    private var wantsLive = false
    private let lowestLiveScale: CGFloat = 0.2
    /// Six, as on the iPhone.
    static let barCount = 6
    static let barWidth: CGFloat = 2
    static let spacing: CGFloat = 1.6
    static let height: CGFloat = 14
    static var width: CGFloat { CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing }

    /// Without the song's own sound, as when it plays over AirPlay on a HomePod (Music then sends it
    /// there itself and nothing on this Mac plays it), the bars move like a level meter: each one goes
    /// up fast and down slowly towards a level of its own that changes every moment.
    private let restingScale: CGFloat = 0.35
    private let frameInterval: TimeInterval = 1.0 / 30
    private var levels: [CGFloat] = []
    private var targets: [CGFloat] = []
    private var nextTargetAt: [TimeInterval] = []
    private var clock: TimeInterval = 0
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupBars()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupBars()
    }

    private func setupBars() {
        let barWidth = Self.barWidth
        let barCount = Self.barCount
        let spacing = Self.spacing
        let totalHeight = Self.height
        frame.size = CGSize(width: Self.width, height: totalHeight)

        for i in 0 ..< barCount {
            let xPosition = CGFloat(i) * (barWidth + spacing)
            let barLayer = CAShapeLayer()
            barLayer.frame = CGRect(x: xPosition, y: 0, width: barWidth, height: totalHeight)
            barLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            barLayer.position = CGPoint(x: xPosition + barWidth / 2, y: totalHeight / 2)
            barLayer.fillColor = NSColor.white.cgColor
            barLayer.backgroundColor = NSColor.white.cgColor
            barLayer.allowsGroupOpacity = false
            barLayer.masksToBounds = true
            let path = NSBezierPath(roundedRect: CGRect(x: 0, y: 0, width: barWidth, height: totalHeight),
                                    xRadius: barWidth / 2,
                                    yRadius: barWidth / 2)
            barLayer.path = path.cgPath
            barLayers.append(barLayer)
            barScales.append(restingScale)
            levels.append(restingScale)
            targets.append(restingScale)
            nextTargetAt.append(0)
            barLayer.transform = CATransform3DMakeScale(1, restingScale, 1)
            layer?.addSublayer(barLayer)
        }
    }
    
    private func startAnimating() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: frameInterval, repeats: true) { [weak self] _ in
            self?.updateBars()
        }
        timer.tolerance = frameInterval / 4
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }
    
    private func stopAnimating() {
        animationTimer?.invalidate()
        animationTimer = nil
        resetBars()
    }
    
    private func updateBars() {
        clock += frameInterval
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, barLayer) in barLayers.enumerated() {
            if clock >= nextTargetAt[i] {
                // The middle bars reach a little higher, as voices and melody sit there
                let middle = 1 - abs(CGFloat(i) - CGFloat(barLayers.count - 1) / 2) / CGFloat(barLayers.count)
                targets[i] = CGFloat.random(in: restingScale ... (0.75 + 0.25 * middle))
                nextTargetAt[i] = clock + TimeInterval.random(in: 0.12 ... 0.35)
            }
            let speed: CGFloat = targets[i] > levels[i] ? 0.45 : 0.12
            levels[i] += (targets[i] - levels[i]) * speed
            barScales[i] = levels[i]
            barLayer.transform = CATransform3DMakeScale(1, levels[i], 1)
        }
        CATransaction.commit()
    }
    
    private func resetBars() {
        for (i, barLayer) in barLayers.enumerated() {
            barLayer.removeAllAnimations()
            barLayer.transform = CATransform3DMakeScale(1, restingScale, 1)
            barScales[i] = restingScale
            levels[i] = restingScale
            targets[i] = restingScale
        }
    }
    
    /// A whole window closing (screen lock) may not dismantle this, and the tap would run on for good.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            setListening(false)
            animationTimer?.invalidate()
            animationTimer = nil
        } else {
            setPlaying(isPlaying, live: wantsLive)
        }
    }

    func setPlaying(_ playing: Bool, live: Bool) {
        isPlaying = playing
        wantsLive = live
        setListening(playing && live)
        if !isPlaying {
            stopAnimating()
        } else if !isLive {
            startAnimating()
        }
    }

    private func setListening(_ listening: Bool) {
        guard listening != isListening else { return }
        isListening = listening
        if listening {
            MusicAudioMeter.shared.add(self, bundleID: MusicManager.shared.bundleIdentifier) { [weak self] levels in
                self?.show(levels)
            }
        } else {
            MusicAudioMeter.shared.remove(self)
            show(nil)
        }
    }

    /// The real levels of the song. Without any, the bars go back to animating.
    private func show(_ levels: [CGFloat]?) {
        guard let levels else {
            guard isLive else { return }
            isLive = false
            resetBars()
            if isPlaying {
                startAnimating()
            }
            return
        }

        if !isLive {
            isLive = true
            animationTimer?.invalidate()
            animationTimer = nil
            barLayers.forEach { $0.removeAllAnimations() }
        }

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.06)
        for (bar, level) in zip(barLayers, levels) {
            bar.transform = CATransform3DMakeScale(1, lowestLiveScale + (1 - lowestLiveScale) * level, 1)
        }
        CATransaction.commit()
    }
}

struct AudioSpectrumView: NSViewRepresentable {
    @Binding var isPlaying: Bool
    @Default(.liveMusicVisualizer) private var live
    
    func makeNSView(context: Context) -> AudioSpectrum {
        let spectrum = AudioSpectrum()
        spectrum.setPlaying(isPlaying, live: live)
        return spectrum
    }
    
    func updateNSView(_ nsView: AudioSpectrum, context: Context) {
        nsView.setPlaying(isPlaying, live: live)
    }
    
    static func dismantleNSView(_ nsView: AudioSpectrum, coordinator: ()) {
        nsView.setPlaying(false, live: false)
    }
}

#Preview {
    AudioSpectrumView(isPlaying: .constant(true))
        .frame(width: 16, height: 20)
        .padding()
}
