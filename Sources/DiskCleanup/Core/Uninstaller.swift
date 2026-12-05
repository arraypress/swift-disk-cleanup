//
//  Uninstaller.swift
//  DiskCleanup
//
//  Created by David Sherlock on 2026.
//
//  Everything one app — or one vendor's apps — left on a Mac, found from
//  what it is rather than what it is called, and installed or long gone:
//
//  1. who: bundle id, team id, names (and executable, for crash reports) and
//     vendor, from the .app while it is here — a path or a name says its
//     vendor through the app, never a host's like io.github — and the
//     installer receipts that match: by exact id or the bundle id's prefix,
//     or the vendor's (`com.apple` is never a vendor). A worked-out vendor's
//     receipt is likely, and none is matched while another of its apps stays;
//  2. exact: what a receipt owns (the deepest paths it owns whole, never a
//     shared parent like Library/Application Support/Avid), the app, the
//     ~/Library places named by its bundle id (or the id and a dot: its
//     helpers' too), its Application Scripts, background downloads and
//     recent-documents list, the browser connectors that run it, its launch
//     jobs and helpers, and its icon in the Dock (kept or recent);
//  3. likely: what is named with its vendor's prefix (group containers,
//     ~/Library places, launch jobs, helpers, audio plug-ins) or its team's,
//     a known SDK's folder for it (io.branch/<id>), and its crash reports in
//     ~/Library and /Library;
//  4. review: folders and dotfiles whose name holds its name or the
//     vendor's (a short name only as whole words; never Apple's, never a
//     shared dotfolder like ~/.local), its folder inside its vendor's
//     (Google/Chrome), ids named for it under another vendor (com.dropbox.*
//     for Dropbox), a folder named by its bundle id inside someone else's in
//     Application Support or Caches, its iCloud Drive documents (protected:
//     shown, never taken), and anything another installed app also uses.
//
//  A name another installed app's bundle id claims more specifically
//  (com.foo.app.pro while removing com.foo.app) is never taken.
//
//  An app a catalogue rule ties to a library outside the home folder
//  (GarageBand, Logic Pro and MainStage to their sound library) brings that
//  rule's folders and receipts along, judged by the rule's own code. A
//  receipt macOS keeps under SIP is never offered for forgetting: there
//  `pkgutil --forget` says it worked and changes nothing.
//
//  No symlink is followed out of where it matched; nothing under /System,
//  no Apple app in /System/Applications and nothing the catalogue protects
//  (bar an app's own plist and group container) is ever offered.
//

import Darwin
import Foundation

public enum Uninstaller {

    /// Protected places whose contents an uninstall may take, item by item.
    /// The two system folders are root's: what is in them only ever goes in
    /// the sudo line a person runs, never by diskmaid's hand.
    public static let allowedInside = ["~/Library/Preferences", "~/Library/Group Containers", "~/Library/LaunchAgents",
                                       "/Library/LaunchAgents", "/Library/LaunchDaemons"]

    /// Evidence tiers, strongest first.
    enum Match: String, Comparable {
        case exact, likely, review
        static func < (a: Match, b: Match) -> Bool { a.order < b.order }
        var order: Int { self == .exact ? 0 : self == .likely ? 1 : 2 }
    }

    /// What uninstalling `target` would take. Nothing is changed.
    public static func plan(_ target: String, catalogue: Catalogue, context: CleanupContext) throws(DiskCleanupError) -> UninstallPlan {
        var search = Search(context: context, catalogue: catalogue)
        try search.resolve(target)
        search.collect()
        return search.finish()
    }

    /// The plan's items to take: exact and likely ones, review ones when
    /// asked or named, and named ones that stay with why.
    public static func select(_ plan: UninstallPlan, ids: Set<String>, includeReview: Bool, now: Date = Date())
        -> (take: [Item], held: [(Item, String)]) {
        let pick = Selection.pick(plan.items, categories: [.leftovers], ids: ids,
                                  includeReview: includeReview, olderThanDays: nil, now: now)
        return (pick.take, pick.held.map { ($0.0, $0.1) })
    }

    /// The one line a person runs for the part diskmaid does not do as
    /// itself: root-owned paths, system launch jobs, and the receipts whose
    /// every path is being taken. `nil` when there is none.
    public static func byHand(_ taking: [Item], plan: UninstallPlan) -> String? {
        HandBack.line(taking, among: plan.items, receipts: plan.identity.receipts)
    }

    /// Takes `items`: refuses while the app runs unless `quit` (then asks it
    /// to quit), unloads its own launch agents, and moves what this user owns
    /// to the Trash, journalled for undo. Root-owned items are skipped with
    /// the sudo command; `byHand` gives the whole line.
    public static func remove(_ items: [Item], plan: UninstallPlan, quit: Bool, catalogue: Catalogue, context: CleanupContext,
                              batch: String = Remover.newBatchID(),
                              progress: ((Item) -> Void)? = nil) throws(DiskCleanupError) -> [RemovalOutcome] {
        var running = stillRunning(plan, context: context)
        if !running.isEmpty {
            guard quit else { throw .appRunning(running) }
            for id in running { _ = context.records.quit(id) }
            running = stillRunning(plan, context: context)
            guard running.isEmpty else { throw .appRunning(running) }
        }
        for item in items where item.evidence["launchDomain"] == "gui" {
            if let label = item.evidence["launchLabel"] { _ = context.records.bootout(label: label) }
        }
        return Remover.remove(items, catalogue: catalogue, context: context, batch: batch, allowing: allowedInside, progress: progress)
    }

