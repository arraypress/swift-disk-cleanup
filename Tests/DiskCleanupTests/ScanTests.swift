//
//  ScanTests.swift
//  DiskCleanupTests
//
//  Created by David Sherlock on 2026.
//

import Foundation
import Testing
@testable import DiskCleanup

struct ScanTests {

    func scan(_ fixture: Fixture, _ categories: Set<CleanupCategory> = [], lookup: FixtureLookup = FixtureLookup(),
              includeRecent: Bool = false) throws -> ScanReport {
        Scanner.scan(catalogue: try Catalogue.builtIn(), context: fixture.context(lookup: lookup),
                     options: ScanScope(categories: categories, includeRecent: includeRecent))
    }

    func item(_ report: ScanReport, _ relative: String, in fixture: Fixture) -> Item? {
        report.items.first { $0.path == fixture.path(relative) }
    }

    @Test func buildFoldersOnlyBesideTheirMarker() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let report = try scan(fixture, [.buildFolders])
        let old = try #require(item(report, "Developer/swift-old/.build", in: fixture))
        #expect(old.rule == "build-swift")
        #expect(old.tier == .safe)
        #expect(old.protected == nil)
        #expect(old.evidence["marker"] == "Package.swift")
        #expect((old.bytes ?? 0) >= 64_000)
        let recent = try #require(item(report, "Developer/swift-recent/.build", in: fixture))
        #expect(recent.protected?.contains("touched") == true)
        #expect(item(report, "Developer/web/node_modules", in: fixture)?.rule == "build-node")
        #expect(item(report, "Developer/rust/target", in: fixture)?.evidence["cachedirTag"] == "yes")
        // No marker, no item; and nothing inside an app bundle.
        #expect(item(report, "Developer/nomarker/.build", in: fixture) == nil)
        #expect(!report.items.contains { $0.path.contains("Tool.app") })
        // The recency guard lifts with the flag.
        let lifted = try scan(fixture, [.buildFolders], includeRecent: true)
        #expect(item(lifted, "Developer/swift-recent/.build", in: fixture)?.protected == nil)
    }

    @Test func onlyTheNewestPlaywrightBrowsersStay() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let browsers = "Library/Caches/ms-playwright/"
        for name in ["chromium-1243", "chromium-1248", "ffmpeg-1011", "ffmpeg-1013", "webkit-2370"] {
            try fixture.file(browsers + name + "/bin", bytes: 10_000)
            try fixture.age(browsers + name, days: 10)
        }
        // Playwright's register: one install still pins chromium 1243; one link is to a deleted project.
        let pinned = "Developer/old-site/node_modules/playwright-core"
        try fixture.file(pinned + "/browsers.json", contents: #"{"browsers": [{"name": "chromium", "revision": "1243"}, {"name": "ffmpeg", "revision": "1013"}]}"#)
        try fixture.file(browsers + ".links/a1", contents: fixture.path(pinned) + "\n")
        try fixture.file(browsers + ".links/b2", contents: fixture.path("Developer/gone/node_modules/playwright-core"))
        let report = try scan(fixture, [.packageCaches, .userCaches])
        let unused = try #require(item(report, browsers + "ffmpeg-1011", in: fixture))
        #expect(unused.rule == "playwright-browsers" && unused.tier == .safe && unused.protected == nil)
        let stillPinned = try #require(item(report, browsers + "chromium-1243", in: fixture))
        #expect(stillPinned.tier == .review && stillPinned.protected == nil)
        #expect(stillPinned.evidence["usedBy"] == fixture.path("Developer/old-site/node_modules"))
        for kept in ["chromium-1248", "ffmpeg-1013", "webkit-2370"] {
            #expect(item(report, browsers + kept, in: fixture)?.protected?.contains("newest") == true)
        }
        // The broad caches sweep no longer offers the whole folder.
        #expect(item(report, "Library/Caches/ms-playwright", in: fixture) == nil)
        // No register to read: nothing older is called unused.
        try FileManager.default.removeItem(atPath: fixture.path(browsers + ".links"))
        let blind = try scan(fixture, [.packageCaches])
        #expect(item(blind, browsers + "ffmpeg-1011", in: fixture)?.tier == .review)
    }

    @Test func gitTrackedBuildFoldersAreProtected() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        guard let git = GitCheck.executable else { return }
        let project = fixture.path("Developer/rust")
        for arguments in [["init", "-q"], ["add", "-f", "target/debug/app"],
                          ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]] {
            _ = CommandRunner.run(git, ["-C", project] + arguments, timeout: 30)
        }
        try fixture.age("Developer/rust/target", days: 40)
        let report = try scan(fixture, [.buildFolders])
        let target = try #require(item(report, "Developer/rust/target", in: fixture))
        #expect(target.protected == "holds files git tracks")
    }

    @Test func xcodeAndCoreAI() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let report = try scan(fixture, [.xcode, .mlCaches])
        #expect(item(report, "Library/Developer/Xcode/DerivedData/App-abcdef", in: fixture)?.tier == .safe)
        let old = try #require(item(report, "Library/Developer/Xcode/iOS DeviceSupport/17.0 (21A329)", in: fixture))
        #expect(old.protected == nil)
        let newest = try #require(item(report, "Library/Developer/Xcode/iOS DeviceSupport/iPhone17,1 18.1 (22B83)", in: fixture))
        #expect(newest.protected?.contains("newest") == true)
        #expect(item(report, "Library/Developer/Xcode/Archives/2026-01-01/App.xcarchive", in: fixture)?.tier == .report)
        let stale = try #require(item(report, "Library/Caches/coreai-cache/25A100", in: fixture))
        #expect(stale.tier == .safe)
        let current = try #require(item(report, "Library/Caches/coreai-cache/\(Fixture.currentBuild)/imagine", in: fixture))
        #expect(current.tier == .review)
        #expect(current.owner == "imagine")
        #expect(item(report, "Library/Caches/coreai-cache/sync/25A100", in: fixture)?.tier == .safe)
        // The fixture home has no xcrun in <home>/bin: simulators are absent, not run for real.
        #expect(!report.items.contains { $0.rule == "simulator-devices" || $0.rule == "simulator-runtimes" })
    }

    @Test func leftoversNeedEveryCheckToPass() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let lookup = FixtureLookup(installed: ["com.installed.app"], silent: ["net.silent.app"])
        let report = try scan(fixture, [.leftovers], lookup: lookup)
        let gone = try #require(item(report, "Library/Caches/com.example.gone", in: fixture))
        #expect(gone.tier == .review)
        #expect(gone.removal == .trash)
        #expect(gone.protected == nil)
        #expect(gone.evidence["bundleID"] == "com.example.gone")
        // Too young: shown, held.
        #expect(item(report, "Library/Caches/com.example.fresh", in: fixture)?.protected?.contains("touched") == true)
        // A tool's cache with no app is owned by its rule, not orphaned.
        #expect(item(report, "Library/Caches/org.swift.swiftpm", in: fixture) == nil)
        // Apple's own, an installed app, an unanswered lookup, a plain name: never leftovers.
        #expect(item(report, "Library/Caches/com.apple.something", in: fixture) == nil)
        #expect(item(report, "Library/Caches/com.installed.app", in: fixture) == nil)
        #expect(item(report, "Library/Caches/net.silent.app", in: fixture) == nil)
        #expect(report.notes.contains { $0.contains("did not answer") })
        #expect(item(report, "Library/Caches/plainname", in: fixture) == nil)
        // A container's owner comes from its metadata.
        let container = try #require(item(report, "Library/Containers/ABC-container", in: fixture))
        #expect(container.evidence["bundleID"] == "com.example.containergone")
    }

    @Test func leftoversReachEveryPlaceAGoneAppWritesTo() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let places = ["Library/Preferences/com.example.gone.plist", "Library/HTTPStorages/com.example.gone",
                      "Library/WebKit/com.example.gone", "Library/Application Scripts/ABCDE12345.com.example.gone",
                      "Library/Application Scripts/group.com.example.gone", "Library/Application Support/com.example.gone"]
        for place in places {
            if place.hasSuffix(".plist") { try fixture.file(place) } else { try fixture.file(place + "/data") }
            try fixture.age(place, days: 90)
        }
        try fixture.file("Library/Preferences/plainname.plist")
        try fixture.age("Library/Preferences/plainname.plist", days: 90)
        try fixture.file("Library/Application Support/Gone App/data")
        try fixture.age("Library/Application Support/Gone App", days: 90)
        let (catalogue, context) = (try Catalogue.builtIn(), fixture.context())
        let report = Scanner.scan(catalogue: catalogue, context: context, options: ScanScope(categories: [.leftovers]))
        for place in places {
            let found = try #require(item(report, place, in: fixture), "\(place)")
            #expect(found.tier == .review)
            #expect(found.protected == nil, "\(place)")
            #expect(found.evidence["bundleID"] == "com.example.gone")
        }
        // Only bundle-id names: never a plain name, and never the folders themselves.
        #expect(item(report, "Library/Preferences/plainname.plist", in: fixture) == nil)
        #expect(item(report, "Library/Application Support/Gone App", in: fixture) == nil)
        #expect(!report.items.contains { $0.path == fixture.path("Library/Preferences") })

        // The Preferences grant is leftover-preferences' alone, at the last door too.
        let pref = try #require(item(report, "Library/Preferences/com.example.gone.plist", in: fixture))
        #expect(pref.rule == "leftover-preferences")
        #expect(Remover.refusal(for: pref.path, catalogue: catalogue, context: context) != nil)
        let outcomes = Remover.remove([pref], catalogue: catalogue, context: context, batch: "prefs")
        #expect(outcomes.first?.result == .trashed)
        #expect(!fixture.exists("Library/Preferences/com.example.gone.plist"))
        #expect(LeftoverPlaces.allowedInside(ruleID: "leftover-caches", catalogue: catalogue).isEmpty)
    }

    @Test func leftoversNeverTakeApplesSDKsPlugInsOrWhatIsInUse() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let places = ["Library/Group Containers/243LU875E5.groups.com.apple.podcasts",
                      "Library/Group Containers/group.is.workflow.shortcuts", "Library/Group Containers/group.tvappservices.container",
                      "Library/Caches/com.juce.locks", "Library/Caches/com.telemetrydeck.abc123",
                      "Library/Application Support/com.xfer.serum2", "Library/Caches/com.xferrecords.serum",
                      "Library/Caches/com.dropbox.client.crashpad"]
        for place in places {
            try fixture.file(place + "/data")
            try fixture.age(place, days: 90)
        }
        // Serum 2 is only a plug-in, and Dropbox's app id is com.getdropbox.
        let plugIn = "Library/Audio/Plug-Ins/Components/Serum2.component/Contents/Info.plist"
        try fixture.file(plugIn, contents: """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.xfer.serum2.AU</string><key>CFBundleName</key><string>Serum</string>
            </dict></plist>
            """)
        try InstallerFixtures.app("Dropbox", id: "com.getdropbox.dropbox", version: "1", in: fixture.home.appendingPathComponent("Applications"))
        // Written to this week: in use by whoever owns it.
        try fixture.file("Library/Group Containers/group.com.facebook.family/data")
        try fixture.file("Library/Group Containers/group.com.example.gone/data")
        try fixture.age("Library/Group Containers/group.com.example.gone", days: 90)
        let report = try scan(fixture, [.leftovers])
        for place in places { #expect(item(report, place, in: fixture) == nil, "\(place)") }
        #expect(item(report, "Library/Group Containers/group.com.facebook.family", in: fixture) == nil)
        #expect(item(report, "Library/Group Containers/group.com.example.gone", in: fixture) != nil)
    }

    @Test func aGroupAnInstalledAppsSignatureClaimsIsNeverALeftover() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        // WhatsApp, net.whatsapp, signs for Meta's group.com.facebook.family.
        try ScanTests.signedApp("Chat", id: "net.example.chat", groups: ["group.com.example.family"], fixture: fixture)
        #expect(AppGroups.claimed(by: fixture.path("Applications/Chat.app")) == ["group.com.example.family"])
        for place in ["Library/Group Containers/group.com.example.family", "Library/Application Scripts/group.com.example.family",
                      "Library/Group Containers/group.com.example.gone"] {
            try fixture.file(place + "/data")
            try fixture.age(place, days: 90)
        }
        let report = try scan(fixture, [.leftovers])
        #expect(item(report, "Library/Group Containers/group.com.example.family", in: fixture) == nil)
        #expect(item(report, "Library/Application Scripts/group.com.example.family", in: fixture) == nil)
        #expect(item(report, "Library/Group Containers/group.com.example.gone", in: fixture) != nil)
    }

    /// An app ad-hoc signed for `groups`, with /usr/bin/true as its executable.
    static func signedApp(_ name: String, id: String, groups: [String], fixture: Fixture) throws {
        let app = fixture.path("Applications/\(name).app")
        try fixture.folder("Applications/\(name).app/Contents/MacOS")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app + "/Contents/MacOS/" + name)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleName": name,
                                                                         "CFBundleExecutable": name, "CFBundlePackageType": "APPL"],
                                                      format: .xml, options: 0)
        try info.write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
        let entitlements = try PropertyListSerialization.data(fromPropertyList: ["com.apple.security.application-groups": groups],
                                                              format: .xml, options: 0)
        let file = fixture.path("entitlements-\(name).plist")
        try entitlements.write(to: URL(fileURLWithPath: file))
        let signed = CommandRunner.run("/usr/bin/codesign", ["-s", "-", "-f", "--entitlements", file, app], timeout: 30)
        #expect(signed?.status == 0)
    }

    @Test func installedAppInAnAppFolderIsNotALeftover() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try InstallerFixtures.app("Gone", id: "com.example.gone", version: "1", in: fixture.home.appendingPathComponent("Applications"))
        let report = try scan(fixture, [.leftovers])
        #expect(item(report, "Library/Caches/com.example.gone", in: fixture) == nil)
    }

    @Test func refusedFolderIsNotVisibleNeverZero() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let report = try scan(fixture, [.userCaches])
        let locked = try #require(item(report, "Library/Caches/locked.cache", in: fixture))
        #expect(locked.visibility == .notVisible)
        #expect(locked.bytes == nil)
        let total = try #require(report.categories.first { $0.category == .userCaches })
        #expect(total.visibility == .partial)
        #expect(report.notVisible.contains(fixture.path("Library/Caches/locked.cache")))
    }

    @Test func overlapsAreCountedOnce() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let report = try scan(fixture)
        let paths = report.items.filter { $0.path.hasPrefix("/") }.map(\.path)
        for (index, path) in paths.enumerated() {
            for other in paths[(index + 1)...] {
                #expect(!PathText.overlaps(path, other), "\(path) and \(other)")
            }
        }
        // The sweep never claims what a specific rule names.
        #expect(item(report, "Library/Caches/org.swift.swiftpm", in: fixture)?.rule == "swiftpm-cache")
        #expect(item(report, "Library/Caches/com.example.gone", in: fixture)?.rule == "leftover-caches")
        #expect(item(report, "Library/Caches/com.apple.something", in: fixture)?.protected?.contains("com.apple") == true)
        #expect(!report.items.contains { $0.path.contains("/.ssh") })
        // A total is the sum of its items.
        for total in report.categories {
            let sum = report.items.filter { $0.category == total.category }.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
            #expect(total.bytes == sum)
        }
    }
}

