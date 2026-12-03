import AppKit
import QuartzCore

/// Transient scene and word accents, independent of the view lifecycle and typography style.
enum StageEffects {
    static let cameraPulseKey = "stageCameraPulse"

    static func addOutgoingAfterimage(
        for prevLine: LyricLine,
        in parent: CALayer,
        size: CGSize,
        backingScale: CGFloat,
        accent: NSColor
    ) {
        let w = size.width
        let h = size.height
        let fontSize = min(54, max(30, round(w * 0.044)))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
        let boxSize = CGSize(width: floor(w * 0.84), height: ceil(fontSize * 1.8))
        guard let img = StageTextRenderer.rasterizeWord(
            prevLine.text,
            font: font,
            size: boxSize,
            scale: backingScale,
            color: accent.withAlphaComponent(0.36),
            glowColor: accent,
            glowBlur: 18
        ) else { return }

        let ghost = CALayer()
        ghost.bounds = CGRect(origin: .zero, size: boxSize)
        ghost.position = CGPoint(x: w / 2, y: h * 0.54)
        ghost.contents = img
        ghost.contentsScale = backingScale
        ghost.opacity = 0
        parent.addSublayer(ghost)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.96
        scaleAnim.toValue = 1.32

        let moveAnim = CABasicAnimation(keyPath: "position.y")
        moveAnim.fromValue = h * 0.52
        moveAnim.toValue = h * 0.62

        let fadeAnim = CAKeyframeAnimation(keyPath: "opacity")
        fadeAnim.keyTimes = [0, 0.2, 1.0]
        fadeAnim.values = [0.42, 0.28, 0.0]

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, moveAnim, fadeAnim]
        group.duration = 0.46
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ghost.add(group, forKey: "afterimageExit")
    }

    static func applyCameraBeatPulse(
        in parent: CALayer,
        words: [StageWordTimeline.WordUnit],
        nowTime: TimeInterval,
        lineTime: TimeInterval
    ) {
        guard !words.isEmpty else { return }
        let lineEnd = (words.last?.end ?? (nowTime + 2)) + 0.85
        let remaining = max(0.08, lineEnd - nowTime)
        let seed = floor(lineTime * 1000)

        var times: [TimeInterval] = [nowTime]
        var scales: [CGFloat] = [1.0]
        var tilts: [CGFloat] = [0.0]

        for (idx, word) in words.enumerated() {
            let isHeavy = idx == 0 || idx == words.count - 1 || (word.end - word.start) >= 0.45 || idx.isMultiple(of: 3)
            guard isHeavy, word.start > nowTime, word.start + 0.24 < lineEnd else { continue }
            let pre = max(nowTime, word.start - 0.03)
            let peak = word.start + 0.05
            let settle = word.start + 0.24
            if pre > (times.last ?? nowTime) {
                times.append(pre)
                scales.append(1.0)
                tilts.append(0.0)
            }
            if peak > (times.last ?? nowTime) {
                let kick: CGFloat = idx == words.count - 1 ? 1.052 : 1.032
                let tiltDir: CGFloat = StageWordAnimation.lineRandom(seed: seed + Double(idx), offset: 31) < 0.5 ? -1 : 1
                times.append(peak)
                scales.append(kick)
                tilts.append(tiltDir * (idx == words.count - 1 ? 0.018 : 0.010))
            }
            if settle > (times.last ?? nowTime) {
                times.append(settle)
                scales.append(1.0)
                tilts.append(0.0)
            }
        }

        guard times.count > 1 else { return }
        times.append(lineEnd)
        scales.append(1.0)
        tilts.append(0.0)

        let keyTimes = StageWordAnimation.normalizedKeyTimes(times, from: nowTime, duration: remaining)
        let group = StageWordAnimation.animationGroup([
            StageWordAnimation.keyframeAnimation(keyPath: "transform.scale", keyTimes: keyTimes, values: scales, duration: remaining),
            StageWordAnimation.keyframeAnimation(keyPath: "transform.rotation.z", keyTimes: keyTimes, values: tilts, duration: remaining),
        ], duration: remaining)
        parent.add(group, forKey: Self.cameraPulseKey)
    }

    /// EVA / Lumiere-style 4-point cross flare (`✦`) that flashes white-hot when a key word lands.
    static func addCrossStarburst(
        in parent: CALayer,
        center: CGPoint,
        wordSize: CGSize,
        word: StageWordTimeline.WordUnit,
        isLast: Bool,
        nowTime: TimeInterval,
        remaining: TimeInterval,
        isPlaying: Bool,
        accent: NSColor
    ) {
        let burstEnd = word.start + 0.52
        guard isPlaying, burstEnd > nowTime else { return }

        let armH = max(wordSize.width, 72) * (isLast ? 1.65 : 1.25)
        let armV = max(wordSize.height, 64) * (isLast ? 2.10 : 1.55)
        let diag = min(armH, armV) * 0.48

        let crossPath = CGMutablePath()
        crossPath.move(to: CGPoint(x: -armH, y: 0))
        crossPath.addLine(to: CGPoint(x: armH, y: 0))
        crossPath.move(to: CGPoint(x: 0, y: -armV))
        crossPath.addLine(to: CGPoint(x: 0, y: armV))
        crossPath.move(to: CGPoint(x: -diag, y: -diag))
        crossPath.addLine(to: CGPoint(x: diag, y: diag))
        crossPath.move(to: CGPoint(x: -diag, y: diag))
        crossPath.addLine(to: CGPoint(x: diag, y: -diag))

        let crossHalo = CAShapeLayer()
        crossHalo.path = crossPath
        crossHalo.strokeColor = accent.withAlphaComponent(0.36).cgColor
        crossHalo.lineWidth = isLast ? 7.0 : 5.0
        crossHalo.lineCap = .round

        let crossLayer = makeBurstLayer(
            path: crossPath,
            position: center,
            strokeColor: NSColor.white.cgColor,
            lineWidth: isLast ? 2.6 : 1.8,
            lineCap: .round
        )
        crossLayer.addSublayer(crossHalo)
        parent.addSublayer(crossLayer)

        addScaleOpacityBurst(
            to: crossLayer,
            wordStart: word.start,
            peakTime: min(burstEnd, max(nowTime, word.start) + 0.06),
            endTime: burstEnd,
            nowTime: nowTime,
            remaining: remaining,
            scales: (0.1, 0.15, 1.15, 1.65),
            opacities: (0, 0, 1.0, 0)
        )
    }

    /// Expanding concentric shockwave ring (`ringOrnament` from Folia `hanabi`).
    static func addShockwaveRing(
        in parent: CALayer,
        center: CGPoint,
        wordSize: CGSize,
        word: StageWordTimeline.WordUnit,
        isLast: Bool,
        nowTime: TimeInterval,
        remaining: TimeInterval,
        isPlaying: Bool,
        accent: NSColor
    ) {
        let ringEnd = word.start + 0.68
        guard isPlaying, ringEnd > nowTime else { return }

        let baseR = max(wordSize.width, wordSize.height) * (isLast ? 0.85 : 0.62)
        let ringPath = CGMutablePath()
        ringPath.addEllipse(in: CGRect(x: -baseR, y: -baseR, width: baseR * 2, height: baseR * 2))

        let ringLayer = makeBurstLayer(
            path: ringPath,
            position: center,
            strokeColor: accent.blended(withFraction: 0.35, of: .white)?.cgColor ?? accent.cgColor,
            lineWidth: isLast ? 2.4 : 1.6
        )
        if !isLast {
            ringLayer.lineDashPattern = [10, 6]
        }
        parent.addSublayer(ringLayer)

        addScaleOpacityBurst(
            to: ringLayer,
            wordStart: word.start,
            peakTime: min(ringEnd, max(nowTime, word.start) + 0.10),
            endTime: ringEnd,
            nowTime: nowTime,
            remaining: remaining,
            scales: (0.2, 0.25, 0.85, isLast ? 2.25 : 1.75),
            opacities: (0, 0, 0.92, 0)
        )
    }

    /// Geometric PV ornaments (`◇` diamond frame, `⌜⌟` corner brackets, or diagonal slash) for `.inkTrace`.
    static func addGeometricOrnament(
        in parent: CALayer,
        center: CGPoint,
        wordSize: CGSize,
        word: StageWordTimeline.WordUnit,
        wordIndex: Int,
        isLast: Bool,
        nowTime: TimeInterval,
        remaining: TimeInterval,
        isPlaying: Bool,
        accent: NSColor
    ) {
        let end = word.start + 0.62
        guard isPlaying, end > nowTime else { return }

        let path = CGMutablePath()
        let hw = wordSize.width / 2 + 12
        let hh = wordSize.height / 2 + 10
        let kind = (wordIndex + Int(floor(word.start * 10))) % 3

        switch kind {
        case 0:
            // Rotating diamond frame (`◇`).
            let r = max(hw, hh) * 1.15
            path.move(to: CGPoint(x: 0, y: r))
            path.addLine(to: CGPoint(x: r, y: 0))
            path.addLine(to: CGPoint(x: 0, y: -r))
            path.addLine(to: CGPoint(x: -r, y: 0))
            path.closeSubpath()
        case 1:
            // Corner HUD target brackets (`⌜ ⌟`).
            let arm: CGFloat = 14
            path.move(to: CGPoint(x: -hw, y: hh - arm))
            path.addLine(to: CGPoint(x: -hw, y: hh))
            path.addLine(to: CGPoint(x: -hw + arm, y: hh))
            path.move(to: CGPoint(x: hw - arm, y: -hh))
            path.addLine(to: CGPoint(x: hw, y: -hh))
            path.addLine(to: CGPoint(x: hw, y: -hh + arm))
        default:
            // Diagonal katana slash line across the word.
            let sx = hw * 1.45
            let sy = hh * 1.25
            path.move(to: CGPoint(x: -sx, y: -sy))
            path.addLine(to: CGPoint(x: sx, y: sy))
        }

        let layer = makeBurstLayer(
            path: path,
            position: center,
            strokeColor: (isLast ? NSColor.white : accent).cgColor,
            lineWidth: isLast ? 2.2 : 1.6
        )
        parent.addSublayer(layer)

        addScaleOpacityBurst(
            to: layer,
            wordStart: word.start,
            peakTime: min(end, max(nowTime, word.start) + 0.09),
            endTime: end,
            nowTime: nowTime,
            remaining: remaining,
            scales: (0.4, 0.45, 1.08, 1.42),
            opacities: (0, 0, 0.90, 0),
            rotations: (-0.35, -0.35, 0.0, 0.22)
        )
    }

    static func addSparksIfNeeded(
        in parent: CALayer,
        center: CGPoint,
        wordSize: CGSize,
        word: StageWordTimeline.WordUnit,
        isLast: Bool,
        nowTime: TimeInterval,
        remaining: TimeInterval,
        isPlaying: Bool,
        accent: NSColor
    ) {
        let sparkDuration = 0.62
        let sparkEnd = word.start + sparkDuration
        guard isPlaying, sparkEnd > nowTime else { return }

        let count = isLast ? 20 : 11
        let reach = max(wordSize.width, wordSize.height) * (isLast ? 1.55 : 0.98)
        let seed = floor(word.start * 1000)

        let sparkPath = CGMutablePath()
        for i in 0..<count {
            let jitter = Double(StageWordAnimation.lineRandom(seed: seed, offset: Double(i))) * 0.75
            let angle = 2 * .pi * (Double(i) + jitter) / Double(count)
            let dx = CGFloat(cos(angle))
            let dy = CGFloat(sin(angle))
            let inner = max(wordSize.width, wordSize.height) * 0.28
            let outer = inner + reach * (0.50 + 0.65 * StageWordAnimation.lineRandom(seed: seed, offset: Double(i) + 40))
            sparkPath.move(to: CGPoint(x: center.x + dx * inner, y: center.y + dy * inner))
            sparkPath.addLine(to: CGPoint(x: center.x + dx * outer, y: center.y + dy * outer))
        }

        let sparkLayer = makeBurstLayer(
            path: sparkPath,
            position: .zero,
            strokeColor: accent.blended(withFraction: 0.5, of: .white)?.cgColor ?? accent.cgColor,
            lineWidth: isLast ? 2.4 : 1.7,
            lineCap: .round
        )
        parent.addSublayer(sparkLayer)

        var times: [TimeInterval] = [nowTime]
        var headVals: [CGFloat] = [0]
        var tailVals: [CGFloat] = [0]
        var opVals: [Float] = [0]

        if word.start > nowTime {
            times.append(word.start)
            headVals.append(0)
            tailVals.append(0)
            opVals.append(0)
        }
        let peak = min(sparkEnd, max(nowTime, word.start) + sparkDuration * 0.28)
        if peak > (times.last ?? nowTime) {
            times.append(peak)
            headVals.append(0.88)
            tailVals.append(0.18)
            opVals.append(1.0)
        }
        if sparkEnd > (times.last ?? nowTime) {
            times.append(sparkEnd)
            headVals.append(1.0)
            tailVals.append(0.95)
            opVals.append(0)
        }

        let endT = nowTime + remaining
        if endT > (times.last ?? nowTime) {
            times.append(endT)
            headVals.append(1.0)
            tailVals.append(1.0)
            opVals.append(0)
        }
        guard times.count > 1 else { return }

        let keyTimes = StageWordAnimation.normalizedKeyTimes(times, from: nowTime, duration: remaining)
        let group = StageWordAnimation.animationGroup([
            StageWordAnimation.keyframeAnimation(keyPath: "strokeEnd", keyTimes: keyTimes, values: headVals, duration: remaining),
            StageWordAnimation.keyframeAnimation(keyPath: "strokeStart", keyTimes: keyTimes, values: tailVals, duration: remaining),
            StageWordAnimation.keyframeAnimation(keyPath: "opacity", keyTimes: keyTimes, values: opVals, duration: remaining),
        ], duration: remaining)
        sparkLayer.add(group, forKey: StageWordAnimation.key)
    }

    private static func makeBurstLayer(
        path: CGPath,
        position: CGPoint,
        strokeColor: CGColor,
        lineWidth: CGFloat,
        lineCap: CAShapeLayerLineCap = .butt
    ) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.path = path
        layer.position = position
        layer.fillColor = nil
        layer.strokeColor = strokeColor
        layer.lineWidth = lineWidth
        layer.lineCap = lineCap
        layer.opacity = 0
        return layer
    }

    private static func addScaleOpacityBurst(
        to layer: CALayer,
        wordStart: TimeInterval,
        peakTime: TimeInterval,
        endTime: TimeInterval,
        nowTime: TimeInterval,
        remaining: TimeInterval,
        scales: (initial: CGFloat, wait: CGFloat, peak: CGFloat, end: CGFloat),
        opacities: (initial: Float, wait: Float, peak: Float, end: Float),
        rotations: (initial: CGFloat, wait: CGFloat, peak: CGFloat, end: CGFloat)? = nil
    ) {
        var times: [TimeInterval] = [nowTime]
        var scaleVals: [CGFloat] = [scales.initial]
        var opVals: [Float] = [opacities.initial]
        var rotVals: [CGFloat] = rotations.map { [$0.initial] } ?? []

        if wordStart > nowTime {
            times.append(wordStart)
            scaleVals.append(scales.wait)
            opVals.append(opacities.wait)
            if let rotations { rotVals.append(rotations.wait) }
        }
        if peakTime > (times.last ?? nowTime) {
            times.append(peakTime)
            scaleVals.append(scales.peak)
            opVals.append(opacities.peak)
            if let rotations { rotVals.append(rotations.peak) }
        }
        if endTime > (times.last ?? nowTime) {
            times.append(endTime)
            scaleVals.append(scales.end)
            opVals.append(opacities.end)
            if let rotations { rotVals.append(rotations.end) }
        }
        let endT = nowTime + remaining
        if endT > (times.last ?? nowTime) {
            times.append(endT)
            scaleVals.append(scales.end)
            opVals.append(opacities.end)
            if let rotations { rotVals.append(rotations.end) }
        }
        guard times.count > 1 else { return }

        let keyTimes = StageWordAnimation.normalizedKeyTimes(times, from: nowTime, duration: remaining)
        var animations: [CAAnimation] = [
            StageWordAnimation.keyframeAnimation(keyPath: "transform.scale", keyTimes: keyTimes, values: scaleVals, duration: remaining),
            StageWordAnimation.keyframeAnimation(keyPath: "opacity", keyTimes: keyTimes, values: opVals, duration: remaining),
        ]
        if rotations != nil {
            animations.append(
                StageWordAnimation.keyframeAnimation(keyPath: "transform.rotation.z", keyTimes: keyTimes, values: rotVals, duration: remaining)
            )
        }
        layer.add(StageWordAnimation.animationGroup(animations, duration: remaining), forKey: StageWordAnimation.key)
    }
}
