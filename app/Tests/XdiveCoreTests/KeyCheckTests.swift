import Foundation
import Testing
@testable import XdiveCore

/// The key check before saving: request shape and verdicts, with a stub network.
@Suite struct KeyCheckTests {
    /// Who has models and takes a key, as `vendors.json` lists them.
    static let accounts = (XdiveDataRegistry.loadVendorsDocument()["vendors"] as? [String: [String: Any]] ?? [:]).values
        .filter { $0["chat_path"] != nil }.compactMap { ($0["key_env"] as? [String])?.first }

    @Test func everyCompanyWithModelsHasAFreeCheckWithTheKeyInAHeader() throws {
        #expect(Self.accounts.count >= 11)
        for account in Self.accounts {
            let r = try #require(KeyCheck.request(account: account, key: " sk-test \n"), "\(account) has no check")
            #expect(r.httpMethod == "GET" && r.httpBody == nil)  // no prompt, no screenshot
            #expect(r.url?.scheme == "https" && r.url?.absoluteString.contains("sk-test") == false, "\(account): key in the URL")
            #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test", "\(account): key not sent")
        }
        #expect(KeyCheck.request(account: "OPENAI_API_KEY", key: "   ") == nil)
        #expect(KeyCheck.request(account: "AWS_ACCESS_KEY_ID", key: "k") == nil)
    }

    @Test func eachCompanyIsAskedWhereItTellsAWrongKeyApart() {
        func where_(_ account: String) -> String? { KeyCheck.request(account: account, key: "k")?.url?.absoluteString }
        #expect(where_("ANTHROPIC_API_KEY") == "https://api.anthropic.com/v1/models")
        #expect(where_("GEMINI_API_KEY") == "https://generativelanguage.googleapis.com/v1beta/openai/models")
        #expect(where_("OPENROUTER_API_KEY") == "https://openrouter.ai/api/v1/key")  // its list of models answers everybody
        #expect(KeyCheck.request(account: "ANTHROPIC_API_KEY", key: "k")?.value(forHTTPHeaderField: "anthropic-version") != nil)
    }

    @Test func verdicts() async throws {
        let question = try #require(KeyCheck.request(account: "ANTHROPIC_API_KEY", key: "k"))
        func check(_ status: Int?) async -> KeyCheck.Verdict {
            await KeyCheck.check(question) { r in
                #expect(r == question)
                return status
            }
        }
        #expect(await check(200) == .valid)
        for refused in [400, 401, 403] { #expect(await check(refused) == .refused) }
        for limited in [402, 429] { #expect(await check(limited) == .limited) }
        for silent in [404, 500, nil] { #expect(await check(silent) == .unreachable) }  // nil: offline
        #expect(KeyCheck.Verdict.valid.saves && KeyCheck.Verdict.limited.saves)
        #expect(!KeyCheck.Verdict.refused.saves && !KeyCheck.Verdict.unreachable.saves)
    }
}
