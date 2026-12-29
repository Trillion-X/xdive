import CoreGraphics
import Foundation
import XCTest
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
@testable import XdiveRoomKit

final class OnDeviceSpeechDecisionTests: XCTestCase {
    @MainActor
    func testReplaysAllTwentyOneScreenshotRequestsThroughTheLocalModel() async throws {
        let fixture = try Self.screenshot()
        let words = "Tap the blue button on the right".split(separator: " ")
        let missing = URL(fileURLWithPath: "/nonexistent/local-model")
        let model = OnDeviceVisionActionModel(name: "Fixture", modelURL: missing, mmprojURL: missing)
        var waits = 0
        var correctTaps = 0

        for trial in 1...3 {
            for count in 1...words.count {
                let instruction = words.prefix(count).joined(separator: " ")
                let request = ModelRequest(instruction: instruction, observation: fixture, sentenceUnfinished: count < words.count)
                var actions: [Action] = []
                for try await event in model.actions(for: request) {
                    if case .action(let action) = event { actions.append(action) }
                }
                let context = "trial \(trial), prefix \(count): \(instruction)"
                if request.sentenceUnfinished {
                    XCTAssertEqual(actions, [.wait(seconds: 0)], context)
                    if actions == [.wait(seconds: 0)] { waits += 1 }
                } else {
                    guard actions.count == 2, case .tapPoint(let x, let y) = actions[0],
                          case .done = actions[1] else {
                        XCTFail("Expected one tap and completion. \(context): \(actions)")
                        continue
                    }
                    let inside = Self.buttons[1].contains(CGPoint(x: x, y: y))
                    XCTAssertTrue(inside, "\(context): tap at \(x), \(y) missed the right button")
                    if inside { correctTaps += 1 }
                }
            }
        }
        XCTAssertEqual(waits, 18)
        XCTAssertEqual(correctTaps, 3)
    }

    func testLocalLoopWaitsThroughPartialSpeechAndReadsTheFinalScreen() async {
        let phone = TestPhone()
        let performed = expectation(description: "Phone receives the final tap")
        await phone.recordTaps(in: performed)
        let missing = URL(fileURLWithPath: "/nonexistent/local-model")
        let model = OnDeviceVisionActionModel(name: "Fixture", modelURL: missing, mmprojURL: missing)
        var config = AgentLoopConfig()
        config.waitsForFinalTranscript = true
        let loop = AgentLoop(phone: phone, model: model, config: config)

        for prefix in ["Tap", "Tap the", "Tap the left", "Tap the blue button"] {
            await loop.handle(partial: prefix)
        }
        let earlyReads = await phone.reads
        let earlyActions = await phone.actions
        XCTAssertEqual(earlyReads, 0)
        XCTAssertTrue(earlyActions.isEmpty)

        await loop.handle(utterance: "Tap the blue button on the right")
        await fulfillment(of: [performed], timeout: 3)
        let completedActions = await phone.actions
        let finalReads = await phone.reads
        XCTAssertEqual(completedActions, [.tap(element: 2)])
        XCTAssertEqual(finalReads, 1)
        await loop.stop()
    }

    func testExplicitScreenTargetAndAmbiguity() {
        let observation = Observation(jpeg: nil, width: 400, height: 400, elements: [
            .init(index: 7, kind: "Button", label: "Save draft", x: 25, y: 150, width: 100, height: 40),
            .init(index: 8, kind: "Button", label: "Save draft", x: 250, y: 150, width: 100, height: 40),
        ])
        let right = ModelRequest(instruction: "Press the Save draft button on the right", observation: observation)
        XCTAssertEqual(OnDeviceSpeechDecision.actions(for: right), [.tap(element: 8), .done(summary: "Tapped Save draft")])

        let ambiguous = ModelRequest(instruction: "Tap Save draft", observation: observation)
        XCTAssertEqual(OnDeviceSpeechDecision.actions(for: ambiguous), [
            .say(text: "Which one should I tap?"),
            .done(summary: "Which one should I tap?"),
        ])

        let cutOff = ModelRequest(instruction: "Tap Save draft on the", observation: observation)
        XCTAssertEqual(OnDeviceSpeechDecision.actions(for: cutOff), OnDeviceSpeechDecision.actions(for: ambiguous))

        let unsupported = ModelRequest(instruction: "Tap Save draft and then open Mail", observation: observation)
        XCTAssertNil(OnDeviceSpeechDecision.actions(for: unsupported))

        var rightSide = observation
        rightSide.elements[0].x = 225
        rightSide.elements[0].y = 30
        XCTAssertEqual(OnDeviceSpeechDecision.actions(for: .init(instruction: right.instruction, observation: rightSide)),
                       OnDeviceSpeechDecision.actions(for: ambiguous))

        var leftSide = observation
        leftSide.elements[1].x = 80
        XCTAssertEqual(OnDeviceSpeechDecision.actions(for: .init(instruction: right.instruction, observation: leftSide)),
                       OnDeviceSpeechDecision.actions(for: ambiguous))
        leftSide.elements.removeLast()
        XCTAssertNil(OnDeviceSpeechDecision.actions(for: .init(instruction: right.instruction, observation: leftSide)))

        let turnOn = ModelRequest(instruction: "Tap Wi-Fi on", observation: observation)
        XCTAssertNil(OnDeviceSpeechDecision.actions(for: turnOn))
    }

    private static let buttons = [
        CGRect(x: 32, y: 270, width: 128, height: 72),
        CGRect(x: 224, y: 270, width: 128, height: 72),
    ]

    @MainActor
    private static func screenshot() throws -> Observation {
        let size = CGSize(width: 384, height: 640)
        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.92) { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for rect in buttons {
                UIColor.systemBlue.setFill()
                context.fill(rect)
                ("Blue" as NSString).draw(in: rect.insetBy(dx: 22, dy: 21), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 24),
                    .foregroundColor: UIColor.white,
                ])
            }
        }
        #elseif canImport(AppKit)
        let image = NSImage(size: size, flipped: true) { bounds in
            NSColor.white.setFill()
            bounds.fill()
            for rect in buttons {
                NSColor.systemBlue.setFill()
                rect.fill()
                ("Blue" as NSString).draw(in: rect.insetBy(dx: 22, dy: 21), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 24),
                    .foregroundColor: NSColor.white,
                ])
            }
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.92]))
        #endif
        return Observation(jpeg: jpeg, width: Double(size.width), height: Double(size.height), elements: [])
    }
}


private actor TestPhone: PhoneControl {
    private(set) var actions: [Action] = []
    private(set) var reads = 0
    private var performed: XCTestExpectation?

    func recordTaps(in expectation: XCTestExpectation) { performed = expectation }

    func observe(includeImage: Bool) async throws -> Observation {
        reads += 1
        return Observation(jpeg: nil, width: 384, height: 640, elements: [
            .init(index: 1, kind: "Button", label: "Blue", x: 32, y: 270, width: 128, height: 72),
            .init(index: 2, kind: "Button", label: "Blue", x: 224, y: 270, width: 128, height: 72),
        ])
    }

    func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        actions.append(action)
        performed?.fulfill()
    }
}
