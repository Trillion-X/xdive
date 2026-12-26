import CoreGraphics
import Foundation
import SwiftUI
import Testing

@testable import XdiveClient

@Suite struct LivingSignalTests {
    @Test func canonicalTokensMatchSharedContract() {
        #expect(LivingSignalTokens.enterBezier == (0.16, 1.0, 0.3, 1.0))
        #expect(LivingSignalTokens.exitBezier == (0.4, 0.0, 1.0, 1.0))
        #expect(LivingSignalTokens.attackMs == 30.0)
        #expect(LivingSignalTokens.releaseMs == 120.0)
        #expect(LivingSignalTokens.noiseGate == 0.015)
        #expect(LivingSignalTokens.blurFactor == 0.5)
        #expect(LivingSignalTokens.defaultStrandCount == 20)
    }

    @Test func polarHarmonicRadiusIsDeterministicPeriodicAndNonNegative() {
        let harmonics = [
            LivingSignalMath.HarmonicTerm(k: 2, amplitude: 12, speed: 0.8, phase: 0.3),
            LivingSignalMath.HarmonicTerm(k: 3, amplitude: 7, speed: -1.1, phase: 1.2),
            LivingSignalMath.HarmonicTerm(k: 5, amplitude: 4, speed: 1.7, phase: 0.5),
        ]
        let r0 = LivingSignalMath.polarHarmonicRadius(theta: 0, time: 2.5, baseRadius: 100, harmonics: harmonics)
        let rTau = LivingSignalMath.polarHarmonicRadius(theta: Double.pi * 2.0, time: 2.5, baseRadius: 100, harmonics: harmonics)
        #expect(abs(r0 - rTau) < 1e-9)

        let expected = 100.0
            + 12.0 * sin(2.0 * 0.7 + 0.3 + 0.8 * 1.25)
            + 7.0 * sin(3.0 * 0.7 + 1.2 - 1.1 * 1.25)
            + 4.0 * sin(5.0 * 0.7 + 0.5 + 1.7 * 1.25)
        let actual = LivingSignalMath.polarHarmonicRadius(theta: 0.7, time: 1.25, baseRadius: 100, harmonics: harmonics)
        #expect(abs(actual - expected) < 1e-9)

        let clamped = LivingSignalMath.polarHarmonicRadius(
            theta: Double.pi * 1.5,
            time: 0,
            baseRadius: 10,
            harmonics: [LivingSignalMath.HarmonicTerm(k: 1, amplitude: 50, speed: 0)]
        )
        #expect(clamped == 0)
    }

    @Test func stepEnvelopeEnforcesAsymmetricAttackReleaseAndNoiseGate() {
        #expect(LivingSignalMath.stepEnvelope(previous: 0, target: 0.014, dtMs: 30) == 0)
        #expect(LivingSignalMath.stepEnvelope(previous: 0, target: 0.015, dtMs: 30) == 0)

        let attack = LivingSignalMath.stepEnvelope(previous: 0, target: 1, dtMs: 30)
        let releaseDrop = 1.0 - LivingSignalMath.stepEnvelope(previous: 1, target: 0, dtMs: 30)
        #expect(attack > 0.60 && attack < 0.65)
        #expect(releaseDrop > 0.20 && releaseDrop < 0.25)
        #expect(attack > releaseDrop * 2.5)
    }

    @Test func cubicBezierEvaluatorMatchesEnterExitAndOvershootCurves() {
        let enter = LivingSignalTokens.enterBezier
        let exit = LivingSignalTokens.exitBezier

        #expect(LivingSignalMath.evaluateCubicBezier(t: 0, p1x: enter.0, p1y: enter.1, p2x: enter.2, p2y: enter.3) == 0)
        #expect(LivingSignalMath.evaluateCubicBezier(t: 1, p1x: enter.0, p1y: enter.1, p2x: enter.2, p2y: enter.3) == 1)
        #expect(LivingSignalMath.evaluateCubicBezier(t: 0, p1x: exit.0, p1y: exit.1, p2x: exit.2, p2y: exit.3) == 0)
        #expect(LivingSignalMath.evaluateCubicBezier(t: 1, p1x: exit.0, p1y: exit.1, p2x: exit.2, p2y: exit.3) == 1)

        let enterMid = LivingSignalMath.evaluateCubicBezier(t: 0.5, p1x: enter.0, p1y: enter.1, p2x: enter.2, p2y: enter.3)
        let exitMid = LivingSignalMath.evaluateCubicBezier(t: 0.5, p1x: exit.0, p1y: exit.1, p2x: exit.2, p2y: exit.3)
        #expect(enterMid > 0.85 && enterMid < 1.0)
        #expect(exitMid > 0.0 && exitMid < 0.35)

        let overshoot = LivingSignalMath.evaluateCubicBezier(t: 0.55, p1x: 0.34, p1y: 1.56, p2x: 0.64, p2y: 1.0)
        #expect(overshoot > 1.0)
    }

