// MSL source of the inspection overlays (#116): a library of its own, compiled the first time an overlay is turned on
// (`RenderContext.prepareInspection`), so that launch compiles exactly what it compiled before and nothing of it runs
// while every overlay is off.
//
// While one is on, the present pass draws the frame into a linear float texture (`frame`: linear Display P3, the
// background composited, what the drawable would show before its encoding), and these passes read it:
//   * `histogramCount` / `histogramScale`: 256 bins of R, G, B and luma of the frame's encoded values inside the
//     image's rectangle (never the background around it), and the height they are drawn to, all on the GPU;
//   * `inspectFS`: the frame to the drawable with the exposure boost, focus peaking and clipping painted in, and the
//     drawable's encoding and dither (the present pass's own, unchanged);
//   * `histogramFS`: the histogram's box over it, blended like the HUD's boxes, which are drawn after it.
// Everything is computed from the displayed image (the frame on screen at its zoom), never from the file.
enum InspectShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    inline float3 enc3(float3 x) { float3 a = fabs(x); float3 e = select(1.055f * pow(a, 1.0f / 2.4f) - 0.055f, 12.92f * a, a <= 0.0031308f); return copysign(e, x); }
    inline float3 dec3(float3 e) { return select(pow((e + 0.055f) / 1.055f, 2.4f), e / 12.92f, e <= 0.04045f); }
    inline float hash12(float2 p) { float3 p3 = fract(float3(p.xyx) * 0.1031f); p3 += dot(p3, p3.yzx + 33.33f); return fract((p3.x + p3.y) * p3.z); }
    // Luma of encoded Display P3 (its primaries' Y), as a histogram and the eye weigh it.
    constant float3 LUMA = float3(0.2290f, 0.6917f, 0.0793f);
    // Focus peaking's lightness: the square root of linear luminance, close to the encoded curve at one square root per
    // pixel instead of three powers (it reads nine pixels per pixel).
    inline float lightness(float3 lin) { return sqrt(clamp(dot(lin, LUMA), 0.0f, 1.0f)); }

    // ---------------- histogram ----------------
    // bins[0..255] R, [256..511] G, [512..767] B, [768..1023] luma; bins[1024]: the count drawn at the box's full height.
    // One pixel of every 2 x 2 is counted (a quarter of the reads and atomics; the shape is the same). A threadgroup of
    // 16 x 16 threads counts 4 x 4 of them each, a 128 x 128 block of the frame, in threadgroup memory, then adds its
    // non-zero bins to the buffer: about 500 blocks at 3456 x 2234.
    kernel void histogramCount(texture2d<float, access::read> frame [[texture(0)]],
                               device atomic_uint* bins [[buffer(0)]], constant int4& rect [[buffer(1)]],
                               uint2 group [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]],
                               uint li [[thread_index_in_threadgroup]])
    {
        threadgroup atomic_uint local[1024];
        for (uint i = li; i < 1024; i += 256) atomic_store_explicit(&local[i], 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int2 base = rect.xy + int2(group) * 128 + int2(tid) * 2;
        for (int j = 0; j < 4; j++) {
            for (int i = 0; i < 4; i++) {
                int2 p = base + int2(i * 32, j * 32);
                if (p.x >= rect.z || p.y >= rect.w) continue;
                float3 e = enc3(clamp(frame.read(uint2(p)).rgb, 0.0f, 1.0f));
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
        float gain;            // the exposure boost, 2^stops (1: none)
        int clipping;          // 1: clipped highlights red, clipped shadows blue
        int peaking;           // 1: sharp edges green
        int encode;            // 1: sRGB-curve encode + dither (8-bit drawable); 0: linear (EDR / float)
        float ditherAmp;
        float peakThreshold;   // lightness step per pixel (Sobel / 4) from which an edge is painted
        float pad0, pad1;
    };
    struct VOut { float4 position [[position]]; };
    vertex VOut inspectVS(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        VOut o; o.position = float4(p * 2.0f - 1.0f, 0.0f, 1.0f); return o;
    }
    // Clipped: a channel at the drawable's white (255 of 8 bits) or all three at its black (0), before the boost, so
    // that the marks are the photo's as shown, not the boost's.
    constant float CLIP_HI = 0.99568f;     // linear of 254.5 / 255
    constant float CLIP_LO = 0.000152f;    // linear of 0.5 / 255
    fragment float4 inspectFS(VOut in [[stage_in]], texture2d<float, access::read> frame [[texture(0)]],
                              constant InspectP& p [[buffer(0)]])
    {
        float2 frag = in.position.xy;
        int2 px = int2(floor(frag));
        float3 lin = frame.read(uint2(px)).rgb;
        float3 shown = lin * p.gain;
        bool inside = frag.x > p.imageRect.x && frag.y > p.imageRect.y && frag.x < p.imageRect.z && frag.y < p.imageRect.w;
        if (inside) {
            if (p.peaking != 0) {
                // Neighbours within the image's pixels: its own edge against the background is not an edge of the photo.
                int2 lo = int2(floor(p.imageRect.xy - 0.5f)) + 1;
                int2 hi = min(int2(ceil(p.imageRect.zw - 0.5f)), int2(frame.get_width(), frame.get_height())) - 1;
                float l[9];
                for (int j = 0; j < 3; j++)
                    for (int i = 0; i < 3; i++)
                        l[j * 3 + i] = lightness(frame.read(uint2(clamp(px + int2(i - 1, j - 1), max(lo, int2(0)), hi))).rgb);
                float gx = (l[2] + 2.0f * l[5] + l[8]) - (l[0] + 2.0f * l[3] + l[6]);
                float gy = (l[6] + 2.0f * l[7] + l[8]) - (l[0] + 2.0f * l[1] + l[2]);
                if (length(float2(gx, gy)) * 0.25f >= p.peakThreshold) shown = float3(0.0f, 1.0f, 0.0f);
            }
            if (p.clipping != 0) {
                if (max3(lin.r, lin.g, lin.b) >= CLIP_HI) shown = float3(1.0f, 0.0f, 0.0f);
                else if (max3(lin.r, lin.g, lin.b) <= CLIP_LO) shown = float3(0.0f, 0.0f, 1.0f);
            }
        }
        if (p.encode != 0) {
            float3 rgb = enc3(clamp(shown, 0.0f, 1.0f));
            rgb += (hash12(frag) + hash12(frag + 17.13f) - 1.0f) * p.ditherAmp;   // TPDF +-1 LSB, as the present pass
            return float4(rgb, 1.0f);
        }
        return float4(shown, 1.0f);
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
