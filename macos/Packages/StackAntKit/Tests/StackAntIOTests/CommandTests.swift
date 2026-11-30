import Foundation
import StackAntCore
import Testing
@testable import StackAntIO

@Suite struct CommandTests {
    @Test func ffmpegArgumentsPlain() {
        let a = FFmpegCommand.arguments(video: "/v/a.mp4")
        #expect(a == ["-hide_banner", "-y", "-i", "/v/a.mp4", "-fps_mode", "vfr", "-pix_fmt", "rgb24", "-start_number", "1", "frame_%05d.tif"])
    }

    @Test func ffmpegArgumentsDecimationAndRange() {
        let a = FFmpegCommand.arguments(video: "x.mp4", decimation: 3, startSeconds: 1.5, endSeconds: 9)
        #expect(a == ["-hide_banner", "-y", "-ss", "1.5", "-to", "9.0", "-i", "x.mp4",
                      "-vf", #"select='not(mod(n\,3))'"#, "-fps_mode", "vfr", "-pix_fmt", "rgb24", "-start_number", "1", "frame_%05d.tif"])
    }

    @Test func probeParsing() {
        #expect(FFmpegCommand.parseFrameCount(probeJSON: #"{"streams":[{"nb_frames":"214"}]}"#) == 214)
        #expect(FFmpegCommand.parseFrameCount(probeJSON: #"{"streams":[{"avg_frame_rate":"30000/1001","duration":"10.0"}]}"#) == 300)
        #expect(FFmpegCommand.parseFrameCount(probeJSON: #"{"streams":[{"avg_frame_rate":"25/1"}],"format":{"duration":"2"}}"#) == 50)
        #expect(FFmpegCommand.parseFrameCount(probeJSON: #"{"streams":[{"nb_frames":"N/A"}]}"#) == nil)
        #expect(FFmpegCommand.parseFrameCount(probeJSON: "garbage") == nil)
    }

    @Test func ffmpegProgressLine() {
        #expect(FFmpegCommand.progressFrame(in: "frame=  123 fps= 30 q=-0.0 size=N/A") == 123)
        #expect(FFmpegCommand.progressFrame(in: "Input #0, mov") == nil)
    }

    @Test func focusStackArguments() throws {
        let a = try FocusStackCommand.arguments(
            frames: ["a.tif", "b.tif"], output: "/o/out.tif",
            params: FocusStackParams(consistency: 3, denoise: false, sharpStrength: 5, noOpenCL: true), haloRadius: 4)
        #expect(a == ["--output=/o/out.tif", "--consistency=3", "--denoise=0", "--halo-radius=4", "--no-opencl", "a.tif", "b.tif"])
        let b = try FocusStackCommand.arguments(frames: ["a.tif"], output: "o.tif",
            params: FocusStackParams(noOpenCL: false), extraCLI: "--threads=2 --x='a b'")
        #expect(b == ["--output=o.tif", "--consistency=2", "--denoise=1", "--threads=2", "--x=a b", "a.tif"])
        let c = try FocusStackCommand.arguments(frames: [], output: "o.tif", extraCLI: "--no-opencl")
        #expect(c.filter { $0 == "--no-opencl" }.count == 1)
    }

    @Test func unbalancedExtraThrows() {
        #expect(throws: StackAntError.self) {
            try FocusStackCommand.arguments(frames: [], output: "o", extraCLI: "--x='oops")
        }
    }

    @Test func shellSplitCases() throws {
        #expect(try FocusStackCommand.shellSplit("") == [])
        #expect(try FocusStackCommand.shellSplit("  a  b ") == ["a", "b"])
        #expect(try FocusStackCommand.shellSplit(#"a "b c" d\ e ''"#) == ["a", "b c", "d e", ""])
        #expect(try FocusStackCommand.shellSplit(#""a\"b""#) == [#"a"b"#])
    }

    @Test func commonDirectory() {
        let (dir, names) = FocusStackCommand.splitCommonDirectory([
            URL(fileURLWithPath: "/t/f/a.tif"), URL(fileURLWithPath: "/t/f/-b.tif")])
        #expect(dir?.path == "/t/f")
        #expect(names == ["a.tif", "./-b.tif"])
        let (none, full) = FocusStackCommand.splitCommonDirectory([
            URL(fileURLWithPath: "/t/f/a.tif"), URL(fileURLWithPath: "/t/g/b.tif")])
        #expect(none == nil)
        #expect(full == ["/t/f/a.tif", "/t/g/b.tif"])
    }

    @Test func openCLDetection() {
        #expect(FocusStackCommand.isOpenCLFailure("can't create cl_mem handle"))
        #expect(FocusStackCommand.isOpenCLFailure("Error: CL_OUT_OF_RESOURCES"))
        #expect(FocusStackCommand.isOpenCLFailure("OpenCL kernel failed to build"))
        #expect(!FocusStackCommand.isOpenCLFailure("Using OpenCL device: Apple M5"))
        #expect(!FocusStackCommand.isOpenCLFailure("CL_DEVICE_NAME: x"))
    }

    @Test func retryRules() {
        let log = "cl_mem failure"
        func r(compare: Bool = false, retried: Bool = false, noCL: Bool = false, extra: String = "") -> Bool {
            FocusStackCommand.shouldRetryWithoutOpenCL(
                log: log, compareMode: compare, alreadyRetried: retried, params: FocusStackParams(noOpenCL: noCL), extraCLI: extra)
        }
        #expect(r())
        #expect(!r(compare: true))
        #expect(!r(retried: true))
        #expect(!r(noCL: true))
        #expect(!r(extra: "--no-opencl"))
        #expect(!FocusStackCommand.shouldRetryWithoutOpenCL(
            log: "other error", compareMode: false, alreadyRetried: false, params: .init(noOpenCL: false), extraCLI: ""))
    }

    @Test func progressParsing() {
        #expect(FocusStackCommand.progressFraction(in: "[ 40/214] Grayscale x.tif") == 40.0 / 214.0)
        #expect(FocusStackCommand.progressFraction(in: "no progress") == nil)
    }
}
