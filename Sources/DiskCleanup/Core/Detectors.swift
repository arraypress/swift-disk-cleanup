//
//  Detectors.swift
//  DiskCleanup
//
//  Created by David Sherlock on 2026.
//
//  Each detector turns a rule's places into candidates. Plain rules need only
//  their paths expanded; the rest read something first — simctl's device
//  list, an installer's Info.plist, Core AI's build folders.
//

import Foundation
import os

enum Detectors {

    /// What the detectors share: the app index and the launch jobs, built once.
    struct Shared: Sendable {
        let index: AppIndex
        let running: Set<String>
        /// Launch job labels and plist names, lower-cased.
        let launchNames: Set<String>
        let ownedPlaces: [String]
        /// Installed audio plug-ins' bundle ids: a plug-in is never an app,
        /// yet its data is not a leftover (Serum 2 is only a plug-in).
        var plugIns: Set<String> = []
        /// Installed apps' and plug-ins' names, folded, five letters or more.
        var names: Set<String> = []
        /// App groups installed apps' signatures claim, lower-cased.
        var groups: Set<String> = []
    }

    /// Installed audio plug-ins (AU, VST, VST3, CLAP, AAX): their bundle ids
    /// and names, folded.
    static func installedPlugIns(_ context: CleanupContext) -> (ids: Set<String>, names: Set<String>) {
        let root = context.root.path == "/" ? "" : context.root.path
        var folders = [root + "/Library/Application Support/Avid/Audio/Plug-Ins"]
        for base in [root + "/Library/Audio/Plug-Ins", context.home.path + "/Library/Audio/Plug-Ins"] {
            folders += PathProbe.list(base).names.map { base + "/" + $0 }
        }
        var ids = Set<String>()
        var names = Set<String>()
        for folder in folders {
            for name in PathProbe.list(folder).names where UninstallMatch.isBundle(name) {
                guard let data = PathProbe.read(folder + "/" + name + "/Contents/Info.plist"),
                      let info = PlistValues.bundleInfo(data) else { continue }
                ids.insert(info.bundleID.lowercased())
                names.insert(UninstallMatch.folded(String(name[..<(name.lastIndex(of: ".") ?? name.endIndex)])))
                if let display = info.name { names.insert(UninstallMatch.folded(display)) }
            }
        }
        return (ids, names.filter { $0.count >= 5 })
    }

    /// Folded names of installed apps, five letters or more.
    static func appNames(_ index: AppIndex) -> Set<String> {
        Set(index.apps.values.flatMap { $0 }.flatMap { app in
            [app.name, PathText.lastComponent(app.path).replacingOccurrences(of: ".app", with: "")].compactMap { $0 }
        }.map(UninstallMatch.folded).filter { $0.count >= 5 })
    }

    /// Whether a gone-looking id is an installed app's or plug-in's after
    /// all: its vendor's, a plug-in's id or vendor, or a name it carries
    /// (`com.dropbox.*` for Dropbox, `com.xferrecords.serum` for Serum).
    static func belongsToInstalled(_ id: String, shared: Shared) -> Bool {
        let known = shared.index.knownIDs
        if BundleIDs.isRelated(id, to: known.ids, vendors: known.vendors) { return true }
        if BundleIDs.isRelated(id, to: shared.plugIns, vendors: Set(shared.plugIns.map(BundleIDs.vendor))) { return true }
        let parts = id.lowercased().split(separator: ".").dropFirst().map { UninstallMatch.folded(String($0)) }
        return parts.contains { $0.count >= 5 && shared.names.contains($0) }
    }

    // MARK: Paths

    static func paths(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        // A rule's globs can overlap (`group.net.whatsapp…` and `*.net.whatsapp…`): one candidate a path,
        // or a detector's per-candidate note says the same thing twice. A path reached through a
        // symlink (`~/Documents/huggingface` → `huggingface.nosync`) is the same place: the first
        // spelling found keeps it, so list the real folder's glob first.
        var seen = Set<String>()
        for place in places(rule, context: context) {
            let expansion = PathProbe.expand(place)
            result.roots += expansion.roots
            for path in expansion.paths where seen.insert(PathText.resolved(path)).inserted {
                var candidate = Candidate(path: path)
                let name = PathText.lastComponent(path)
                if let pattern = rule.protect.first(where: { Glob.matches($0, name) }) {
                    candidate.protected = "kept by this rule (\(pattern))"
                }
                result.candidates.append(candidate)
            }
        }
        return result
    }