    static func stillRunning(_ plan: UninstallPlan, context: CleanupContext) -> [String] {
        let running = context.lookup.runningBundleIDs()
        return plan.identity.bundleIDs.filter { running.contains($0.lowercased()) }
    }

    /// Whether this user can move `path` to the Trash: they own it and may
    /// write the folder it is in. Otherwise only root can remove it.
    static func needsRoot(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_uid != getuid() || access(PathText.parent(path), W_OK) != 0
    }

    /// Whether `path` is where its name says: no folder on the way to it is a
    /// symlink to somewhere else.
    static func staysPut(_ path: String) -> Bool {
        let parent = PathText.parent(path)
        guard let resolved = realpath(parent, nil) else { return false }
        defer { free(resolved) }
        return PathText.normalised(String(cString: resolved)) == PathText.normalised(parent)
    }

    // MARK: The search

    struct Found {
        var match: Match
        var why: String
        var evidence: [String: String] = [:]
    }

    struct Search {
        let context: CleanupContext
        let catalogue: Catalogue
        var identity = UninstallIdentity(input: "")
        var index = AppIndex(apps: [:], unreadable: [])
        var receipts: [PackageReceipt] = []
        /// Matched receipts macOS holds: they find files, but are never forgotten.
        var held: Set<String> = []
        var found: [String: Found] = [:]
        /// The app's icons in the Dock.
        var dock: [DockEdit.Tile] = []
        var notes: [String] = []
        /// Bundle ids of installed apps that are staying, read once per collect.
        var otherIDs: [String] = []
        /// Whether the vendor was asked for (a vendor or team id typed), not
        /// worked out from an app's bundle id.
        var vendorTyped = false
        /// Receipts matched only by a worked-out vendor: likely, not exact.
        var vendorOnly: Set<String> = []
        /// Vendor receipts left alone because another of the vendor's apps stays.
        var vendorKept: [String] = []

        init(context: CleanupContext, catalogue: Catalogue) {
            self.context = context
            self.catalogue = catalogue
        }

        var home: String { context.home.path }
        var root: String { context.root.path == "/" ? "" : context.root.path }
        var bundleIDs: [String] { identity.bundleIDs.map { $0.lowercased() } }
        var tokens: [String] { UninstallMatch.tokens(names: identity.names, vendor: identity.vendor) }

        /// Which of the app's bundle ids `name` is named by, unless a staying
        /// app's id claims it more specifically.
        func ownID(_ name: String) -> String? {
            UninstallMatch.namedBy(name, bundleIDs: bundleIDs, others: otherIDs)
        }

        /// Installed apps that are not being uninstalled.
        var others: [InstalledApp] {
            index.apps.values.flatMap { $0 }.filter { app in
                !bundleIDs.contains(app.bundleID.lowercased()) && !identity.apps.contains(app.path)
            }
        }

        // MARK: 1. Who

        mutating func resolve(_ target: String) throws(DiskCleanupError) {
            identity = UninstallIdentity(input: target)
            index = AppIndex.build(folders: context.applicationFolders)
            let lowered = target.lowercased()
            let parts = target.split(separator: ".", omittingEmptySubsequences: false)

            if target.contains("/") {
                let path = PathText.normalised(PathText.expand(target, home: home))
                guard let app = AppIndex.read(appAt: path) else { throw .refusedTarget("\(target) is not an app bundle") }
                try adopt(app)
            } else if UninstallMatch.isTeamID(target) {
                identity.teamIDs = [target]
                for app in index.apps.values.flatMap({ $0 }) where !BundleIDs.isApple(app.bundleID)
                    && context.records.teamID(appAt: app.path) == target {
                    try adopt(app)
                }
                let vendors = Set(identity.bundleIDs.map(BundleIDs.vendor))
                if vendors.count == 1 { identity.vendor = vendors.first }
                vendorTyped = true
            } else if parts.count == 2, parts.allSatisfy({ !$0.isEmpty }), BundleIDs.looksLikeBundleID(target + ".x") {
                guard !BundleIDs.isApple(lowered + ".") else {
                    throw .refusedTarget("com.apple is not one vendor: name the app's bundle id, like com.apple.garageband10")
                }
                identity.vendor = lowered
                vendorTyped = true
                for app in index.apps.values.flatMap({ $0 }) where app.bundleID.lowercased().hasPrefix(lowered + ".") {
                    try adopt(app)
                }
            } else if BundleIDs.looksLikeBundleID(target) {
                let apps = installed(target)
                if apps.isEmpty {
                    identity.bundleIDs = [target]
                    identity.names = Search.nameFromID(target).map { [$0] } ?? []
                } else {
                    for app in apps { try adopt(app) }
                }
                identity.vendor = UninstallMatch.vendor(of: [target])
            } else {
                let wanted = UninstallMatch.folded(lowered.hasSuffix(".app") ? String(target.dropLast(4)) : target)
                let apps = index.apps.values.flatMap { $0 }.filter { app in
                    UninstallMatch.folded(app.name ?? "") == wanted
                        || UninstallMatch.folded(PathText.lastComponent(app.path).replacingOccurrences(of: ".app", with: "")) == wanted
                }
                for app in apps { try adopt(app) }
                if identity.names.isEmpty { identity.names = [target] }
            }
            // A path or a name says its vendor through the app it finds.
            if identity.vendor == nil { identity.vendor = UninstallMatch.vendor(of: identity.bundleIDs) }
            matchReceipts()
        }

        /// The installed copies of a bundle id: app folders first, then LaunchServices.
        func installed(_ bundleID: String) -> [InstalledApp] {
            if let apps = index.apps[bundleID.lowercased()], !apps.isEmpty { return apps }
            if case .installed(let apps) = context.lookup.launchServices(bundleID) { return apps }
            return []
        }