/// Core AI's compiled copies, told apart by whether their model is still on the disk.
struct CompiledCopyTests {

    static let live = String(repeating: "ab", count: 32)
    static let linked = String(repeating: "cd", count: 32)
    static let gone = String(repeating: "EF", count: 32)

    func scan(_ fixture: Fixture) -> ScanReport {
        Scanner.scan(catalogue: try! Catalogue.builtIn(), context: fixture.context(), options: ScanScope(categories: [.mlCaches]))
    }

    func hashFile(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! })
    }

    @Test func aCopyWhoseModelIsGoneIsSafeAndALiveOneNamesItsModel() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let cache = "Library/Caches/coreai-cache/\(Fixture.currentBuild)/imagine/"
        // Core AI names copies in either case; models' hashes are matched in lower case.
        for hash in [Self.live.uppercased(), Self.linked, Self.gone] { try fixture.file(cache + hash + "/main.bin", bytes: 20_000) }
        // One model kept in an app's folder, one reached only through a link named *.aimodel
        // to a Hugging Face–style blob — both still loadable.
        try fixture.folder("Library/Application Support/imagine-x/Transformer.aimodel")
        try hashFile(Self.live).write(to: URL(fileURLWithPath: fixture.path("Library/Application Support/imagine-x/Transformer.aimodel/main.hash")))
        try fixture.folder("Elsewhere/blobs")
        try hashFile(Self.linked).write(to: URL(fileURLWithPath: fixture.path("Elsewhere/blobs/hash-blob")))
        try fixture.folder("Elsewhere/real/Encoder.aimodel")
        try FileManager.default.createSymbolicLink(atPath: fixture.path("Elsewhere/real/Encoder.aimodel/main.hash"),
                                                   withDestinationPath: fixture.path("Elsewhere/blobs/hash-blob"))
        try fixture.folder("Library/Application Support/bundle")
        try FileManager.default.createSymbolicLink(atPath: fixture.path("Library/Application Support/bundle/Encoder.aimodel"),
                                                   withDestinationPath: fixture.path("Elsewhere/real/Encoder.aimodel"))
        let report = scan(fixture)
        let gone = try #require(report.items.first { $0.path == fixture.path(cache + Self.gone) })
        #expect(gone.tier == .safe)
        #expect(gone.evidence["model"] == "none on disk has this hash")
        let live = try #require(report.items.first { $0.path == fixture.path(cache + Self.live.uppercased()) })
        #expect(live.tier == .review)
        #expect(live.evidence["model"]?.hasSuffix("imagine-x/Transformer.aimodel") == true)
        let linked = try #require(report.items.first { $0.path == fixture.path(cache + Self.linked) })
        #expect(linked.tier == .review, "a model reached only through a link still loads")
    }

    @Test func documentsAndDesktopAreNeverListed() throws {
        let fixture = try Fixture.make()
        let roots = ModelAssets.roots(fixture.context())
        fixture.remove()
        #expect(!roots.contains { $0.hasSuffix("/Documents") || $0.hasSuffix("/Desktop") }, "iCloud would download them")
        #expect(roots.contains { $0.hasSuffix("/Library/Application Support") } && roots.contains { $0.hasSuffix("/.cache") })
    }

    @Test func modelsInsideBuildFoldersAndGitAreNotLookedFor() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let cache = "Library/Caches/coreai-cache/\(Fixture.currentBuild)/tool/"
        try fixture.file(cache + Self.live + "/main.bin")
        try fixture.folder("Developer/app/.build/release/Model.aimodel")
        try hashFile(Self.live).write(to: URL(fileURLWithPath: fixture.path("Developer/app/.build/release/Model.aimodel/main.hash")))
        let item = try #require(scan(fixture).items.first { $0.path == fixture.path(cache + Self.live) })
        #expect(item.tier == .safe, "a build folder's copy of a model is rebuilt with it, not kept")
    }

    @Test func hashNamesAreSixtyFourHexDigits() {
        #expect(CompiledModelNames.isAssetHash(Self.live) && CompiledModelNames.isAssetHash(Self.gone))
        #expect(!CompiledModelNames.isAssetHash("model.bin") && !CompiledModelNames.isAssetHash(String(Self.live.dropLast())))
        #expect(!CompiledModelNames.isAssetHash(String(repeating: "g", count: 64)), "hex digits only")
        #expect(CompiledModelNames.hash(Data([0xAB, 0x01])) == "ab01")
        #expect(CompiledModelNames.hash(Data()) == nil)
    }
}
