import Foundation

/// The files that ship inside the app, one folder for this module and one for the app itself.
///
/// Never use `Bundle.module` for them. It looks beside the app and in the folder the app was built in, and stops the app
/// when neither has them: fine on the Mac that built xdive, a crash on every other.
public extension Bundle {
    static let xdiveClient = shipped("xdive_XdiveClient")
    static let xdiveApp = shipped("xdive_XdiveApp")

    /// One of these files. SwiftPM puts what it processes at the top of the bundle, without its folder.
    func file(_ name: String, in folder: String) -> URL? {
        url(forResource: name, withExtension: nil, subdirectory: folder) ?? url(forResource: name, withExtension: nil)
    }

    private static func shipped(_ name: String) -> Bundle {
        // In the finished app they are in Contents/Resources. `swift build` and `swift test` put them beside the program.
        let folders = [main.resourceURL, Bundle(for: ThisCode.self).bundleURL.deletingLastPathComponent()]
        return folders.lazy.compactMap { $0.flatMap { Bundle(url: $0.appendingPathComponent("\(name).bundle")) } }.first ?? main
    }
}

private final class ThisCode {}