        mutating func adopt(_ app: InstalledApp) throws(DiskCleanupError) {
            if PathText.isWithin(app.path, "/System") || PathText.isWithin(app.path, root + "/System") {
                throw .refusedTarget("\(app.name ?? app.bundleID) is part of macOS (\(app.path))")
            }
            if !identity.bundleIDs.contains(where: { $0.lowercased() == app.bundleID.lowercased() }) {
                identity.bundleIDs.append(app.bundleID)
            }
            if !identity.apps.contains(app.path) { identity.apps.append(app.path) }
            for name in [app.name, PathText.lastComponent(app.path).replacingOccurrences(of: ".app", with: "")].compactMap({ $0 })
            where !identity.names.contains(name) {
                identity.names.append(name)
            }
            if !BundleIDs.isApple(app.bundleID), let team = context.records.teamID(appAt: app.path), !identity.teamIDs.contains(team) {
                identity.teamIDs.append(team)
            }
        }

        /// `com.apple.garageband10` → `garageband`: a name for a gone app.
        static func nameFromID(_ id: String) -> String? {
            let last = String(id.split(separator: ".").last ?? "")
            let trimmed = String(last.reversed().drop(while: \.isNumber).reversed())
            let name = trimmed.count >= 4 ? trimmed : last
            // `com.native-instruments.shared` is not called Shared: a guess
            // that is a common word would match anyone's folders.
            return UninstallMatch.genericNames.contains(UninstallMatch.folded(name)) ? nil : name
        }

        mutating func matchReceipts() {
            guard let ids = context.records.packageIDs() else {
                notes.append("installer receipts were not read: pkgutil did not answer")
                return
            }
            let input = identity.input.lowercased()
            let nameOnly = identity.bundleIDs.isEmpty && identity.vendor == nil && identity.teamIDs.isEmpty
            for id in ids {
                let lowered = id.lowercased()
                let byBundle = bundleIDs.contains { lowered == $0 || lowered.hasPrefix($0 + ".") }
                let byVendor = identity.vendor.map { lowered.hasPrefix($0 + ".") } ?? false
                let byName = nameOnly && !BundleIDs.isApple(id) && tokens.contains { UninstallMatch.folded(id).contains($0) }
                guard lowered == input || byBundle || byVendor || byName, let receipt = context.records.receipt(id) else { continue }
                if byVendor, !vendorTyped, lowered != input, !byBundle {
                    // Another of the vendor's apps stays: the receipt is as
                    // likely to be its own, so it is neither taken nor forgotten.
                    if let vendor = identity.vendor, let users = shared(vendor) {
                        vendorKept.append(id)
                        if vendorKept.count == 1 { notes.append("receipts of \(vendor) that are not \(identity.names.first ?? identity.input)'s stay: \(Search.names(users)) may use them") }
                        continue
                    }
                    vendorOnly.insert(id)
                }
                if UninstallMatch.isSystemHeld(context.records.receiptStore(id)) {
                    held.insert(id)
                } else {
                    identity.receipts.append(id)
                }
                receipts.append(receipt)
            }
            if !held.isEmpty {
                notes.append("\(held.count) receipt\(held.count == 1 ? "" : "s") macOS keeps under SIP (\(UninstallMatch.systemReceipts)) cannot be forgotten, so the sudo line leaves them")
            }
        }

        // MARK: 2–4. What

        mutating func collect() {
            otherIDs = others.map(\.bundleID)
            for receipt in receipts { collectReceipt(receipt, receiptMatch(receipt.id)) }
            for app in identity.apps { add(app, .exact, "the app (\(identity.bundleIDs.joined(separator: ", ")))") }
            // An app a receipt owns says who it is, even when only a package id was typed.
            for (path, entry) in found where entry.evidence["receipt"] != nil && entry.match == .exact && path.hasSuffix(".app") {
                if let app = AppIndex.read(appAt: path), !bundleIDs.contains(app.bundleID.lowercased()) {
                    identity.bundleIDs.append(app.bundleID)
                    if let name = app.name { identity.names.append(name) }
                }
            }
            collectLibrary()
            collectElsewhere()
            collectAppLibraries()
            collectLaunchJobs()
            collectHelpers()
            collectGroupContainers()
            collectPlugIns()
            collectVendorFolders()
            collectNames()
            collectDock()
        }

        /// The app's tiles in the Dock's kept and recent icons.
        mutating func collectDock() {
            guard !identity.bundleIDs.isEmpty || !identity.apps.isEmpty else { return }
            dock = DockEdit.tiles(bundleIDs: identity.bundleIDs, apps: identity.apps, dock: context.dock)
        }

        /// The deepest paths a receipt owns whole: a bundle it lists, a file it
        /// lists, or a folder whose every entry it lists and whose name is the
        /// product's or the vendor's. A folder holding anything else is shared.
        mutating func collectReceipt(_ receipt: PackageReceipt, _ match: Match = .exact) {
            let base = UninstallMatch.base(of: receipt, root: root.isEmpty ? "/" : root)
            let listed = Set(receipt.files.map { PathText.components($0).joined(separator: "/") })
            var taken: [String] = []
            for relative in listed.sorted(by: { PathText.components($0).count < PathText.components($1).count }) {
                guard !taken.contains(where: { relative.hasPrefix($0 + "/") }) else { continue }
                let path = "/" + (PathText.components(base) + PathText.components(relative)).joined(separator: "/")
                guard PathProbe.exists(path), staysPut(path) else { continue }
                // A vendor's receipt never reaches into an app that stays.
                if match != .exact, others.contains(where: { PathText.isWithin(path, $0.path) }) { continue }
                let name = PathText.lastComponent(path)
                let owned = !PathProbe.isDirectory(path) || UninstallMatch.isBundle(name)
                    || (UninstallMatch.matchedToken(name, tokens: tokens + [UninstallMatch.folded(receipt.id)]) != nil
                        && ownsWhole(path, relative: relative, listed: listed))
                guard owned else { continue }
                taken.append(relative)
                let evidence = [held.contains(receipt.id) ? "heldReceipt" : "receipt": receipt.id]
                add(path, match, match == .exact ? "receipt \(receipt.id)" : "receipt \(receipt.id) has the vendor prefix", evidence)
            }
        }

