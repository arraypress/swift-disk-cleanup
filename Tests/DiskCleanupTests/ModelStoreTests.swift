//
//  ModelStoreTests.swift
//  DiskCleanupTests
//
//  Created by David Sherlock on 2026.
//
//  Everything a person can fetch again goes with `clean --review`: the
//  fleet's own models, the stores other tools keep (WhisperKit, FluidAudio,
//  sfx), what other tools leave in the Hugging Face hub, and simulators that
//  still work. Hand-installed models stay report-only.
//

import Foundation
import Testing
@testable import DiskCleanup

struct ModelStoreTests {

    func scan(_ fixture: Fixture, _ categories: Set<CleanupCategory>) throws -> ScanReport {
        Scanner.scan(catalogue: try Catalogue.builtIn(), context: fixture.context(),
                     options: ScanScope(categories: categories))
    }

    func link(_ fixture: Fixture, _ relative: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: fixture.path(relative), withDestinationPath: destination)
    }

    @Test func modelsThatComeBackAreReviewAndHandMadeOnesStay() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        try fixture.file("Library/Application Support/imagine-flux3-klein/full/model.bin", bytes: 30_000)
        try fixture.file("Library/Application Support/sfx/stable-audio-3/MLX/dit.npz", bytes: 20_000)
        try fixture.file(".cache/fluidaudio/Models/vad.bin", bytes: 10_000)
        try fixture.file("Documents/huggingface.nosync/models/argmaxinc/whisperkit-coreml/large/weights.bin", bytes: 40_000)
        try link(fixture, "Documents/huggingface", to: "huggingface.nosync")
        try fixture.file(".config/arraypress/muse/models/gate.mlmodel", bytes: 5_000)
        let report = try scan(fixture, [.mlCaches])
        func found(_ relative: String) -> Item? { report.items.first { $0.path == fixture.path(relative) } }

        #expect(found("Library/Application Support/imagine-flux3-klein")?.tier == .review)
        #expect(found("Library/Application Support/sfx/stable-audio-3")?.rule == "fleet-models-sfx")
        #expect(found(".cache/fluidaudio")?.rule == "fluidaudio-models")
        let whisper = try #require(found("Documents/huggingface.nosync/models/argmaxinc/whisperkit-coreml"))
        #expect(whisper.rule == "whisperkit-models" && whisper.tier == .review)
        #expect(!report.items.contains { $0.path.hasPrefix(fixture.path("Documents/huggingface/")) },
                "the symlinked spelling is the same folder: listed once")
        #expect(found(".config/arraypress/muse/models")?.tier == .report, "muse's classifiers were installed by hand")

        let swept = Selection.pick(report.items, categories: [.mlCaches], ids: [], includeReview: true,
                                   olderThanDays: nil, now: Date()).take.map(\.rule)
        #expect(Set(swept).isSuperset(of: ["fleet-models-imagine", "fleet-models-sfx", "fluidaudio-models", "whisperkit-models"]))
        #expect(!swept.contains("fleet-models-muse"))
        let quiet = Selection.pick(report.items, categories: [.mlCaches], ids: [], includeReview: false,
                                   olderThanDays: nil, now: Date()).take.map(\.rule)
        #expect(!quiet.contains("fleet-models-imagine"), "review items wait for --review")
    }

    @Test func trainedPeopleNeverGoAndTheMergedToolsFoldersAreFound() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let support = "Library/Application Support/"
        try fixture.file(support + "imagine-people/me/person.safetensors", bytes: 9_000)
        try fixture.file(support + "imagine-flux3-klein/full/model.bin", bytes: 9_000)
        try fixture.file(support + "imagine/default-model.json", contents: "{}")
        try fixture.file(support + "audio/tune-crepe-full-float32.aimodel/weights.bin", bytes: 9_000)
        try fixture.file(support + "cutout-birefnet/cutout-birefnet-float16.aimodel/weights.bin", bytes: 9_000)
        try fixture.file(support + "photos/semantic.aimodel/weights.bin", bytes: 9_000)
        try fixture.file(support + "photos/index.sqlite", bytes: 9_000)
        try fixture.file(support + "muse/muse-sample-types.aimodel/weights.bin", bytes: 9_000)
        try fixture.file(support + "FluidAudio/Models/parakeet/weights.bin", bytes: 9_000)
        let report = try scan(fixture, [.mlCaches])
        func found(_ relative: String) -> Item? { report.items.first { $0.path == fixture.path(support + relative) } }

        let people = try #require(found("imagine-people"))
        #expect(people.rule == "imagine-people" && people.tier == .report, "a trained person is made here, never fetched")
        #expect(!report.items.contains { $0.rule == "fleet-models-imagine" && $0.path.contains("imagine-people") })
        #expect(found("imagine") == nil, "imagine's saved default is a setting")
        #expect(found("audio/tune-crepe-full-float32.aimodel")?.tier == .review)
        #expect(found("cutout-birefnet/cutout-birefnet-float16.aimodel")?.rule == "fleet-models-cutout")
        #expect(found("photos/semantic.aimodel")?.rule == "fleet-models-pix")
        #expect(found("photos/index.sqlite") == nil, "the photo index is data")
        #expect(found("muse/muse-sample-types.aimodel")?.tier == .review)
        #expect(found("FluidAudio/Models")?.rule == "fluidaudio-models")

        let swept = Selection.pick(report.items, categories: [.mlCaches], ids: [], includeReview: true,
                                   olderThanDays: nil, now: Date()).take
        #expect(!swept.contains { $0.path.contains("imagine-people") })
    }

    @Test func theHubsStraysAreFoundAndItsOwnBooksAreNot() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let hub = ".cache/huggingface/hub/"
        try fixture.file(hub + "models--org--repo/blobs/abc", bytes: 8_000)
        try fixture.folder(hub + "models--org--repo/snapshots/rev")
        try link(fixture, hub + "models--org--repo/snapshots/rev/weights.bin", to: "../../blobs/abc")
        try fixture.file(hub + "blobs/loose-1", bytes: 50_000)
        try fixture.file(hub + "mlx-audio/mlx-community_Qwen3-TTS/model.safetensors", bytes: 30_000)
        try fixture.file(hub + "mlx-audio/ibm-granite_granite-speech/model.safetensors", bytes: 30_000)
        try fixture.file(hub + ".locks/models--org--repo/abc.lock")
        try fixture.file(hub + "version.txt", contents: "1")
        let report = try scan(fixture, [.mlCaches])
        let hubItems = report.items.filter { $0.rule == "hf-hub" }.map { String($0.path.dropFirst(fixture.path(hub).count)) }
        #expect(Set(hubItems) == ["models--org--repo", "blobs", "mlx-audio/mlx-community_Qwen3-TTS",
                                  "mlx-audio/ibm-granite_granite-speech"])
        let loose = try #require(report.items.first { $0.path == fixture.path(hub + "blobs") })
        #expect(loose.evidence["kind"] == "loose blobs" && loose.tier == .review)
        #expect(report.items.first { $0.path == fixture.path(hub + "mlx-audio/mlx-community_Qwen3-TTS") }?.owner == "mlx-audio")

        // A link anywhere in the hub into the loose blobs keeps them.
        try fixture.folder(hub + "models--other--repo/snapshots/rev")
        try link(fixture, hub + "models--other--repo/snapshots/rev/w.bin", to: fixture.path(hub + "blobs/loose-1"))
        let linked = try scan(fixture, [.mlCaches])
        #expect(!linked.items.contains { $0.path == fixture.path(hub + "blobs") })
    }

    @Test func workingSimulatorsAreReviewAndALoneRuntimeGoesOnlyByID() throws {
        let fixture = try Fixture.make()
        defer { fixture.remove() }
        let device = "Library/Developer/CoreSimulator/Devices/11111111-2222-3333-4444-555555555555"
        try fixture.file(device + "/data/disk.img", bytes: 20_000)
        let devices = #"{"devices":{"r.iOS-27-0":[{"udid":"11111111-2222-3333-4444-555555555555","name":"iPhone","state":"Shutdown","isAvailable":true,"dataPath":"\#(fixture.path(device))/data"}]}}"#
        let runtimes = #"{"A":{"identifier":"EA286DDE-86EB-4BAB-AF03-061B21B49E80","runtimeIdentifier":"r.iOS-27-0","build":"24A434","sizeBytes":8000000000,"deletable":true}}"#
        try fixture.file("simctl-devices.json", contents: devices)
        try fixture.file("simctl-runtimes.json", contents: runtimes)
        let here = "$(dirname \"$0\")/.."
        try fixture.file("bin/xcrun", contents: """
            #!/bin/sh
            case "$2" in
              list) cat "\(here)/simctl-devices.json" ;;
              runtime) cat "\(here)/simctl-runtimes.json" ;;
            esac
            """)
        _ = CommandRunner.run("/bin/chmod", ["755", fixture.path("bin/xcrun")], timeout: 10)

        let report = try scan(fixture, [.xcode])
        let sim = try #require(report.items.first { $0.rule == "simulator-devices" })
        #expect(sim.tier == .review && sim.protected == nil)
        let runtime = try #require(report.items.first { $0.rule == "simulator-runtimes" })
        #expect(runtime.tier == .review && runtime.byIDOnly)

        let swept = Selection.pick(report.items, categories: [.xcode], ids: [], includeReview: true,
                                   olderThanDays: nil, now: Date()).take.map(\.rule)
        #expect(swept.contains("simulator-devices") && !swept.contains("simulator-runtimes"))
        let named = Selection.pick(report.items, categories: [], ids: [runtime.id], includeReview: false,
                                   olderThanDays: nil, now: Date()).take
        #expect(named.map(\.id) == [runtime.id])
    }
}
