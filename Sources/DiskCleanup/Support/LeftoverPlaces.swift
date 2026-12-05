//
//  LeftoverPlaces.swift
//  DiskCleanup
//
//  Created by David Sherlock on 2026.
//
//  The one protected place a cleaning rule may reach inside, granted here in
//  code so no catalogue can widen it: a gone app's own `<bundle id>.plist`,
//  which only the leftovers detector finds, may go from ~/Library/Preferences.
//  The folder itself, and anything another detector finds there, never.
//

import Foundation

enum LeftoverPlaces {

    /// Rule id → the protected catalogue entries it may take items inside.
    static let grants: [String: [String]] = ["leftover-preferences": ["~/Library/Preferences"]]

    /// What `rule` may reach inside: only its grant, and only as a leftovers rule.
    static func allowedInside(_ rule: Rule) -> [String] {
        rule.detector == .leftovers ? grants[rule.id] ?? [] : []
    }

    /// What an item of `ruleID` may be removed from, looked up in `catalogue`
    /// so the grant holds only for a leftovers rule of that id.
    static func allowedInside(ruleID: String, catalogue: Catalogue) -> [String] {
        catalogue.rules.first { $0.id == ruleID }.map(allowedInside) ?? []
    }
}
