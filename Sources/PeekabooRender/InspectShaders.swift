// MSL source of the inspection overlays (#116): a library of its own, compiled the first time an overlay is turned on
// (`RenderContext.prepareInspection`), so that launch compiles exactly what it compiled before and nothing of it runs
// while every overlay is off.
//
// While one is on, the present pass draws the frame it would draw into a texture of the drawable's format (`frame`: for
// the SDR drawable its 8 bits, encoded Display P3 and dithered, as on screen; for a float drawable linear Display P3), the
// background composited, and these passes read it:
//   * `histogramCount`: 256 bins of R, G, B and luma of the frame's encoded values inside the image's rectangle (never
//     the background around it), all on the GPU;
//   * `inspectFS`: the frame to the drawable with the exposure boost, focus peaking and clipping painted in (a pixel
//     none of them changes is copied as it is);
//   * `histogramVS` / `histogramFS`: the histogram's box over it (its height from the tallest bin), blended like the
//     HUD's boxes, which are drawn after it.
// Everything is computed from the displayed image (the frame on screen at its zoom), never from the file.
enum InspectShaders {
    /// The histogram counts one pixel of every 4 x 4; a thread of its 16 x 16 counts `histogramPerThread`² of them, so a
    /// threadgroup counts a block of `histogramBlock`² pixels (the count's time hardly depends on it).
    static let histogramPerThread = 2
    static let histogramBlock = 64 * histogramPerThread

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    inline float3 enc3(float3 x) { float3 a = fabs(x); float3 e = select(1.055f * pow(a, 1.0f / 2.4f) - 0.055f, 12.92f * a, a <= 0.0031308f); return copysign(e, x); }
    inline float3 dec3(float3 e) { return select(pow((e + 0.055f) / 1.055f, 2.4f), e / 12.92f, e <= 0.04045f); }
    inline float hash12(float2 p) { float3 p3 = fract(float3(p.xyx) * 0.1031f); p3 += dot(p3, p3.yzx + 33.33f); return fract((p3.x + p3.y) * p3.z); }
    // Luma of encoded Display P3 (its primaries' Y), as a histogram and the eye weigh it.
    constant float3 LUMA = float3(0.2290f, 0.6917f, 0.0793f);
    // Focus peaking's lightness: the luma of an encoded frame's values, or for a linear frame the square root of its
    // luminance (`white`: the frame's top), which follows the encoded curve closely at one square root.
    inline half lightness(half3 v, bool encoded, half white) {
        return encoded ? dot(v, half3(LUMA)) : sqrt(clamp(dot(v, half3(LUMA)) / white, 0.0h, 1.0h));
    }

