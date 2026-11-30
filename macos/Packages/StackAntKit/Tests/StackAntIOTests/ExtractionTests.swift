import AVFoundation
import Foundation
import StackAntCore
import Testing
@testable import StackAntIO

@Suite struct ExtractionTests {
    @Test func extractsEveryFrameWithDimensions() async throws {
        let d = try TestSupport.scratchDir("ext")
        defer { try? FileManager.default.removeItem(at: d) }
        let video = d.appendingPathComponent("v.mp4")
        try await TestSupport.makeVideo(at: video, frames: 30)
        let out = d.appendingPathComponent("frames")
        let last = LockedBox(0.0)
        let r = try await VideoFrameExtractor().extract(video: video, into: out, preference: .avFoundationOnly) { f in
            last.mutate { $0 = max($0, f) }
        }
        #expect(r.backend == .avFoundation)
        #expect(r.frameURLs.count == 30)
        #expect(r.frameURLs.first?.lastPathComponent == "frame_00001.tif")
        #expect(r.frameURLs.last?.lastPathComponent == "frame_00030.tif")
        #expect(r.width == 320 && r.height == 240)
        #expect(last.value == 1.0)
        let dims = try #require(FolderLoader.imageSize(of: r.frameURLs[0]))
        #expect(dims.width == 320 && dims.height == 240)
        // gray level grows with the frame index
        let a = TestSupport.pixel(try TestSupport.readRGBA(r.frameURLs[2]), 200, 150)
        let b = TestSupport.pixel(try TestSupport.readRGBA(r.frameURLs[20]), 200, 150)
        #expect(abs(a.r - 16) <= 6 && abs(b.r - 160) <= 6)
    }