    @Test func liquidStrandMaintainsHollowCenterAndBraidsAcrossTwelveBands() {
        let baseRadius = 100.0
        let twelveBand = [0.85, 0.78, 0.70, 0.62, 0.55, 0.48, 0.42, 0.36, 0.30, 0.24, 0.18, 0.12]
        let triad = LivingSignalMath.extractSignalTriad(bands: twelveBand, fallbackLevel: 0.5)
        #expect(triad.low > triad.mid && triad.mid > triad.high)

        let center = CGPoint(x: 160, y: 160)
        var radialOffsets: [Double] = []
        var strands: [LivingSignalMath.LiquidStrand] = []
        for idx in 0..<LivingSignalTokens.defaultStrandCount {
            let strand = LivingSignalMath.liquidStrand(
                center: center,
                baseRadius: baseRadius,
                time: 1.4,
                strandIndex: idx,
                strandCount: LivingSignalTokens.defaultStrandCount,
                bands: twelveBand,
                strength: 0.82,
                sampleCount: 64,
                level: 0.6
            )
            strands.append(strand)
            #expect(strand.points.count == 64)
            #expect(strand.strokeWidth >= 0.8 && strand.strokeWidth <= 1.8)
            #expect(strand.opacity >= 0.25 && strand.opacity <= 0.85)
            radialOffsets.append(strand.radialOffset)
            for pt in strand.points {
                #expect(pt.r > baseRadius * 0.25, "hollow core invariant (>25% R) broken: \(pt.r)")
            }
            if idx == 10 {
                let radii = strand.points.map(\.r)
                let activeExcursion = ((radii.max() ?? 0) - (radii.min() ?? 0)) / (2.0 * baseRadius)
                #expect(activeExcursion >= 0.18, "active fluid strand must weave organically (>=18% R), got \(activeExcursion)")
            }
        }
        #expect((radialOffsets.first ?? 0) < 0 && (radialOffsets.last ?? 0) > 0)

        // Even at rest (zero bands / level), strands hold organic multi-directional waves (>=12% R) and stay deterministic.
        let restA = LivingSignalMath.liquidStrand(
            center: center,
            baseRadius: baseRadius,
            time: 0.0,
            strandIndex: 10,
            strandCount: LivingSignalTokens.defaultStrandCount,
            bands: [0, 0, 0],
            strength: 0.80,
            sampleCount: 64,
            level: 0
        )
        let restB = LivingSignalMath.liquidStrand(
            center: center,
            baseRadius: baseRadius,
            time: 0.0,
            strandIndex: 10,
            strandCount: LivingSignalTokens.defaultStrandCount,
            bands: [0, 0, 0],
            strength: 0.80,
            sampleCount: 64,
            level: 0
        )
        #expect(restA == restB)
        let restRadii = restA.points.map(\.r)
        let restExcursion = ((restRadii.max() ?? 0) - (restRadii.min() ?? 0)) / (2.0 * baseRadius)
        #expect(restExcursion >= 0.12, "resting fluid strand must still weave organically (>=12% R), got \(restExcursion)")

        // Adjacent strands diverge independently rather than stacking as concentric rings.
        let meanSep = zip(strands[0].points, strands[1].points)
            .reduce(0.0) { $0 + hypot($1.0.x - $1.1.x, $1.0.y - $1.1.y) } / Double(strands[0].points.count)
        #expect(meanSep > baseRadius * 0.15)
    }

    @Test func voiceSignatureLocksSmoothlyAndDeterministically() {
        let bands = [0.9, 0.45, 0.2]
        let live = LivingSignalMath.normalizeVoiceSignature(bands: bands, sampleCount: 48, lockProgress: 0)
        let locked = LivingSignalMath.normalizeVoiceSignature(bands: bands, sampleCount: 48, lockProgress: 1)
        #expect(live.count == 48 && locked.count == 48)
        #expect(live == LivingSignalMath.normalizeVoiceSignature(bands: bands, sampleCount: 48, lockProgress: 0))
        for v in live + locked {
            #expect(v >= 0 && v <= 1)
        }
        func variance(_ arr: [Double]) -> Double {
            let mean = arr.reduce(0, +) / Double(arr.count)
            return arr.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(arr.count)
        }
        #expect(variance(locked) < variance(live))
    }

