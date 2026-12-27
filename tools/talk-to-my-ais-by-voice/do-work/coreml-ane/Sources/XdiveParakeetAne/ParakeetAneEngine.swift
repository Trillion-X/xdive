// TDT decoding algorithm adapted from FluidAudio (Apache-2.0) for Parakeet v3 / Ultra CoreML bundles.
@preconcurrency import CoreML
import Foundation

public enum ParakeetAneError: Error, LocalizedError {
    case invalidModelDirectory(String)
    case missingArtifact(String)
    case invalidVocabulary(String)
    case unexpectedTensorShape(String)
    case invalidDurationBin(Int)
    case missingFeature(String)

    public var errorDescription: String? {
        switch self {
        case .invalidModelDirectory(let msg): return "Invalid model directory: \(msg)"
        case .missingArtifact(let name): return "Missing required model artifact: \(name)"
        case .invalidVocabulary(let msg): return "Invalid vocabulary file: \(msg)"
        case .unexpectedTensorShape(let msg): return "Unexpected CoreML tensor shape: \(msg)"
        case .invalidDurationBin(let bin): return "Duration bin out of range: \(bin)"
        case .missingFeature(let key): return "Missing CoreML feature: \(key)"
        }
    }
}

private final class JointInputProvider: MLFeatureProvider {
    let encoderStep: MLMultiArray
    let decoderStep: MLMultiArray
    let featureNames: Set<String> = ["encoder_step", "decoder_step"]

    init(encoderStep: MLMultiArray, decoderStep: MLMultiArray) {
        self.encoderStep = encoderStep
        self.decoderStep = decoderStep
    }

    func featureValue(for featureName: String) -> MLFeatureValue? {
        switch featureName {
        case "encoder_step":
            return MLFeatureValue(multiArray: encoderStep)
        case "decoder_step":
            return MLFeatureValue(multiArray: decoderStep)
        default:
            return nil
        }
    }
}

private final class PreprocessorInputProvider: MLFeatureProvider {
    let audioSignal: MLMultiArray
    let audioLength: MLMultiArray
    let featureNames: Set<String> = ["audio_signal", "audio_length"]

    init(audioSignal: MLMultiArray, audioLength: MLMultiArray) {
        self.audioSignal = audioSignal
        self.audioLength = audioLength
    }

    func featureValue(for featureName: String) -> MLFeatureValue? {
        switch featureName {
        case "audio_signal":
            return MLFeatureValue(multiArray: audioSignal)
        case "audio_length":
            return MLFeatureValue(multiArray: audioLength)
        default:
            return nil
        }
    }
}

private final class DecoderInputProvider: MLFeatureProvider {
    let targets: MLMultiArray
    let targetLength: MLMultiArray
    var hIn: MLMultiArray
    var cIn: MLMultiArray
    let featureNames: Set<String> = ["targets", "target_length", "h_in", "c_in"]

    init(targets: MLMultiArray, targetLength: MLMultiArray, hIn: MLMultiArray, cIn: MLMultiArray) {
        self.targets = targets
        self.targetLength = targetLength
        self.hIn = hIn
        self.cIn = cIn
    }

    func featureValue(for featureName: String) -> MLFeatureValue? {
        switch featureName {
        case "targets": return MLFeatureValue(multiArray: targets)
        case "target_length": return MLFeatureValue(multiArray: targetLength)
        case "h_in": return MLFeatureValue(multiArray: hIn)
        case "c_in": return MLFeatureValue(multiArray: cIn)
        default: return nil
        }
    }
}

public final class ParakeetAneEngine: @unchecked Sendable {
    // Parakeet-TDT-0.6b-v3 / Ultra architecture constants (verified against model descriptions on load)
    private static let sampleRate = 16_000
    private static let melHopSize = 160
    private static let encoderSubsampling = 8
    private static let samplesPerEncoderFrame = melHopSize * encoderSubsampling // 1280 (80ms)
    private static let durationBins = [0, 1, 2, 3, 4]
    private static let maxSymbolsPerStep = 10
    private static let consecutiveBlankLimit = 5
    private static let overlapSamples = 2 * sampleRate // 2.0s overlap for audio > 15s
    private static let wordBoundary = "▁"

    private let lock = NSLock()

    private let preprocessor: MLModel
    private let encoder: MLModel
    private let decoder: MLModel
    private let joint: MLModel
    private let vocab: [Int: String]
    private let blankId: Int
    private let punctuationIds: Set<Int>

    private let maxModelSamples: Int
    private let encoderHiddenSize: Int
    private let decoderLayers: Int
    private let decoderHiddenSize: Int

    // Reusable pre-allocated buffers (protected by `lock`)
    private let audioSignalBuf: MLMultiArray
    private let audioLengthBuf: MLMultiArray
    private let preprocessorInput: PreprocessorInputProvider

    private let targetBuf: MLMultiArray
    private let targetLengthBuf: MLMultiArray
    private let decoderH: [MLMultiArray]
    private let decoderC: [MLMultiArray]
    private let decoderOutBuf: MLMultiArray
    private let decoderInput: DecoderInputProvider
    private let decoderPredOptions = MLPredictionOptions()
    private var stateSlot = 0
    /// What `audioSignalBuf` holds, as the encoder sees it.
    private var lastSound: (tensor: MLMultiArray, frames: Int, count: Int)?