    @Test func decimationKeepsEveryNth() async throws {
        let d = try TestSupport.scratchDir("dec")
        defer { try? FileManager.default.removeItem(at: d) }
        let video = d.appendingPathComponent("v.mp4")
        try await TestSupport.makeVideo(at: video, frames: 30)
        let out = d.appendingPathComponent("frames")
        // stale frames from an earlier run must go
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: out.appendingPathComponent("frame_00099.tif").path, contents: Data())
        let r = try await VideoFrameExtractor().extract(video: video, into: out, decimation: 4, preference: .avFoundationOnly)
        #expect(r.frameURLs.count == 8) // source frames 0,4,...,28
        #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("frame_00099.tif").path))
        // kept frame k is source frame 4k: level 32k
        let px = TestSupport.pixel(try TestSupport.readRGBA(r.frameURLs[5]), 200, 150)
        #expect(abs(px.r - 160) <= 8)
    }

    @Test func honoursRotationTransform() async throws {
        let d = try TestSupport.scratchDir("rot")
        defer { try? FileManager.default.removeItem(at: d) }
        let video = d.appendingPathComponent("v.mp4")
        // 90 degrees clockwise, the iPhone portrait convention
        try await TestSupport.makeVideo(at: video, frames: 3, transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 240, ty: 0))
        let r = try await VideoFrameExtractor().extract(video: video, into: d.appendingPathComponent("f"), preference: .avFoundationOnly)
        #expect(r.width == 240 && r.height == 320)
        let img = try TestSupport.readRGBA(r.frameURLs[0])
        #expect(img.w == 240 && img.h == 320)
        let topRight = TestSupport.pixel(img, 235, 5)
        let topLeft = TestSupport.pixel(img, 5, 5)
        #expect(topRight.r > 200 && topRight.g < 80, "red marker should land top-right after a 90 degree CW rotation")
        #expect(topLeft.r < 80 || abs(topLeft.r - topLeft.g) < 40)
    }

    @Test func cancellationThrows() async throws {
        let d = try TestSupport.scratchDir("cancel")
        defer { try? FileManager.default.removeItem(at: d) }
        let video = d.appendingPathComponent("v.mp4")
        try await TestSupport.makeVideo(at: video, frames: 30)
        let out = d.appendingPathComponent("f")
        let task = Task {
            try await VideoFrameExtractor().extract(video: video, into: out, preference: .avFoundationOnly)
        }
        task.cancel()
        await #expect(throws: StackAntError.self) { try await task.value }
    }

    @Test func garbageFileFails() async throws {
        let d = try TestSupport.scratchDir("garbage")
        defer { try? FileManager.default.removeItem(at: d) }
        let bad = d.appendingPathComponent("bad.mp4")
        try Data("not a video".utf8).write(to: bad)
        await #expect(throws: StackAntError.self) {
            try await VideoFrameExtractor().extract(video: bad, into: d.appendingPathComponent("f"), preference: .avFoundationOnly)
        }
    }

    // MARK: ffmpeg

    static let ffmpegAvailable = ToolLocator.shared.ffmpeg != nil

    @Test(.enabled(if: ffmpegAvailable))
    func ffmpegBackendMatchesSemantics() async throws {
        let d = try TestSupport.scratchDir("ff")
        defer { try? FileManager.default.removeItem(at: d) }
        let video = d.appendingPathComponent("v.mp4")
        try await TestSupport.makeVideo(at: video, frames: 30)
        let r = try await VideoFrameExtractor().extract(video: video, into: d.appendingPathComponent("f"), decimation: 3, preference: .ffmpegOnly)
        #expect(r.backend == .ffmpeg)
        #expect(r.frameURLs.count == 10)
        #expect(r.frameURLs.first?.lastPathComponent == "frame_00001.tif")
        #expect(r.width == 320 && r.height == 240, "got \(r.width)x\(r.height)")
    }

    @Test(.enabled(if: ffmpegAvailable))
    func fallsBackToFFmpegWhenAVFoundationCannotOpen() async throws {
        let d = try TestSupport.scratchDir("fb")
        defer { try? FileManager.default.removeItem(at: d) }
        let mkv = d.appendingPathComponent("v.mkv") // AVFoundation does not read Matroska
        let ffmpeg = try #require(ToolLocator.shared.ffmpeg)
        let gen = try await ProcessRunner.run(
            executable: ffmpeg,
            arguments: ["-hide_banner", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=160x120:rate=10:duration=2", "-c:v", "mpeg4", mkv.path],
            onLine: { _ in })
        try #require(gen.succeeded)
        let warnings = LockedBox<[String]>([])
        let extractor = VideoFrameExtractor(log: { level, msg in if level == .warning { warnings.mutate { $0.append(msg) } } })
        let r = try await extractor.extract(video: mkv, into: d.appendingPathComponent("f"))
        #expect(r.backend == .ffmpeg)
        #expect(r.frameURLs.count == 20)
        #expect(r.width == 160 && r.height == 120)
        #expect(warnings.value.count == 1)
    }

    /// A corrupt file fails AVFoundation, then ffmpeg cannot open it either: the error carries
    /// ffmpeg's reason, not "ffmpeg exited with code 183" plus raw log lines.
    @Test(.enabled(if: ffmpegAvailable))
    func corruptVideoIsUnreadableInput() async throws {
        let d = try TestSupport.scratchDir("corrupt")
        defer { try? FileManager.default.removeItem(at: d) }
        let truncated = d.appendingPathComponent("corrupt.mp4")
        try Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) }).write(to: truncated)
        let logged = LockedBox<[String]>([])
        let extractor = VideoFrameExtractor(log: { _, m in logged.mutate { $0.append(m) } })
        do {
            _ = try await extractor.extract(video: truncated, into: d.appendingPathComponent("f"))
            Issue.record("expected a failure")
        } catch StackAntError.unreadableInput(let reason) {
            #expect(reason == "invalid data found when processing input")
        }
        #expect(logged.value.contains { $0.contains("Error opening input") }, "raw ffmpeg output stays in the log")
    }

    @Test func openFailureReasonParsesFFmpegLog() {
        let log = """
        [in#0 @ 0x78c4c1c000] moov atom not found
        [in#0 @ 0x78c4c14000] Error opening input: Invalid data found when processing input
        Error opening input file garbage.mp4.
        Error opening input files: Invalid data found when processing input
        """
        #expect(FFmpegCommand.openFailureReason(in: log) == "invalid data found when processing input")
        #expect(FFmpegCommand.openFailureReason(in: "Output file does not contain any stream") == "no video stream")
        #expect(FFmpegCommand.openFailureReason(in: "frame=  12\nNo space left on device") == nil)
    }

    @Test func missingFFmpegGivesClearError() async throws {
        let d = try TestSupport.scratchDir("noff")
        defer { try? FileManager.default.removeItem(at: d) }
        let bad = d.appendingPathComponent("bad.mkv")
        try Data("x".utf8).write(to: bad)
        let extractor = VideoFrameExtractor(tools: ToolLocator(searchDirectories: []))
        await #expect(throws: StackAntError.self) {
            try await extractor.extract(video: bad, into: d.appendingPathComponent("f"))
        }
    }
}

