import AppKit
import XCTest
@testable import MacSignal

/// Antigravity: its hooks in ~/.gemini/config/hooks.json, and its quota from `agy usage --json`.
final class AntigravityTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Language.current = .chinese
    }

    private var antigravity: Integration { Integration.all.first { $0.id == "antigravity" }! }

    private func temporaryHome() throws -> String {
        let dir = NSTemporaryDirectory() + "macsignal-antigravity-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/.gemini/config", withIntermediateDirectories: true)
        let originalHome = Integration.home
        addTeardownBlock {
            Integration.home = originalHome
            try FileManager.default.removeItem(atPath: dir)
        }
        Integration.home = dir
        return dir
    }

    private func root() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: antigravity.hooksFile))) as? [String: Any])
    }

    // MARK: Hooks

    /// Antigravity's hooks.json names each hook at the top level; a Claude Code style "hooks" wrapper
    /// would load as one hook named "hooks".
    func testHooksGoUnderTheirOwnNameAndTheUsersHooksStay() throws {
        let home = try temporaryHome()
        XCTAssertEqual(antigravity.hooksFile, home + "/.gemini/config/hooks.json")
        let lint: [String: Any] = ["PostToolUse": [["matcher": "run_command", "hooks": [["command": "./lint.sh"]]]]]
        try JSONSerialization.data(withJSONObject: ["lint-checker": lint]).write(to: URL(fileURLWithPath: antigravity.hooksFile))
        XCTAssertFalse(antigravity.installed)

        try antigravity.install()
        var file = try root()
        XCTAssertNil(file["hooks"])
        XCTAssertEqual(file["lint-checker"] as? NSDictionary, lint as NSDictionary)
        let ours = try XCTUnwrap(file["macsignal"] as? [String: Any])
        // Events without a tool are plain handler lists; tool events group handlers under a matcher.
        func handler(_ event: String) throws -> [String: Any] {
            let list = try XCTUnwrap(ours[event] as? [[String: Any]], event)
            XCTAssertEqual(list.count, 1, event)
            return list[0]
        }
        func command(_ handler: [String: Any]?) -> String { handler?["command"] as? String ?? "" }
        XCTAssertTrue(command(try handler("PreInvocation")).hasSuffix("hook working antigravity"))
        XCTAssertTrue(command(try handler("Stop")).hasSuffix("hook done antigravity"))
        let ask = try handler("PreToolUse")
        XCTAssertEqual(ask["matcher"] as? String, "ask_question")
        XCTAssertTrue(command((ask["hooks"] as? [[String: Any]])?.first).hasSuffix("hook waiting antigravity"))
        // PreInvocation already runs before every model call, so only the question gets a hook after it.
        let answered = try handler("PostToolUse")
        XCTAssertEqual(answered["matcher"] as? String, "ask_question")
        XCTAssertTrue(command((answered["hooks"] as? [[String: Any]])?.first).hasSuffix("hook working antigravity"))
        XCTAssertEqual(Set(ours.keys), ["PreInvocation", "PreToolUse", "PostToolUse", "Stop"])
        XCTAssertTrue(antigravity.installed)
        XCTAssertTrue(antigravity.current)
        XCTAssertTrue(FileManager.default.fileExists(atPath: antigravity.hooksFile + ".bak-macsignal"))

        // Checking the agent again does not add a second set.
        try antigravity.install()
        XCTAssertEqual(antigravity.ourCommands.count, 4)

        try antigravity.uninstall()
        file = try root()
        XCTAssertNil(file["macsignal"])
        XCTAssertEqual(file["lint-checker"] as? NSDictionary, lint as NSDictionary)
        XCTAssertFalse(antigravity.installed)
    }

    func testHooksOfAMovedAppAreRewritten() throws {
        _ = try temporaryHome()
        let old = "/Users/me/Downloads/MacSignal.app/Contents/MacOS/MacSignal"
        let command = "[ -x \"\(old)\" ] || exit 0; \"\(old)\" hook done antigravity"
        try JSONSerialization.data(withJSONObject: ["macsignal": ["Stop": [["type": "command", "command": command]]]])
            .write(to: URL(fileURLWithPath: antigravity.hooksFile))
        XCTAssertTrue(antigravity.installed)
        XCTAssertFalse(antigravity.current)
        try antigravity.install()
        XCTAssertTrue(antigravity.current)
        XCTAssertFalse(try antigravity.text.contains("Downloads"))
    }

    /// A hook the user named "macsignal" is theirs: checking the agent fails and changes nothing.
    func testAHookOfTheUsersUnderOurNameIsLeftAlone() throws {
        _ = try temporaryHome()
        let text = #"{"macsignal":{"Stop":[{"type":"command","command":"./notify.sh"}]}}"#
        try Data(text.utf8).write(to: URL(fileURLWithPath: antigravity.hooksFile))
        XCTAssertFalse(antigravity.installed)
        XCTAssertThrowsError(try antigravity.install())
        XCTAssertThrowsError(try antigravity.uninstall())
        XCTAssertEqual(try antigravity.text, text)
    }

    /// Stop also fires when you cancel the turn: that session leaves the list instead of lighting yellow.
    func testACancelledTurnEndsTheSession() {
        XCTAssertEqual(hookState("done", payload: ["terminationReason": "USER_CANCELED"]), "end")
        XCTAssertEqual(hookState("done", payload: ["terminationReason": "NO_TOOL_CALL"]), "done")
        XCTAssertEqual(hookState("working", payload: ["terminationReason": "USER_CANCELED"]), "working")
    }

    func testANewHooksFileIsCreated() throws {
        let home = try temporaryHome()
        try FileManager.default.removeItem(atPath: home + "/.gemini")
        try antigravity.install()
        XCTAssertTrue(antigravity.current)
    }

    func testAnUnreadableHooksFileIsLeftAlone() throws {
        _ = try temporaryHome()
        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: antigravity.hooksFile))
        XCTAssertThrowsError(try antigravity.install())
        XCTAssertEqual(try antigravity.text, "{ not json")
    }

    // MARK: Quota

    /// What `agy usage --json` printed on 2026-12-03 (trimmed): Gemini used, Claude and GPT not yet.
    private let usage = #"""
    {"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[
     {"name":"Gemini Models","buckets":[
      {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.9802412986755371,"reset_time":"2026-12-10T02:21:43Z"},
      {"id":"gemini-5h","window":"5h","remaining_fraction":0.9520319104194641,"reset_time":"2026-12-03T07:21:43Z"}]},
     {"name":"Claude and GPT models","buckets":[
      {"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
      {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#

    func testQuotaHasAWindowPerGroupAndAGroupNotUsedYetCountsAsReset() throws {
        let now = try XCTUnwrap(parseTimestamp("2026-12-03T02:46:00Z"))
        let quota = try XCTUnwrap(AntigravityUsage.quota(from: Data(usage.utf8), captured: now.timeIntervalSince1970))
        XCTAssertEqual(quota.agent, "antigravity")
        XCTAssertEqual(quota.windows.count, 4)
        XCTAssertEqual(quota.live(at: now).map(\.span), ["Gemini · 本周", "Gemini · 5 小时"])
        // The cell shows the most used window.
        XCTAssertEqual(try XCTUnwrap(quota.used(at: now)), 0.048, accuracy: 0.001)
        let text = quota.describe(now: now)
        XCTAssertTrue(text.hasPrefix("Gemini · 本周已用 2%，"), text)
        XCTAssertTrue(text.contains("；Gemini · 5 小时已用 5%，"), text)
        XCTAssertFalse(text.contains("Claude"), text)
        XCTAssertEqual(quota.windows.compactMap(\.group), ["Gemini", "Gemini", "Claude and GPT", "Claude and GPT"])
    }

    func testAReplyWithoutQuotaGivesNoneAndSaysWhy() {
        // What `agy usage --json` printed signed out (2026-12-03): nothing on stdout, exit status 1.
        let signedOut = Data("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\n".utf8)
        XCTAssertNil(AntigravityUsage.quota(from: Data(), captured: 0))
        XCTAssertEqual(AntigravityUsage.failure(output: Data(), errors: signedOut),
                       "Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.")
        let reply = Data(#"{"status":"ERROR","response":"Quota unavailable\nTry again later"}"#.utf8)
        XCTAssertNil(AntigravityUsage.quota(from: reply, captured: 0))
        XCTAssertEqual(AntigravityUsage.failure(output: reply, errors: Data()), "Quota unavailable")
        XCTAssertEqual(AntigravityUsage.failure(output: Data(), errors: Data()), "no quota in the reply")
    }

    func testASignedOutCLIIsShownWithHowToSignIn() {
        var r = Readings()
        r.quotaAgents = ["antigravity"]
        r.signedOut = ["antigravity"]
        XCTAssertEqual(DetailMenuContent.lines(.quota, r, now: Date()).map { "\($0.0) | \($0.1)" }, ["Antigravity | 需登录：终端运行 agy 登录"])
        XCTAssertEqual(r.tooltipLines().last, "Antigravity 额度：需登录：终端运行 agy 登录")
    }

    /// An unnamed group gets no name, and a fraction outside 0–1 stays within 0–100 %.
    func testAnOddReplyStaysInRange() throws {
        let reply = #"{"command":{"data":{"groups":[{"name":" Models","buckets":[{"window":"5h","remaining_fraction":1.2,"reset_time":"2026-12-03T07:21:43Z"},{"window":"weekly","remaining_fraction":-0.5,"reset_time":"2026-12-10T02:21:43Z"}]}]}}}"#
        let quota = try XCTUnwrap(AntigravityUsage.quota(from: Data(reply.utf8), captured: 0))
        XCTAssertEqual(quota.windows.map(\.used), [0, 100])
        XCTAssertEqual(quota.windows.map(\.group), [nil, nil])
    }

    /// Quota saved by an earlier version has no group and reads as before.
    func testQuotaSavedBeforeGroupsStillLoads() throws {
        let saved = #"{"agent":"codex","windows":[{"used":26,"minutes":300,"resets":2000000000}],"captured":1}"#
        let quota = try JSONDecoder().decode(AgentQuota.self, from: Data(saved.utf8))
        XCTAssertNil(quota.windows[0].group)
        XCTAssertEqual(quota.windows[0].span, "5 小时")
    }

    func testMenuBarCellAndMenuRows() throws {
        let now = try XCTUnwrap(parseTimestamp("2026-12-03T02:46:00Z"))
        var r = Readings()
        r.quotaAgents = ["codex", "claude", "antigravity"]
        r.quota["antigravity"] = AntigravityUsage.quota(from: Data(usage.utf8), captured: now.timeIntervalSince1970)
        let cells = StatusModule.quota.cells(r, now: now)
        XCTAssertEqual(cells.count, 1)
        guard case let .reading(caption, _, fraction, _, _) = cells[0] else { return XCTFail("not a reading") }
        XCTAssertEqual(caption, "AGY")
        XCTAssertEqual(try XCTUnwrap(fraction), 0.048, accuracy: 0.001)
        let rows = DetailMenuContent.lines(.quota, r, now: now).map(\.0)
        XCTAssertEqual(rows, ["Codex", "Claude Code", "Antigravity · Gemini · 本周", "Antigravity · Gemini · 5 小时"])
    }
}
