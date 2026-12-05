//
//  UninstallMatch.swift
//  DiskCleanup
//
//  Created by David Sherlock on 2026.
//
//  The pure half of uninstalling: reading what pkgutil and codesign print,
//  turning names into tokens a folder name can match, telling a bundle from
//  a shared folder, and writing the one sudo line a person runs.
//

import Foundation

enum UninstallMatch {

    /// A receipt from `pkgutil --pkg-info` and `--files` output.
    static func receipt(id: String, info: String, files: String) -> PackageReceipt {
        var fields: [String: String] = [:]
        for line in info.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let listed = files.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        return PackageReceipt(id: id, volume: fields["volume"] ?? "/", location: fields["location"] ?? "", files: listed)
    }

    /// Where a receipt's paths start, under `root` (`/`, or a fixture's).
    static func base(of receipt: PackageReceipt, root: String) -> String {
        let parts = PathText.components(receipt.volume) + PathText.components(receipt.location)
        let prefix = root == "/" ? "" : root
        return prefix + "/" + parts.joined(separator: "/")
    }

    /// Where macOS keeps its own receipts, SIP-restricted: they cannot be forgotten.
    static let systemReceipts = "/Library/Apple/System/Library/Receipts"

    /// Whether a receipt kept in `store` is macOS's to keep.
    static func isSystemHeld(_ store: String?) -> Bool {
        store.map { PathText.isWithin($0, systemReceipts) } ?? false
    }

