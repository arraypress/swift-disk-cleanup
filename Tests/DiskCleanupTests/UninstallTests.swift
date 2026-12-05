//
//  UninstallTests.swift
//  DiskCleanupTests
//
//  Created by David Sherlock on 2026.
//
//  Uninstalls in a fixture home: receipts, signatures, launchd and quitting
//  answered by FixtureRecords, apps from the fixture's Applications, and
//  /Library read from <home>/root — never this Mac's own.
//

import Foundation
import os
import Testing
@testable import DiskCleanup

/// pkgutil, codesign and launchctl, answered from tables; quits and bootouts recorded.
final class FixtureRecords: InstallRecords {
    let receipts: [String: PackageReceipt]
    let teams: [String: String]
    /// Receipts kept where macOS keeps its own; the rest are in /var/db/receipts.
    let held: Set<String>
    private let calls = OSAllocatedUnfairLock(initialState: (quits: [String](), bootouts: [String]()))

    init(receipts: [PackageReceipt] = [], teams: [String: String] = [:], held: Set<String> = []) {
        self.receipts = Dictionary(uniqueKeysWithValues: receipts.map { ($0.id, $0) })
        self.teams = teams
        self.held = held
    }

    var quits: [String] { calls.withLock { $0.quits } }
    var bootouts: [String] { calls.withLock { $0.bootouts } }

    func packageIDs() -> [String]? { receipts.keys.sorted() }
    func receipt(_ id: String) -> PackageReceipt? { receipts[id] }
    func owners(of path: String) -> [String]? {
        receipts.values.filter { UninstallMatch.listedPaths($0).contains(path) }.map(\.id).sorted()
    }
    func receiptStore(_ id: String) -> String? {
        held.contains(id) ? "/Library/Apple/System/Library/Receipts" : "/var/db/receipts"
    }
    func teamID(appAt path: String) -> String? { teams[PathText.lastComponent(path)] }
    func quit(_ bundleID: String) -> Bool { calls.withLock { $0.quits.append(bundleID) }; return false }
    func bootout(label: String) -> Bool { calls.withLock { $0.bootouts.append(label) }; return true }
}

struct UninstallTests {

    func context(_ fixture: Fixture, records: FixtureRecords, lookup: FixtureLookup = FixtureLookup()) -> CleanupContext {
        var context = fixture.context(lookup: lookup)
        context.records = records
        return context
    }

    func plan(_ target: String, _ fixture: Fixture, records: FixtureRecords, lookup: FixtureLookup = FixtureLookup()) throws -> UninstallPlan {
        try Uninstaller.plan(target, catalogue: try Catalogue.builtIn(), context: context(fixture, records: records, lookup: lookup))
    }

    func match(_ plan: UninstallPlan, _ relative: String, in fixture: Fixture) -> String? {
        plan.items.first { $0.path == fixture.path(relative) }?.evidence["match"]
    }

    func app(_ name: String, id: String, in fixture: Fixture) throws {
        try InstallerFixtures.app(name, id: id, version: "1.0", in: fixture.home.appendingPathComponent("Applications"))
    }

