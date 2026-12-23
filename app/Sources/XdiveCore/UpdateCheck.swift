import Foundation

/// Is a newer xdive out? One question to GitHub: how the public release compares with the commit this
/// copy was built from. It sends that commit's id and nothing else. Your browser does the download.
public enum UpdateCheck {
    static let repo = "Trillion-X/xdive"
    public static let download = URL(string: "https://github.com/\(repo)/releases/latest/download/xdive-latest-arm64.dmg")!
    public static let notes = URL(string: "https://github.com/\(repo)/releases/latest")!

    public enum Outcome: Equatable, Sendable {
        case available
        case upToDate
        /// GitHub does not know this commit, or it is on another line of work: someone built this copy.
        case ownBuild
        case failed(String)
    }

    /// The second page holds no file list, so the answer is about 9 KB however far apart the two are.
    public static func request(commit: String) -> URLRequest? {
        guard (7...40).contains(commit.count), commit.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        let url = URL(string: "https://api.github.com/repos/\(repo)/compare/\(commit)...latest?per_page=1&page=2")!
        var ask = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        ask.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return ask
    }

    public static func outcome(status: Int, body: Data) -> Outcome {
        struct Answer: Decodable { var status: String }
        switch status {
        case 200:
            // "ahead": the release has commits this copy lacks.
            switch (try? JSONDecoder().decode(Answer.self, from: body))?.status {
            case "ahead": return .available
            case "identical", "behind": return .upToDate
            case "diverged": return .ownBuild
            default: return .failed("xdive could not read GitHub's answer. Try again later.")
            }
        case 404: return .ownBuild
        case 403, 429: return .failed("GitHub is limiting requests from your network. Try again in an hour.")
        default: return .failed("GitHub did not answer (\(status)). Try again later.")
        }
    }

    public enum Trigger: Equatable, Sendable {
        case user  // "Check for Updates..."
        case daily  // Settings > Startup, off by default
    }

    /// Whether to ask GitHub now. The daily check is off by default, and asks at most once a day. A click always asks.
    public static func shouldCheck(_ trigger: Trigger, dailyOptIn: Bool, lastCheck: Date?, now: Date = Date()) -> Bool {
        if trigger == .user { return true }
        guard dailyOptIn else { return false }
        guard let last = lastCheck else { return true }
        return now.timeIntervalSince(last) >= 24 * 3600 || now < last
    }
}
