import StackAntCore

/// Default parameters, ported from `stackant/config.py` and the defaults in `stackant/settings.py`.
public enum Defaults {
    /// Second-stage decimation: frame counts above `decimationHigh` are reduced to the midpoint.
    public static let decimationLow = 50
    public static let decimationHigh = 100

    public static let focusStackConsistency = 2
    public static let focusStackDenoise = true
    public static let focusStackSharpStrength = 1

    /// macOS OpenCL is deprecated and focus-stack's GPU wavelet kernel is unreliable there.
    public static let focusStackNoOpenCL: Bool = {
        #if os(macOS)
        true
        #else
        false
        #endif
    }()

    public static let jpegQuality = 95
    public static let previewMaxPixels = 800

    public static let method: StackMethod = .pyramid

    /// nil means automatic depth (the Python settings store this as -1).
    public static let pyramidDepth: Int? = nil
    public static let guidedRadius = 8
    public static let guidedRadiusRange = 4...32
    public static let dropMisaligned = true
}
