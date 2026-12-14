//
//  HubLinks.swift
//  DiskCleanup
//
//  Created by David Sherlock on 2026.
//
//  Whether anything in a Hugging Face hub still links into a folder of
//  blobs. A repo's snapshot files are symlinks into its own `blobs`; a loose
//  `blobs` at the hub's top is another tool's, and it is dead weight only
//  when no link anywhere in the hub lands inside it.
//

import Foundation

enum HubLinks {

    /// `true` when a symlink under `root` (outside `skipping`) resolves into
    /// `target`. Blob folders are not walked: they hold files, not links. A
    /// hub that cannot be read counts as linking, so nothing is offered blind.
    static func anyLink(in root: String, into target: String, skipping: String) -> Bool {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey]
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                                          options: [], errorHandler: { _, _ in true }) else { return true }
        let skip = PathText.normalised(skipping)
        let target = PathText.normalised(target)
        for case let url as URL in walker {
            let path = PathText.normalised(url.path)
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                if PathText.isWithin(PathText.resolved(path), target) { return true }
                continue
            }
            if values?.isDirectory == true, path == skip || url.lastPathComponent == "blobs" {
                walker.skipDescendants()
            }
        }
        return false
    }
}