    /// The `pkgid:` lines of `pkgutil --file-info`.
    static func owners(fromFileInfo text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            line.hasPrefix("pkgid: ") ? String(line.dropFirst("pkgid: ".count)) : nil
        }
    }

    /// Every path a receipt lists, absolute on its volume (`/Library/…`).
    static func listedPaths(_ receipt: PackageReceipt) -> [String] {
        let base = PathText.components(receipt.location)
        return receipt.files.map { "/" + (base + PathText.components($0)).joined(separator: "/") }
    }

    /// `TeamIdentifier=ABCDE12345` from `codesign -dv`; `nil` when unsigned or ad hoc.
    static func teamID(fromCodesign text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("TeamIdentifier=") {
            let value = String(line.dropFirst("TeamIdentifier=".count))
            return isTeamID(value) ? value : nil
        }
        return nil
    }

    /// Ten upper-case letters and digits.
    static func isTeamID(_ text: String) -> Bool {
        text.count == 10 && text.allSatisfy { ($0.isUppercase && $0.isASCII) || ($0.isNumber && $0.isASCII) }
    }

    /// Lower-case letters and digits only: `Valhalla DSP, LLC` → `valhalladspllc`.
    static func folded(_ name: String) -> String {
        String(name.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }

    /// A vendor's own word without the trade it names: `com.valhalladsp` →
    /// `valhalla`, `com.native-instruments` → `nativeinstruments`.
    static func vendorStem(_ vendor: String) -> String {
        var word = folded(String(vendor.split(separator: ".").last ?? ""))
        for suffix in ["software", "studios", "studio", "audio", "sound", "music", "labs", "apps", "dsp", "inc", "llc", "ltd"]
        where word.hasSuffix(suffix) && word.count - suffix.count >= 5 {
            word = String(word.dropLast(suffix.count))
            break
        }
        return word
    }

    /// The words a folder name must contain to be a name match: each name of
    /// four letters or more, and the vendor's stem of five or more.
    static func tokens(names: [String], vendor: String?) -> [String] {
        var tokens = names.map(folded).filter { $0.count >= 4 }
        if let vendor {
            let stem = vendorStem(vendor)
            if stem.count >= 5 { tokens.append(stem) }
        }
        return Array(Set(tokens)).sorted()
    }

    /// The token a file or folder name contains, if any. A token of six
    /// letters or fewer — often a word (Local, Create, Notes) — must be whole
    /// words of the name (`local-lightning.log`, `DropboxUpdateClient`), not
    /// part of one (`localizationswitcherd`); a longer one may sit anywhere.
    static func matchedToken(_ name: String, tokens: [String]) -> String? {
        let whole = folded(name)
        let runs = wordRuns(name)
        return tokens.first { $0.count > 6 ? whole.contains($0) : runs.contains($0) }
    }

    /// Every run of consecutive words in a name, folded: `Mullvad VPN` →
    /// mullvad, vpn, mullvadvpn. Words split at anything not a letter or
    /// digit, at camel case (`FLStudio` → FL, Studio) and between letters and digits.
    static func wordRuns(_ name: String) -> Set<String> {
        var words: [String] = []
        var word = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            guard character.isASCII, character.isLetter || character.isNumber else {
                if !word.isEmpty { words.append(word); word = "" }
                continue
            }
            if let last = word.last {
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                let lowerToUpper = last.isLowercase && character.isUppercase
                let acronymEnd = last.isUppercase && character.isUppercase && (next?.isLowercase ?? false)
                let digitEdge = last.isNumber != character.isNumber
                if lowerToUpper || acronymEnd || digitEdge { words.append(word); word = "" }
            }
            word.append(character)
        }
        if !word.isEmpty { words.append(word) }
        let lowered = words.map { $0.lowercased() }
        var runs: Set<String> = []
        for start in lowered.indices {
            var run = ""
            for end in start..<lowered.count { run += lowered[end]; runs.insert(run) }
        }
        return runs
    }

    /// Dotfolders in the home folder that many tools share (the XDG ones,
    /// package managers'): a name match there is never one app's.
    static let sharedDotfiles: Set<String> = [".local", ".config", ".cache", ".share", ".npm", ".yarn", ".pnpm-store",
                                              ".cargo", ".rustup", ".gem", ".bundle", ".m2", ".gradle", ".docker",
                                              ".kube", ".ssh", ".gnupg", ".zsh_sessions", ".bash_sessions", ".oh-my-zsh"]

    /// Which of `bundleIDs` a file or folder is named by: the id itself or
    /// the id and a dot (`com.foo.app.helper`, `com.foo.app.plist`,
    /// `com.foo.app.startuphelper.sfl4`), with a leading team id or `group.`
    /// ignored. The most specific id wins, so a name that belongs to another
    /// installed app sharing the prefix (`com.foo.app.pro`) is not ours.
    static func namedBy(_ name: String, bundleIDs: [String], others: [String] = []) -> String? {
        let base = BundleIDs.groupBase(name).lowercased()
        func owns(_ id: String) -> Bool { base == id || base.hasPrefix(id + ".") }
        guard let ours = bundleIDs.map({ $0.lowercased() }).filter(owns).max(by: { $0.count < $1.count }) else { return nil }
        let theirs = others.map { $0.lowercased() }.filter { owns($0) && $0.count > ours.count }
        return theirs.isEmpty ? ours : nil
    }

    /// Reverse-DNS prefixes that name a host or a template, not a vendor:
    /// `io.github.someone`, Electron's and Unity's defaults. A vendor is never
    /// worked out from one; it is still used when typed.
    static let hostVendors: Set<String> = ["com.github", "io.github", "com.gitlab", "io.gitlab", "com.electron", "org.electron",
                                           "com.googlecode", "net.sourceforge", "com.example", "org.example", "com.yourcompany",
                                           "com.mycompany", "com.company", "com.defaultcompany", "unity.defaultcompany",
                                           "com.unity3d", "org.qt-project", "org.nwjs", "io.nwjs"]

    /// The vendor an app's bundle ids say, when they all say the same one
    /// and it is a vendor at all: never Apple's, never a host's.
    static func vendor(of bundleIDs: [String]) -> String? {
        let vendors = Set(bundleIDs.map(BundleIDs.vendor))
        guard vendors.count == 1, let vendor = vendors.first, vendor.contains("."),
              !BundleIDs.isApple(vendor + "."), !hostVendors.contains(vendor) else { return nil }
        return vendor
    }

    /// Words a gone app's name is never guessed as from its bundle id.
    static let genericNames: Set<String> = ["shared", "app", "apps", "helper", "agent", "client", "service", "services",
                                            "mac", "macos", "desktop", "plugin", "plugins", "installer", "updater",
                                            "update", "common", "core", "main", "data", "cache", "settings", "prefs",
                                            "preferences", "support", "framework", "engine", "daemon", "tool", "tools",
                                            "access", "myapp", "extension", "widget", "widgets", "finder", "launcher",
                                            "login", "loginitem", "store", "sync", "share", "player", "editor", "pro"]

    /// Executable names too generic to say whose a crash report is.
    static let genericExecutables: Set<String> = ["electron", "main", "app", "launcher", "run", "stable", "nwjs", "java",
                                                  "python", "node", "wine", "wine64", "applet", "start", "bootstrap",
                                                  "updater", "helper", "client", "player"]

    /// macOS's own folders directly in ~/Library and /Library, folded: a name
    /// match there is never an app's, however its name reads.
    static let libraryFolders: Set<String> = Set([
        "Accessibility", "Accounts", "Application Scripts", "Application Support", "Assistant", "Assistants", "Audio",
        "Autosave Information", "Biome", "Bluetooth", "Caches", "Calendars", "CallServices", "CloudStorage", "ColorPickers",
        "ColorSync", "Colors", "Components", "Compositions", "Containers", "ContextualMenuItems", "Contextual Menu Items",
        "Cookies", "CoreAnalytics", "CoreMediaIO", "Daemon Containers", "DES", "Desktop Pictures", "Developer",
        "Dictionaries", "DirectoryServices", "Documentation", "DoNotDisturb", "DriverExtensions", "Extensions", "Favorites",
        "FileProvider", "Filesystems", "Finance", "Fonts", "Frameworks", "FrontBoard", "GameKit", "Graphics",
        "Group Containers", "HomeKit", "HTTPStorages", "IdentityServices", "Image Capture", "Input Methods", "Intents",
        "Internet Plug-Ins", "Java", "Keyboard", "Keyboard Layouts", "KeyboardServices", "Keychains", "LanguageModeling",
        "LaunchAgents", "LaunchDaemons", "Logs", "Mail", "Messages", "Metadata", "Mobile Documents", "Modem Scripts",
        "Music", "News", "OSAnalytics", "Passes", "PDF Services", "Perl", "PersonalizationPortrait", "Photos",
        "PreferencePanes", "Preferences", "Printers", "PrivateCloudCompute", "PrivilegedHelperTools", "Python",
        "QuickLook", "Receipts", "Reminders", "ResponseKit", "Ruby", "Safari", "Sandbox", "Saved Application State",
        "Screen Savers", "Scripts", "Security", "Services", "Sharing", "Shortcuts", "Sounds", "Speech", "Spelling",
        "Spotlight", "Staging", "Status", "StatusKit", "Suggestions", "SyncedPreferences", "SystemExtensions",
        "SystemMigration", "Templates", "Translation", "Trial", "Updates", "User Pictures", "User Template", "Video",
        "Weather", "WebKit", "Widgets",
    ].map(folded))

    /// The bundle id an iCloud Drive folder holds an app's documents for:
    /// `iCloud~net~whatsapp~WhatsApp` and `57T9237FN3~net~whatsapp~WhatsApp`
    /// → `net.whatsapp.whatsapp`.
    static func iCloudID(_ name: String) -> String? {
        let parts = name.split(separator: "~").map(String.init)
        guard parts.count >= 3, parts[0] == "iCloud" || isTeamID(parts[0]) else { return nil }
        return parts.dropFirst().joined(separator: ".").lowercased()
    }

    /// A bundle-id-shaped name's vendor word, folded: `com.dropbox.DropboxUpdater`
    /// → `dropbox`. `nil` for a name of fewer than three parts.
    static func vendorWord(_ name: String) -> String? {
        let parts = BundleIDs.groupBase(name).split(separator: ".")
        guard parts.count >= 3 else { return nil }
        return folded(String(parts[1]))
    }

    /// Folders in Application Support or Caches that SDKs bundled into many
    /// apps keep one subfolder per app in, named by its bundle id: only these
    /// make such a subfolder likely rather than review.
    static let sdkHolders: Set<String> = ["io.branch"]

    /// The crash report kinds macOS writes per process.
    static let crashExtensions: Set<String> = ["ips", "crash", "diag", "spin", "hang"]

    /// The app name a crash file is for: `Spotify-2026-11-01-101010.ips`,
    /// `Spotify Helper (Renderer)-….ips` in DiagnosticReports,
    /// `Spotify_<uuid>.plist` (and its helpers') in Application
    /// Support/CrashReporter, and a helper process named on from it in the
    /// same case (`DropboxFileProvider_….diag`, for names of five letters or
    /// more). Names shorter than three letters never match.
    static func crashReport(_ file: String, names: [String]) -> String? {
        let lowered = file.lowercased()
        guard let dot = lowered.lastIndex(of: ".") else { return nil }
        let ext = String(lowered[lowered.index(after: dot)...])
        let isPlist = ext == "plist"
        guard isPlist || crashExtensions.contains(ext) else { return nil }
        return names.first { original in
            let name = original.lowercased()
            guard name.count >= 3 else { return false }
            if lowered.hasPrefix(name + " helper") { return true }
            // A helper process named on from it: DropboxFileProvider_….
            if original.count >= 5, file.hasPrefix(original), let next = file.dropFirst(original.count).first,
               next.isUppercase, !isPlist || file.contains("_") { return true }
            if isPlist { return lowered.hasPrefix(name + "_") }
            return lowered.hasPrefix(name + "-") || lowered.hasPrefix(name + "_")
        }
    }

    /// The program a browser's native messaging host manifest runs: its `path`.
    static func nativeHostProgram(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["path"] as? String, path.hasPrefix("/") else { return nil }
        return path
    }

    /// A folder that is one product whole: an app, a plug-in, a framework.
    static func isBundle(_ name: String) -> Bool {
        let bundles: Set<String> = ["app", "component", "vst", "vst3", "clap", "aaxplugin", "bundle", "plugin", "framework",
                                    "kext", "appex", "prefpane", "mdimporter", "qlgenerator", "saver", "driver", "dext", "xpc"]
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return bundles.contains(name[name.index(after: dot)...].lowercased())
    }

    /// The one line a person runs for what diskmaid will not do as itself:
    /// launch jobs unloaded, root-owned paths removed, receipts forgotten.
    /// `guiJobs` are unloaded from this user's session, which needs no sudo:
    /// the line is pinned to their uid, so it holds when run under sudo.
    static func byHand(paths: [String], systemJobs: [String], guiJobs: [String] = [], receipts: [String],
                       uid: UInt32 = getuid()) -> String? {
        var steps: [String] = []
        if !paths.isEmpty { steps.append("sudo rm -rf " + paths.map(PathText.shellQuoted).joined(separator: " ")) }
        // A few receipts read best one by one; hundreds (Apple's sound content) as a loop.
        if receipts.count <= 3 {
            steps += receipts.map { "sudo pkgutil --forget " + PathText.shellQuoted($0) }
        } else {
            steps.append("for id in " + receipts.map(PathText.shellQuoted).joined(separator: " ") + "; do sudo pkgutil --forget \"$id\"; done")
        }
        let unload = (systemJobs.map { "sudo launchctl bootout system/" + PathText.shellQuoted($0) }
                      + guiJobs.map { "launchctl bootout " + PathText.shellQuoted("gui/\(uid)/" + $0) }).joined(separator: "; ")
        guard !steps.isEmpty || !unload.isEmpty else { return nil }
        // Unloading may say "not loaded"; that must not stop the removal after it.
        let rest = steps.joined(separator: " && ")
        if unload.isEmpty { return rest }
        return rest.isEmpty ? unload : unload + "; " + rest
    }
}