    // ---------------- histogram ----------------
    struct HistogramCountP {
        int4 rect;             // the image's pixels in the drawable (x0, y0, x1, y1), x1 and y1 excluded
        float white;           // a linear frame's top (SDR white, or the EDR headroom with an HDR image)
        int encoded;           // 1: the frame holds encoded values (SDR); 0: linear
        float pad0, pad1;
    };
    // bins[0..255] R, [256..511] G, [512..767] B, [768..1023] luma; bins[1024]: the count drawn at the box's full height.
    // One pixel of every 4 x 4 is counted (a sixteenth of the reads and atomics; at 3456 x 2234 still about 480,000
    // pixels for 256 bins, so the shape is the same). A threadgroup of 16 x 16 threads counts 2 x 2 of them each, a
    // 128 x 128 block of the frame, in threadgroup memory, then adds its non-zero bins to the buffer: about 500 blocks at
    // 3456 x 2234.
    kernel void histogramCount(texture2d<float, access::read> frame [[texture(0)]],
                               device atomic_uint* bins [[buffer(0)]], constant HistogramCountP& p [[buffer(1)]],
                               uint2 group [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]],
                               uint li [[thread_index_in_threadgroup]])
    {
        threadgroup atomic_uint local[1024];
        for (uint i = li; i < 1024; i += 256) atomic_store_explicit(&local[i], 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int2 base = p.rect.xy + int2(group) * \(histogramBlock) + int2(tid) * 4;
        for (int j = 0; j < \(histogramPerThread); j++) {
            for (int i = 0; i < \(histogramPerThread); i++) {
                int2 q = base + int2(i * 64, j * 64);
                if (q.x >= p.rect.z || q.y >= p.rect.w) continue;
                float3 v = frame.read(uint2(q)).rgb;
                float3 e = p.encoded != 0 ? v : enc3(clamp(v / p.white, 0.0f, 1.0f));
                uint3 b = uint3(min(e * 256.0f, 255.0f));
                uint l = uint(min(dot(e, LUMA) * 256.0f, 255.0f));
                atomic_fetch_add_explicit(&local[b.x], 1u, memory_order_relaxed);
                atomic_fetch_add_explicit(&local[256 + b.y], 1u, memory_order_relaxed);
                atomic_fetch_add_explicit(&local[512 + b.z], 1u, memory_order_relaxed);
                atomic_fetch_add_explicit(&local[768 + l], 1u, memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = li; i < 1024; i += 256) {
            uint v = atomic_load_explicit(&local[i], memory_order_relaxed);
            if (v != 0u) atomic_fetch_add_explicit(&bins[i], v, memory_order_relaxed);
        }
    }

    // One threadgroup of 256 threads: the tallest bin but the two ends (where clipped pixels pile up and would flatten
    // the rest), or the tallest of all when only the ends hold pixels.
    kernel void histogramScale(device uint* bins [[buffer(0)]], uint i [[thread_index_in_threadgroup]])
    {
        threadgroup uint inner[256], all[256];
        uint v = max(max(bins[i], bins[256 + i]), max(bins[512 + i], bins[768 + i]));
        inner[i] = (i > 0 && i < 255) ? v : 0u;
        all[i] = v;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint s = 128; s > 0; s >>= 1) {
            if (i < s) { inner[i] = max(inner[i], inner[i + s]); all[i] = max(all[i], all[i + s]); }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (i == 0) bins[1024] = max(inner[0] != 0u ? inner[0] : all[0], 1u);
    }

    // ---------------- the frame to the drawable ----------------
    struct InspectP {
        float4 imageRect;      // the image in drawable pixels (x0, y0, x1, y1): overlays only inside it
        float2 peakLo, peakHi; // the centres of the image's first and last pixels (peaking reads within them)
        float gain;            // the exposure boost, 2^stops (1: none)
        int clipping;          // 1: clipped highlights red, clipped shadows blue
        int peaking;           // 1: sharp edges green
        int encoded;           // 1: the frame and the drawable hold encoded, dithered 8-bit values (SDR); 0: linear
        float ditherAmp;       // the dither of a pixel the boost changes (SDR: +-1 LSB)
        float peakThreshold;   // lightness step per pixel (Sobel / 4) from which an edge is painted
        float white;           // a linear frame's top: SDR white, or the EDR headroom with an HDR image
        float pad0;
    };
    struct VOut { float4 position [[position]]; };
    vertex VOut inspectVS(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        VOut o; o.position = float4(p * 2.0f - 1.0f, 0.0f, 1.0f); return o;
    }
    // Clipped: a channel at the frame's white (255 of 8 bits; with an HDR image the headroom) or all three at its black
    // (0), before the boost, so that the marks are the photo's as shown, not the boost's.
    constant float CLIP_HI = 0.99568f;     // linear of 254.5 / 255
    constant float CLIP_LO = 0.000152f;    // linear of 0.5 / 255
    constexpr sampler bilinear(coord::pixel, filter::linear, address::clamp_to_edge);
    fragment half4 inspectFS(VOut in [[stage_in]], texture2d<half> frame [[texture(0)]], constant InspectP& p [[buffer(0)]],
                             constant half* boosted [[buffer(1)]])
    {
        float2 frag = in.position.xy;
        bool encoded = p.encoded != 0;
        half3 v = frame.read(uint2(frag)).rgb;
        bool inside = frag.x > p.imageRect.x && frag.y > p.imageRect.y && frag.x < p.imageRect.z && frag.y < p.imageRect.w;
        if (!inside) return half4(v, 1.0h);
        if (p.peaking != 0) {
            // Sobel from four bilinear reads, each the mean of the 2 x 2 pixels around one of the pixel's corners: (right
            // pair - left pair) and (bottom pair - top pair) of them are Sobel's gradients / 4, from four reads instead of
            // nine. Their centres stay within the image's pixels: its own edge against the background is not an edge of
            // the photo.
            half white = half(p.white);
            half a = lightness(frame.sample(bilinear, clamp(frag + float2(-0.5f, -0.5f), p.peakLo, p.peakHi)).rgb, encoded, white);
            half b = lightness(frame.sample(bilinear, clamp(frag + float2(0.5f, -0.5f), p.peakLo, p.peakHi)).rgb, encoded, white);
            half d = lightness(frame.sample(bilinear, clamp(frag + float2(-0.5f, 0.5f), p.peakLo, p.peakHi)).rgb, encoded, white);
            half e = lightness(frame.sample(bilinear, clamp(frag + float2(0.5f, 0.5f), p.peakLo, p.peakHi)).rgb, encoded, white);
            if (length(half2((b + e) - (a + d), (d + e) - (a + b))) >= half(p.peakThreshold)) return half4(0.0h, 1.0h, 0.0h, 1.0h);
        }
        if (p.clipping != 0) {
            float top = float(max3(v.r, v.g, v.b));
            if (top >= (encoded ? 254.5f / 255.0f : CLIP_HI * p.white)) return half4(1.0h, 0.0h, 0.0h, 1.0h);
            if (top <= (encoded ? 0.5f / 255.0f : CLIP_LO)) return half4(0.0h, 0.0h, 1.0h, 1.0h);
        }
        if (p.gain == 1.0f) return half4(v, 1.0h);
        // The boost, in linear light. An encoded frame's 8-bit values index `boosted`: each one decoded, brightened and
        // encoded again (the renderer's table for this gain), then dithered.
        if (!encoded) return half4(half3(float3(v) * p.gain), 1.0h);
        uint3 k = uint3(float3(v) * 255.0f + 0.5f);
        float3 rgb = float3(boosted[k.r], boosted[k.g], boosted[k.b]);
        rgb += (hash12(frag) + hash12(frag + 17.13f) - 1.0f) * p.ditherAmp;   // TPDF +-1 LSB, as the present pass
        return half4(half3(rgb), 1.0h);
    }

    // ---------------- the histogram's box ----------------
    struct HistogramP {
        float4 rect;           // the box in drawable pixels (x0, y0, x1, y1)
        float2 viewport;       // the drawable's size in pixels
        float radius;          // corner radius in pixels
        float boxAlpha;
        float inset;           // the plot's inset from the box's edges, in pixels
        int encode;            // 1: colours in the drawable's encoding (SDR); 0: linear (EDR)
        float pad0, pad1;
    };
    vertex VOut histogramVS(uint vid [[vertex_id]], constant HistogramP& o [[buffer(0)]]) {
        float2 corner = float2(float(vid & 1), float(vid >> 1));   // triangle strip
        float2 p = mix(o.rect.xy, o.rect.zw, corner);
        VOut out; out.position = float4(p.x / o.viewport.x * 2.0f - 1.0f, 1.0f - p.y / o.viewport.y * 2.0f, 0.0f, 1.0f);
        return out;
    }
    // R, G and B as filled areas that add up where they overlap (white where all three are), luma as gray behind them,
    // over a black box with rounded corners; premultiplied, blended over the frame as the HUD's boxes are.
    fragment float4 histogramFS(VOut in [[stage_in]], constant HistogramP& o [[buffer(0)]], device const uint* bins [[buffer(1)]])
    {
        float2 size = o.rect.zw - o.rect.xy;
        float2 p = in.position.xy - o.rect.xy;
        float2 k = abs(p - size * 0.5f) - (size * 0.5f - o.radius);
        float d = length(max(k, 0.0f)) + min(max(k.x, k.y), 0.0f) - o.radius;
        float box = clamp(0.5f - d, 0.0f, 1.0f);
        float2 plot = size - 2.0f * o.inset;
        float2 q = (p - o.inset) / plot;                            // 0...1 across the plot, y down
        if (any(q < 0.0f) || any(q >= 1.0f)) return float4(0.0f, 0.0f, 0.0f, box * o.boxAlpha);
        uint b = min(uint(q.x * 256.0f), 255u);
        float h = 1.0f - q.y;                                       // height above the plot's bottom
        float scale = 1.0f / float(bins[1024]);
        float3 n = float3(float(bins[b]), float(bins[256 + b]), float(bins[512 + b])) * scale;
        float l = float(bins[768 + b]) * scale;
        float3 on = select(float3(0.0f), float3(1.0f), h <= n);
        float3 c = on * 0.85f;
        float a = max3(on.r, on.g, on.b);
        if (a == 0.0f && h <= l) { c = float3(0.35f); a = 1.0f; }
        if (o.encode == 0) c = dec3(c);
        return float4(c * box, box * mix(o.boxAlpha, 1.0f, a));
    }
    """
}