    /// A plug-in bundle with its own Info.plist.
    func plugIn(_ relative: String, id: String, in fixture: Fixture) throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
        try fixture.file(relative + "/Contents/Info.plist", contents: String(decoding: plist, as: UTF8.self))
    }

    func launchAgent(_ relative: String, label: String, program: String, in fixture: Fixture) throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Label": label, "Program": program], format: .xml, options: 0)
        try fixture.file(relative, contents: String(decoding: plist, as: UTF8.self))
    }

    // MARK: An installed app

    @Test func anInstalledAppTakesItsOwnAndUndoPutsItBack() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Mosaic", id: "dev.mosaic.app", in: fixture)
        try fixture.file("Library/Containers/dev.mosaic.app/Data/state.db", bytes: 8_000)
        try fixture.file("Library/Preferences/dev.mosaic.app.plist", bytes: 500)
        try fixture.file("Library/Caches/dev.mosaic.app/blob", bytes: 9_000)
        try fixture.file("Library/Caches/dev.someone.else/blob", bytes: 9_000)
        try launchAgent("Library/LaunchAgents/dev.mosaic.helper.plist", label: "dev.mosaic.helper",
                        program: fixture.path("Applications/Mosaic.app/Contents/MacOS/helper"), in: fixture)
        try fixture.file("Library/Group Containers/ABCDE12345.dev.mosaic.shared/x", bytes: 1_000)
        try fixture.file("Library/Application Support/Mosaic/library.json", bytes: 1_000)
        let records = FixtureRecords(teams: ["Mosaic.app": "ABCDE12345"])

        let plan = try plan("Mosaic", fixture, records: records)
        #expect(plan.identity.bundleIDs == ["dev.mosaic.app"])
        #expect(plan.identity.teamIDs == ["ABCDE12345"])
        #expect(match(plan, "Applications/Mosaic.app", in: fixture) == "exact")
        #expect(match(plan, "Library/Containers/dev.mosaic.app", in: fixture) == "exact")
        #expect(match(plan, "Library/Preferences/dev.mosaic.app.plist", in: fixture) == "exact")
        #expect(match(plan, "Library/Caches/dev.mosaic.app", in: fixture) == "exact")
        #expect(match(plan, "Library/LaunchAgents/dev.mosaic.helper.plist", in: fixture) == "exact")
        #expect(match(plan, "Library/Group Containers/ABCDE12345.dev.mosaic.shared", in: fixture) == "likely")
        #expect(match(plan, "Library/Application Support/Mosaic", in: fixture) == "review")
        #expect(match(plan, "Library/Caches/dev.someone.else", in: fixture) == nil)
        #expect(plan.items.allSatisfy { $0.protected == nil && $0.removal == .trash }, "\(plan.items.map { ($0.path, $0.protected) })")

        let catalogue = try Catalogue.builtIn()
        let context = context(fixture, records: records)
        let taking = Uninstaller.select(plan, ids: [], includeReview: false).take
        #expect(taking.count == 6)
        let outcomes = try Uninstaller.remove(taking, plan: plan, quit: false, catalogue: catalogue, context: context, batch: "u1")
        #expect(outcomes.allSatisfy { $0.result == .trashed }, "\(outcomes)")
        #expect(records.bootouts == ["dev.mosaic.helper"])
        #expect(!fixture.exists("Applications/Mosaic.app"))
        #expect(!fixture.exists("Library/Preferences/dev.mosaic.app.plist"))
        #expect(fixture.exists("Library/Application Support/Mosaic"))   // review: only when asked
        #expect(fixture.exists("Library/Caches/dev.someone.else"))

        let restored = try Restorer.undo("u1", journal: context.journal)
        #expect(restored.count == 6 && restored.allSatisfy { $0.result == .restored }, "\(restored)")
        #expect(fixture.exists("Applications/Mosaic.app"))
        #expect(fixture.exists("Library/Preferences/dev.mosaic.app.plist"))
        #expect(fixture.exists("Library/Group Containers/ABCDE12345.dev.mosaic.shared/x"))
    }

    /// What a real uninstall (Spotify, 1Password) left behind before: the
    /// places macOS, browsers and SDKs name by bundle id or app name.
    @Test func findsWhatMacOSBrowsersAndSDKsKeepForIt() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Mosaic", id: "dev.mosaic.app", in: fixture)
        try app("Mosaic Pro", id: "dev.mosaic.app.pro", in: fixture)   // stays: shares the prefix
        try fixture.file("Library/Caches/dev.mosaic.app.helper/blob")
        try fixture.file("Library/Caches/dev.mosaic.app.pro/blob")
        try fixture.file("Library/Preferences/dev.mosaic.app.helper.plist")
        try fixture.file("Library/Application Scripts/dev.mosaic.app/x")
        try fixture.file("Library/Application Scripts/ABCDE12345.dev.mosaic.app.share/x")
        try fixture.file("Library/Caches/com.apple.nsurlsessiond/Downloads/dev.mosaic.app/x")
        let recents = "Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/"
        try fixture.file(recents + "dev.mosaic.app.startuphelper.sfl4")
        try fixture.file(recents + "dev.mosaic.app.pro.sfl4")
        try fixture.file("Library/Application Support/io.branch/dev.mosaic.app/x")
        try fixture.file("Library/Application Support/io.branch/dev.someone.else/x")
        try fixture.file("Library/Application Support/SomeBackup/dev.mosaic.app/settings-copy")
        try fixture.file("Library/Application Support/CrashReporter/Mosaic_1A2B.plist")
        try fixture.file("Library/Logs/DiagnosticReports/Mosaic-2026-11-01-101010.ips")
        try fixture.file("Library/Logs/DiagnosticReports/Mosaic Helper (Renderer)-2026-11-01-101010.ips")
        try fixture.file("Library/Logs/DiagnosticReports/Mosaic Pro-2026-11-01-101010.ips")
        try fixture.file("Library/Logs/DiagnosticReports/Mosaicker-2026-11-01-101010.ips")
        let bridge = #"{"name": "dev.mosaic.bridge", "path": "\#(fixture.path("Applications/Mosaic.app/Contents/MacOS/bridge"))"}"#
        try fixture.file("Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.mosaic.bridge.json", contents: bridge)
        try fixture.file("Library/Application Support/Mozilla/NativeMessagingHosts/dev.mosaic.app.json", contents: #"{"path": "/opt/x"}"#)
        try fixture.file("Library/Application Support/Mozilla/NativeMessagingHosts/org.other.host.json", contents: #"{"path": "/opt/y"}"#)

        let plan = try plan("Mosaic", fixture, records: FixtureRecords())
        #expect(plan.identity.bundleIDs == ["dev.mosaic.app"])
        #expect(match(plan, "Library/Caches/dev.mosaic.app.helper", in: fixture) == "exact")
        #expect(match(plan, "Library/Preferences/dev.mosaic.app.helper.plist", in: fixture) == "exact")
        #expect(match(plan, "Library/Application Scripts/dev.mosaic.app", in: fixture) == "exact")
        #expect(match(plan, "Library/Application Scripts/ABCDE12345.dev.mosaic.app.share", in: fixture) == "exact")
        #expect(match(plan, "Library/Caches/com.apple.nsurlsessiond/Downloads/dev.mosaic.app", in: fixture) == "exact")
        #expect(match(plan, recents + "dev.mosaic.app.startuphelper.sfl4", in: fixture) == "exact")
        #expect(match(plan, "Library/Application Support/io.branch/dev.mosaic.app", in: fixture) == "likely")
        // Inside a folder that is not a known SDK's: a person's copy, perhaps. Review.
        #expect(match(plan, "Library/Application Support/SomeBackup/dev.mosaic.app", in: fixture) == "review")
        #expect(match(plan, "Library/Application Support/CrashReporter/Mosaic_1A2B.plist", in: fixture) == "likely")
        #expect(match(plan, "Library/Logs/DiagnosticReports/Mosaic-2026-11-01-101010.ips", in: fixture) == "likely")
        #expect(match(plan, "Library/Logs/DiagnosticReports/Mosaic Helper (Renderer)-2026-11-01-101010.ips", in: fixture) == "likely")
        #expect(match(plan, "Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.mosaic.bridge.json", in: fixture) == "exact")
        #expect(match(plan, "Library/Application Support/Mozilla/NativeMessagingHosts/dev.mosaic.app.json", in: fixture) == "exact")
        // Mosaic Pro's, someone else's, and a longer name that only starts the same.
        #expect(match(plan, "Library/Caches/dev.mosaic.app.pro", in: fixture) == nil)
        #expect(match(plan, recents + "dev.mosaic.app.pro.sfl4", in: fixture) == nil)
        #expect(match(plan, "Library/Application Support/io.branch/dev.someone.else", in: fixture) == nil)
        #expect(match(plan, "Library/Logs/DiagnosticReports/Mosaic Pro-2026-11-01-101010.ips", in: fixture) == nil)
        #expect(match(plan, "Library/Logs/DiagnosticReports/Mosaicker-2026-11-01-101010.ips", in: fixture) == nil)
        #expect(match(plan, "Library/Application Support/Mozilla/NativeMessagingHosts/org.other.host.json", in: fixture) == nil)
        #expect(plan.items.allSatisfy { $0.protected == nil }, "\(plan.items.map { ($0.path, $0.protected) })")

        let taking = Uninstaller.select(plan, ids: [], includeReview: false).take
        #expect(!taking.contains { $0.path.contains("dev.mosaic.app.pro") || $0.path.contains("Mosaic Pro") })
    }

    /// A stand-in home never asks this Mac: Safari is on every Mac, yet not in the fixture.
    @Test func aStandInHomeKnowsOnlyItsOwnApps() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Mosaic", id: "dev.mosaic.app", in: fixture)
        let lookup = CleanupContext.live(home: fixture.home).lookup
        if case .notInstalled = lookup.launchServices("com.apple.Safari") {} else { Issue.record("Safari leaked in from this Mac") }
        if case .notInstalled = lookup.spotlight("com.apple.Safari") {} else { Issue.record("Spotlight leaked in from this Mac") }
        if case .installed(let apps) = lookup.launchServices("dev.mosaic.app") {
            #expect(apps.first?.path.hasSuffix("/Applications/Mosaic.app") == true)
        } else {
            Issue.record("the fixture's own app was not found")
        }
        #expect(lookup.runningBundleIDs().isEmpty)
    }

    @Test func recentDocumentsAreNotMistakenForSSH() throws {
        let catalogue = try Catalogue.builtIn()
        let home = "/Users/someone"
        let recents = home + "/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments"
        #expect(PathSafety.reason(for: recents + "/com.foo.app.sfl4", catalogue: catalogue, home: home) == nil)
        #expect(PathSafety.reason(for: recents + "/com.foo.ssh.sfl4", catalogue: catalogue, home: home) != nil)
        #expect(PathSafety.reason(for: home + "/.ssh/id_ed25519", catalogue: catalogue, home: home) != nil)
        #expect(PathSafety.reason(for: home + "/Library/Caches/LSSharedFileList-ssh", catalogue: catalogue, home: home) != nil)
        // A surname in Arturia's designer credits.
        let credits = "/Library/Arturia/Shared/images/vc8_images/designers/"
        #expect(PathSafety.reason(for: credits + "Matthieu Bosshardt.jpg", catalogue: catalogue, home: home) == nil)
        #expect(PathSafety.reason(for: credits + "Bosshardt ssh.jpg", catalogue: catalogue, home: home) != nil)
    }

    @Test func namedByPrefersTheMostSpecificInstalledID() {
        #expect(UninstallMatch.namedBy("com.foo.app.plist", bundleIDs: ["com.foo.app"]) == "com.foo.app")
        #expect(UninstallMatch.namedBy("ABCDE12345.com.foo.app.share", bundleIDs: ["com.foo.app"]) == "com.foo.app")
        #expect(UninstallMatch.namedBy("com.foo.application", bundleIDs: ["com.foo.app"]) == nil)
        #expect(UninstallMatch.namedBy("com.foo.app.pro.plist", bundleIDs: ["com.foo.app"], others: ["com.foo.app.pro"]) == nil)
        #expect(UninstallMatch.namedBy("com.foo.app.plist", bundleIDs: ["com.foo.app"], others: ["com.foo.app.pro"]) == "com.foo.app")
        #expect(UninstallMatch.crashReport("Arc-2026-01-01.ips", names: ["Arc"]) == "Arc")
        #expect(UninstallMatch.crashReport("Arc-2026-01-01.txt", names: ["Arc"]) == nil)
        #expect(UninstallMatch.crashReport("Archive-2026.ips", names: ["Arc"]) == nil)
        #expect(UninstallMatch.crashReport("Go-1.ips", names: ["Go"]) == nil)
    }

    // MARK: A gone app, found by its receipts

    static func valhalla(_ fixture: Fixture) throws -> FixtureRecords {
        let tests = UninstallTests()
        try tests.plugIn("root/Library/Audio/Plug-Ins/Components/ValhallaRoom.component", id: "com.valhalladsp.ValhallaRoom", in: fixture)
        try tests.plugIn("root/Library/Audio/Plug-Ins/VST/ValhallaRoom.vst", id: "com.valhalladsp.ValhallaRoom", in: fixture)
        try tests.plugIn("root/Library/Audio/Plug-Ins/VST3/ValhallaRoom.vst3", id: "com.valhalladsp.ValhallaRoom", in: fixture)
        try tests.plugIn("root/Library/Application Support/Avid/Audio/Plug-Ins/ValhallaRoom.aaxplugin", id: "com.valhalladsp.ValhallaRoom", in: fixture)
        try tests.plugIn("root/Library/Application Support/Avid/Audio/Plug-Ins/Other.aaxplugin", id: "com.other.Other", in: fixture)
        try tests.plugIn("root/Library/Audio/Plug-Ins/Components/Serum.component", id: "com.xfer.serum", in: fixture)
        try tests.plugIn("root/Library/Audio/Plug-Ins/VST3/ValhallaSupermassive.vst3", id: "com.valhalladsp.Supermassive", in: fixture)
        try fixture.file("root/Library/Audio/Presets/Valhalla DSP, LLC/ValhallaRoom/Big Hall.vpreset", bytes: 300)
        try fixture.file("Library/Preferences/ValhallaRoom.settings", bytes: 300)
        func bundle(_ name: String) -> [String] { [name, name + "/Contents", name + "/Contents/Info.plist"] }
        let avid = ["Library", "Library/Application Support", "Library/Application Support/Avid", "Library/Application Support/Avid/Audio",
                    "Library/Application Support/Avid/Audio/Plug-Ins"]
        return FixtureRecords(receipts: [
            PackageReceipt(id: "com.valhalladsp.ValhallaRoom.pkg.au", volume: "/", location: "Library/Audio/Plug-Ins/Components/",
                           files: bundle("ValhallaRoom.component")),
            PackageReceipt(id: "com.valhalladsp.ValhallaRoom.pkg.vst", volume: "/", location: "Library/Audio/Plug-Ins/VST",
                           files: bundle("ValhallaRoom.vst")),
            PackageReceipt(id: "com.valhalladsp.ValhallaRoom.pkg.vst3", volume: "/", location: "Library/Audio/Plug-Ins/VST3",
                           files: bundle("ValhallaRoom.vst3")),
            PackageReceipt(id: "com.valhalladsp.ValhallaRoom.pkg.aax", volume: "/", location: "",
                           files: avid + bundle("Library/Application Support/Avid/Audio/Plug-Ins/ValhallaRoom.aaxplugin")),
            PackageReceipt(id: "com.valhalladsp.ValhallaRoom.pkg.presets", volume: "/", location: "Library/Audio/Presets",
                           files: ["Valhalla DSP, LLC", "Valhalla DSP, LLC/ValhallaRoom", "Valhalla DSP, LLC/ValhallaRoom/Big Hall.vpreset"]),
            PackageReceipt(id: "com.xfer.serum.AU", volume: "/", location: "Library/Audio/Plug-Ins/Components", files: bundle("Serum.component")),
        ])
    }

    @Test func aGoneAppIsFoundByItsReceipts() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let records = try UninstallTests.valhalla(fixture)
        let plan = try plan("com.valhalladsp", fixture, records: records)
        #expect(plan.identity.receipts.count == 5 && !plan.identity.receipts.contains("com.xfer.serum.AU"))
        #expect(match(plan, "root/Library/Audio/Plug-Ins/Components/ValhallaRoom.component", in: fixture) == "exact")
        #expect(match(plan, "root/Library/Audio/Plug-Ins/VST/ValhallaRoom.vst", in: fixture) == "exact")
        #expect(match(plan, "root/Library/Audio/Plug-Ins/VST3/ValhallaRoom.vst3", in: fixture) == "exact")
        #expect(match(plan, "root/Library/Application Support/Avid/Audio/Plug-Ins/ValhallaRoom.aaxplugin", in: fixture) == "exact")
        #expect(match(plan, "root/Library/Audio/Presets/Valhalla DSP, LLC", in: fixture) == "exact")
        #expect(match(plan, "root/Library/Audio/Plug-Ins/VST3/ValhallaSupermassive.vst3", in: fixture) == "likely")
        #expect(match(plan, "Library/Preferences/ValhallaRoom.settings", in: fixture) == "review")
        // The shared parents a receipt lists are never items, nor what else is in them.
        for shared in ["root/Library/Application Support/Avid", "root/Library/Application Support/Avid/Audio/Plug-Ins",
                       "root/Library/Application Support/Avid/Audio/Plug-Ins/Other.aaxplugin",
                       "root/Library/Audio/Plug-Ins/Components/Serum.component", "root/Library", "root/Library/Audio/Presets"] {
            #expect(match(plan, shared, in: fixture) == nil, "\(shared)")
        }
        // Everything a receipt owns is taken, so each receipt is forgotten — by a person, with sudo.
        let taking = Uninstaller.select(plan, ids: [], includeReview: false).take
        let line = try #require(Uninstaller.byHand(taking, plan: plan))
        // Five receipts: forgotten in one loop, after the files.
        #expect(line.hasPrefix("for id in ") && line.contains("'com.valhalladsp.ValhallaRoom.pkg.au'"), "\(line)")
        #expect(line.hasSuffix("; do sudo pkgutil --forget \"$id\"; done"))
        #expect(!line.contains("serum"))
        #expect(!line.contains("rm -rf"))   // all of it is this user's in a fixture
    }

    @Test func aReceiptMacOSHoldsFindsFilesButIsNeverForgotten() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let valhalla = try UninstallTests.valhalla(fixture)
        let records = FixtureRecords(receipts: Array(valhalla.receipts.values), held: ["com.valhalladsp.ValhallaRoom.pkg.au"])
        let plan = try plan("com.valhalladsp", fixture, records: records)
        let component = try #require(plan.items.first { $0.path.hasSuffix("ValhallaRoom.component") })
        #expect(component.evidence["match"] == "exact" && component.evidence["heldReceipt"] == "com.valhalladsp.ValhallaRoom.pkg.au")
        let line = try #require(Uninstaller.byHand(Uninstaller.select(plan, ids: [], includeReview: false).take, plan: plan))
        #expect(!line.contains("pkg.au") && line.contains("'com.valhalladsp.ValhallaRoom.pkg.vst3'"), "\(line)")
        #expect(plan.notes.contains { $0.hasPrefix("1 receipt macOS keeps under SIP") })
    }

    @Test func rootOwnedPathsJoinTheSudoLine() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let records = try UninstallTests.valhalla(fixture)
        // A folder this user may not write: what is in it needs root.
        _ = CommandRunner.run("/bin/chmod", ["555", fixture.path("root/Library/Audio/Plug-Ins/Components")], timeout: 10)
        let plan = try plan("com.valhalladsp", fixture, records: records)
        let component = try #require(plan.items.first { $0.path.hasSuffix("ValhallaRoom.component") })
        #expect(component.removal == .sudo)
        let taking = Uninstaller.select(plan, ids: [], includeReview: false).take
        let line = try #require(Uninstaller.byHand(taking, plan: plan))
        #expect(line.hasPrefix("sudo rm -rf '\(component.path)' && for id in "), "\(line)")
        let outcomes = try Uninstaller.remove(taking, plan: plan, quit: false, catalogue: try Catalogue.builtIn(),
                                              context: context(fixture, records: records))
        #expect(outcomes.first { $0.path == component.path }?.result == .skipped)
        #expect(fixture.exists("root/Library/Audio/Plug-Ins/Components/ValhallaRoom.component"))
        #expect(!fixture.exists("root/Library/Audio/Plug-Ins/VST3/ValhallaRoom.vst3"))
    }

    @Test func aRootOwnedAgentAReceiptOwnsIsUnloadedByTheSudoLine() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let valhalla = try UninstallTests.valhalla(fixture)
        try launchAgent("root/Library/LaunchAgents/com.valhalladsp.agent.plist", label: "com.valhalladsp.agent",
                        program: "/Library/Valhalla/agent", in: fixture)
        let agentReceipt = PackageReceipt(id: "com.valhalladsp.agent.pkg", volume: "/", location: "Library/LaunchAgents",
                                          files: ["com.valhalladsp.agent.plist"])
        let records = FixtureRecords(receipts: Array(valhalla.receipts.values) + [agentReceipt])
        // /Library/LaunchAgents is root's: the agent can only go by the sudo line.
        let agents = fixture.path("root/Library/LaunchAgents")
        _ = CommandRunner.run("/bin/chmod", ["555", agents], timeout: 10)
        defer { _ = CommandRunner.run("/bin/chmod", ["755", agents], timeout: 10) }
        let plan = try plan("com.valhalladsp", fixture, records: records)
        let agent = try #require(plan.items.first { $0.path.hasSuffix("com.valhalladsp.agent.plist") })
        // Found by its receipt (exact), yet it still knows it is a launch job.
        #expect(agent.evidence["match"] == "exact" && agent.removal == .sudo)
        #expect(agent.evidence["launchLabel"] == "com.valhalladsp.agent" && agent.evidence["launchDomain"] == "gui")
        let line = try #require(Uninstaller.byHand(Uninstaller.select(plan, ids: [], includeReview: false).take, plan: plan))
        #expect(line.hasPrefix("launchctl bootout 'gui/\(getuid())/com.valhalladsp.agent'; sudo rm -rf "), "\(line)")
        #expect(line.contains("'\(agent.path)'") && line.contains("'com.valhalladsp.agent.pkg'"))
    }

    @Test func aGuiJobIsUnloadedWithoutSudoAndPinnedToItsUser() {
        let line = UninstallMatch.byHand(paths: ["/Library/LaunchAgents/a.plist"], systemJobs: ["d"], guiJobs: ["a"], receipts: [], uid: 501)
        #expect(line == "sudo launchctl bootout system/'d'; launchctl bootout 'gui/501/a'; sudo rm -rf '/Library/LaunchAgents/a.plist'")
    }

    @Test func onlyWhatIsInsideAnAllowedPlaceMayGo() throws {
        let catalogue = try Catalogue.builtIn()
        let home = "/Users/example"
        func reason(_ path: String, _ allowing: [String] = Uninstaller.allowedInside) -> String? {
            PathSafety.reason(for: path, catalogue: catalogue, home: home, allowing: allowing)
        }
        #expect(reason("/Library/LaunchDaemons/net.example.daemon.plist") == nil)
        #expect(reason("/Library/LaunchDaemons/net.example.daemon.plist", []) != nil)
        #expect(reason("/Library/LaunchDaemons") != nil)
        #expect(reason(home + "/Library/Preferences/net.example.app.plist") == nil)
        #expect(reason(home + "/Library/Preferences") != nil)
        #expect(reason(home + "/Library/Keychains/login.keychain-db") != nil)
        #expect(reason(home + "/Library/Preferences/com.agilebits.onepassword.plist") != nil)
        #expect(reason("/System/Library/LaunchDaemons/x.plist") != nil)
    }

    // MARK: Shared, Apple, running, symlinks

    @Test func whatAnotherInstalledAppSharesIsOnlyReview() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Paint", id: "dev.acmesoft.paint", in: fixture)
        try fixture.file("Library/Group Containers/group.dev.acmesoft.shared/x", bytes: 1_000)
        try fixture.file("Library/Application Support/AcmeSoft/settings.json", bytes: 1_000)
        let alone = try plan("dev.acmesoft.paint", fixture, records: FixtureRecords())
        #expect(match(alone, "Library/Group Containers/group.dev.acmesoft.shared", in: fixture) == "likely")

        try app("Draw", id: "dev.acmesoft.draw", in: fixture)
        let plan = try plan("dev.acmesoft.paint", fixture, records: FixtureRecords())
        let group = try #require(plan.items.first { $0.path == fixture.path("Library/Group Containers/group.dev.acmesoft.shared") })
        #expect(group.evidence["match"] == "review" && group.tier == .review)
        #expect(group.evidence["sharedWith"] == "Draw")
        let folder = try #require(plan.items.first { $0.path == fixture.path("Library/Application Support/AcmeSoft") })
        #expect(folder.evidence["sharedWith"] == "Draw")
        #expect(match(plan, "Applications/Draw.app", in: fixture) == nil)
        #expect(!Uninstaller.select(plan, ids: [], includeReview: false).take.contains { $0.path == group.path })
        // Named, a review item goes too — with the rest, not instead of it.
        let named = Uninstaller.select(plan, ids: [group.id], includeReview: false).take
        #expect(named.contains { $0.path == group.path } && named.contains { $0.path.hasSuffix("Paint.app") })
    }

    @Test func appleIsNeverAVendorAndSystemAppsAreRefused() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        #expect(throws: DiskCleanupError.self) { try plan("com.apple", fixture, records: FixtureRecords()) }
        try InstallerFixtures.app("Chess", id: "com.apple.Chess", version: "3", in: fixture.home.appendingPathComponent("root/System/Applications"))
        #expect(throws: DiskCleanupError.self) {
            try plan(fixture.path("root/System/Applications/Chess.app"), fixture, records: FixtureRecords())
        }
        try plugIn("root/Library/Audio/Plug-Ins/Components/AUNewPitch.component", id: "com.apple.audio.units.NewPitch", in: fixture)
        try fixture.file("Library/Group Containers/group.com.apple.notes/x", bytes: 1_000)
        try fixture.file("Library/Preferences/com.apple.garageband10.plist", bytes: 500)
        let plan = try plan("com.apple.garageband10", fixture, records: FixtureRecords())
        #expect(plan.identity.vendor == nil)
        #expect(plan.items.map(\.path) == [fixture.path("Library/Preferences/com.apple.garageband10.plist")])
    }

    @Test func aRunningAppIsNotRemovedWithoutQuit() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Mosaic", id: "dev.mosaic.app", in: fixture)
        let records = FixtureRecords()
        let lookup = FixtureLookup(running: ["dev.mosaic.app"])
        let plan = try plan("dev.mosaic.app", fixture, records: records, lookup: lookup)
        #expect(plan.running == ["dev.mosaic.app"])
        let taking = Uninstaller.select(plan, ids: [], includeReview: false).take
        let catalogue = try Catalogue.builtIn()
        let context = context(fixture, records: records, lookup: lookup)
        #expect(throws: DiskCleanupError.appRunning(["dev.mosaic.app"])) {
            try Uninstaller.remove(taking, plan: plan, quit: false, catalogue: catalogue, context: context)
        }
        #expect(records.quits.isEmpty)
        // --quit asks; an app that will not quit still stops it.
        #expect(throws: DiskCleanupError.appRunning(["dev.mosaic.app"])) {
            try Uninstaller.remove(taking, plan: plan, quit: true, catalogue: catalogue, context: context)
        }
        #expect(records.quits == ["dev.mosaic.app"])
        #expect(fixture.exists("Applications/Mosaic.app"))
    }

    @Test func symlinksAreNotFollowedOutOfWhereTheyMatched() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        // A receipt's folder that is a symlink to somewhere else entirely.
        try fixture.file("Outside/ValhallaRoom/Big Hall.vpreset", bytes: 300)
        try fixture.folder("root/Library/Audio/Presets")
        try FileManager.default.createSymbolicLink(atPath: fixture.path("root/Library/Audio/Presets/Valhalla DSP, LLC"),
                                                   withDestinationPath: fixture.path("Outside"))
        let records = FixtureRecords(receipts: [
            PackageReceipt(id: "com.valhalladsp.ValhallaRoom.pkg.presets", volume: "/", location: "Library/Audio/Presets",
                           files: ["Valhalla DSP, LLC/ValhallaRoom", "Valhalla DSP, LLC/ValhallaRoom/Big Hall.vpreset"]),
        ])
        let plan = try plan("com.valhalladsp", fixture, records: records)
        #expect(!plan.items.contains { $0.path.contains("/Outside") || $0.path.contains("Valhalla DSP, LLC/") }, "\(plan.items.map(\.path))")
    }
}
