//
//  AppGroups.swift
//  DiskCleanup
//
//  Created by David Sherlock on 2026.
//
//  The app groups an app's signature says it uses. A group container's name
//  is a guess at its owner (WhatsApp, net.whatsapp, writes Meta's
//  group.com.facebook.family); the application-groups entitlement is the
//  app's own word. Read in-process from the signature, the app's and its
//  extensions' and login items'.
//

import Foundation
import Security

enum AppGroups {

    /// Lower-cased app groups claimed by the app at `appPath`.
    static func claimed(by appPath: String) -> Set<String> {
        var bundles = [appPath]
        for folder in ["/Contents/PlugIns", "/Contents/Library/LoginItems", "/Contents/Extensions"] {
            bundles += PathProbe.list(appPath + folder).names.filter(UninstallMatch.isBundle).map { appPath + folder + "/" + $0 }
        }
        return Set(bundles.flatMap(groups).map { $0.lowercased() })
    }

    /// Every group claimed by these apps, mapped to the apps that claim it.
    static func claims(_ apps: [InstalledApp]) -> [String: [InstalledApp]] {
        var claims: [String: [InstalledApp]] = [:]
        for app in apps {
            for group in claimed(by: app.path) { claims[group, default: []].append(app) }
        }
        return claims
    }

    static func groups(_ bundlePath: String) -> [String] {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: bundlePath) as CFURL, [], &code) == errSecSuccess,
              let code else { return [] }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }
}