    @Test func cornerBracketsFlyInwardAndLockOntoTargetRect() {
        let rect = CGRect(x: 100, y: 80, width: 220, height: 120)
        let start = LivingSignalMath.cornerBracketLayout(rect: rect, progress: 0)
        let locked = LivingSignalMath.cornerBracketLayout(rect: rect, progress: 1)
        #expect(start.corners.count == 4)
        #expect(locked.corners.count == 4)
        #expect(start.insetOffset > 15)
        #expect(locked.insetOffset == 0)
        #expect(locked.opacity == 1)
        #expect(locked.corners[0].vertex == CGPoint(x: 100, y: 80))
        #expect(locked.corners[1].vertex == CGPoint(x: 320, y: 80))
        #expect(locked.corners[2].vertex == CGPoint(x: 100, y: 200))
        #expect(locked.corners[3].vertex == CGPoint(x: 320, y: 200))
    }

    @MainActor @Test func overlayControllerTogglesHideForCaptureCleanly() {
        let controller = OverlayController()
        #expect(controller.model.hideForCapture == false)
        controller.setVisibleToCapture(true)
        #expect(controller.model.hideForCapture == true)
        controller.setVisibleToCapture(false)
        #expect(controller.model.hideForCapture == false)
    }

    @Test func materializeModifierRespectsReduceMotionAndActiveShimmer() {
        let hidden = LivingMaterializeState.resolve(visible: false, active: false, reduceMotion: false)
        #expect(hidden.opacity == 0 && hidden.scale < 1 && hidden.offsetY > 0 && hidden.blurRadius > 0)

        let active = LivingMaterializeState.resolve(visible: true, active: true, reduceMotion: false)
        #expect(active.opacity == 1 && active.scale == 1 && active.offsetY == 0 && active.blurRadius == 0 && active.shimmerOpacity > 0)

        let reducedHidden = LivingMaterializeState.resolve(visible: false, active: true, reduceMotion: true)
        #expect(reducedHidden.opacity == 0 && reducedHidden.scale == 1 && reducedHidden.offsetY == 0 && reducedHidden.blurRadius == 0 && reducedHidden.shimmerOpacity == 0)

        let reducedActive = LivingMaterializeState.resolve(visible: true, active: true, reduceMotion: true)
        #expect(reducedActive.opacity == 1 && reducedActive.scale == 1 && reducedActive.shimmerOpacity == 0)
    }

    @Test func deterministicGrainIsReproducibleAndViewsConstructCleanly() {
        let a = LivingSignalMath.deterministicGrainPoints(seed: 42, count: 32, size: CGSize(width: 300, height: 300))
        let b = LivingSignalMath.deterministicGrainPoints(seed: 42, count: 32, size: CGSize(width: 300, height: 300))
        #expect(a == b && a.count == 32)

        let customColors = [Theme.Palette.canopy, Theme.Palette.sky, Theme.Palette.landed]
        let orb = LivingOrbView(level: 0.6, bands: [0.7, 0.5, 0.3], time: 1.0, colors: customColors, strandCount: 20, reduceMotion: false)
        let brackets = CornerBracketLockView(targetRect: CGRect(x: 10, y: 10, width: 100, height: 60), progress: 0.8, color: Theme.Palette.canopy, reduceMotion: false)
        #expect(orb.strandCount == 20)
        #expect(brackets.progress == 0.8)
    }