    /// A rule's paths and globs with the home filled in, and the environment's
    /// overrides for caches that can move (real homes only).
    static func places(_ rule: Rule, context: CleanupContext) -> [String] {
        let root = context.root.path == "/" ? "" : context.root.path
        var places = (rule.paths + rule.globs).map { $0.hasPrefix("/") ? root + $0 : PathText.expand($0, home: context.home.path) }
        if !context.isFixture {
            let overrides: [String: String] = ["uv-cache": "UV_CACHE_DIR", "hf-hub": "HF_HUB_CACHE"]
            // Folders of versions: the override is the folder, the glob goes under it.
            let folderOverrides: [String: (String, String)] = ["playwright-browsers": ("PLAYWRIGHT_BROWSERS_PATH", "/*"),
                                                               "puppeteer-browsers": ("PUPPETEER_CACHE_DIR", "/*/*")]
            if let key = overrides[rule.id], let value = context.environment[key], value.hasPrefix("/") {
                places = [value]
            } else if let (key, glob) = folderOverrides[rule.id], let value = context.environment[key], value.hasPrefix("/") {
                places = [value + glob]   // PLAYWRIGHT_BROWSERS_PATH=0 puts them in node_modules: not absolute, default kept
            } else if rule.id == "hf-hub", let value = context.environment["HF_HOME"], value.hasPrefix("/") {
                places = [value + "/hub"]
            }
        }
        return places
    }

    // MARK: Device support

    static func deviceSupport(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = paths(rule, context: context)
        let byPlatform = Dictionary(grouping: result.candidates.indices) { PathText.parent(result.candidates[$0].path) }
        for (_, indices) in byPlatform {
            let names = indices.map { PathText.lastComponent(result.candidates[$0].path) }
            let kept = DeviceSupportNames.kept(names, keep: rule.keepNewest ?? 1)
            for index in indices {
                let name = PathText.lastComponent(result.candidates[index].path)
                if let version = DeviceSupportNames.version(name) {
                    result.candidates[index].evidence["version"] = version.version
                    result.candidates[index].evidence["build"] = version.build ?? ""
                }
                result.candidates[index].evidence["platform"] = PathText.lastComponent(PathText.parent(result.candidates[index].path))
                if kept.contains(name) {
                    result.candidates[index].protected = "the newest build for this device model, kept"
                }
            }
        }
        return result
    }

    // MARK: Superseded versions

    /// One candidate per versioned folder; the newest per product, and any
    /// folder whose name is not a product and a version, are protected.
    static func superseded(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = paths(rule, context: context)
        let byParent = Dictionary(grouping: result.candidates.indices) { PathText.parent(result.candidates[$0].path) }
        for (_, indices) in byParent {
            let names = indices.map { PathText.lastComponent(result.candidates[$0].path) }
            let old = VersionedNames.superseded(names, keep: rule.keepNewest ?? 1)
            for index in indices {
                let name = PathText.lastComponent(result.candidates[index].path)
                guard let split = VersionedNames.split(name) else {
                    result.candidates[index].protected = "not a versioned folder"
                    continue
                }
                result.candidates[index].evidence["product"] = split.product
                result.candidates[index].evidence["version"] = split.version
                if !old.contains(name) { result.candidates[index].protected = "the newest \(split.product), kept" }
            }
        }
        return result
    }

    /// Superseded Playwright builds, judged against the installs that use
    /// the folder: one some install still needs is review, saying which; one
    /// none needs is safe. A register that is missing or unreadable makes
    /// every older build review — not knowing is never "unused".
    static func playwrightBrowsers(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = superseded(rule, context: context)
        let parents = Set(result.candidates.map { PathText.parent($0.path) })
        var needed: [String: [String: [String]]] = [:]   // folder → browser folder name → installs
        var unknown: Set<String> = []
        for parent in parents {
            let links = PathProbe.list(parent + "/.links")
            guard links.visibility == .visible else { unknown.insert(parent); continue }
            for link in links.names {
                guard let data = PathProbe.read(parent + "/.links/" + link, limit: 4096), let install = PlaywrightLinks.install(data),
                      let browsers = PathProbe.read(install + "/browsers.json", limit: 1 << 20) else { continue }
                for name in PlaywrightLinks.folders(browsers) { needed[parent, default: [:]][name, default: []].append(install) }
            }
        }
        for index in result.candidates.indices where result.candidates[index].protected == nil {
            let path = result.candidates[index].path
            let parent = PathText.parent(path), name = PathText.lastComponent(path)
            if unknown.contains(parent) {
                result.candidates[index].tier = .review
                result.candidates[index].evidence["usedBy"] = "unknown: no .links register to read"
            } else if let installs = needed[parent]?[name] {
                result.candidates[index].tier = .review
                result.candidates[index].evidence["usedBy"] = installs.map { PathText.parent($0) }.sorted().joined(separator: "\n")
            }
        }
        return result
    }