    private let encoderStepBuf: MLMultiArray
    private let decoderStepBuf: MLMultiArray
    private let jointInput: JointInputProvider
    private let jointPredOptions = MLPredictionOptions()
    private let tokenIdBacking: MLMultiArray
    private let tokenProbBacking: MLMultiArray
    private let durationBacking: MLMultiArray
    private let topKBackings: [String: MLMultiArray]
    private let encoderPredOptions = MLPredictionOptions()

    public init(modelDirectory: String) throws {
        let trimmed = modelDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ParakeetAneError.invalidModelDirectory("empty path")
        }
        let dirURL = URL(fileURLWithPath: trimmed, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ParakeetAneError.invalidModelDirectory("directory does not exist: \(dirURL.path)")
        }

        let preURL = dirURL.appendingPathComponent("Preprocessor.mlmodelc", isDirectory: true)
        let encURL = dirURL.appendingPathComponent("Encoder.mlmodelc", isDirectory: true)
        let decURL = dirURL.appendingPathComponent("Decoder.mlmodelc", isDirectory: true)
        let jointURL = dirURL.appendingPathComponent("JointDecisionv3.mlmodelc", isDirectory: true)
        for url in [preURL, encURL, decURL, jointURL] {
            guard fm.fileExists(atPath: url.path) else {
                throw ParakeetAneError.missingArtifact(url.lastPathComponent)
            }
        }

        let vocabURL: URL
        let v3Vocab = dirURL.appendingPathComponent("parakeet_v3_vocab.json")
        let fallbackVocab = dirURL.appendingPathComponent("parakeet_vocab.json")
        if fm.fileExists(atPath: v3Vocab.path) {
            vocabURL = v3Vocab
        } else if fm.fileExists(atPath: fallbackVocab.path) {
            vocabURL = fallbackVocab
        } else {
            throw ParakeetAneError.missingArtifact("parakeet_v3_vocab.json")
        }

        let loadedVocab = try Self.loadVocabulary(from: vocabURL)
        self.vocab = loadedVocab
        let maxKey = loadedVocab.keys.max() ?? -1
        self.blankId = maxKey + 1
        self.punctuationIds = Self.resolvePunctuationIds(in: loadedVocab)

        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine

        self.preprocessor = try MLModel(contentsOf: preURL, configuration: config)
        self.encoder = try MLModel(contentsOf: encURL, configuration: config)
        self.decoder = try MLModel(contentsOf: decURL, configuration: config)
        self.joint = try MLModel(contentsOf: jointURL, configuration: config)

        // Read static shapes directly from compiled CoreML model descriptions
        guard
            let audioShape = preprocessor.modelDescription.inputDescriptionsByName["audio_signal"]?
                .multiArrayConstraint?.shape.map(\.intValue),
            audioShape.count == 2, audioShape[0] == 1, audioShape[1] > 0
        else {
            throw ParakeetAneError.unexpectedTensorShape("Preprocessor audio_signal must be [1, N]")
        }
        self.maxModelSamples = audioShape[1]

        guard
            let encOutShape = encoder.modelDescription.outputDescriptionsByName["encoder"]?
                .multiArrayConstraint?.shape.map(\.intValue),
            encOutShape.count == 3, encOutShape[0] == 1, encOutShape[1] > 0
        else {
            throw ParakeetAneError.unexpectedTensorShape("Encoder output must be [1, H, T]")
        }
        self.encoderHiddenSize = encOutShape[1]

        guard
            let hShape = decoder.modelDescription.inputDescriptionsByName["h_in"]?
                .multiArrayConstraint?.shape.map(\.intValue),
            hShape.count == 3, hShape[0] > 0, hShape[1] == 1, hShape[2] > 0
        else {
            throw ParakeetAneError.unexpectedTensorShape("Decoder h_in must be [L, 1, H]")
        }
        self.decoderLayers = hShape[0]
        self.decoderHiddenSize = hShape[2]

        // Pre-allocate ANE-aligned input/output buffers
        self.audioSignalBuf = try AneMemory.createAlignedArray(shape: [1, maxModelSamples], dataType: .float32)
        self.audioLengthBuf = try MLMultiArray(shape: [1], dataType: .int32)
        self.preprocessorInput = PreprocessorInputProvider(audioSignal: audioSignalBuf, audioLength: audioLengthBuf)

        self.targetBuf = try MLMultiArray(shape: [1, 1], dataType: .int32)
        self.targetLengthBuf = try MLMultiArray(shape: [1], dataType: .int32)
        self.targetLengthBuf.dataPointer.assumingMemoryBound(to: Int32.self)[0] = 1

        let h0 = try AneMemory.createAlignedArray(shape: [decoderLayers, 1, decoderHiddenSize], dataType: .float32)
        let h1 = try AneMemory.createAlignedArray(shape: [decoderLayers, 1, decoderHiddenSize], dataType: .float32)
        let c0 = try AneMemory.createAlignedArray(shape: [decoderLayers, 1, decoderHiddenSize], dataType: .float32)
        let c1 = try AneMemory.createAlignedArray(shape: [decoderLayers, 1, decoderHiddenSize], dataType: .float32)
        self.decoderH = [h0, h1]
        self.decoderC = [c0, c1]
        self.decoderOutBuf = try AneMemory.createAlignedArray(shape: [1, decoderHiddenSize, 1], dataType: .float32)
        self.decoderInput = DecoderInputProvider(targets: targetBuf, targetLength: targetLengthBuf, hIn: h0, cIn: c0)