        /// A receipt the bundle id or the typed input matched is exact; one
        /// only a worked-out vendor matched is likely when its id holds the
        /// app's name, else review (one whose vendor has another app here is
        /// never matched at all).
        func receiptMatch(_ id: String) -> Match {
            guard vendorOnly.contains(id) else { return .exact }
            // com.arturia.jup-8000v.vst3 for Jup-8000 V names it; a shared
            // com.arturia.common.images does not, so only review.
            let folded = UninstallMatch.folded(id)
            // A gone app's name is a guess with its version trimmed (serum2 →
            // serum), which Serum 1's receipts would match: there, the id's
            // own last part must be in the receipt's.
            let names = (identity.apps.isEmpty ? identity.bundleIDs.compactMap { $0.split(separator: ".").last.map(String.init) }
                                               : identity.names)
                .map(UninstallMatch.folded).filter { $0.count >= 5 }
            return names.contains(where: { folded.contains($0) }) ? .likely : .review
        }

        /// How a bundle-id-shaped name that is not the app's own relates to
        /// it: the vendor's prefix is likely in a `strong` place or when the
        /// vendor was typed, else review (and review while another of the
        /// vendor's apps stays); a vendor word that is the app's name
        /// (`com.dropbox.*` for Dropbox, whose id is com.getdropbox.dropbox)
        /// is review. A name a staying app's id claims is not this app's.
        func kin(_ name: String, strong: Bool = false) -> (match: Match, why: String, evidence: [String: String])? {
            let base = BundleIDs.groupBase(name).lowercased()
            guard !BundleIDs.isApple(base), UninstallMatch.namedBy(base, bundleIDs: otherIDs) == nil else { return nil }
            if let vendor = identity.vendor, base.hasPrefix(vendor + ".") {
                // Likely for a typed vendor, or for what serves an app (its
                // launch jobs, helpers, group containers); a cache or a
                // preferences file by the prefix may be a sibling app's.
                let likely = shared(vendor) == nil && (vendorTyped || strong)
                return (likely ? .likely : .review, "has the vendor prefix", sharedNote(vendor))
            }
            let names = Set(identity.names.map(UninstallMatch.folded))
            if let word = UninstallMatch.vendorWord(base), word.count >= 5, names.contains(word) {
                return (.review, "is named for \(identity.names.first ?? word)", sharedNote(BundleIDs.vendor(base)))
            }
            return nil
        }

        func ownsWhole(_ path: String, relative: String, listed: Set<String>) -> Bool {
            PathProbe.list(path).names.allSatisfy { name in
                let child = relative + "/" + name
                guard listed.contains(child) else { return false }
                return !PathProbe.isDirectory(path + "/" + name) || ownsWhole(path + "/" + name, relative: child, listed: listed)
            }
        }

        /// ~/Library places an app's sandbox and frameworks name by bundle id.
        mutating func collectLibrary() {
            let library = home + "/Library"
            for name in PathProbe.list(library + "/Containers").names {
                let path = library + "/Containers/" + name
                let owner = (PathProbe.read(path + "/.com.apple.containermanagerd.metadata.plist").flatMap(PlistValues.containerOwner) ?? name).lowercased()
                if let id = ownID(owner) {
                    add(path, .exact, "container of \(id)")
                }
            }
            // The id itself or the id and a dot: `com.foo.app.helper` in Caches,
            // `com.foo.app.plist`, `com.foo.app.savedstate`, ByHost's `com.foo.app.<host>.plist`.
            let named = ["Caches", "HTTPStorages", "WebKit", "Logs", "Application Support", "Saved Application State",
                         "Preferences", "Preferences/ByHost"]
            for folder in named {
                for name in PathProbe.list(library + "/" + folder).names {
                    if let id = ownID(name) {
                        add(library + "/" + folder + "/" + name, .exact, "named by bundle id \(id)")
                    } else if BundleIDs.looksLikeBundleID(name), let kin = kin(name) {
                        add(library + "/" + folder + "/" + name, kin.match, "\(name) \(kin.why)", kin.evidence)
                    }
                }
            }
        }