    // MARK: Chat stores

    /// Chat stores as found, with WhatsApp's unlisted media as evidence and a
    /// note. Report only: Group Containers are never removed from, so the
    /// note says where it can be cleared.
    static func chatStores(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = paths(rule, context: context)
        for index in result.candidates.indices where result.candidates[index].path.hasSuffix(".net.whatsapp.WhatsApp.shared") {
            switch ChatMedia.whatsAppUnlisted(container: result.candidates[index].path) {
            case .success(let unlisted):
                result.candidates[index].evidence["listedMedia"] = String(unlisted.listed)
                result.candidates[index].evidence["unlistedMediaFiles"] = String(unlisted.files)
                result.candidates[index].evidence["unlistedMediaBytes"] = String(unlisted.bytes)
                if unlisted.files > 0 {
                    let size = ByteCountFormatter.string(fromByteCount: unlisted.bytes, countStyle: .file)
                    result.notes.append("WhatsApp: \(unlisted.files) media file(s) (\(size) of their own) in Message/Media are not in its database — a deleted chat's media or a download that looped. Clear them in WhatsApp's storage settings, or quit WhatsApp and remove them by hand.")
                }
            case .failure(let reason):
                result.candidates[index].evidence["unlistedMedia"] = "not checked: \(reason.text)"
            }
        }
        return result
    }

    // MARK: Simulators

    static func simulatorDevices(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        guard let xcrun = CommandLocator.find("xcrun", in: context) else {
            result.roots.append(("xcrun", .absent))
            return result
        }
        guard let output = CommandRunner.run(xcrun, ["simctl", "list", "devices", "-j"], timeout: 90), output.succeeded,
              let devices = SimctlJSON.devices(output.stdout) else {
            result.notes.append("simctl did not list devices")
            result.roots.append(("simctl", .absent))
            return result
        }
        let fallback = context.home.path + "/Library/Developer/CoreSimulator/Devices"
        result.roots.append((fallback, PathProbe.visibility(fallback)))
        for device in devices {
            let path = device.folder ?? fallback + "/" + device.udid
            guard PathProbe.exists(path) else { continue }
            var candidate = Candidate(path: path, evidence: [
                "udid": device.udid, "name": device.name, "runtime": device.runtime,
                "state": device.state ?? "", "available": device.isAvailable ? "yes" : "no",
            ])
            // A device that still boots is a choice, not dead weight: review. Xcode makes a
            // fresh one of each kind again for any runtime that is installed.
            if device.isAvailable { candidate.tier = .review }
            result.candidates.append(candidate)
        }
        return result
    }

    static func simulatorRuntimes(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        guard let xcrun = CommandLocator.find("xcrun", in: context) else {
            result.roots.append(("xcrun", .absent))
            return result
        }
        guard let output = CommandRunner.run(xcrun, ["simctl", "runtime", "list", "-j"], timeout: 90), output.succeeded,
              let runtimes = SimctlJSON.runtimes(output.stdout) else {
            result.notes.append("simctl did not list runtimes")
            result.roots.append(("simctl", .absent))
            return result
        }
        result.roots.append(("simctl runtime list", .visible))
        let shared = SimctlJSON.shared(runtimes)
        for runtime in runtimes {
            var candidate = Candidate(path: "simulator-runtime:\(runtime.identifier)", evidence: [
                "identifier": runtime.identifier, "runtime": runtime.runtimeIdentifier,
                "version": runtime.version ?? "", "build": runtime.build ?? "", "state": runtime.state ?? "",
            ])
            candidate.bytes = runtime.bytes
            candidate.skipMeasure = true
            candidate.isVirtual = true
            if !runtime.deletable {
                candidate.protected = "simctl says it cannot be deleted"
            } else if !shared.contains(runtime.identifier) {
                // The only image of its runtime: a multi-gigabyte download to get back, so it
                // goes only when named, never with a category.
                candidate.tier = .review
                candidate.byIDOnly = true
            } else {
                candidate.byIDOnly = true
                candidate.evidence["sharedWith"] = runtimes
                    .filter { $0.runtimeIdentifier == runtime.runtimeIdentifier && $0.identifier != runtime.identifier }
                    .map { "\($0.build ?? $0.identifier)" }.joined(separator: ", ")
            }
            result.candidates.append(candidate)
        }
        return result
    }

