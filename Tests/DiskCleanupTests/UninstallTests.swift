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

    // MARK: Gaps found uninstalling real apps (2026-12-06)

    /// An app's Info.plist with its own executable name.
    func app(_ name: String, id: String, executable: String, in fixture: Fixture) throws {
        try app(name, id: id, in: fixture)
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": executable,
                                    "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try fixture.file("Applications/\(name).app/Contents/Info.plist", contents: String(decoding: data, as: UTF8.self))
    }

    @Test func aPathSaysItsVendorAndTheAppsFolderInsideTheVendorsIsFound() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        // Splice's Create: its data in Application Support/Splice/Create, a
        // cache named "Splice Create", and the vendor folder holds nothing else.
        try app("Create", id: "com.splice.flow", in: fixture)
        try fixture.file("Library/Application Support/Splice/Create/Create.settings", bytes: 100)
        try fixture.file("Library/Caches/Splice Create/onsets/x", bytes: 100)
        try fixture.file("Library/Caches/com.splice.helper/x", bytes: 100)
        let plan = try plan(fixture.path("Applications/Create.app"), fixture, records: FixtureRecords())
        #expect(plan.identity.vendor == "com.splice")
        #expect(match(plan, "Library/Application Support/Splice", in: fixture) == "review")
        #expect(match(plan, "Library/Caches/Splice Create", in: fixture) == "review")
        #expect(match(plan, "Library/Caches/com.splice.helper", in: fixture) == "review")
    }

    @Test func insideASharedVendorFolderOnlyTheAppsOwnIsReview() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Google Chrome", id: "com.google.Chrome", in: fixture)
        for folder in ["Chrome", "Chrome Beta", "Chrome for Testing"] {
            try fixture.file("Library/Application Support/Google/\(folder)/Default/Bookmarks", bytes: 100)
        }
        try fixture.file("Library/Google/Google Chrome Brand.plist", bytes: 60)
        try fixture.file("Library/Google/GoogleSoftwareUpdate/x", bytes: 60)
        let plan = try plan("Google Chrome", fixture, records: FixtureRecords())
        #expect(match(plan, "Library/Application Support/Google/Chrome", in: fixture) == "review")
        #expect(match(plan, "Library/Application Support/Google/Chrome Beta", in: fixture) == nil)
        #expect(match(plan, "Library/Application Support/Google/Chrome for Testing", in: fixture) == nil)
        #expect(match(plan, "Library/Application Support/Google", in: fixture) == nil)
        #expect(match(plan, "Library/Google/Google Chrome Brand.plist", in: fixture) == "review")
        #expect(match(plan, "Library/Google", in: fixture) == nil)
    }

    @Test func idsNamedForTheAppUnderAnotherVendorAreReview() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        // Dropbox is com.getdropbox.dropbox; its updater is com.dropbox.*.
        try app("Dropbox", id: "com.getdropbox.dropbox", in: fixture)
        try launchAgent("Library/LaunchAgents/com.dropbox.DropboxUpdater.wake.plist", label: "com.dropbox.DropboxUpdater.wake",
                        program: "/somewhere/DropboxUpdater", in: fixture)
        try fixture.file("Library/HTTPStorages/com.dropbox.DropboxUpdater/x", bytes: 100)
        try fixture.file("Library/Group Containers/com.dropbox.client.crashpad/x", bytes: 100)
        try fixture.file("Library/Caches/DropboxUpdateClient/x", bytes: 100)
        try fixture.file("Library/Caches/com.getdropbox.DropboxMetaInstaller/x", bytes: 100)
        try fixture.file("Library/Dropbox/instance1/x", bytes: 100)
        try fixture.file("Library/Mobile Documents/iCloud~com~getdropbox~Dropbox/Documents/x", bytes: 100)
        try fixture.file("Library/Mobile Documents/iCloud~com~other~Thing/Documents/x", bytes: 100)
        let plan = try plan(fixture.path("Applications/Dropbox.app"), fixture, records: FixtureRecords())
        let agent = try #require(plan.items.first { $0.path.hasSuffix("com.dropbox.DropboxUpdater.wake.plist") })
        #expect(agent.evidence["match"] == "review" && agent.evidence["launchDomain"] == "gui")
        #expect(match(plan, "Library/HTTPStorages/com.dropbox.DropboxUpdater", in: fixture) == "review")
        #expect(match(plan, "Library/Group Containers/com.dropbox.client.crashpad", in: fixture) == "review")
        #expect(match(plan, "Library/Caches/DropboxUpdateClient", in: fixture) == "review")
        #expect(match(plan, "Library/Caches/com.getdropbox.DropboxMetaInstaller", in: fixture) == "review")
        #expect(match(plan, "Library/Dropbox", in: fixture) == "review")
        // Its iCloud Drive documents are shown and protected, never taken.
        let cloud = try #require(plan.items.first { $0.path.hasSuffix("iCloud~com~getdropbox~Dropbox") })
        #expect(cloud.evidence["match"] == "review" && cloud.protected != nil)
        #expect(match(plan, "Library/Mobile Documents/iCloud~com~other~Thing", in: fixture) == nil)
        #expect(!Uninstaller.select(plan, ids: [cloud.id], includeReview: true).take.contains { $0.id == cloud.id })
    }

    @Test func crashReportsGoByExecutableAndInTheSystemsFolder() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("FL Studio 2026", id: "com.image-line.flstudio", executable: "OsxFL", in: fixture)
        try app("Dropbox", id: "com.getdropbox.dropbox", in: fixture)
        // Another app whose executable is a staying app's name.
        try app("Claude", id: "com.anthropic.claudefordesktop", in: fixture)
        try app("Claude Code URL Handler", id: "com.anthropic.claude-code-url-handler", executable: "claude", in: fixture)
        try fixture.file("root/Library/Logs/DiagnosticReports/OsxFL_2026-12-05-231041_Mac.diag", bytes: 100)
        try fixture.file("Library/Application Support/CrashReporter/OsxFL_17671161.plist", bytes: 100)
        try fixture.file("root/Library/Logs/DiagnosticReports/DropboxFileProvider_2026-11-30-122659_Mac.diag", bytes: 100)
        try fixture.file("Library/Application Support/CrashReporter/Dropbox Helper (Renderer)_17671161.plist", bytes: 100)
        try fixture.file("root/Library/Logs/DiagnosticReports/Claude_2026-12-02-062934_Mac.diag", bytes: 100)
        let fl = try plan(fixture.path("Applications/FL Studio 2026.app"), fixture, records: FixtureRecords())
        #expect(match(fl, "root/Library/Logs/DiagnosticReports/OsxFL_2026-12-05-231041_Mac.diag", in: fixture) == "likely")
        #expect(match(fl, "Library/Application Support/CrashReporter/OsxFL_17671161.plist", in: fixture) == "likely")
        let dropbox = try plan("Dropbox", fixture, records: FixtureRecords())
        #expect(match(dropbox, "root/Library/Logs/DiagnosticReports/DropboxFileProvider_2026-11-30-122659_Mac.diag", in: fixture) == "likely")
        #expect(match(dropbox, "Library/Application Support/CrashReporter/Dropbox Helper (Renderer)_17671161.plist", in: fixture) == "likely")
        let handler = try plan("Claude Code URL Handler", fixture, records: FixtureRecords())
        #expect(match(handler, "root/Library/Logs/DiagnosticReports/Claude_2026-12-02-062934_Mac.diag", in: fixture) == nil)
    }

    @Test func aVendorsReceiptIsLikelyAloneAndLeftWhileASiblingStays() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Jup", id: "com.arturia.jup", in: fixture)
        try fixture.file("root/Library/Arturia/Shared/images/x.png", bytes: 100)
        let shared = PackageReceipt(id: "com.arturia.common.images", volume: "/", location: "Library/Arturia",
                                    files: ["Shared", "Shared/images", "Shared/images/x.png"])
        let records = FixtureRecords(receipts: [shared])
        let alone = try plan(fixture.path("Applications/Jup.app"), fixture, records: records)
        // A vendor's receipt that does not name the app is only review.
        #expect(match(alone, "root/Library/Arturia/Shared/images/x.png", in: fixture) == "review")
        #expect(alone.identity.receipts.contains("com.arturia.common.images"))

        try app("Mini", id: "com.arturia.mini", in: fixture)
        let sibling = try plan(fixture.path("Applications/Jup.app"), fixture, records: records)
        #expect(match(sibling, "root/Library/Arturia/Shared/images/x.png", in: fixture) == nil)
        #expect(!sibling.identity.receipts.contains("com.arturia.common.images"))
        let line = Uninstaller.byHand(Uninstaller.select(sibling, ids: [], includeReview: true).take, plan: sibling) ?? ""
        #expect(!line.contains("com.arturia.common.images"))
        // Typed as the vendor, everything of it is wanted.
        let vendor = try plan("com.arturia", fixture, records: records)
        #expect(match(vendor, "root/Library/Arturia/Shared/images/x.png", in: fixture) == "exact")
    }

    @Test func aHostIsNeverAVendor() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Tool", id: "io.github.someone.tool", in: fixture)
        try fixture.file("Library/Caches/io.github.other.app/x", bytes: 100)
        let plan = try plan(fixture.path("Applications/Tool.app"), fixture, records: FixtureRecords())
        #expect(plan.identity.vendor == nil)
        #expect(match(plan, "Library/Caches/io.github.other.app", in: fixture) == nil)
    }

    @Test func theVendorsPlugInsAndOtherAppsDataAreOnlyReview() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        // A gone app by bundle id: nothing installed says its siblings are wanted.
        try plugIn("Library/Audio/Plug-Ins/Components/Echo.component", id: "com.filterspark.echo.component", in: fixture)
        try fixture.file("Library/Preferences/com.filterspark.Rackz.plist", bytes: 100)
        try fixture.file("Library/Caches/com.filterspark.Rackz/x", bytes: 100)
        try fixture.file("Library/Preferences/com.filterspark.Lull.plist", bytes: 100)
        let plan = try plan("com.filterspark.lull", fixture, records: FixtureRecords())
        #expect(match(plan, "Library/Preferences/com.filterspark.Lull.plist", in: fixture) == "exact")
        #expect(match(plan, "Library/Audio/Plug-Ins/Components/Echo.component", in: fixture) == "review")
        #expect(match(plan, "Library/Preferences/com.filterspark.Rackz.plist", in: fixture) == "review")
        #expect(match(plan, "Library/Caches/com.filterspark.Rackz", in: fixture) == "review")
    }

    @Test func aGuessedNameIsNeverACommonWord() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try fixture.file("Library/Caches/SharedImageCache/x", bytes: 100)
        try fixture.file("Library/Preferences/com.native-instruments.Shared.plist", bytes: 100)
        let plan = try plan("com.native-instruments.shared", fixture, records: FixtureRecords())
        #expect(match(plan, "Library/Preferences/com.native-instruments.Shared.plist", in: fixture) == "exact")
        #expect(match(plan, "Library/Caches/SharedImageCache", in: fixture) == nil)
        #expect(Uninstaller.Search.nameFromID("com.native-instruments.massive") == "massive")
        #expect(Uninstaller.Search.nameFromID("com.example.myapp") == nil)
    }

    @Test func aGroupAStayingAppSignsForIsNotTaken() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Family", id: "com.example.family", in: fixture)
        try ScanTests.signedApp("Chat", id: "net.example.chat", groups: ["group.com.example.family"], fixture: fixture)
        try fixture.file("Library/Group Containers/group.com.example.family/x", bytes: 100)
        let family = try plan(fixture.path("Applications/Family.app"), fixture, records: FixtureRecords())
        let item = family.items.first { $0.path == fixture.path("Library/Group Containers/group.com.example.family") }
        #expect(item?.evidence["match"] == "review")
        #expect(item?.evidence["sharedWith"] == "Chat")
        // The app whose signature claims it, alone, takes it.
        let chat = try plan(fixture.path("Applications/Chat.app"), fixture, records: FixtureRecords())
        #expect(match(chat, "Library/Group Containers/group.com.example.family", in: fixture) == "review")
        try FileManager.default.removeItem(atPath: fixture.path("Applications/Family.app"))
        let alone = try plan(fixture.path("Applications/Chat.app"), fixture, records: FixtureRecords())
        #expect(match(alone, "Library/Group Containers/group.com.example.family", in: fixture) == "exact")
    }

    @Test func aGoneVersionTwoLeavesVersionOnesReceipts() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let receipts = [
            PackageReceipt(id: "com.xfer.serum2.Presets", volume: "/", location: "Library/Audio/Presets/Xfer Records",
                           files: ["Serum 2 Presets", "Serum 2 Presets/a.SerumPreset"]),
            PackageReceipt(id: "com.xfer.Serum.Presets", volume: "/", location: "Library/Audio/Presets/Xfer Records",
                           files: ["Serum Presets", "Serum Presets/b.fxp"]),
        ]
        for receipt in receipts {
            for file in receipt.files where file.contains(".") { try fixture.file("root/" + receipt.location + "/" + file, bytes: 10) }
        }
        let plan = try plan("com.xfer.serum2", fixture, records: FixtureRecords(receipts: receipts))
        #expect(match(plan, "root/Library/Audio/Presets/Xfer Records/Serum 2 Presets", in: fixture) == "exact")
        #expect(match(plan, "root/Library/Audio/Presets/Xfer Records/Serum Presets", in: fixture) == "review")
    }

    @Test func aShortNameMatchesWholeWordsOnly() throws {
        #expect(UninstallMatch.matchedToken("local-lightning.log", tokens: ["local"]) == "local")
        #expect(UninstallMatch.matchedToken("localizationswitcherd.plist", tokens: ["local"]) == nil)
        #expect(UninstallMatch.matchedToken("DropboxUpdateClient", tokens: ["dropbox"]) == "dropbox")
        #expect(UninstallMatch.matchedToken("mullvad-vpn", tokens: ["mullvadvpn"]) == "mullvadvpn")
        #expect(UninstallMatch.matchedToken("Claude - ask.workflow", tokens: ["claude"]) == "claude")
        #expect(UninstallMatch.matchedToken("spotifycache", tokens: ["spotify"]) == "spotify")   // seven letters: anywhere
        #expect(UninstallMatch.wordRuns("FLStudio").isSuperset(of: ["fl", "studio", "flstudio"]))
        #expect(UninstallMatch.iCloudID("57T9237FN3~net~whatsapp~WhatsApp") == "net.whatsapp.whatsapp")
        #expect(UninstallMatch.iCloudID("com~apple~CloudDocs") == nil)

        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try app("Local", id: "com.getflywheel.lightning.local", in: fixture)
        try fixture.file(".local/bin/x", bytes: 10)
        try fixture.file("Library/Preferences/com.apple.speech.localspeechrecognition.plist", bytes: 10)
        try fixture.file("Library/Logs/local-lightning.log", bytes: 10)
        let plan = try plan("Local", fixture, records: FixtureRecords())
        #expect(match(plan, ".local", in: fixture) == nil)
        #expect(match(plan, "Library/Preferences/com.apple.speech.localspeechrecognition.plist", in: fixture) == nil)
        #expect(match(plan, "Library/Logs/local-lightning.log", in: fixture) == "review")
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