    @Test func centerWaveRadiatesSymmetricallyAndSupportsCompactAndActorAvatar() {
        let active = LivingSignalMath.centerWaveAmplitudes(
            bands: [0.85, 0.65, 0.4],
            level: 0.8,
            time: 1.3,
            barCount: 21,
            strength: 0.85,
            reduceMotion: false
        )
        #expect(active.count == 21)
        for i in 0..<active.count {
            #expect(active[i] == active[active.count - 1 - i])
            #expect(active[i] >= 0 && active[i] <= 1)
        }
        #expect(active[10] > active[0])

        let resting = LivingSignalMath.centerWaveAmplitudes(
            bands: [0, 0, 0],
            level: 0,
            time: 1.3,
            barCount: 21,
            strength: 0.85,
            reduceMotion: false
        )
        #expect((resting.max() ?? 1) < 0.12)

        let reducedA = LivingSignalMath.centerWaveAmplitudes(bands: [0.8, 0.5, 0.3], level: 0.7, time: 0.5, barCount: 13, strength: 0.8, reduceMotion: true)
        let reducedB = LivingSignalMath.centerWaveAmplitudes(bands: [0.8, 0.5, 0.3], level: 0.7, time: 9.5, barCount: 13, strength: 0.8, reduceMotion: true)
        #expect(reducedA == reducedB)

        let compactWave = CenterWaveView(signal: [0.7, 0.5, 0.3], accent: Theme.Palette.canopy, active: true, compact: true)
        let actorWave = CenterWaveView(signal: [0.6, 0.4, 0.2], accent: Theme.Palette.sky, active: true, compact: false) {
            Circle().fill(Theme.Palette.sky).frame(width: 24, height: 24)
        }
        #expect(compactWave.barCount == 13)
        #expect(actorWave.barCount == 21)
    }

