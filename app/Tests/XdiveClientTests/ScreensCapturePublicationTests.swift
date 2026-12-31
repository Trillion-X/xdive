import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient

private func wait(_ event: DispatchSemaphore) -> Bool {
    event.wait(timeout: .now() + 2) == .success
}

private func registrationWins() -> Bool {
    let protection = ScreensCaptureProtection(now: { 20 })
    let preliminaryCheck = DispatchSemaphore(value: 0)
    let registrationFinished = DispatchSemaphore(value: 0)
    let published = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = protection.publish(at: 19, allowed: {
            preliminaryCheck.signal()
            return wait(registrationFinished)
        }) { published.signal() }
        finished.signal()
    }
    guard wait(preliminaryCheck) else { return false }
    protection.change(71, protected: true)
    registrationFinished.signal()
    return wait(finished) && published.wait(timeout: .now()) == .timedOut
}

private func handoffWins() -> Bool {
    let protection = ScreensCaptureProtection(now: { 20 })
    let handingOff = DispatchSemaphore(value: 0)
    let registrationAttempted = DispatchSemaphore(value: 0)
    let registered = DispatchSemaphore(value: 0)
    let observedBlocked = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = protection.publish(at: 19, allowed: { true }) {
            handingOff.signal()
            if wait(registrationAttempted), registered.wait(timeout: .now() + .milliseconds(30)) == .timedOut {
                observedBlocked.signal()
            }
        }
        finished.signal()
    }
    guard wait(handingOff) else { return false }
    DispatchQueue.global().async {
        registrationAttempted.signal()
        protection.change(71, protected: true)
        registered.signal()
    }
    return wait(finished) && wait(observedBlocked) && wait(registered) && protection.snapshot().ids == [71]
}

private func aClosedAndReopenedWindowDoesNotAdmitOldFrames() -> Bool {
    let protection = ScreensCaptureProtection(now: { 20 })
    protection.change(71, protected: true)
    protection.change(71, protected: false)
    protection.change(72, protected: true)
    return protection.snapshot().ids == [72]
        && protection.publish(at: 19, allowed: { true }, { true }) == nil
        && protection.publish(at: 20, allowed: { true }, { true }) == nil
        && protection.publish(at: 21, allowed: { false }, { true }) == nil
        && protection.publish(at: 21, allowed: { true }, { true }) == true
}

private func checkEqualClockTicks() -> Bool {
    let protection = ScreensCaptureProtection(now: { 20 })
    protection.change(71, protected: true)
    return protection.publish(at: 21, allowed: {
        protection.change(71, protected: false)
        protection.change(71, protected: true)
        return true
    }, { true }) == nil
}

struct ScreensCapturePublicationTests {
    @Test func dropsAFrameQueuedBeforeRegistration() { #expect(registrationWins()) }
    @Test func registrationWaitsForAnAlreadyAdmittedHandoff() { #expect(handoffWins()) }
    @Test func closeAndReopenRejectsStaleAndEqualTimestamps() { #expect(aClosedAndReopenedWindowDoesNotAdmitOldFrames()) }
    @Test func equalClockTicksStillInvalidateAnInFlightCheck() { #expect(checkEqualClockTicks()) }
}