        /// The places macOS, browsers and bundled SDKs name by the app's
        /// bundle id or its name, outside the folders `collectLibrary` reads.
        mutating func collectElsewhere() {
            let library = home + "/Library"
            // Stubs for its extensions and scripts, downloads nsurlsessiond
            // ran for it, and the list of its recent documents.
            let byID = [("Application Scripts", "script folder"),
                        ("Caches/com.apple.nsurlsessiond/Downloads", "background downloads"),
                        ("Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments",
                         "recent documents list")]
            for (folder, what) in byID {
                for name in PathProbe.list(library + "/" + folder).names {
                    if let id = ownID(name) {
                        add(library + "/" + folder + "/" + name, .exact, "\(what) of \(id)")
                    } else if let kin = kin(name) {
                        add(library + "/" + folder + "/" + name, kin.match, "\(what): \(name) \(kin.why)", kin.evidence)
                    }
                }
            }
            // Its documents in iCloud Drive: always review, and protected, so
            // shown but never taken — removing them removes them everywhere.
            for name in PathProbe.list(library + "/Mobile Documents").names {
                guard let id = UninstallMatch.iCloudID(name) else { continue }
                let path = library + "/Mobile Documents/" + name
                if let own = ownID(id) {
                    add(path, .review, "its documents in iCloud Drive (\(own)): removing them removes them from every device")
                }
            }
            // One level inside another folder. A known SDK's per-app data
            // (io.branch/<id>) is likely; anywhere else it is review, since
            // the folder around it is someone else's — a backup tool or a
            // launcher may keep a person's copy of the app's data there.
            for parent in ["Application Support", "Caches"] {
                for holder in PathProbe.list(library + "/" + parent).names where ownID(holder) == nil {
                    let folder = library + "/" + parent + "/" + holder
                    guard PathProbe.isDirectory(folder) else { continue }
                    let sdk = UninstallMatch.sdkHolders.contains(holder.lowercased())
                    for name in PathProbe.list(folder).names {
                        if let id = ownID(name) {
                            add(folder + "/" + name, sdk ? .likely : .review,
                                sdk ? "\(holder) SDK data of \(id)" : "named by bundle id \(id) inside \(parent)/\(holder)")
                        }
                    }
                }
            }
            collectCrashReports(library)
            collectNativeHosts(library)
        }

        /// Crash, hang and spin reports by the app's name. Not for a gone app
        /// typed as a bundle id: its name is only guessed from the id.
        mutating func collectCrashReports(_ library: String) {
            if identity.apps.isEmpty && BundleIDs.looksLikeBundleID(identity.input) { return }
            // Reports carry the process name: the executable (FL Studio's is OsxFL).
            // One another app here is also called (Claude Code's URL handler
            // runs as `claude`, Claude's name) says nothing.
            var names = identity.names
            let theirs = Set(others.flatMap { [$0.name, PathText.lastComponent($0.path).replacingOccurrences(of: ".app", with: "")] }
                .compactMap { $0?.lowercased() })
            for app in identity.apps {
                guard let data = PathProbe.read(app + "/Contents/Info.plist"), let executable = PlistValues.executable(data),
                      !UninstallMatch.genericExecutables.contains(executable.lowercased()), !theirs.contains(executable.lowercased()),
                      !names.contains(where: { $0.lowercased() == executable.lowercased() }) else { continue }
                names.append(executable)
            }
            // Its own, and the system-wide ones macOS keeps in /Library.
            for base in [library, root + "/Library"] {
                for folder in ["Logs/DiagnosticReports", "Logs/DiagnosticReports/Retired", "Application Support/CrashReporter"] {
                    for file in PathProbe.list(base + "/" + folder).names {
                        if let name = UninstallMatch.crashReport(file, names: names) {
                            add(base + "/" + folder + "/" + file, .likely, "crash report of \(name)")
                        }
                    }
                }
            }
        }

        /// Browser native messaging hosts (`NativeMessagingHosts/*.json`, in
        /// Chrome, Edge, Brave, Arc, Firefox and the rest, found one or two
        /// folders down rather than from a list of browsers): exact when the
        /// manifest runs a program inside the app or is named by its bundle
        /// id, likely or review by the vendor's prefix.
        mutating func collectNativeHosts(_ library: String) {
            var folders: [String] = []
            for base in [library + "/Application Support", root + "/Library/Application Support", root + "/Library/Google",
                         root + "/Library/Microsoft"] {
                for first in PathProbe.list(base).names {
                    let one = base + "/" + first
                    guard PathProbe.isDirectory(one) else { continue }
                    if first == "NativeMessagingHosts" { folders.append(one); continue }
                    for second in PathProbe.list(one).names where second == "NativeMessagingHosts" || PathProbe.isDirectory(one + "/" + second + "/NativeMessagingHosts") {
                        folders.append(second == "NativeMessagingHosts" ? one + "/" + second : one + "/" + second + "/NativeMessagingHosts")
                    }
                }
            }
            for folder in folders {
                for name in PathProbe.list(folder).names where name.lowercased().hasSuffix(".json") {
                    let path = folder + "/" + name
                    let stem = String(name.dropLast(5))
                    let program = PathProbe.read(path, limit: 1 << 16).flatMap(UninstallMatch.nativeHostProgram)
                    if let program, let app = identity.apps.first(where: { PathText.isWithin(program, $0) || PathText.isWithin(root + program, $0) }) {
                        add(path, .exact, "browser connector runs \(PathText.lastComponent(app))")
                    } else if let id = ownID(stem) {
                        add(path, .exact, "browser connector named by bundle id \(id)")
                    } else if let vendor = identity.vendor, stem.lowercased().hasPrefix(vendor + ".") {
                        add(path, shared(vendor) == nil ? .likely : .review, "browser connector has the vendor prefix", sharedNote(vendor))
                    }
                }
            }
        }