        self.encoderStepBuf = try AneMemory.createAlignedArray(shape: [1, encoderHiddenSize, 1], dataType: .float32)
        self.decoderStepBuf = try AneMemory.createAlignedArray(shape: [1, decoderHiddenSize, 1], dataType: .float32)
        self.jointInput = JointInputProvider(encoderStep: encoderStepBuf, decoderStep: decoderStepBuf)

        self.tokenIdBacking = try MLMultiArray(shape: [1, 1, 1], dataType: .int32)
        self.tokenProbBacking = try MLMultiArray(shape: [1, 1, 1], dataType: .float32)
        self.durationBacking = try MLMultiArray(shape: [1, 1, 1], dataType: .int32)

        var kBackings: [String: MLMultiArray] = [:]
        let jointOuts = joint.modelDescription.outputDescriptionsByName
        if let idConstraint = jointOuts["top_k_ids"]?.multiArrayConstraint,
           let logitConstraint = jointOuts["top_k_logits"]?.multiArrayConstraint
        {
            kBackings["top_k_ids"] = try MLMultiArray(
                shape: idConstraint.shape, dataType: idConstraint.dataType
            )
            kBackings["top_k_logits"] = try MLMultiArray(
                shape: logitConstraint.shape, dataType: logitConstraint.dataType
            )
        }
        self.topKBackings = kBackings

        // Back all 5 JointDecisionv3 outputs to stay on CoreML's fast path
        var jointBackings: [String: Any] = [
            "token_id": tokenIdBacking,
            "token_prob": tokenProbBacking,
            "duration": durationBacking,
        ]
        for (name, arr) in kBackings {
            jointBackings[name] = arr
        }
        self.jointPredOptions.outputBackings = jointBackings

