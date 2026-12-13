/// Kernel of the renderer's high-quality pass (`[view] resample_filter`, #114): the residual resample that draws a settled
/// view when zoomed out or in, between the pyramid levels (always Lanczos-3) and 400 % (sharp bilinear). Only kernels
/// that fit the 3.5 ms GPU budget of a 3456×2234 frame are offered (`peekaboo-bench render`): Magic Kernel Sharp 2021
/// (radius 4.5, up to 19 taps per axis) took 3.9 ms there and is not one.
public enum ResampleFilter: String, Sendable, CaseIterable {
    /// Lanczos-3: matches a direct offline Lanczos-3 resample (48–74 dB). The default.
    case lanczos3
    /// Magic Kernel Sharp 2013: sharpens slightly.
    case crisp
    /// Mitchell–Netravali (B = C = 1/3): softer, with less ringing.
    case soft
}