        /// The libraries a catalogue rule ties to this app, gathered by the
        /// rule's own code: likely while none of the rule's other apps is
        /// installed, review — saying who — while one is.
        mutating func collectAppLibraries() {
            let known = index.knownIDs
            let running = context.lookup.runningBundleIDs()
            for rule in catalogue.rules where rule.detector == .appLibraries {
                let ours = rule.apps.filter { bundleIDs.contains($0.lowercased()) }
                guard !ours.isEmpty else { continue }
                let users = rule.apps.filter { id in
                    !ours.contains(id) && Detectors.appInstalled(id, known: known, running: running, context: context) != false
                }
                let names = users.map { index.apps[$0.lowercased()]?.first?.name ?? $0 }.joined(separator: ", ")
                let contents = Detectors.libraryContents(rule, context: context)
                for candidate in contents.result.candidates {
                    var evidence = candidate.evidence
                    if !users.isEmpty { evidence["sharedWith"] = names }
                    add(candidate.path, users.isEmpty ? .likely : .review, "\(rule.id): \(rule.owner ?? "its apps")' library", evidence)
                }
                if users.isEmpty {
                    identity.receipts += contents.orphaned.filter { !identity.receipts.contains($0) }
                } else if !contents.orphaned.isEmpty {
                    notes.append("\(rule.id): \(contents.orphaned.count) receipt\(contents.orphaned.count == 1 ? "" : "s") for content no longer on disk stay — \(names) still uses them")
                }
                if contents.held > 0 { notes.append(Detectors.heldNote(contents.held, rule: rule)) }
            }
        }

        /// Launch agents and daemons that run the app, or carry its bundle id
        /// (exact) or its vendor's prefix (likely) as their label.
        mutating func collectLaunchJobs() {
            let owned = found.filter { $0.value.match == .exact }.map(\.key) + identity.apps
            let folders = [(home + "/Library/LaunchAgents", "gui"), (root + "/Library/LaunchAgents", "gui"),
                           (root + "/Library/LaunchDaemons", "system")]
            for (folder, domain) in folders {
                for name in PathProbe.list(folder).names where name.hasSuffix(".plist") {
                    let path = folder + "/" + name
                    guard let data = PathProbe.read(path, limit: 1 << 20), let job = PlistValues.launchJob(data) else { continue }
                    let label = (job.label ?? String(name.dropLast(6)))
                    let lowered = label.lowercased()
                    let extra = ["launchLabel": label, "launchDomain": domain]
                    if let program = job.program, owned.contains(where: { PathText.isWithin(root + program, $0) || PathText.isWithin(program, $0) }) {
                        add(path, .exact, "launch job runs \(program)", extra)
                    } else if let id = ownID(lowered) {
                        add(path, .exact, "launch job label \(label) is \(id)'s", extra)
                    } else if let kin = kin(lowered, strong: true) {
                        add(path, kin.match, "launch job label \(label) \(kin.why)", extra.merging(kin.evidence) { a, _ in a })
                    }
                }
            }
        }

        /// /Library/PrivilegedHelperTools items named by the bundle id or vendor.
        mutating func collectHelpers() {
            let folder = root + "/Library/PrivilegedHelperTools"
            for name in PathProbe.list(folder).names {
                let lowered = name.lowercased()
                if let id = ownID(lowered) {
                    add(folder + "/" + name, .exact, "helper named by bundle id \(id)")
                } else if let kin = kin(lowered, strong: true) {
                    add(folder + "/" + name, kin.match, "helper \(kin.why)", kin.evidence)
                }
            }
        }

        /// Group containers: the app's own by bundle id, its team's or vendor's
        /// as likely — or review when another installed app is the vendor's
        /// too, or claims the group in its signature.
        mutating func collectGroupContainers() {
            let folder = home + "/Library/Group Containers"
            let claims = AppGroups.claims(others)
            let ownClaims = Set(identity.apps.flatMap { AppGroups.claimed(by: $0) })
            for name in PathProbe.list(folder).names {
                let base = BundleIDs.groupBase(name).lowercased()
                let path = folder + "/" + name
                // A staying app's signature claims it: the app's own is
                // shared (review), anyone else's is not ours to take.
                if let users = claims[name.lowercased()] {
                    if ownID(base) != nil || ownClaims.contains(name.lowercased()) {
                        add(path, .review, "group container also used by \(Search.names(users))", ["sharedWith": Search.names(users)])
                    }
                    continue
                }
                if let id = ownID(base) {
                    add(path, .exact, "group container of \(id)")
                } else if ownClaims.contains(name.lowercased()) {
                    // WhatsApp signs for Meta's group.com.facebook.family; one
                    // named for a staying app is that app's too.
                    if let staying = UninstallMatch.namedBy(base, bundleIDs: otherIDs) {
                        add(path, .review, "group container its signature claims, named for \(staying)", ["sharedWith": staying])
                    } else {
                        add(path, .exact, "group container its signature claims")
                    }
                } else if let team = identity.teamIDs.first(where: { name.hasPrefix($0 + ".") }) {
                    let vendor = BundleIDs.vendor(base)
                    add(path, shared(vendor) == nil ? .likely : .review, "team id \(team)", sharedNote(vendor))
                } else if let kin = kin(base, strong: true) {
                    add(path, kin.match, "group container \(kin.why)", kin.evidence)
                }
            }
        }

        /// Audio plug-ins (AU, VST, VST3, CLAP, AAX) whose bundle id is the
        /// app's (exact) or has the vendor's prefix (likely).
        mutating func collectPlugIns() {
            var folders: [String] = []
            for base in [root + "/Library/Audio/Plug-Ins", home + "/Library/Audio/Plug-Ins"] {
                folders += PathProbe.list(base).names.map { base + "/" + $0 }
            }
            folders.append(root + "/Library/Application Support/Avid/Audio/Plug-Ins")
            for folder in folders {
                for name in PathProbe.list(folder).names where UninstallMatch.isBundle(name) {
                    let path = folder + "/" + name
                    guard let data = PathProbe.read(path + "/Contents/Info.plist"), let id = PlistValues.bundleInfo(data)?.bundleID.lowercased() else { continue }
                    if ownID(id) != nil {
                        add(path, .exact, "plug-in bundle id \(id)")
                    } else if let vendor = identity.vendor, id.hasPrefix(vendor + ".") {
                        // A plug-in is never an installed app, so nothing says
                        // it is still wanted: only a typed vendor takes it.
                        add(path, vendorTyped && shared(vendor) == nil ? .likely : .review,
                            "plug-in bundle id \(id) has the vendor prefix", sharedNote(vendor))
                    }
                }
            }
        }

