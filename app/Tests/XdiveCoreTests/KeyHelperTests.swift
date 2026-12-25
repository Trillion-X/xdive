import Foundation
import Testing
@testable import XdiveCore

/// A program of the person's own hands out the keys that the Keychain doesn't have.
@Suite struct KeyHelperTests {
    /// Answers after half a second with the name it was asked for. It knows no key called NOBODY.
    static let slow = KeyHelper(command: ["/bin/sh", "-c", "sleep 0.5; [ \"$1\" = NOBODY ] || echo \" key of $1 \"", "-", "{name}"], names: ["B": "b-in-the-vault"])

    @Test func everyMissingKeyIsAskedForAtOnce() {
        let start = Date()
        let keys = KeyHelper.keys(for: ["A", "B", "C", "D", "NOBODY"], keychain: ["A": "saved"], helper: Self.slow)
        #expect(keys == ["A": "saved", "B": "key of b-in-the-vault", "C": "key of C", "D": "key of D"])
        #expect(Date().timeIntervalSince(start) < 1.9, "one after another they take 2 seconds")
        #expect(KeyHelper.keys(for: ["A", "B"], keychain: ["A": "saved"], helper: nil) == ["A": "saved"])
    }

    @Test func aProgramThatNeverAnswersIsGivenUp() {
        let start = Date()
        #expect(KeyHelper(command: ["/bin/sleep", "20"]).value(for: "A", limit: 0.3) == nil)
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(KeyHelper(command: ["/usr/bin/false"]).value(for: "A") == nil && KeyHelper(command: ["/not/there"]).value(for: "A") == nil)
    }
}