    @Test func silkRibbonPointsStaysCalmAtSilenceScalesWithVoiceAndLocksInReduceMotion() {
        func maxDisplacement(level: Double, active: Bool, time: Double) -> Double {
            (0..<14).map { idx in
                LivingSignalMath.silkRibbonPoints(
                    ribbonIndex: idx,
                    ribbonCount: 14,
                    sampleCount: 64,
                    bands: [level, level * 0.85, level * 0.7],
                    level: level,
                    time: time,
                    active: active,
                    reduceMotion: false
                ).points.map { abs($0.offsetY) }.max() ?? 0
            }.max() ?? 0
        }

        let silentIdleT0 = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 6,
            ribbonCount: 14,
            sampleCount: 64,
            bands: [0, 0, 0],
            level: 0,
            time: 0.0,
            active: false,
            reduceMotion: false
        )
        let silentIdleT1 = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 6,
            ribbonCount: 14,
            sampleCount: 64,
            bands: [0, 0, 0],
            level: 0,
            time: 1.35,
            active: false,
            reduceMotion: false
        )
        let speakingT1 = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 6,
            ribbonCount: 14,
            sampleCount: 64,
            bands: [0.85, 0.70, 0.55],
            level: 0.80,
            time: 1.35,
            active: true,
            reduceMotion: false
        )

        #expect(silentIdleT0.points.count == 64)
        #expect(abs((silentIdleT0.points.first?.offsetY ?? 1)) < 1e-6)
        #expect(abs((silentIdleT0.points.last?.offsetY ?? 1)) < 1e-6)

        // Smoothness across consecutive samples.
        let maxStepDelta = zip(speakingT1.points, speakingT1.points.dropFirst())
            .map { abs($1.offsetY - $0.offsetY) }
            .max() ?? 1.0
        #expect(maxStepDelta < 0.2)

        // Silent (level == 0, both idle and listening-in-silence): calm resting filament with near-zero drift.
        let silentPeakIdle = maxDisplacement(level: 0.0, active: false, time: 1.35)
        let silentPeakListening = maxDisplacement(level: 0.0, active: true, time: 1.35)
        let silentSubThreshold = maxDisplacement(level: 0.02, active: true, time: 1.35)
        let speakingPeak = maxDisplacement(level: 0.80, active: true, time: 1.35)
        let maxSilentDriftPerPoint = zip(silentIdleT0.points, silentIdleT1.points)
            .map { abs($1.offsetY - $0.offsetY) }
            .max() ?? 1.0

        #expect(silentPeakIdle < 0.04, "silent idle filament must stay calm (< 0.04), got \(silentPeakIdle)")
        #expect(silentPeakListening < 0.04, "silent listening filament must not flap (< 0.04), got \(silentPeakListening)")
        #expect(silentSubThreshold < 0.04, "sub-threshold (<0.025) audio must stay calm, got \(silentSubThreshold)")
        #expect(maxSilentDriftPerPoint < 0.01, "silent drift must be near-zero, got \(maxSilentDriftPerPoint)")
        #expect(silentPeakListening < speakingPeak * 0.12, "silent displacement must be < 12% of active speaking displacement")
        #expect(speakingPeak > silentPeakListening * 4.0, "speaking displacement at level 0.8 must be > 4x silent displacement")

        // Strict monotonic scaling with real voice energy across speaking levels.
        let levels = [0.0, 0.2, 0.45, 0.65, 0.80, 1.0]
        let peaks = levels.map { maxDisplacement(level: $0, active: true, time: 1.35) }
        for i in 1..<peaks.count {
            #expect(peaks[i] > peaks[i - 1], "expected peak at level \(levels[i]) (\(peaks[i])) > level \(levels[i - 1]) (\(peaks[i - 1]))")
        }

        // Phase velocity in LivingSignalSmoother stays near-still during silence and accelerates during speech.
        let silentSmoother = LivingSignalSmoother()
        _ = silentSmoother.sample(level: 0, bands: [0, 0, 0], active: true, now: 1.0, initialTime: 0)
        var silentSnap = silentSmoother.sample(level: 0, bands: [0, 0, 0], active: true, now: 1.0)
        for step in 1...60 {
            silentSnap = silentSmoother.sample(level: 0, bands: [0, 0, 0], active: true, now: 1.0 + Double(step) / 60.0)
        }
        let voiceSmoother = LivingSignalSmoother()
        _ = voiceSmoother.sample(level: 0.8, bands: [0.8, 0.8, 0.8], active: true, now: 1.0, initialTime: 0)
        var voiceSnap = voiceSmoother.sample(level: 0.8, bands: [0.8, 0.8, 0.8], active: true, now: 1.0)
        for step in 1...60 {
            voiceSnap = voiceSmoother.sample(level: 0.8, bands: [0.8, 0.8, 0.8], active: true, now: 1.0 + Double(step) / 60.0)
        }
        #expect(silentSnap.phaseTime < 0.08, "silent phase drift over 1s must be tiny, got \(silentSnap.phaseTime)")
        #expect(voiceSnap.phaseTime > 1.0, "speaking phase velocity over 1s must be energetic, got \(voiceSnap.phaseTime)")

        // Reduce Motion is strictly deterministic across timestamps.
        let reducedA = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 4,
            ribbonCount: 14,
            sampleCount: 48,
            bands: [0.7, 0.5, 0.3],
            level: 0.65,
            time: 0.4,
            active: true,
            reduceMotion: true
        )
        let reducedB = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 4,
            ribbonCount: 14,
            sampleCount: 48,
            bands: [0.7, 0.5, 0.3],
            level: 0.65,
            time: 9.2,
            active: true,
            reduceMotion: true
        )
        #expect(reducedA == reducedB)

        let silentWave = CenterWaveView(signal: [0, 0, 0], active: true, time: 1.2, ribbonCount: 14)
        let silkWave = CenterWaveView(signal: [0.8, 0.7, 0.6], active: true, time: 1.2, ribbonCount: 14)
        #expect(silentWave.level == 0)
        #expect(silkWave.ribbonCount == 14)
    }

    @Test func hazyBloomTokensAndDisplayRateSmootherEliminateStepJumps() {
        #expect(LivingSignalTokens.outerHazeBlurRadius == 14.0)
        #expect(LivingSignalTokens.midMistBlurRadius == 6.0)
        #expect(LivingSignalTokens.wispCoreOpacityMin == 0.14)
        #expect(LivingSignalTokens.wispCoreOpacityMax == 0.34)
        #expect(LivingSignalTokens.wispStrokeWidthMin == 0.7)
        #expect(LivingSignalTokens.wispStrokeWidthMax == 1.2)

        let smoother = LivingSignalSmoother()
        // First sample initializes immediately so static PNG shots are exact.
        let s0 = smoother.sample(level: 0.12, bands: [0.1, 0.1, 0.1], active: false, now: 10.0, reduceMotion: false)
        #expect(abs(s0.level - 0.12) < 1e-9)
        #expect(s0.activeWeight == 0.0)

        // Sudden spike to 1.0 + active == true must glide smoothly across 60fps frames (never snap in 1 frame).
        var prev = s0
        var maxStep = 0.0
        for step in 1...24 {
            let now = 10.0 + Double(step) * (1.0 / 60.0)
            let cur = smoother.sample(level: 1.0, bands: [1.0, 0.9, 0.8], active: true, now: now, reduceMotion: false)
            #expect(cur.level >= prev.level)
            #expect(cur.activeWeight > prev.activeWeight)
            maxStep = max(maxStep, cur.level - prev.level)
            prev = cur
        }
        #expect(maxStep < 0.25, "60fps smoothed level must glide without jarring single-frame jump, got \(maxStep)")
        #expect(prev.level > 0.85, "smoothed level should converge smoothly within ~400ms")
        #expect(prev.activeWeight > 0.85, "activeWeight should bloom smoothly within ~400ms")

        // Reduce motion bypasses smoothing drift deterministically.
        let reduced = smoother.sample(level: 0.42, bands: [0.4, 0.3, 0.2], active: true, now: 20.0, reduceMotion: true)
        #expect(abs(reduced.level - 0.42) < 1e-9)
        #expect(reduced.activeWeight == 1.0)
    }

    @Test func listeningHidesDuplicateBuddyOrbAndMicEnvelopeGlidesWithoutDeadband() {
        #expect(OverlayRootView.showsBuddyOrb(state: .listening, hasConfirm: false) == false)
        #expect(OverlayRootView.showsBuddyOrb(state: .working, hasConfirm: false) == false)
        #expect(OverlayRootView.showsBuddyOrb(state: .thinking, hasConfirm: false) == false)
        #expect(OverlayRootView.showsBuddyOrb(state: .waiting, hasConfirm: true) == false)
        #expect(OverlayRootView.showsBuddyOrb(state: .idle, hasConfirm: false) == true)

        let model = BuddyModel()
        model.setMicLevel(0.8)
        var prev = model.micLevel
        for i in 1...15 {
            model.advance(pointer: .zero, now: 100.0 + Double(i) * (1.0 / 60.0))
            #expect(model.micLevel > prev)
            prev = model.micLevel
        }
        #expect(prev > 0.5 && prev < 0.8)
    }

    @Test func velvetyAuroraOrbDefaultsToSixDiffusedCurrentsWhilePreservingLegacyAPI() {
        #expect(LivingSignalTokens.auroraCurrentCount == 6)
        #expect(LivingSignalTokens.auroraOuterMistBlurRadius >= 16.0 && LivingSignalTokens.auroraOuterMistBlurRadius <= 24.0)
        #expect(LivingSignalTokens.auroraMidBloomBlurRadius == 9.0)
        #expect(LivingSignalTokens.auroraSilkSheenBlurRadius == 4.0)
        #expect(LivingSignalTokens.auroraSilkSheenOpacityMin == 0.10)
        #expect(LivingSignalTokens.auroraSilkSheenOpacityMax == 0.18)

        let legacyOrb = LivingOrbView(level: 0.5, strandCount: 20)
        #expect(legacyOrb.strandCount == 20)
        #expect(legacyOrb.auroraCurrentCount == 6)

        let velvetOrb = LivingOrbView(level: 0.5, strandCount: 6)
        #expect(velvetOrb.strandCount == 6)
        #expect(velvetOrb.auroraCurrentCount == 6)
    }

    @Test func audioLevelPerceptualScalingGatesSilenceAndLiftsConversationalSpeech() {
        // Dead silence and quiet room floor (< -58 dBFS) stay strictly 0.0 (calm resting filament).
        for quietRMS in [0.0, 0.0002, 0.0005, 0.001, 0.0012] {
            let lv = AudioLevel.perceptualLevel(rms: quietRMS)
            #expect(lv == 0.0, "expected 0.0 for silence/room floor rms \(quietRMS), got \(lv)")
            #expect(LivingSignalMath.voiceEnergy(level: lv) == 0.0)
        }

        // Typical MacBook Pro / AirPods conversational speech (RMS 0.01–0.08, -40 to -22 dBFS) lifts cleanly
        // into 0.35–0.92 so living silk waves dance responsively in hands-free and PTT modes.
        let conversationalRMS: [Double] = [0.01, 0.02, 0.04, 0.08]
        var prev = 0.0
        for rms in conversationalRMS {
            let lv = AudioLevel.perceptualLevel(rms: rms)
            #expect(lv >= 0.35 && lv <= 0.92, "conversational rms \(rms) should map into 0.35...0.92, got \(lv)")
            #expect(lv > prev, "perceptual curve must be strictly monotonic (\(lv) > \(prev))")
            #expect(LivingSignalMath.voiceEnergy(level: lv) > 0.35, "conversational speech must drive visible silk wave energy")
            prev = lv
        }

        // Loud speech saturates cleanly at 1.0 without exceeding bounds.
        let loud = AudioLevel.perceptualLevel(rms: 0.35)
        #expect(loud == 1.0)

        // Hands-free restingState returns overlay to `.listening` after transient `.done` clears.
        let model = BuddyModel()
        model.restingState = { .listening }
        model.set(state: .done)
        #expect(model.state == .done)
        model.advance(pointer: .zero, now: BuddyModel.now + 5.0)
        #expect(model.state == .listening)
    }
}