        /// Name matches, always review: Application Support (both), Preferences,
        /// Logs, and dotfiles in the home folder.
        mutating func collectNames() {
            let tokens = self.tokens
            guard !tokens.isEmpty else { return }
            let folders = [home + "/Library/Application Support", root + "/Library/Application Support",
                           home + "/Library/Preferences", home + "/Library/Logs"]
            var places = folders.flatMap { folder in PathProbe.list(folder).names.map { folder + "/" + $0 } }
            // Caches and logs named by name, not id (DropboxUpdateClient,
            // /Library/Caches/mullvad-vpn), and Quick Actions it installed.
            let byName = [home + "/Library/Caches", home + "/Library/HTTPStorages", home + "/Library/Services",
                          root + "/Library/Caches", root + "/Library/Logs"]
            places += byName.flatMap { folder in
                PathProbe.list(folder).names.filter { !BundleIDs.looksLikeBundleID($0) }.map { folder + "/" + $0 }
            }
            // Straight in ~/Library or /Library only a name that IS the app's
            // or the vendor's (~/Library/Dropbox), and never macOS's own folders.
            for folder in [home + "/Library", root + "/Library"] {
                places += PathProbe.list(folder).names.filter { name in
                    let folded = UninstallMatch.folded(name)
                    return tokens.contains(folded) && !UninstallMatch.libraryFolders.contains(folded)
                }.map { folder + "/" + $0 }
            }
            places += PathProbe.list(home).names.filter { name in
                name.hasPrefix(".") && name != ".Trash" && !UninstallMatch.sharedDotfiles.contains(name.lowercased())
            }.map { home + "/" + $0 }
            let nameTokens = UninstallMatch.tokens(names: identity.names, vendor: nil)
            for path in places {
                let name = PathText.lastComponent(path)
                guard !BundleIDs.isApple(name), let token = UninstallMatch.matchedToken(name, tokens: tokens),
                      UninstallMatch.namedBy(name, bundleIDs: otherIDs) == nil else { continue }
                // Only the vendor's word, for one app: when collectVendorFolders
                // found the app's own folders inside, those stand for it, not
                // the whole vendor folder (Google/Chrome, not Google).
                if !vendorTyped, UninstallMatch.matchedToken(name, tokens: nameTokens) == nil,
                   found.keys.contains(where: { PathText.isWithin($0, path) && $0 != path }) { continue }
                let vendorFolder = identity.vendor.map { UninstallMatch.vendorStem($0) == token } ?? false
                let users = others.filter { app in
                    UninstallMatch.folded(app.name ?? "").contains(token)
                        || UninstallMatch.folded(PathText.lastComponent(app.path)).contains(token)
                        || (vendorFolder && BundleIDs.vendor(app.bundleID) == identity.vendor)
                }
                var extra: [String: String] = [:]
                if !users.isEmpty { extra["sharedWith"] = Search.names(users) }
                add(path, .review, "name match \"\(token)\"", extra)
            }
        }

        /// An app's folder inside its vendor's — `Application Support/Google/Chrome`,
        /// `Application Support/Splice/Create` — and the vendor's folder itself
        /// when it holds nothing else and none of the vendor's other apps is
        /// installed. Always review: a vendor folder is where its other apps go.
        mutating func collectVendorFolders() {
            // Holders: the vendor's stem, and the first word of a two-word name.
            var holders: Set<String> = []
            if let vendor = identity.vendor {
                let stem = UninstallMatch.vendorStem(vendor)
                if stem.count >= 4 { holders.insert(stem) }
            }
            let full = Set(identity.names.map(UninstallMatch.folded).filter { $0.count >= 4 })
            var rest: [String: Set<String>] = [:]
            for name in identity.names {
                let words = name.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" }).map { UninstallMatch.folded(String($0)) }
                guard words.count >= 2, words[0].count >= 4 else { continue }
                holders.insert(words[0])
                let remainder = words.dropFirst().joined()
                if remainder.count >= 4 { rest[words[0], default: []].insert(remainder) }
            }
            guard !holders.isEmpty, !full.isEmpty else { return }
            let bases = [(home + "/Library/Application Support", false), (home + "/Library/Caches", false),
                         (home + "/Library/Logs", false), (home + "/Library/Preferences", false), (home + "/Library", true),
                         (root + "/Library/Application Support", false), (root + "/Library/Caches", false),
                         (root + "/Library/Logs", false), (root + "/Library", true)]
            for (base, isLibrary) in bases {
                for holder in PathProbe.list(base).names {
                    let word = UninstallMatch.folded(holder)
                    let folder = base + "/" + holder
                    guard holders.contains(word), found[folder] == nil, PathProbe.isDirectory(folder),
                          !(isLibrary && UninstallMatch.libraryFolders.contains(word)) else { continue }
                    let wanted = full.union(rest[word] ?? [])
                    let entries = PathProbe.list(folder).names.filter { $0 != ".DS_Store" && $0 != ".localized" }
                    let ours = entries.filter { entry in
                        let folded = UninstallMatch.folded(entry)
                        let stem = entry.contains(".") ? UninstallMatch.folded(String(entry[..<entry.lastIndex(of: ".")!])) : folded
                        return wanted.contains(folded) || wanted.contains(stem) || full.contains { $0.count >= 5 && folded.contains($0) }
                    }
                    guard !ours.isEmpty else { continue }
                    let users = others.filter { app in
                        UninstallMatch.folded(app.name ?? "").contains(word)
                            || (identity.vendor.map { BundleIDs.vendor(app.bundleID) == $0 } ?? false)
                    }
                    let app = identity.names.first ?? identity.input
                    if ours.count == entries.count, users.isEmpty {
                        add(folder, .review, "\(holder) holds only \(app)'s")
                    } else {
                        let note = users.isEmpty ? [:] : ["sharedWith": Search.names(users)]
                        for entry in ours { add(folder + "/" + entry, .review, "\(app)'s, inside \(holder)", note) }
                    }
                }
            }
        }