        // Pre-warm static shapes on ANE
        try warmUp()
    }

    public func transcribe(samples: UnsafeBufferPointer<Float>) throws -> String {
        lock.lock()
        defer { lock.unlock() }

        guard samples.count > 0, let baseAddr = samples.baseAddress else {
            return ""
        }

        // Single-window fast path (<= 15 s)
        if samples.count <= maxModelSamples {
            resetDecoderState()
            let primedProj = try primeDecoder()
            let (tokens, _) = try runWindow(
                samples: baseAddr,
                count: samples.count,
                isLastChunk: true,
                globalFrameOffset: 0,
                initialDecoderProj: primedProj
            )
            return decodeTokens(tokens)
        }

        // Multi-window sliding decode (> 15 s) with 2 s overlap and decoder state continuity
        let strideSamples = max(Self.samplesPerEncoderFrame, maxModelSamples - Self.overlapSamples)
        resetDecoderState()
        var currentProj = try primeDecoder()

        var accumulatedTokens: [Int] = []
        var accumulatedTimestamps: [Int] = []
        var lastToken: Int? = nil
        var start = 0
        var timeJump: Int? = nil

        while start < samples.count {
            let remaining = samples.count - start
            let chunkLen = min(maxModelSamples, remaining)
            let isLast = (start + chunkLen >= samples.count)
            let frameOffset = start / Self.samplesPerEncoderFrame
            let initialFrame = Self.calculateInitialFrame(timeJump: timeJump)

            let (chunkTokens, chunkTimestamps, nextJump, nextLastToken, nextProj) = try runWindowStateful(
                samples: baseAddr.advanced(by: start),
                count: chunkLen,
                isLastChunk: isLast,
                globalFrameOffset: frameOffset,
                initialTimeIndex: initialFrame,
                lastTokenIn: lastToken,
                initialDecoderProj: currentProj
            )
            timeJump = nextJump
            lastToken = nextLastToken
            currentProj = nextProj

            if accumulatedTokens.isEmpty {
                accumulatedTokens.append(contentsOf: chunkTokens)
                accumulatedTimestamps.append(contentsOf: chunkTimestamps)
            } else {
                let removed = Self.overlapRemoveCount(
                    previous: accumulatedTokens,
                    current: chunkTokens,
                    punctuationIds: punctuationIds
                )
                if removed < chunkTokens.count {
                    accumulatedTokens.append(contentsOf: chunkTokens.dropFirst(removed))
                    accumulatedTimestamps.append(contentsOf: chunkTimestamps.dropFirst(removed))
                }
            }

            if isLast {
                break
            }
            start += strideSamples
        }

        return decodeTokens(accumulatedTokens)
    }

    // MARK: - Internal pipeline

    private func warmUp() throws {
        AneMemory.zeroFillFloat32(audioSignalBuf)
        audioLengthBuf.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(maxModelSamples)

        let preOut = try preprocessor.prediction(from: preprocessorInput)
        let encOut = try encoder.prediction(from: preOut, options: encoderPredOptions)

        resetDecoderState()
        let decProj = try primeDecoder()
        try normalizeDecoderProjection(decProj, into: decoderStepBuf)

        guard let encTensor = encOut.featureValue(for: "encoder")?.multiArrayValue else {
            throw ParakeetAneError.missingFeature("encoder")
        }
        try copyEncoderFrame(from: encTensor, timeIndex: 0)
        _ = try joint.prediction(from: jointInput, options: jointPredOptions)

        resetDecoderState()
    }

    private func resetDecoderState() {
        stateSlot = 0
        AneMemory.zeroFillFloat32(decoderH[0])
        AneMemory.zeroFillFloat32(decoderH[1])
        AneMemory.zeroFillFloat32(decoderC[0])
        AneMemory.zeroFillFloat32(decoderC[1])
    }

    private func primeDecoder() throws -> MLMultiArray {
        return try runDecoder(token: blankId)
    }

    private func runDecoder(token: Int) throws -> MLMultiArray {
        let inSlot = stateSlot
        let outSlot = 1 - stateSlot
        targetBuf.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(token)
        decoderInput.hIn = decoderH[inSlot]
        decoderInput.cIn = decoderC[inSlot]

        decoderPredOptions.outputBackings = [
            "decoder": decoderOutBuf,
            "h_out": decoderH[outSlot],
            "c_out": decoderC[outSlot],
        ]

        let output = try decoder.prediction(from: decoderInput, options: decoderPredOptions)
        stateSlot = outSlot
        guard let proj = output.featureValue(for: "decoder")?.multiArrayValue else {
            throw ParakeetAneError.missingFeature("decoder")
        }
        return proj
    }

    private func runWindow(
        samples: UnsafePointer<Float>,
        count: Int,
        isLastChunk: Bool,
        globalFrameOffset: Int,
        initialDecoderProj: MLMultiArray
    ) throws -> ([Int], [Int]) {
        let (tokens, timestamps, _, _, _) = try runWindowStateful(
            samples: samples,
            count: count,
            isLastChunk: isLastChunk,
            globalFrameOffset: globalFrameOffset,
            initialTimeIndex: 0,
            lastTokenIn: nil,
            initialDecoderProj: initialDecoderProj
        )
        return (tokens, timestamps)
    }

    private func runWindowStateful(
        samples: UnsafePointer<Float>,
        count: Int,
        isLastChunk: Bool,
        globalFrameOffset: Int,
        initialTimeIndex: Int,
        lastTokenIn: Int?,
        initialDecoderProj: MLMultiArray
    ) throws -> (tokens: [Int], timestamps: [Int], timeJump: Int?, lastToken: Int?, lastDecoderProj: MLMultiArray) {
        let (encTensor, frames) = try encode(samples: samples, count: count)
        return try decode(
            encTensor, frames, isLastChunk: isLastChunk, globalFrameOffset: globalFrameOffset,
            initialTimeIndex: initialTimeIndex, lastTokenIn: lastTokenIn, initialDecoderProj: initialDecoderProj
        )
    }

    /// The sound of one window as the encoder sees it, and how many frames of 80 ms of it are sound. What was said is asked about twice in a row, once for
    /// its words and once for a name, so the same sound isn't encoded again.
    private func encode(samples: UnsafePointer<Float>, count: Int) throws -> (tensor: MLMultiArray, frames: Int) {
        // Align length up to encoder frame boundary (1280 samples = 80ms), capped at maxModelSamples
        let copyCount = min(count, maxModelSamples)
        let alignedCandidate =
            ((copyCount + Self.samplesPerEncoderFrame - 1) / Self.samplesPerEncoderFrame)
            * Self.samplesPerEncoderFrame
        let alignedLength = min(alignedCandidate, maxModelSamples)

        // Copy audio into ANE-aligned input buffer and zero-pad remainder
        let dst = audioSignalBuf.dataPointer.assumingMemoryBound(to: Float.self)
        let audioStride = audioSignalBuf.strides[1].intValue
        if let lastSound, lastSound.count == copyCount, audioStride == 1, memcmp(dst, samples, copyCount * MemoryLayout<Float>.stride) == 0 {
            return (lastSound.tensor, lastSound.frames)
        }
        lastSound = nil
        if audioStride == 1 {
            dst.update(from: samples, count: copyCount)
            if copyCount < maxModelSamples {
                dst.advanced(by: copyCount).initialize(repeating: 0, count: maxModelSamples - copyCount)
            }
        } else {
            AneMemory.zeroFillFloat32(audioSignalBuf)
            for i in 0..<copyCount {
                dst[i * audioStride] = samples[i]
            }
        }
        audioLengthBuf.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(alignedLength)

        // 1. Preprocessor
        let preOut = try preprocessor.prediction(from: preprocessorInput)
        // 2. Encoder
        let encOut = try encoder.prediction(from: preOut, options: encoderPredOptions)

        guard let encTensor = encOut.featureValue(for: "encoder")?.multiArrayValue else {
            throw ParakeetAneError.missingFeature("encoder")
        }
        guard let encLenTensor = encOut.featureValue(for: "encoder_length")?.multiArrayValue else {
            throw ParakeetAneError.missingFeature("encoder_length")
        }

        let encSeqLen = Int(encLenTensor.dataPointer.assumingMemoryBound(to: Int32.self)[0])
        let actualAudioFrames = Int(ceil(Double(alignedLength) / Double(Self.samplesPerEncoderFrame)))
        let encAvailableFrames = encTensor.shape[2].intValue
        // Validate encoder tensor layout once per window
        let encShape = encTensor.shape.map(\.intValue)
        guard encShape.count == 3, encShape[0] == 1, encShape[1] == encoderHiddenSize,
              encTensor.dataType == .float32
        else {
            throw ParakeetAneError.unexpectedTensorShape("Encoder output \(encShape) dtype=\(encTensor.dataType.rawValue)")
        }
        let frames = min(encSeqLen, min(actualAudioFrames, encAvailableFrames))
        lastSound = (encTensor, frames, copyCount)
        return (encTensor, frames)
    }

    private func decode(
        _ encTensor: MLMultiArray,
        _ effectiveSeqLen: Int,
        isLastChunk: Bool,
        globalFrameOffset: Int,
        initialTimeIndex: Int,
        lastTokenIn: Int?,
        initialDecoderProj: MLMultiArray
    ) throws -> (tokens: [Int], timestamps: [Int], timeJump: Int?, lastToken: Int?, lastDecoderProj: MLMultiArray) {
        guard effectiveSeqLen > 1 else {
            return ([], [], nil, lastTokenIn, initialDecoderProj)
        }
        let encHiddenStride = encTensor.strides[1].intValue
        let encTimeStride = encTensor.strides[2].intValue
        let encBasePtr = encTensor.dataPointer.assumingMemoryBound(to: Float.self)
        let encStepPtr = encoderStepBuf.dataPointer.assumingMemoryBound(to: Float.self)
        let encStepStride = encoderStepBuf.strides[1].intValue

        // Prepare initial decoder projection
        var currentDecoderProj = initialDecoderProj
        try normalizeDecoderProjection(currentDecoderProj, into: decoderStepBuf)

        var timeIndices = initialTimeIndex
        if timeIndices >= effectiveSeqLen {
            return ([], [], isLastChunk ? nil : timeIndices - effectiveSeqLen, lastTokenIn, currentDecoderProj)
        }
        let lastTimestep = effectiveSeqLen - 1
        var safeTime = min(timeIndices, lastTimestep)
        var active = timeIndices < effectiveSeqLen
        var timeCurrentLabel = timeIndices

        var tokens: [Int] = []
        var timestamps: [Int] = []
        var lastToken = lastTokenIn
        var lastEmissionTimestamp = -1
        var emissionsAtTimestamp = 0

        let tokenIdPtr = tokenIdBacking.dataPointer.assumingMemoryBound(to: Int32.self)
        let durationPtr = durationBacking.dataPointer.assumingMemoryBound(to: Int32.self)

        // 3. TDT greedy decode loop
        while active {
            var decision = try runJoint(
                encBasePtr: encBasePtr,
                encHiddenStride: encHiddenStride,
                encTimeStride: encTimeStride,
                encStepPtr: encStepPtr,
                encStepStride: encStepStride,
                timeIndex: safeTime,
                tokenIdPtr: tokenIdPtr,
                durationPtr: durationPtr
            )

            var label = decision.token
            var duration = try mapDuration(decision.durationBin)
            var isBlank = (label == blankId)

            let currentTime = timeIndices
            if !isBlank && duration == 0
                && currentTime == lastEmissionTimestamp
                && emissionsAtTimestamp >= 1
            {
                duration = 1
            }
            if isBlank && duration == 0 {
                duration = 1
            }

            timeCurrentLabel = timeIndices
            timeIndices += duration
            safeTime = min(timeIndices, lastTimestep)
            active = timeIndices < effectiveSeqLen
            var advanceBlank = active && isBlank

            // Inner loop: skip consecutive blanks without re-running the LSTM decoder
            while advanceBlank {
                timeCurrentLabel = timeIndices
                decision = try runJoint(
                    encBasePtr: encBasePtr,
                    encHiddenStride: encHiddenStride,
                    encTimeStride: encTimeStride,
                    encStepPtr: encStepPtr,
                    encStepStride: encStepStride,
                    timeIndex: safeTime,
                    tokenIdPtr: tokenIdPtr,
                    durationPtr: durationPtr
                )
                label = decision.token
                duration = try mapDuration(decision.durationBin)
                isBlank = (label == blankId)
                if isBlank && duration == 0 {
                    duration = 1
                }
                timeIndices += duration
                safeTime = min(timeIndices, lastTimestep)
                active = timeIndices < effectiveSeqLen
                advanceBlank = active && isBlank
            }

            if active && label != blankId {
                tokens.append(label)
                timestamps.append(timeCurrentLabel + globalFrameOffset)
                lastToken = label

                currentDecoderProj = try runDecoder(token: label)
                try normalizeDecoderProjection(currentDecoderProj, into: decoderStepBuf)

                if timeCurrentLabel == lastEmissionTimestamp {
                    emissionsAtTimestamp += 1
                } else {
                    lastEmissionTimestamp = timeCurrentLabel
                    emissionsAtTimestamp = 1
                }

                if emissionsAtTimestamp >= Self.maxSymbolsPerStep {
                    timeIndices = min(timeIndices + 1, lastTimestep)
                    safeTime = min(timeIndices, lastTimestep)
                    emissionsAtTimestamp = 0
                    lastEmissionTimestamp = -1
                }
            }

            active = timeIndices < effectiveSeqLen
        }

        // 4. Pending-token flush at end of utterance
        if isLastChunk {
            var additionalSteps = 0
            var consecutiveBlanks = 0
            var finalTime = timeIndices
            let frameVariations = [
                min(finalTime, effectiveSeqLen - 1),
                effectiveSeqLen - 1,
                max(0, effectiveSeqLen - 2),
            ]
            while additionalSteps < Self.maxSymbolsPerStep && consecutiveBlanks < Self.consecutiveBlankLimit {
                let frameIndex = additionalSteps == 0
                    ? min(finalTime, effectiveSeqLen - 1)
                    : frameVariations[additionalSteps % frameVariations.count]

                let decision = try runJoint(
                    encBasePtr: encBasePtr,
                    encHiddenStride: encHiddenStride,
                    encTimeStride: encTimeStride,
                    encStepPtr: encStepPtr,
                    encStepStride: encStepStride,
                    timeIndex: frameIndex,
                    tokenIdPtr: tokenIdPtr,
                    durationPtr: durationPtr
                )
                let duration = try mapDuration(decision.durationBin)
                if decision.token == blankId {
                    consecutiveBlanks += 1
                } else {
                    consecutiveBlanks = 0
                    tokens.append(decision.token)
                    timestamps.append(min(finalTime, effectiveSeqLen - 1) + globalFrameOffset)
                    lastToken = decision.token
                    currentDecoderProj = try runDecoder(token: decision.token)
                    try normalizeDecoderProjection(currentDecoderProj, into: decoderStepBuf)
                }
                finalTime = min(finalTime + max(1, duration), effectiveSeqLen)
                additionalSteps += 1
            }
        }

        let nextTimeJump: Int? = isLastChunk ? nil : (timeIndices - effectiveSeqLen)
        return (tokens, timestamps, nextTimeJump, lastToken, currentDecoderProj)
    }

    @inline(__always)
    private static func copyFloats(
        from src: UnsafePointer<Float>,
        srcStride: Int,
        into dst: UnsafeMutablePointer<Float>,
        dstStride: Int,
        count: Int
    ) {
        if srcStride == 1 && dstStride == 1 {
            dst.update(from: src, count: count)
        } else {
            for i in 0..<count {
                dst[i * dstStride] = src[i * srcStride]
            }
        }
    }

    @inline(__always)
    private func runJoint(
        encBasePtr: UnsafePointer<Float>,
        encHiddenStride: Int,
        encTimeStride: Int,
        encStepPtr: UnsafeMutablePointer<Float>,
        encStepStride: Int,
        timeIndex: Int,
        tokenIdPtr: UnsafePointer<Int32>,
        durationPtr: UnsafePointer<Int32>
    ) throws -> (token: Int, durationBin: Int) {
        let srcPtr = encBasePtr.advanced(by: timeIndex * encTimeStride)
        Self.copyFloats(
            from: srcPtr,
            srcStride: encHiddenStride,
            into: encStepPtr,
            dstStride: encStepStride,
            count: encoderHiddenSize
        )
        _ = try joint.prediction(from: jointInput, options: jointPredOptions)
        return (Int(tokenIdPtr[0]), Int(durationPtr[0]))
    }

    private func copyEncoderFrame(from encTensor: MLMultiArray, timeIndex: Int) throws {
        let encHiddenStride = encTensor.strides[1].intValue
        let encTimeStride = encTensor.strides[2].intValue
        let srcPtr = encTensor.dataPointer.assumingMemoryBound(to: Float.self)
            .advanced(by: timeIndex * encTimeStride)
        let dstPtr = encoderStepBuf.dataPointer.assumingMemoryBound(to: Float.self)
        let dstStride = encoderStepBuf.strides[1].intValue
        Self.copyFloats(
            from: srcPtr,
            srcStride: encHiddenStride,
            into: dstPtr,
            dstStride: dstStride,
            count: encoderHiddenSize
        )
    }

    private func normalizeDecoderProjection(_ src: MLMultiArray, into dst: MLMultiArray) throws {
        let srcShape = src.shape.map(\.intValue)
        guard srcShape.count == 3, srcShape[0] == 1 else {
            throw ParakeetAneError.unexpectedTensorShape("Decoder projection \(srcShape)")
        }
        let hiddenAxis = (srcShape[1] == decoderHiddenSize) ? 1 : 2
        guard srcShape[hiddenAxis] == decoderHiddenSize else {
            throw ParakeetAneError.unexpectedTensorShape("Decoder projection hidden mismatch \(srcShape)")
        }
        let srcStride = src.strides[hiddenAxis].intValue
        let dstStride = dst.strides[1].intValue
        let srcPtr = src.dataPointer.assumingMemoryBound(to: Float.self)
        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float.self)
        Self.copyFloats(
            from: srcPtr,
            srcStride: srcStride,
            into: dstPtr,
            dstStride: dstStride,
            count: decoderHiddenSize
        )
    }

    @inline(__always)
    private func mapDuration(_ binIndex: Int) throws -> Int {
        guard binIndex >= 0 && binIndex < Self.durationBins.count else {
            throw ParakeetAneError.invalidDurationBin(binIndex)
        }
        return Self.durationBins[binIndex]
    }

    private func decodeTokens(_ tokenIds: [Int]) -> String {
        guard !tokenIds.isEmpty else { return "" }
        var pieces: [String] = []
        pieces.reserveCapacity(tokenIds.count)
        for id in tokenIds {
            guard id != blankId, let piece = vocab[id], !piece.isEmpty else { continue }
            if piece == "<unk>" || piece == "<pad>" { continue }
            if piece.hasPrefix("<|") && piece.hasSuffix("|>") { continue }
            pieces.append(piece)
        }
        return pieces.joined()
            .replacingOccurrences(of: Self.wordBoundary, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private static func loadVocabulary(from url: URL) throws -> [Int: String] {
        let data = try Data(contentsOf: url)
        let json = try JSONSerialization.jsonObject(with: data)
        if let dict = json as? [String: String] {
            var vocab: [Int: String] = [:]
            vocab.reserveCapacity(dict.count)
            for (k, v) in dict {
                if let id = Int(k) {
                    vocab[id] = v
                }
            }
            guard !vocab.isEmpty else {
                throw ParakeetAneError.invalidVocabulary("no integer token entries in \(url.lastPathComponent)")
            }
            return vocab
        } else if let array = json as? [String] {
            var vocab: [Int: String] = [:]
            vocab.reserveCapacity(array.count)
            for (id, piece) in array.enumerated() {
                vocab[id] = piece
            }
            return vocab
        }
        throw ParakeetAneError.invalidVocabulary("expected JSON object or array in \(url.lastPathComponent)")
    }

    private static func resolvePunctuationIds(in vocab: [Int: String]) -> Set<Int> {
        let marks: Set<String> = [".", "?", "!", "。", "？", "！"]
        var ids: Set<Int> = []
        for (id, piece) in vocab {
            var core = Substring(piece)
            if core.hasPrefix(wordBoundary) {
                core = core.dropFirst(wordBoundary.count)
            } else if core.hasPrefix(" ") {
                core = core.dropFirst()
            }
            if marks.contains(String(core)) {
                ids.insert(id)
            }
        }
        return ids
    }

    private static func calculateInitialFrame(timeJump: Int?) -> Int {
        guard let prevJump = timeJump else { return 0 }
        if prevJump == 0 {
            return 25 // 2.0s overlap at 80ms/frame
        }
        return max(0, prevJump)
    }

    private static func overlapRemoveCount(
        previous: [Int],
        current: [Int],
        punctuationIds: Set<Int>,
        maxOverlap: Int = 12
    ) -> Int {
        guard !previous.isEmpty, !current.isEmpty else { return 0 }
        var removed = 0
        var startIdx = 0
        if previous.last == current[0] && punctuationIds.contains(current[0]) {
            removed += 1
            startIdx = 1
        }
        let curCount = current.count - startIdx
        let limit = min(maxOverlap, min(previous.count, curCount))
        for len in stride(from: limit, through: 1, by: -1) {
            let prevStart = previous.count - len
            var match = true
            for i in 0..<len {
                if previous[prevStart + i] != current[startIdx + i] {
                    match = false
                    break
                }
            }
            if match {
                return removed + len
            }
        }
        return removed
    }
}

// MARK: - Which name that is here

extension ParakeetAneEngine {
    /// A name written as far as `letters`, with what the decoder remembers at that point.
    private struct Way {
        var letters = ""
        var score: Float = 0
        var at = -1
        var next = 0
        var h: [Float]
        var c: [Float]
        var step: [Float]
    }

    /// So many ways are followed at each place.
    private static let ways = 10

    /// Milliseconds of quiet put before and after a short word. The recognizer hears in steps of 80, and how well a name fits depends on where in a step
    /// the word begins. So it is looked at four times, spread over one step.
    private static let quietAround = [(before: 0, after: 0), (before: 20, after: 400), (before: 40, after: 400), (before: 60, after: 400)]

    /// Something short was said, and what was written names nobody. Which of these names is the likeliest at the same place in the sound, if it is at most
    /// `within` behind what was written (natural logarithm of the likelihood)?
    public func likeliestName(samples: UnsafeBufferPointer<Float>, names: [String], within: Float) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        let quiet = { (ms: Int) in [Float](repeating: 0, count: ms * 16) }
        let looks = try Self.quietAround.compactMap { around in
            try (quiet(around.before) + samples + quiet(around.after)).withUnsafeBufferPointer { try likeliestName(in: $0, names: names, within: within) }
        }
        return looks.min { $0.behind < $1.behind }?.name
    }

    /// One look. At each step the recognizer has 64 guesses, and `transcribe` takes the first.
    private func likeliestName(in samples: UnsafeBufferPointer<Float>, names: [String], within: Float) throws -> (name: String, behind: Float)? {
        guard let start = samples.baseAddress, samples.count > 0, samples.count <= maxModelSamples, !names.isEmpty else { return nil }
        let (sound, frames) = try encode(samples: start, count: samples.count)
        guard frames > 1 else { return nil }

        // What was written, and how sure the recognizer was of its letters.
        resetDecoderState()
        let (tokens, places, _, _, _) = try decode(
            sound, frames, isLastChunk: true, globalFrameOffset: 0, initialTimeIndex: 0, lastTokenIn: nil, initialDecoderProj: try primeDecoder())
        resetDecoderState()
        try normalizeDecoderProjection(try primeDecoder(), into: decoderStepBuf)
        let nothingYet = Way(h: Self.floats(decoderH[stateSlot]), c: Self.floats(decoderC[stateSlot]), step: Self.floats(decoderStepBuf))
        var written: Float = 0, first = frames, last = 0
        for (token, place) in zip(tokens, places) {
            if vocab[token]?.contains(where: \.isLetter) == true {
                written += try look(sound, place).guesses.first { $0.id == token }?.likely ?? 0
                (first, last) = (min(first, place), max(last, place))
            }
            try normalizeDecoderProjection(try runDecoder(token: token), into: decoderStepBuf)
        }
        guard first <= last else { return nil }

        // All names at once, piece by piece, one frame of leeway on both sides. Only a piece that leads on to a name is followed, and nothing that has
        // fallen too far behind: it never catches up.
        let wanted = names.map { " " + $0.lowercased() }, until = min(frames - 1, last + 1)
        func leadsOn(_ way: Way) -> Bool { wanted.contains { $0.hasPrefix(way.letters) && $0 != way.letters } }
        var all = ["": nothingYet], whole: [String: Way] = [:]
        for place in max(0, first - 1)...until {
            var front = all.values.filter(leadsOn)
            for _ in 0..<Self.maxSymbolsPerStep where !front.isEmpty {
                var found: [(from: Way, token: Int, letters: String, score: Float, next: Int)] = []
                for way in front {
                    Self.put(way.step, into: decoderStepBuf)
                    let here = try look(sound, place)
                    for guess in here.guesses where way.score + guess.likely >= written - within && guess.id != blankId {
                        guard let piece = vocab[guess.id]?.lowercased(), !piece.isEmpty else { continue }
                        let letters = way.letters + piece
                        guard wanted.contains(where: { $0.hasPrefix(letters) }) else { continue }
                        found.append((way, guess.id, letters, way.score + guess.likely, place + here.duration))
                    }
                }
                var further: [String: Way] = [:]
                for one in found.sorted(by: { $0.score > $1.score }).prefix(Self.ways)
                where one.score > (further[one.letters] ?? all[one.letters])?.score ?? -.infinity {
                    stateSlot = 0
                    Self.put(one.from.h, into: decoderH[0])
                    Self.put(one.from.c, into: decoderC[0])
                    try normalizeDecoderProjection(try runDecoder(token: one.token), into: decoderStepBuf)
                    further[one.letters] = Way(letters: one.letters, score: one.score, at: place, next: one.next, h: Self.floats(decoderH[stateSlot]),
                                               c: Self.floats(decoderC[stateSlot]), step: Self.floats(decoderStepBuf))
                }
                all.merge(further) { $1 }
                whole.merge(further.filter { wanted.contains($0.key) }) { $1 }
                front = further.values.filter(leadsOn)
            }
            let best = all.values.filter { !$0.letters.isEmpty }.sorted { $0.score > $1.score }.prefix(2 * Self.ways)
            all = Dictionary(uniqueKeysWithValues: best.map { ($0.letters, $0) } + [("", nothingYet)])
        }

        // "Iris" is not all of "Irish": behind the name the recognizer has to want a pause or a sign.
        var likeliest: (letters: String, score: Float)?
        for way in whole.values {
            Self.put(way.step, into: decoderStepBuf)
            var score = way.score, place = max(way.at + 1, way.next)
            while place <= until {
                let ends = try look(sound, place).guesses.reduce(into: Float(0)) { sum, guess in
                    if guess.id == blankId || vocab[guess.id]?.contains(where: { $0.isLetter || $0.isNumber }) == false { sum += exp(guess.likely) }
                }
                score += log(max(ends, 1e-6))
                place += 1
            }
            if score > likeliest?.score ?? -.infinity { likeliest = (way.letters, score) }
        }
        guard let likeliest, written - likeliest.score <= within, let which = wanted.firstIndex(of: likeliest.letters) else { return nil }
        return (names[which], written - likeliest.score)
    }

    /// The 64 best guesses at one place after what stands in `decoderStepBuf`, each with the logarithm of its likelihood.
    private func look(_ sound: MLMultiArray, _ place: Int) throws -> (guesses: [(id: Int, likely: Float)], duration: Int) {
        let first = try runJoint(
            encBasePtr: sound.dataPointer.assumingMemoryBound(to: Float.self), encHiddenStride: sound.strides[1].intValue,
            encTimeStride: sound.strides[2].intValue, encStepPtr: encoderStepBuf.dataPointer.assumingMemoryBound(to: Float.self),
            encStepStride: encoderStepBuf.strides[1].intValue, timeIndex: place,
            tokenIdPtr: tokenIdBacking.dataPointer.assumingMemoryBound(to: Int32.self),
            durationPtr: durationBacking.dataPointer.assumingMemoryBound(to: Int32.self))
        guard let ids = topKBackings["top_k_ids"], let weights = topKBackings["top_k_logits"] else { throw ParakeetAneError.missingFeature("top_k_logits") }
        var guesses = (0..<ids.count).map { (id: ids[$0].intValue, likely: weights[$0].floatValue) }
        // The recognizer gives the likelihood of its first guess only. From that the others follow.
        let all = (guesses.map(\.likely).max() ?? 0) - log(max(tokenProbBacking[0].floatValue, 1e-6))
        for i in guesses.indices { guesses[i].likely -= all }
        return (guesses, try mapDuration(first.durationBin))
    }

    private static func floats(_ array: MLMultiArray) -> [Float] {
        var all: [Float] = []
        all.reserveCapacity(array.count)
        eachPlace(array) { all.append($0.pointee) }
        return all
    }

    private static func put(_ all: [Float], into array: MLMultiArray) {
        var i = 0
        eachPlace(array) { $0.pointee = all[i]; i += 1 }
    }

    /// Rows for the Neural Engine have gaps between them.
    private static func eachPlace(_ array: MLMultiArray, _ body: (UnsafeMutablePointer<Float>) -> Void) {
        let start = array.dataPointer.assumingMemoryBound(to: Float.self), shape = array.shape.map(\.intValue), strides = array.strides.map(\.intValue)
        for x in 0..<shape[0] { for y in 0..<shape[1] { for z in 0..<shape[2] { body(start + x * strides[0] + y * strides[1] + z * strides[2]) } } }
    }
}