    // MARK: Package managers

    static func homebrew(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        guard let place = places(rule, context: context).first else { return result }
        guard let brew = CommandLocator.find("brew", in: context) else {
            result.roots.append((place, .absent))
            return result
        }
        var environment = context.environment
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        environment["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
        guard let output = CommandRunner.run(brew, ["cleanup", "-n"], timeout: 180, environment: environment),
              output.succeeded, let bytes = BrewOutput.wouldFree(output.text) else {
            result.notes.append("brew cleanup -n did not answer")
            result.roots.append((place, .absent))
            return result
        }
        result.roots.append((place, .visible))
        var candidate = Candidate(path: place, evidence: [
            "wouldRemove": String(output.text.components(separatedBy: "Would remove").count - 1),
        ])
        candidate.bytes = bytes
        candidate.skipMeasure = true
        if bytes > 0 { result.candidates.append(candidate) }
        return result
    }

    // MARK: ML caches

    static func coreAIBuilds(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        let current = context.osBuild
        // The models on disk, found only once a compiled copy needs telling apart.
        var assets: [String: String]?
        let live = { () -> [String: String] in
            if let assets { return assets }
            let found = ModelAssets.hashes(under: ModelAssets.roots(context)); assets = found; return found
        }
        for root in places(rule, context: context) {
            let listing = PathProbe.list(root)
            result.roots.append((root, listing.visibility))
            for name in listing.names where !name.hasPrefix(".") {
                let path = root + "/" + name
                guard PathProbe.isDirectory(path) else { continue }
                if OSBuild.isBuild(name) {
                    result.candidates += buildFolder(path, build: name, current: current, live: live)
                } else {
                    // `sync`, `tmp`: build folders one level down.
                    for inner in PathProbe.list(path).names where !inner.hasPrefix(".") {
                        let innerPath = path + "/" + inner
                        guard PathProbe.isDirectory(innerPath) else { continue }
                        if OSBuild.isBuild(inner), inner != current, current != nil {
                            result.candidates.append(Candidate(path: innerPath, evidence: ["build": inner, "current": current ?? ""]))
                        } else {
                            result.candidates.append(Candidate(path: innerPath, evidence: ["build": inner, "current": current ?? ""], tier: .review))
                        }
                    }
                }
            }
        }
        return result
    }

    /// A build's folder: whole and safe when it is not this Mac's build;
    /// split per tool when it is, and per compiled copy where the tool's folder
    /// holds them by hash — safe when no model on disk has that hash (nothing can
    /// load it again), review with its model named when one does.
    private static func buildFolder(_ path: String, build: String, current: String?,
                                    live: () -> [String: String]) -> [Candidate] {
        guard let current, build == current else {
            return [Candidate(path: path, evidence: ["build": build, "current": current ?? "unknown"],
                              tier: current == nil ? .review : nil)]
        }
        var candidates: [Candidate] = []
        for tool in PathProbe.list(path).names where !tool.hasPrefix(".") {
            let toolPath = path + "/" + tool
            let evidence = ["build": build, "current": current, "tool": tool]
            let entries = PathProbe.list(toolPath).names.filter { !$0.hasPrefix(".") }
            guard PathProbe.isDirectory(toolPath), entries.contains(where: CompiledModelNames.isAssetHash) else {
                candidates.append(Candidate(path: toolPath, evidence: evidence, tier: .review))
                continue
            }
            let models = live()
            for entry in entries {
                var detail = evidence
                if CompiledModelNames.isAssetHash(entry), models[entry.lowercased()] == nil {
                    detail["model"] = "none on disk has this hash"
                    candidates.append(Candidate(path: toolPath + "/" + entry, evidence: detail))
                } else {
                    detail["model"] = models[entry.lowercased()] ?? "not a compiled copy"
                    candidates.append(Candidate(path: toolPath + "/" + entry, evidence: detail, tier: .review))
                }
            }
        }
        return candidates
    }

    static func huggingFaceRepos(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        for root in places(rule, context: context) {
            let listing = PathProbe.list(root)
            result.roots.append((root, listing.visibility))
            for name in listing.names {
                guard let repo = ModelStoreNames.huggingFace(name) else {
                    result.candidates += huggingFaceStrays(name, root: root)
                    continue
                }
                let path = root + "/" + name
                let snapshots = PathProbe.list(path + "/snapshots").names.count
                result.candidates.append(Candidate(path: path, evidence: [
                    "repo": repo.repo, "kind": repo.kind, "revisions": String(snapshots),
                ]))
            }
        }
        return result
    }

    /// What other tools leave in the hub beside the repos: a loose `blobs`
    /// folder no repo's snapshot links into, and model copies kept in a
    /// folder of their own (mlx-audio's `org_repo` folders), one per model.
    /// The hub's own bookkeeping (`.locks`, `version.txt`) is never an item.
    static func huggingFaceStrays(_ name: String, root: String) -> [Candidate] {
        let path = root + "/" + name
        guard !name.hasPrefix("."), PathProbe.isDirectory(path) else { return [] }
        if name == "blobs" {
            let blobs = PathText.resolved(path)
            if HubLinks.anyLink(in: root, into: blobs, skipping: path) { return [] }
            return [Candidate(path: path, evidence: ["kind": "loose blobs", "repo": "none links to them"])]
        }
        return PathProbe.list(path).names.filter { !$0.hasPrefix(".") }.map {
            Candidate(path: path + "/" + $0, evidence: ["kind": "copy", "repo": $0, "tool": name])
        }
    }

    static func ollamaModels(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        for root in places(rule, context: context) {
            let manifests = root + "/manifests"
            result.roots.append((root, PathProbe.visibility(root)))
            for path in files(under: manifests, depth: 5) {
                guard let data = PathProbe.read(path, limit: 1 << 20), let bytes = ModelStoreNames.ollamaBytes(data),
                      let model = ModelStoreNames.ollamaModel(path, manifests: manifests) else { continue }
                var candidate = Candidate(path: path, evidence: ["model": model])
                candidate.bytes = bytes
                candidate.skipMeasure = true
                result.candidates.append(candidate)
            }
        }
        return result
    }

    static func lmStudioModels(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        for root in places(rule, context: context) {
            let listing = PathProbe.list(root)
            result.roots.append((root, listing.visibility))
            for publisher in listing.names where !publisher.hasPrefix(".") {
                for model in PathProbe.list(root + "/" + publisher).names where !model.hasPrefix(".") {
                    let path = root + "/" + publisher + "/" + model
                    if PathProbe.isDirectory(path) {
                        result.candidates.append(Candidate(path: path, evidence: ["model": publisher + "/" + model]))
                    }
                }
            }
        }
        return result
    }

    static func files(under folder: String, depth: Int) -> [String] {
        guard depth > 0 else { return [] }
        var found: [String] = []
        for name in PathProbe.list(folder).names where !name.hasPrefix(".") {
            let path = folder + "/" + name
            if PathProbe.isDirectory(path) { found += files(under: path, depth: depth - 1) } else if PathProbe.isFile(path) { found.append(path) }
        }
        return found
    }

    // MARK: Snapshots

    static func snapshots(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = DetectorResult()
        guard let tmutil = CommandLocator.find("tmutil", in: context),
              let output = CommandRunner.run(tmutil, ["listlocalsnapshots", "/"], timeout: 60), output.succeeded else {
            result.roots.append(("tmutil", .absent))
            return result
        }
        result.roots.append(("tmutil listlocalsnapshots /", .visible))
        for name in TmutilText.snapshots(output.text) {
            var candidate = Candidate(path: "snapshot:\(name)", evidence: ["snapshot": name])
            candidate.skipMeasure = true
            candidate.isVirtual = true
            if TmutilText.isSystemOwned(name) { candidate.protected = "belongs to the system (OS update)" }
            result.candidates.append(candidate)
        }
        return result
    }

    // MARK: Installers

    static func installers(_ rule: Rule, context: CleanupContext, options: ScanScope, shared: Shared,
                           progress: ((String) -> Void)?) -> DetectorResult {
        var result = DetectorResult()
        var found: [String] = []
        for folder in (options.installerFolders ?? context.installerFolders).map(\.path) {
            let visibility = PathProbe.visibility(folder)
            result.roots.append((folder, visibility))
            guard visibility == .visible else { continue }
            found += installerPaths(in: folder, depth: 2)
        }
        // Leftover macOS installers sit in the app folders.
        for folder in context.applicationFolders.map(\.path) where !folder.hasSuffix("Caskroom") {
            found += PathProbe.list(folder).names
                .filter { $0.lowercased().hasPrefix("install macos") && $0.hasSuffix(".app") }
                .map { folder + "/" + $0 }
        }
        for path in found {
            progress?("reading \(PathText.lastComponent(path))")
            guard let info = InstallerReader.inspect(path, context: context, index: shared.index) else { continue }
            var candidate = Candidate(path: path, evidence: evidence(of: info))
            if info.kind == .xip { candidate.tier = .review }
            if info.verdict != .dead { candidate.protected = "\(info.verdict.rawValue): \(info.reason)" }
            result.candidates.append(candidate)
        }
        return result
    }

    static func installerPaths(in folder: String, depth: Int) -> [String] {
        guard depth > 0 else { return [] }
        var found: [String] = []
        for name in PathProbe.list(folder).names where !name.hasPrefix(".") {
            let path = folder + "/" + name
            if InstallerReader.kind(of: path) != nil, !Sizer.isDataless(path) {
                found.append(path)
            } else if PathProbe.isDirectory(path), !name.hasSuffix(".app"), !Sizer.isDataless(path) {
                found += installerPaths(in: path, depth: depth - 1)
            }
        }
        return found
    }

    static func evidence(of info: InstallerInfo) -> [String: String] {
        var evidence: [String: String] = ["kind": info.kind.rawValue, "verdict": info.verdict.rawValue, "reason": info.reason]
        evidence["bundleID"] = info.bundleID
        evidence["name"] = info.name
        evidence["version"] = info.version
        evidence["build"] = info.build
        evidence["installedVersion"] = info.installedVersion
        evidence["installedPath"] = info.installedPath
        if !info.packageIDs.isEmpty { evidence["packages"] = info.packageIDs.joined(separator: ", ") }
        return evidence
    }

    // MARK: Leftovers

    static func leftovers(_ rule: Rule, context: CleanupContext, catalogue: Catalogue, shared: Shared) -> DetectorResult {
        var result = paths(rule, context: context)
        let candidates = result.candidates
        result.candidates = []
        guard shared.index.unreadable.isEmpty else {
            result.notes.append("\(rule.id): not judged — \(shared.index.unreadable.count) app(s) have an unreadable Info.plist, and a leftover is only called when every app answered")
            return result
        }
        var unanswered = 0
        for candidate in candidates {
            let path = candidate.path
            let name = PathText.lastComponent(path)
            let owner: String?
            if rule.id == "leftover-containers" {
                owner = PathProbe.read(path + "/.com.apple.containermanagerd.metadata.plist").flatMap(PlistValues.containerOwner)
            } else {
                // `<id>.savedState`, `<id>.plist`, `<id>.binarycookies`, and
                // Application Scripts' `TEAMID.<id>` / `group.<id>`.
                var stem = name
                for suffix in [".savedState", ".plist", ".binarycookies"] where stem.hasSuffix(suffix) {
                    stem = String(stem.dropLast(suffix.count))
                    break
                }
                owner = BundleIDs.groupBase(stem)
            }
            guard let id = owner, BundleIDs.looksLikeBundleID(id), !BundleIDs.isApple(id), !BundleIDs.isSDK(id),
                  !shared.groups.contains(name.lowercased()) else { continue }
            guard PathSafety.reason(for: path, catalogue: catalogue, home: context.home.path,
                                    allowing: LeftoverPlaces.allowedInside(rule)) == nil else { continue }
            guard !shared.ownedPlaces.contains(where: { owned in
                Glob.hasWildcard(owned) ? Glob.matchesPath(owned, path) : PathText.overlaps(path, owned)
            }) else { continue }
            guard !belongsToInstalled(id, shared: shared),
                  !BundleIDs.isRelated(id, to: shared.running, vendors: Set(shared.running.map(BundleIDs.vendor))),
                  !shared.launchNames.contains(where: { $0.contains(id.lowercased()) }) else { continue }
            switch context.lookup.launchServices(id) {
            case .installed: continue
            case .noAnswer: unanswered += 1; continue
            case .notInstalled: break
            }
            switch context.lookup.spotlight(id) {
            case .installed: continue
            case .noAnswer: unanswered += 1; continue
            case .notInstalled: break
            }
            result.candidates.append(Candidate(path: path, evidence: [
                "bundleID": id,
                "checked": "app folders, running apps, launch jobs, LaunchServices, Spotlight: none",
            ]))
        }
        if unanswered > 0 {
            result.notes.append("\(rule.id): \(unanswered) left alone because LaunchServices or Spotlight did not answer")
        }
        return result
    }

    /// An app's library outside the home folder, kept while any of `apps` is
    /// installed. The same checks as a leftover — app folders, running apps,
    /// LaunchServices, Spotlight — but an Apple id matches only exactly
    /// (some Apple app is always installed), and a third party's matches its
    /// whole vendor. No answer, or an unreadable app, keeps it.
    static func appLibraries(_ rule: Rule, context: CleanupContext, shared: Shared) -> DetectorResult {
        let contents = libraryContents(rule, context: context)
        var result = contents.result
        guard !result.candidates.isEmpty || !contents.orphaned.isEmpty || contents.held > 0 else { return result }
        guard shared.index.unreadable.isEmpty else {
            result.notes.append("\(rule.id): not judged — \(shared.index.unreadable.count) app(s) have an unreadable Info.plist")
            result.candidates = []
            return result
        }
        var answers: [Bool?] = []
        for id in rule.apps {
            let answer = appInstalled(id, known: shared.index.knownIDs, running: shared.running, context: context)
            answers.append(answer)
            if answer != false { break }
        }
        guard answers.allSatisfy({ $0 == false }) else {
            if answers.contains(where: { $0 == nil }) {
                result.notes.append("\(rule.id): left alone because LaunchServices or Spotlight did not answer")
            }
            result.candidates = []
            return result
        }
        for index in result.candidates.indices {
            result.candidates[index].evidence["apps"] = rule.apps.joined(separator: ", ")
            result.candidates[index].evidence["checked"] = "app folders, running apps, LaunchServices, Spotlight: none installed"
        }
        if !contents.orphaned.isEmpty {
            var receipts = Candidate(path: "pkgutil: receipts for content no longer on disk (\(rule.id))", evidence: [
                "receipts": contents.orphaned.joined(separator: " "), "receiptCount": String(contents.orphaned.count),
                "apps": rule.apps.joined(separator: ", "),
            ])
            receipts.bytes = 0
            receipts.skipMeasure = true
            receipts.isVirtual = true
            result.candidates.append(receipts)
        }
        if contents.held > 0 { result.notes.append(heldNote(contents.held, rule: rule)) }
        return result
    }

    /// An app library's folders that are here, each with the forgettable
    /// receipts that own files in it; forgettable receipts whose files are
    /// all gone; and how many receipts macOS holds (SIP), which no one can
    /// forget. Receipts are found by what they list (`pkgutil --file-info`),
    /// then read whole: one that also owns files outside the rule's paths
    /// is left alone. Whether the apps are installed is the caller's to ask.
    static func libraryContents(_ rule: Rule, context: CleanupContext) -> (result: DetectorResult, orphaned: [String], held: Int) {
        var result = paths(rule, context: context)
        let root = context.root.path == "/" ? "" : context.root.path
        let places = rule.paths.map { PathText.expand($0, home: context.home.path) }
        var owners = Set<String>()
        for place in places { owners.formUnion(context.records.owners(of: place) ?? []) }
        let ids = owners.sorted()
        let held = ids.filter { UninstallMatch.isSystemHeld(context.records.receiptStore($0)) }
        let forgettable = ids.filter { !held.contains($0) }
        let read = OSAllocatedUnfairLock(initialState: [String: PackageReceipt]())
        DispatchQueue.concurrentPerform(iterations: forgettable.count) { index in
            if let receipt = context.records.receipt(forgettable[index]) { read.withLock { $0[receipt.id] = receipt } }
        }
        let receipts = read.withLock { $0 }
        var orphaned: [String] = []
        var elsewhere = 0
        for id in forgettable {
            guard let receipt = receipts[id], PathText.components(receipt.volume).isEmpty else { continue }
            let listed = UninstallMatch.listedPaths(receipt)
            guard listed.allSatisfy({ path in places.contains { PathText.overlaps(path, $0) } }) else {
                elsewhere += 1
                continue
            }
            let owned = places.filter { place in listed.contains { PathText.isWithin($0, place) } }
            let present = result.candidates.indices.filter { owned.contains(String(result.candidates[$0].path.dropFirst(root.count))) }
            if present.isEmpty { orphaned.append(id) }
            for index in present {
                let earlier = result.candidates[index].evidence["receipts"].map { $0 + " " } ?? ""
                result.candidates[index].evidence["receipts"] = earlier + id
            }
        }
        if elsewhere > 0 {
            result.notes.append("\(rule.id): \(elsewhere) receipt(s) also own files outside it, so they are left alone")
        }
        return (result, orphaned, held.count)
    }

    /// The note for receipts macOS keeps however the files went.
    static func heldNote(_ count: Int, rule: Rule) -> String {
        var apps = (rule.owner ?? "its app").components(separatedBy: ", ")
        let last = apps.removeLast()
        let who = apps.isEmpty ? last : apps.joined(separator: ", ") + " or " + last
        return "\(count) Apple content \(count == 1 ? "receipt remains" : "receipts remain"); macOS protects them; \(who) can download the sounds again from its Sound Library menu."
    }

    /// Whether an app is installed: the app folders and running apps first
    /// (an Apple id exactly, anyone else's by vendor), then LaunchServices
    /// and Spotlight. `nil` when they did not answer, which keeps data.
    static func appInstalled(_ id: String, known: (ids: Set<String>, vendors: Set<String>), running: Set<String>,
                             context: CleanupContext) -> Bool? {
        let running = Set(running.map { $0.lowercased() })
        let present = BundleIDs.isApple(id)
            ? known.ids.contains(id.lowercased()) || running.contains(id.lowercased())
            : BundleIDs.isRelated(id, to: known.ids, vendors: known.vendors)
                || BundleIDs.isRelated(id, to: running, vendors: Set(running.map(BundleIDs.vendor)))
        if present { return true }
        for answer in [context.lookup.launchServices(id), context.lookup.spotlight(id)] {
            switch answer {
            case .installed: return true
            case .noAnswer: return nil
            case .notInstalled: continue
            }
        }
        return false
    }

    static func groupContainers(_ rule: Rule, context: CleanupContext, shared: Shared) -> DetectorResult {
        var result = paths(rule, context: context)
        result.candidates = result.candidates.compactMap { candidate in
            let name = PathText.lastComponent(candidate.path)
            let owner = PathProbe.read(candidate.path + "/.com.apple.containermanagerd.metadata.plist")
                .flatMap(PlistValues.containerOwner) ?? name
            let base = BundleIDs.groupBase(owner)
            guard BundleIDs.looksLikeBundleID(base) || base.split(separator: ".").count == 2 else { return nil }
            guard !BundleIDs.isApple(base), !base.lowercased().hasPrefix("apple."), !BundleIDs.isSDK(base),
                  !shared.groups.contains(PathText.lastComponent(candidate.path).lowercased()),
                  !belongsToInstalled(base, shared: shared),
                  !BundleIDs.isRelated(base, to: shared.running, vendors: Set(shared.running.map(BundleIDs.vendor))) else { return nil }
            // Written to lately, it is in use (Meta's family group by WhatsApp,
            // whose id is net.whatsapp): whoever owns it, not a leftover.
            let touched = ([candidate.path] + PathProbe.list(candidate.path).names.map { candidate.path + "/" + $0 })
                .compactMap(PathProbe.modified).max()
            if Ages.tooYoung(touched, minDays: rule.minAgeDays, now: context.now) != nil { return nil }
            return Candidate(path: candidate.path, evidence: ["group": owner, "checked": "no installed or running app from this vendor"])
        }
        return result
    }

    static func launchAgents(_ rule: Rule, context: CleanupContext) -> DetectorResult {
        var result = paths(rule, context: context)
        result.candidates = result.candidates.compactMap { candidate in
            guard let data = PathProbe.read(candidate.path, limit: 1 << 20), let job = PlistValues.launchJob(data),
                  let program = job.program, program.hasPrefix("/"), !PathProbe.exists(program) else { return nil }
            return Candidate(path: candidate.path, evidence: ["label": job.label ?? "", "program": program, "programExists": "no"])
        }
        return result
    }

    /// Launch job labels and plist names in the context's launch folders.
    static func launchNames(_ context: CleanupContext) -> Set<String> {
        var names = Set<String>()
        for folder in context.launchFolders.map(\.path) {
            for name in PathProbe.list(folder).names where name.hasSuffix(".plist") {
                names.insert(name.lowercased())
                if let data = PathProbe.read(folder + "/" + name, limit: 1 << 20), let label = PlistValues.launchJob(data)?.label {
                    names.insert(label.lowercased())
                }
            }
        }
        return names
    }

    /// Every place a rule with a named owner covers: a cache a tool owns is
    /// never an orphan, even when that tool has no app.
    static func ownedPlaces(_ catalogue: Catalogue, home: String) -> [String] {
        catalogue.rules.filter { $0.owner != nil && $0.detector != .marker }
            .flatMap { ($0.paths + $0.globs).map { PathText.expand($0, home: home) } }
    }
}