        /// Installed apps outside the uninstall from `vendor`, if any.
        func shared(_ vendor: String) -> [InstalledApp]? {
            guard !BundleIDs.isApple(vendor + ".") else { return nil }
            let users = others.filter { BundleIDs.vendor($0.bundleID) == vendor }
            return users.isEmpty ? nil : users
        }

        func sharedNote(_ vendor: String) -> [String: String] {
            shared(vendor).map { ["sharedWith": Search.names($0)] } ?? [:]
        }

        static func names(_ apps: [InstalledApp]) -> String {
            Array(Set(apps.map { $0.name ?? PathText.lastComponent($0.path) })).sorted().joined(separator: ", ")
        }

        /// Records `path`, keeping the strongest evidence for it.
        mutating func add(_ path: String, _ match: Match, _ why: String, _ evidence: [String: String] = [:]) {
            let path = "/" + PathText.components(path).joined(separator: "/")
            guard PathProbe.exists(path), staysPut(path) else { return }
            if var earlier = found[path], earlier.match <= match {
                // A weaker find can still say what the path is: a launch job a
                // receipt already owns must still be unloaded when it goes.
                if earlier.evidence["launchLabel"] == nil, let label = evidence["launchLabel"] {
                    earlier.evidence["launchLabel"] = label
                    earlier.evidence["launchDomain"] = evidence["launchDomain"]
                    found[path] = earlier
                }
                return
            }
            var entry = Found(match: match, why: why, evidence: evidence)
            if let sharedWith = evidence["sharedWith"] { entry.why += " — also used by \(sharedWith)" }
            found[path] = entry
        }

        // MARK: The plan

        /// Items, strongest first. One inside another of the same or stronger
        /// evidence goes with it; one inside a weaker (review) item stays its
        /// own, so taking only exact items still takes it.
        func finish() -> UninstallPlan {
            let ordered = found.sorted { a, b in
                a.value.match != b.value.match ? a.value.match < b.value.match : a.key < b.key
            }
            var items: [Item] = []
            var kept: [(String, Match)] = []
            for (path, entry) in ordered {
                if kept.contains(where: { PathText.isWithin(path, $0.0) && $0.1 <= entry.match && path != $0.0 }) { continue }
                kept.append((path, entry.match))
                items.append(item(path, entry))
            }
            if let tile = dockItem() { items.append(tile) }
            for index in items.indices {
                items[index].ignored = context.ignore.reason(for: items[index], home: home)
            }
            let running = context.lookup.runningBundleIDs()
            var notes = self.notes
            if identity.apps.isEmpty && !identity.bundleIDs.isEmpty {
                notes.append("no app by \(identity.bundleIDs.joined(separator: ", ")) is installed: looking for what it left")
            }
            return UninstallPlan(identity: identity, items: items,
                                 running: identity.bundleIDs.filter { running.contains($0.lowercased()) }, notes: notes)
        }

        /// One item for all the app's Dock icons: exact, since the Dock itself
        /// names the bundle id or the app's path.
        func dockItem() -> Item? {
            guard !dock.isEmpty else { return nil }
            let names = Array(Set(dock.compactMap(\.label))).sorted()
            let keys = Array(Set(dock.map(\.key))).sorted()
            let shown = names.isEmpty ? (identity.names.first ?? identity.input) : names.joined(separator: ", ")
            return Item(
                id: ItemID.make(rule: "uninstall", path: "dock:" + identity.bundleIDs.joined(separator: ",") + "|" + identity.apps.joined(separator: ",")),
                rule: "uninstall", category: .leftovers, path: "Dock icon: \(shown)", bytes: nil, tier: .safe, removal: .dock,
                regenerable: false, owner: identity.names.first ?? identity.input, newest: nil, visibility: .visible, protected: nil,
                evidence: ["match": "exact", "why": "its Dock icon (\(keys.joined(separator: ", ")))",
                           "dockBundleIDs": identity.bundleIDs.joined(separator: "\n"), "dockApps": identity.apps.joined(separator: "\n"),
                           "dockTiles": String(dock.count)],
                note: nil, identity: nil
            )
        }

        func item(_ path: String, _ entry: Found) -> Item {
            let measurement = Sizer.measure(path)
            var evidence = entry.evidence
            evidence["match"] = entry.match.rawValue
            evidence["why"] = entry.why
            let protected = PathSafety.reason(for: path, catalogue: catalogue, home: home, allowing: Uninstaller.allowedInside)
            return Item(
                id: ItemID.make(rule: "uninstall", path: path), rule: "uninstall", category: .leftovers, path: path,
                bytes: measurement.visibility == .notVisible ? nil : measurement.bytes,
                tier: entry.match == .review ? .review : .safe,
                removal: Uninstaller.needsRoot(path) ? .sudo : .trash, regenerable: false,
                owner: identity.names.first ?? identity.input, newest: measurement.newest,
                visibility: measurement.visibility, protected: protected, evidence: evidence, note: nil,
                identity: Sizer.identity(path, bytes: measurement.bytes)
            )
        }
    }
}
