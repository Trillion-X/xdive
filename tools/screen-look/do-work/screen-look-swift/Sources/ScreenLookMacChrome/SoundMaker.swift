// ScreenLookMacChrome/SoundMaker.swift
//
// The one maker of made-up sounds: notes in, samples out. Every path in SoundPlayer goes through `samples`.
// Each profile in the catalog carries the exact numbers its app had; the two shapes keep the two exact formulas.
// Pure Foundation: no audio hardware, no files.

import Foundation

/// Rendered samples: one array per channel, at one rate. Voice-shape samples are 16-bit steps stored as Float.
public struct SoundSamples: Equatable, Sendable {
    public let sampleRate: Int
    public let channels: [[Float]]

    public var frameCount: Int { channels.first?.count ?? 0 }
}

public enum SoundMaker {
    /// Made-up notes -> samples, at the profile's rate and level.
    public static func samples(notes: [SoundNote], profile: SoundSynthProfile) -> SoundSamples {
        switch profile.shape {
        case .stream:
            return SoundSamples(sampleRate: profile.sampleRate, channels: streamChannels(notes: notes, p: profile))
        case .voice:
            return SoundSamples(sampleRate: profile.sampleRate, channels: [voiceChannel(notes: notes, p: profile)])
        }
    }

    /// The notes moved by a pack's pitch. A shift of 1.0 returns the notes unchanged.
    public static func pitched(_ notes: [SoundNote], by shift: Double) -> [SoundNote] {
        guard abs(shift - 1.0) > 0.0001 else { return notes }
        return notes.map { note in
            var moved = note
            moved.freqHz = note.freqHz * shift
            moved.freqEndHz = note.freqEndHz.map { $0 * shift }
            return moved
        }
    }

    // MARK: Stream shape (the first app's exact formula): Float, stereo, fade tail, peak ceiling.

    private static func streamChannels(notes: [SoundNote], p: SoundSynthProfile) -> [[Float]] {
        let sampleRate = Double(p.sampleRate)
        let totalDurationMs = notes.map { $0.startMs + $0.durationMs }.max() ?? 180.0
        let totalFrames = max(p.minFrames, Int(ceil((totalDurationMs + p.padMs) * sampleRate / 1000.0)))
        var left = [Float](repeating: 0, count: totalFrames)
        var right = [Float](repeating: 0, count: totalFrames)

        for note in notes {
            let startFrame = max(0, Int(note.startMs * sampleRate / 1000.0))
            let durFrames = max(1, Int(note.durationMs * sampleRate / 1000.0))
            let endFrame = min(totalFrames, startFrame + durFrames)
            let attackSec = max(p.minAttackSeconds, (note.attackMs ?? p.defaultAttackMs) / 1000.0)
            let decaySec = max(p.minDecaySeconds, (note.decayMs ?? (note.durationMs * p.defaultDecayFraction)) / 1000.0)
            let f0 = note.freqHz
            let f1 = note.freqEndHz ?? note.freqHz
            let durSec = max(p.minDurationSeconds, Double(durFrames) / sampleRate)

            var phase = 0.0
            for idx in startFrame..<endFrame {
                let localFrame = idx - startFrame
                let t = Double(localFrame) / sampleRate
                let progress = min(1.0, t / durSec)
                let freq = f0 + (f1 - f0) * progress
                phase += (2.0 * Double.pi * freq) / sampleRate

                var sample = sin(phase)
                for h in note.harmonics {
                    sample += h.gain * sin(phase * h.ratio)
                }

                let attackEnv = min(1.0, t / attackSec)
                let decayEnv = exp(-t / decaySec)
                let tailFade: Double = (endFrame - idx) < p.tailFadeFrames
                    ? Double(endFrame - idx) / Double(p.tailFadeFrames)
                    : 1.0
                let env = attackEnv * decayEnv * tailFade
                let value = Float(sample * note.gain * env * p.level)

                left[idx] += value
                right[idx] += value
            }
        }

        if let ceiling = p.peakCeiling {
            var peak: Float = 0.0
            for i in 0..<totalFrames {
                peak = max(peak, abs(left[i]))
            }
            if peak > Float(ceiling) {
                let scale = Float(ceiling) / peak
                for i in 0..<totalFrames {
                    left[i] *= scale
                    right[i] *= scale
                }
            }
        }
        return [left, right]
    }

    // MARK: Voice shape (the second app's exact formula): Double mix, clamp, 16-bit steps, mono.

    private static func voiceChannel(notes: [SoundNote], p: SoundSynthProfile) -> [Float] {
        guard !notes.isEmpty, p.sampleRate > 0 else { return [] }
        let sampleRate = Double(p.sampleRate)
        let totalMs = notes.map { $0.startMs + $0.durationMs }.max() ?? 160
        let totalSamples = max(1, Int((totalMs / 1000.0) * sampleRate) + p.padSamples)
        var mix = [Double](repeating: 0, count: totalSamples)
        let tau = Double.pi * 2.0

        for note in notes {
            let startIdx = max(0, Int((note.startMs / 1000.0) * sampleRate))
            let len = max(1, Int((note.durationMs / 1000.0) * sampleRate))
            let attackSamples = max(1.0, ((note.attackMs ?? p.defaultAttackMs) / 1000.0) * sampleRate)
            let decaySamples = max(1.0, ((note.decayMs ?? (note.durationMs * p.defaultDecayFraction)) / 1000.0) * sampleRate)
            let f0 = note.freqHz
            let f1 = note.freqEndHz ?? f0

            var phase = 0.0
            for i in 0..<len {
                let idx = startIdx + i
                guard idx < totalSamples else { break }
                let progress = Double(i) / Double(len)
                let freq = f0 + (f1 - f0) * progress
                phase += tau * freq / sampleRate

                let env: Double
                if Double(i) < attackSamples {
                    env = Double(i) / attackSamples
                } else {
                    env = exp(-Double(i - Int(attackSamples)) / decaySamples)
                }

                var sample = sin(phase)
                for h in note.harmonics {
                    sample += sin(phase * h.ratio) * h.gain
                }
                mix[idx] += sample * note.gain * env * p.level
            }
        }

        return mix.map { s in
            let clamped = max(-p.clamp, min(p.clamp, s))
            let step = Int16(clamped * 32767.0)
            return Float(step) / 32767.0
        }
    }
}