@Suite struct ProcessAndToolTests {
    @Test func locatorFindsExecutablesAndIgnoresMissing() throws {
        let loc = ToolLocator(searchDirectories: ["/usr/bin", "/nonexistent"])
        #expect(loc.locate("env") != nil)
        #expect(loc.locate("definitely-not-a-tool") == nil)
        #expect(ToolLocator.shared.directories.contains("/opt/homebrew/bin"))
    }

    @Test func streamsLinesAndExitCode() async throws {
        let lines = LockedBox<[String]>([])
        let r = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo one; echo two >&2; printf 'three\\rfour\\n'; exit 3"]
        ) { line in lines.mutate { $0.append(line) } }
        #expect(r.exitCode == 3 && !r.succeeded)
        #expect(Set(lines.value) == ["one", "two", "three", "four"])
    }

    @Test func cancelKillsProcess() async throws {
        let task = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"]) { _ in }
        }
        try await Task.sleep(for: .milliseconds(200))
        let t0 = ContinuousClock.now
        task.cancel()
        await #expect(throws: StackAntError.self) { try await task.value }
        #expect(ContinuousClock.now - t0 < .seconds(3))
    }

    @Test func timeoutKills() async throws {
        let r = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 0.3) { _ in }
        #expect(r.timedOut && !r.succeeded)
    }

    @Test func missingExecutableThrowsToolMissing() async {
        await #expect(throws: StackAntError.self) {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/nonexistent/tool"), arguments: []) { _ in }
        }
    }

    /// Fake focus-stack: fails with an OpenCL signature unless --no-opencl is passed, then writes the output.
    @Test func focusStackRunnerRetriesOnceWithoutOpenCL() async throws {
        let d = try TestSupport.scratchDir("fs")
        defer { try? FileManager.default.removeItem(at: d) }
        let bin = d.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let script = bin.appendingPathComponent("focus-stack")
        try """
        #!/bin/sh
        out=""; cl=1
        for a in "$@"; do
          case "$a" in --output=*) out="${a#--output=}";; --no-opencl) cl=0;; esac
        done
        echo "[ 1/2] Loading"
        if [ $cl = 1 ]; then
          echo "can't create cl_mem handle"
          i=0; while [ $i -lt 400 ]; do echo "[ 2/2] filler line $i to push the signature out of any tail"; i=$((i+1)); done
          exit 1
        fi
        echo "[ 2/2] done"
        echo result > "$out"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let frames = (1...2).map { d.appendingPathComponent("frame_\($0).tif") }
        for f in frames { try Data().write(to: f) }
        let out = d.appendingPathComponent("res/out.tif")

        let logs = LockedBox<[String]>([])
        let runner = FocusStackRunner(tools: ToolLocator(searchDirectories: [bin.path]), log: { _, m in logs.mutate { $0.append(m) } })
        let outcome = try await runner.stack(frames: frames, output: out, params: FocusStackParams(noOpenCL: false))
        #expect(outcome.retriedWithoutOpenCL)
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(logs.value.contains { $0.contains("--no-opencl") })

        // compare mode: no retry, error surfaces
        await #expect(throws: StackAntError.self) {
            try await runner.stack(frames: frames, output: d.appendingPathComponent("o2.tif"), params: FocusStackParams(noOpenCL: false), compareMode: true)
        }
        // CPU default: no retry needed, runs once
        let direct = try await runner.stack(frames: frames, output: d.appendingPathComponent("o3.tif"))
        #expect(!direct.retriedWithoutOpenCL)
    }

    @Test func focusStackMissingToolReported() async {
        let runner = FocusStackRunner(tools: ToolLocator(searchDirectories: []))
        await #expect(throws: StackAntError.self) {
            try await runner.stack(frames: [URL(fileURLWithPath: "/x/a.tif")], output: URL(fileURLWithPath: "/tmp/stackant_nope.tif"))
        }
    }
}
