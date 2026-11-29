#import <Cocoa/Cocoa.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>
#import "smooth.h"

static const NSInteger kProcessWidth = 1280, kProcessHeight = 720;
static const NSInteger kFullWidth = 1920, kFullHeight = 1080;
// Warm-up calls run back to back, which an M2 Pro does in 14 ms against 20 ms at one call per frame.
static const double kFullCallLimit = 0.025;
static const OSType kProcessFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
static const double kRepeatRatio = 0.3;
static const NSInteger kFlowWidth = 480, kFlowHeight = 270;
static const double kLeadMargin = 0.0025;

static double HostNow(void) { return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())); }
static CMTime HostTime(double seconds) { return CMTimeMakeWithSeconds(seconds, 1000000000); }

static CVPixelBufferPoolRef NewPool(NSDictionary *base, OSType format, size_t width, size_t height) {
    NSMutableDictionary *attributes = [base mutableCopy] ?: [NSMutableDictionary dictionary];
    attributes[(id)kCVPixelBufferWidthKey] = @(width);
    attributes[(id)kCVPixelBufferHeightKey] = @(height);
    attributes[(id)kCVPixelBufferPixelFormatTypeKey] = @(format);
    attributes[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    attributes[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, &pool);
    return pool;
}

static NSString *const kShaders = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Out { float4 position [[position]]; float2 uv; };\n"
    "vertex Out fullscreen(uint id [[vertex_id]]) {\n"
    "    float2 p = float2((id << 1) & 2, id & 2);\n"
    "    Out o; o.position = float4(p * 2.0 - 1.0, 0, 1); o.uv = float2(p.x, 1.0 - p.y); return o;\n"
    "}\n"
    "constexpr sampler smooth(address::clamp_to_edge, filter::linear);\n"
    "constexpr sampler exact(address::clamp_to_edge, filter::nearest);\n"
    // --- Output: colour conversion, sharpening and grain. `values` is (range or strength, grain, seed, grain cells a pixel).
    "static float hash(float2 p, float seed) {\n"
    "    float3 q = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973) + seed);\n"
    "    q += dot(q, q.yzx + 33.33);\n"
    "    return fract((q.x + q.y) * q.z);\n"
    "}\n"
    // Fine noise that changes every frame reads as texture: it hides the smoothness of the compressed stream and the
    // difference in detail between real and generated frames. One cell a source pixel, strongest in the midtones.
    "static float3 grain(float3 color, float2 position, float4 values) {\n"
    "    if (values.y <= 0.0) return color;\n"
    "    float2 p = position * values.w, cell = floor(p), part = p - cell;\n"
    "    part = part * part * (3.0 - 2.0 * part);\n"
    "    float noise = mix(mix(hash(cell, values.z), hash(cell + float2(1, 0), values.z), part.x),\n"
    "                      mix(hash(cell + float2(0, 1), values.z), hash(cell + float2(1, 1), values.z), part.x), part.y) - 0.5;\n"
    "    float level = dot(color, float3(0.2126, 0.7152, 0.0722));\n"
    "    return saturate(color + noise * values.y * (0.3 + 2.8 * level * (1.0 - level)));\n"
    "}\n"
    // The stream's dark gradients come as bands one level apart. Where four points 12 pixels away all sit within 1.6
    // levels of this one it is such a gradient, not texture: take their mean, with noise so 8 bits can hold it.
    "static float flatten(texture2d<float> luma, float2 uv, float center, float2 position, float seed) {\n"
    "    float turn = hash(position, seed) * 1.5708;\n"
    "    float2 along = float2(cos(turn), sin(turn)) * 12.0, across = float2(-along.y, along.x);\n"
    "    float2 texel = 1.0 / float2(luma.get_width(), luma.get_height());\n"
    "    float4 taps = float4(luma.sample(exact, uv + along * texel).r, luma.sample(exact, uv - along * texel).r,\n"
    "                         luma.sample(exact, uv + across * texel).r, luma.sample(exact, uv - across * texel).r);\n"
    "    if (any(abs(taps - center) > 1.6 / 255.0)) return center;\n"
    "    return (center + taps.x + taps.y + taps.z + taps.w) * 0.2 + (hash(position + 17.0, seed) - 0.5) / 255.0;\n"
    "}\n"
    // The stream's colour samples sit on even luma columns, between two rows. Each of the four around a pixel counts
    // by its distance and by how close the luma there is to the pixel's own, so colour stops at a luma edge.
    "static float2 tint(texture2d<float> luma, texture2d<float> chroma, float2 uv, float y) {\n"
    "    float2 size = float2(chroma.get_width(), chroma.get_height());\n"
    "    float2 place = uv * size - float2(0.25, 0.5), base = floor(place), part = place - base;\n"
    "    float2 total = float2(0.0);\n"
    "    float weights = 0.0;\n"
    "    for (int index = 0; index < 4; index++) {\n"
    "        float2 step = float2(index & 1, index >> 1), at = base + step;\n"
    "        float guide = luma.sample(smooth, (at * 2.0 + float2(0.5, 1.0)) / (size * 2.0)).r - y;\n"
    "        float2 near = mix(1.0 - part, part, step);\n"
    "        float weight = near.x * near.y * 0.000984 / (0.000984 + guide * guide) + 1e-6;\n"
    "        total += chroma.read(uint2(clamp(at, float2(0.0), size - 1.0))).rg * weight;\n"
    "        weights += weight;\n"
    "    }\n"
    "    return total / weights - 0.5;\n"
    "}\n"
    "static float4 convert(float y, float2 c, float2 position, float4 values) {\n"
    "    if (values.x < 0.5) { y = (y - 16.0 / 255.0) * (255.0 / 219.0); c *= 255.0 / 224.0; }\n"
    "    return float4(grain(float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x), position, values), 1.0);\n"
    "}\n"
    "fragment float4 ycbcr(Out in [[stage_in]], texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]],\n"
    "                      constant float4 &values [[buffer(0)]]) {\n"
    "    float y = luma.sample(smooth, in.uv).r;\n"
    "    return convert(flatten(luma, in.uv, y, in.position.xy, values.z), tint(luma, chroma, in.uv, y), in.position.xy, values);\n"
    "}\n"
    "fragment float4 ycbcrBanded(Out in [[stage_in]], texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]],\n"
    "                            constant float4 &values [[buffer(0)]]) {\n"
    "    float y = luma.sample(smooth, in.uv).r;\n"
    "    return convert(y, tint(luma, chroma, in.uv, y), in.position.xy, values);\n"
    "}\n"
    // The decoded frame with nothing done to it, for the comparison view.
    "fragment float4 ycbcrPlain(Out in [[stage_in]], texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]],\n"
    "                           constant float4 &values [[buffer(0)]]) {\n"
    "    float2 c = chroma.sample(smooth, in.uv + float2(0.25 / chroma.get_width(), 0.0)).rg - 0.5;\n"
    "    return convert(luma.sample(smooth, in.uv).r, c, in.position.xy, values);\n"
    "}\n"
    // Contrast-adaptive sharpening (after AMD CAS): flat and already-contrasty pixels get less, so edges do not ring.
    "fragment float4 sharpen(Out in [[stage_in]], texture2d<float> image [[texture(0)]], constant float4 &values [[buffer(0)]]) {\n"
    "    uint2 p = uint2(in.position.xy), last = uint2(image.get_width() - 1, image.get_height() - 1);\n"
    "    float3 center = image.read(p).rgb;\n"
    "    float strength = values.x;\n"
    "    if (strength <= 0.0) return float4(grain(center, in.position.xy, values), 1.0);\n"
    "    float3 up = image.read(uint2(p.x, p.y > 0 ? p.y - 1 : 0)).rgb, down = image.read(uint2(p.x, min(p.y + 1, last.y))).rgb;\n"
    "    float3 left = image.read(uint2(p.x > 0 ? p.x - 1 : 0, p.y)).rgb, right = image.read(uint2(min(p.x + 1, last.x), p.y)).rgb;\n"
    "    float3 low = min(center, min(min(up, down), min(left, right)));\n"
    "    float3 high = max(center, max(max(up, down), max(left, right)));\n"
    "    float3 amount = sqrt(saturate(min(low, 1.0 - high) / max(high, 1e-4)));\n"
    "    float3 weight = amount * (-1.0 / mix(8.0, 5.0, strength));\n"
    "    return float4(grain(saturate(((up + down + left + right) * weight + center) / (1.0 + 4.0 * weight)), in.position.xy, values), 1.0);\n"
    "}\n"
    // The last stretch from MetalFX's 2x to a larger window: Catmull-Rom over 4x4 texels, taken as nine bilinear taps.
    // Core Animation's bilinear stretch of the drawable blurred the picture MetalFX and the sharpening had just made.
    "fragment float4 enlarge(Out in [[stage_in]], texture2d<float> image [[texture(0)]], constant float4 &values [[buffer(0)]]) {\n"
    "    float2 size = float2(image.get_width(), image.get_height());\n"
    "    float2 place = in.uv * size, center = floor(place - 0.5) + 0.5, f = place - center;\n"
    "    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);\n"
    "    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);\n"
    "    float2 w12 = w1 + w2, t0 = (center - 1.0) / size, t12 = (center + w2 / w12) / size, t3 = (center + 2.0) / size;\n"
    "    float3 color = (image.sample(smooth, float2(t0.x, t0.y)).rgb * w0.x + image.sample(smooth, float2(t12.x, t0.y)).rgb * w12.x\n"
    "                    + image.sample(smooth, float2(t3.x, t0.y)).rgb * w3.x) * w0.y\n"
    "                 + (image.sample(smooth, float2(t0.x, t12.y)).rgb * w0.x + image.sample(smooth, float2(t12.x, t12.y)).rgb * w12.x\n"
    "                    + image.sample(smooth, float2(t3.x, t12.y)).rgb * w3.x) * w12.y\n"
    "                 + (image.sample(smooth, float2(t0.x, t3.y)).rgb * w0.x + image.sample(smooth, float2(t12.x, t3.y)).rgb * w12.x\n"
    "                    + image.sample(smooth, float2(t3.x, t3.y)).rgb * w3.x) * w3.y;\n"
    "    return float4(grain(saturate(color), in.position.xy, values), 1.0);\n"
    "}\n"
    // --- Middle frames from optical flow.
    // A quarter-size copy: four bilinear taps average each 4x4 block.
    "fragment float4 shrink(Out in [[stage_in]], texture2d<float> image [[texture(0)]]) {\n"
    "    float2 texel = 1.0 / float2(image.get_width(), image.get_height());\n"
    "    return 0.25 * (image.sample(smooth, in.uv + texel * float2(-1, -1)) + image.sample(smooth, in.uv + texel * float2(1, -1))\n"
    "                 + image.sample(smooth, in.uv + texel * float2(-1, 1)) + image.sample(smooth, in.uv + texel * float2(1, 1)));\n"
    "}\n"
    // What a motion through this point costs: how unlike the two real frames are at its two ends over a 3x3 grid of
    // taps, plus up to 8 luma levels a tap for departing (by up to 8 pixels) from the flow measured here, less up to
    // 20 levels a tap for structure at both ends. Sky matches sky and a plain panel matches itself under almost any
    // motion; without the last two terms such matches punched holes in thin trunks and erased overlay icons.
    "static float price(texture2d<float> first, texture2d<float> second, float2 uv, float2 motion, float2 here, float2 there, float2 toPixels) {\n"
    "    float2 texel = 2.0 / float2(first.get_width(), first.get_height());\n"
    "    float before[9], after[9];\n"
    "    float unlike = 0.0, beforeMean = 0.0, afterMean = 0.0;\n"
    "    for (int i = 0; i < 9; i++) {\n"
    "        float2 at = uv + float2(i % 3 - 1, i / 3 - 1) * texel;\n"
    "        before[i] = first.sample(smooth, at - 0.5 * motion).r;\n"
    "        after[i] = second.sample(smooth, at + 0.5 * motion).r;\n"
    "        unlike += abs(before[i] - after[i]);\n"
    "        beforeMean += before[i] / 9.0;\n"
    "        afterMean += after[i] / 9.0;\n"
    "    }\n"
    "    float beforeStructure = 0.0, afterStructure = 0.0;\n"
    "    for (int i = 0; i < 9; i++) { beforeStructure += abs(before[i] - beforeMean) / 9.0; afterStructure += abs(after[i] - afterMean) / 9.0; }\n"
    "    float departure = min(distance(motion * toPixels, here * toPixels), distance(motion * toPixels, there * toPixels));\n"
    "    return unlike + 72.0 / 255.0 * min(departure, 8.0) / 8.0 - 4.5 * min(min(beforeStructure, afterStructure), 40.0 / 255.0);\n"
    "}\n"
    // The flow field is coarse and blends motions where a limb crosses the background, which doubled outlines. Each
    // point instead takes, from the motions of the nearby flow cells and no motion at all (overlays), the best match.
    "fragment float4 choose(Out in [[stage_in]], texture2d<float> first [[texture(0)]], texture2d<float> second [[texture(1)]],\n"
    "                       texture2d<float> forward [[texture(2)]], texture2d<float> backward [[texture(3)]],\n"
    "                       constant float &pixelsPerCell [[buffer(0)]]) {\n"
    "    float2 cell = 1.0 / float2(forward.get_width(), forward.get_height());\n"
    "    float2 here = forward.sample(smooth, in.uv).rg * cell, there = -backward.sample(smooth, in.uv).rg * cell;\n"
    "    float2 toPixels = pixelsPerCell / cell;\n"
    "    float2 best = here;\n"
    "    float bestError = price(first, second, in.uv, best, here, there, toPixels);\n"
    "    float error = price(first, second, in.uv, there, here, there, toPixels);\n"
    "    if (error < bestError) { bestError = error; best = there; }\n"
    "    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) for (int side = 0; side < 2; side++) {\n"
    "        float2 at = in.uv + float2(x, y) * cell;\n"
    "        float2 motion = side == 0 ? forward.sample(exact, at).rg * cell : -backward.sample(exact, at).rg * cell;\n"
    "        error = price(first, second, in.uv, motion, here, there, toPixels);\n"
    "        if (error < bestError) { bestError = error; best = motion; }\n"
    "    }\n"
    // A near, thin object moves a few pixels differently from every flow cell around it (a trunk 80 pixels against
    // 88 for what is behind it), and off by that much it does not match itself. Nudging the best motion by 6 and
    // then 3 pixels finds it before "no motion" is tried.
    "    for (int round = 0; round < 2; round++) {\n"
    "        float2 from = best;\n"
    "        float reach = round == 0 ? 6.0 : 3.0;\n"
    "        for (int i = 0; i < 4; i++) {\n"
    "            float2 motion = from + (i < 2 ? float2(i == 0 ? reach : -reach, 0.0) : float2(0.0, i == 2 ? reach : -reach)) / toPixels;\n"
    "            error = price(first, second, in.uv, motion, here, there, toPixels);\n"
    "            if (error < bestError) { bestError = error; best = motion; }\n"
    "        }\n"
    "    }\n"
    "    error = price(first, second, in.uv, float2(0.0), here, there, toPixels);\n"
    "    if (error < bestError) { bestError = error; best = float2(0.0); }\n"
    "    return float4(best, bestError, 1.0);\n"
    "}\n"
    // Removes stray choices by taking the most central of the 3x3 motions around a point. An average would invent
    // motions between a limb's and the background's, and pixels moved by those drew thin lines around the character.
    "fragment float4 settle(Out in [[stage_in]], texture2d<float> motion [[texture(0)]]) {\n"
    "    float2 texel = 1.0 / float2(motion.get_width(), motion.get_height());\n"
    "    float2 around[9];\n"
    "    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) around[(y + 1) * 3 + x + 1] = motion.sample(exact, in.uv + float2(x, y) * texel).rg;\n"
    "    float2 best = around[4];\n"
    "    float bestCost = 1e9;\n"
    "    for (int i = 0; i < 9; i++) {\n"
    "        float cost = 0.0;\n"
    "        for (int j = 0; j < 9; j++) cost += distance(around[i], around[j]);\n"
    "        if (cost < bestCost) { bestCost = cost; best = around[i]; }\n"
    "    }\n"
    "    float cost = 0.0;\n"
    "    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) cost += motion.sample(exact, in.uv + float2(x, y) * texel).b / 25.0;\n"
    "    return float4(best, cost, 1.0);\n"
    "}\n"
    // Beside a fast-moving outline only one real frame shows what is there, no motion matches, and the pixels brought
    // in came out as hard fragments. The interpolation network is soft everywhere but coherent there, so the two are
    // compared at coarse scale (3x3 quarter-size points) and the network's picture is used where they differ.
    "static float4 native(float4 value, float range) {\n"
    "    if (range > 1.5) return (value - 0.5) * (255.0 / 224.0) + 0.5;\n"
    "    if (range > 0.5) return (value - 16.0 / 255.0) * (255.0 / 219.0);\n"
    "    return value;\n"
    "}\n"
    "fragment float4 differ(Out in [[stage_in]], texture2d<float> crisp [[texture(0)]], texture2d<float> rough [[texture(1)]],\n"
    "                       constant float &range [[buffer(0)]]) {\n"
    "    float2 texel = 1.0 / float2(crisp.get_width(), crisp.get_height());\n"
    "    float ours = 0.0, theirs = 0.0;\n"
    "    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {\n"
    "        ours += crisp.sample(smooth, in.uv + float2(x, y) * texel).r;\n"
    "        theirs += native(rough.sample(smooth, in.uv + float2(x, y) * texel), range).r;\n"
    "    }\n"
    "    return float4(abs(ours - theirs) / 9.0);\n"
    "}\n"
    // The network's picture takes over between 8 and 20 luma levels of coarse difference, or where the chosen motion
    // cost between 6 and 16 levels a tap.
    "fragment float4 finish(Out in [[stage_in]], texture2d<float> crisp [[texture(0)]], texture2d<float> rough [[texture(1)]],\n"
    "                       texture2d<float> chosen [[texture(2)]], texture2d<float> apart [[texture(3)]],\n"
    "                       constant float &range [[buffer(0)]]) {\n"
    "    float4 sharp = crisp.sample(smooth, in.uv);\n"
    "    float2 texel = 1.0 / float2(apart.get_width(), apart.get_height());\n"
    "    float difference = 0.0;\n"
    "    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) difference += apart.sample(smooth, in.uv + float2(x, y) * texel).r / 9.0;\n"
    "    float doubt = max(saturate((chosen.sample(smooth, in.uv).b * 255.0 / 9.0 - 6.0) / 10.0), saturate((difference * 255.0 - 8.0) / 12.0));\n"
    "    if (doubt <= 0.0) return sharp;\n"
    "    return mix(sharp, native(rough.sample(smooth, in.uv), range), doubt);\n"
    "}\n"
    "static float2 pick(texture2d<float> chosen, texture2d<float> firstLuma, texture2d<float> secondLuma, float2 uv, float2 toPixels) {\n"
    // Blends the motion between the four chosen points around this pixel only where they agree within 2 pixels. Where
    // they do not, the nearest point's motion left 4-pixel steps along outlines, so the pixel takes whichever of the
    // four matches the two real frames best around it, at full size.
    "    float2 size = float2(chosen.get_width(), chosen.get_height());\n"
    "    float2 place = uv * size - 0.5, corner = floor(place), part = place - corner;\n"
    "    float2 limit = size - 1.0;\n"
    "    float2 m00 = chosen.read(uint2(clamp(corner, float2(0.0), limit))).rg, m10 = chosen.read(uint2(clamp(corner + float2(1, 0), float2(0.0), limit))).rg;\n"
    "    float2 m01 = chosen.read(uint2(clamp(corner + float2(0, 1), float2(0.0), limit))).rg, m11 = chosen.read(uint2(clamp(corner + float2(1, 1), float2(0.0), limit))).rg;\n"
    "    float2 motion = part.y < 0.5 ? (part.x < 0.5 ? m00 : m10) : (part.x < 0.5 ? m01 : m11);\n"
    "    float spread = max(max(distance(m00 * toPixels, motion * toPixels), distance(m10 * toPixels, motion * toPixels)),\n"
    "                       max(distance(m01 * toPixels, motion * toPixels), distance(m11 * toPixels, motion * toPixels)));\n"
    "    if (spread < 2.0) {\n"
    "        motion = mix(mix(m00, m10, part.x), mix(m01, m11, part.x), part.y);\n"
    "    } else {\n"
    "        float2 nearest = motion, options[4] = {m00, m10, m01, m11};\n"
    "        float2 texel = 1.0 / float2(firstLuma.get_width(), firstLuma.get_height());\n"
    "        float bestError = 1e9;\n"
    "        for (int i = 0; i < 4; i++) {\n"
    "            float error = all(options[i] == nearest) ? 0.0 : 9.0 / 255.0;\n"
    "            for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {\n"
    "                float2 at = uv + float2(x, y) * texel;\n"
    "                error += abs(firstLuma.sample(smooth, at - 0.5 * options[i]).r - secondLuma.sample(smooth, at + 0.5 * options[i]).r);\n"
    "            }\n"
    "            if (error < bestError) { bestError = error; motion = options[i]; }\n"
    "        }\n"
    "    }\n"
    "    return motion;\n"
    "}\n"
    "fragment float4 warp(Out in [[stage_in]], texture2d<float> first [[texture(0)]], texture2d<float> second [[texture(1)]],\n"
    "                     texture2d<float> chosen [[texture(2)]], texture2d<float> forward [[texture(3)]],\n"
    "                     texture2d<float> backward [[texture(4)]], texture2d<float> firstLuma [[texture(5)]],\n"
    "                     texture2d<float> secondLuma [[texture(6)]], constant float &pixelsPerCell [[buffer(0)]]) {\n"
    "    float2 cell = 1.0 / float2(forward.get_width(), forward.get_height());\n"
    "    float2 motion = pick(chosen, firstLuma, secondLuma, in.uv, pixelsPerCell / cell);\n"
    // The stream's outermost pixels are a dark rim, not scene: it stays where it is, and is not carried inward.
    "    float2 rim = 2.0 / float2(firstLuma.get_width(), firstLuma.get_height());\n"
    "    if (any(in.uv < rim) || any(in.uv > 1.0 - rim)) motion = float2(0.0);\n"
    "    float2 fromFirst = in.uv - 0.5 * motion, fromSecond = in.uv + 0.5 * motion;\n"
    // A source whose own flow disagrees with the motion is hidden or new in that frame, so the other one counts more.
    "    float2 firstError = (forward.sample(smooth, fromFirst).rg * cell - motion) / cell * pixelsPerCell;\n"
    "    float2 secondError = (-backward.sample(smooth, fromSecond).rg * cell - motion) / cell * pixelsPerCell;\n"
    "    float firstWeight = 1.0 / (1.0 + 0.1 * dot(firstError, firstError)), secondWeight = 1.0 / (1.0 + 0.1 * dot(secondError, secondError));\n"
    "    if (any(motion != float2(0.0))) {\n"
    "        if (any(fromFirst < rim) || any(fromFirst > 1.0 - rim)) firstWeight *= 0.001;\n"
    "        if (any(fromSecond < rim) || any(fromSecond > 1.0 - rim)) secondWeight *= 0.001;\n"
    "    }\n"
    "    return (firstWeight * first.sample(smooth, fromFirst) + secondWeight * second.sample(smooth, fromSecond)) / (firstWeight + secondWeight);\n"
    "}\n"
    // The frame half a step after the second one, with no later frame to go by: the second frame's pixels carried on
    // along the pair's motion. The motion kept at a point is the one through the pair's middle, a whole motion back.
    "fragment float4 ahead(Out in [[stage_in]], texture2d<float> first [[texture(0)]], texture2d<float> second [[texture(1)]],\n"
    "                      texture2d<float> chosen [[texture(2)]], texture2d<float> forward [[texture(3)]],\n"
    "                      texture2d<float> backward [[texture(4)]], texture2d<float> firstLuma [[texture(5)]],\n"
    "                      texture2d<float> secondLuma [[texture(6)]], constant float &pixelsPerCell [[buffer(0)]]) {\n"
    "    float2 rim = 2.0 / float2(firstLuma.get_width(), firstLuma.get_height());\n"
    "    if (any(in.uv < rim) || any(in.uv > 1.0 - rim)) return second.sample(smooth, in.uv);\n"
    // Read blended, not picked per pixel as the warp does: with no network picture to cover them, the picks left
    // hard fragments along moving outlines, and the blend leaves a soft stretch instead.
    "    float2 motion = chosen.sample(smooth, in.uv).rg;\n"
    "    for (int round = 0; round < 3; round++) motion = chosen.sample(smooth, in.uv - motion).rg;\n"
    "    return second.sample(smooth, clamp(in.uv - 0.5 * motion, rim, 1.0 - rim));\n"
    "}\n";

@interface Smoother : NSObject
- (void)submit:(CVPixelBufferRef)frame;
- (void)hide;
@end

@implementation Smoother {
    dispatch_queue_t _queue;
    BOOL _debug, _debugDiff, _prepared;
    int _failed;

    VTFrameProcessor *_processor;
    CVPixelBufferPoolRef _middlePool;
    CVPixelBufferPoolRef _fullPool;
    VTFrameProcessor *_scaler;
    CVPixelBufferPoolRef _scaledPool;
    VTPixelTransferSessionRef _transfer;

    VTFrameProcessor *_flow;
    CVPixelBufferPoolRef _flowInputPool, _flowFieldPool, _warpPool;
    CVPixelBufferRef _previousFlowInput, _currentFlowInput;
    id<MTLRenderPipelineState> _shrinkPipeline, _choosePipeline, _settlePipeline, _warpLumaPipeline, _warpChromaPipeline;
    id<MTLRenderPipelineState> _aheadLumaPipeline, _aheadChromaPipeline;
    id<MTLRenderPipelineState> _finishLumaPipeline, _finishChromaPipeline, _differPipeline;
    id<MTLTexture> _quarterFirst, _quarterSecond, _chosen, _settled, _crispLuma, _crispChroma, _quarterCrisp, _quarterRough, _apart;
    CVPixelBufferPoolRef _smallPool;

    id<MTLDevice> _device;
    id<MTLCommandQueue> _commands;
    id<MTLLibrary> _library;
    CVMetalTextureCacheRef _textures, _presentTextures;
    id<MTLRenderPipelineState> _presentPipeline, _plainPipeline, _sharpenPipeline, _enlargePipeline;
    CAMetalLayer *_layer;
    NSObject *_presentLock;
    id<MTLFXSpatialScaler> _upscaler;
    id<MTLTexture> _converted, _upscaled, _sharpened;
    BOOL _upscale, _deband, _compare, _predict;
    CVPixelBufferRef _compareReal;
    NSArray<NSString *> *_compareNames;
    NSArray<CATextLayer *> *_compareLabels;
    float _sharpen, _grain, _grainSeed;
    size_t _viewPixelWidth, _viewPixelHeight;
    double _presentSum;
    int _presentCount;

    NSWindow *_host;
    NSPanel *_child;
    BOOL _attached, _hidden;

    NSMutableArray *_pending;
    int _shown, _missed, _dropped, _shifts, _lastOffset, _lateRun, _resynced;
    BOOL _resync;
    int _glass[4];
    double _slotVsync, _period;
    // How long before a refresh a frame has to be committed to make it: its GPU work, measured, plus a margin.
    double _lead;
    // The slowest recent generated frame, from arrival to ready, coming down slowly.
    double _makeTime;
    // The least time to spare before its refresh among the last real frames shown in predicting, and how many they are.
    double _spare;
    int _spareCount;
    BOOL _slotFilled;

    CVPixelBufferRef _previousFrame, _previousNative;
    double _previousTime;
    uint8_t *_previousSamples;
    size_t _sampleCount;
    int _repeatsInRow;
    double _lastNewMean, _lastRepeatMean, _lastNewTime, _motionLevel;
    BOOL _sceneCut;
    CVPixelBufferRef _restFrame, _restNative;
    double _restTime;
    NSUInteger _generation;

    double _sourceInterval, _lastTarget;

    NSString *_dumpDirectory;
    dispatch_queue_t _dumpQueue;
    int _dumpCount, _dumpCandidates;
    double _lastMean;

    double _statsStart, _interpSum, _scaleSum, _delaySum;
    int _received, _unique, _interpolated, _scaled, _cuts, _holds, _skipped, _delayCount;
}

- (instancetype)init {
    self = [super init];
    _queue = dispatch_queue_create("smooth.frames", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    _presentLock = [NSObject new];
    _pending = [NSMutableArray array];
    _period = 1.0 / 60.0;
    _sourceInterval = 1.0 / 30.0;
    _lead = 0.013;
    _makeTime = 0.018;
    _debug = getenv("SMOOTH_DEBUG") != NULL;
    _debugDiff = getenv("SMOOTH_DIFF") != NULL;
    _upscale = !getenv("SMOOTH_UPSCALE") || atoi(getenv("SMOOTH_UPSCALE")) != 0;
    _sharpen = getenv("SMOOTH_SHARPEN") ? fminf(fmaxf(atof(getenv("SMOOTH_SHARPEN")), 0), 1) : 0.7f;
    // At 1 the grain spans 25 of 255 levels peak to peak in the midtones.
    _grain = (getenv("SMOOTH_GRAIN") ? fminf(fmaxf(atof(getenv("SMOOTH_GRAIN")), 0), 1) : 0.3f) * 0.1f;
    _deband = !getenv("SMOOTH_DEBAND") || atoi(getenv("SMOOTH_DEBAND")) != 0;
    _predict = getenv("SMOOTH_PREDICT") && atoi(getenv("SMOOTH_PREDICT")) != 0;
    // SMOOTH_COMPARE=1, or "top label|bottom label" to choose the captions.
    NSArray<NSString *> *names = getenv("SMOOTH_COMPARE") ? [@(getenv("SMOOTH_COMPARE")) componentsSeparatedByString:@"|"] : nil;
    _compare = names.count == 2 || [names.firstObject intValue] != 0;
    _compareNames = names.count == 2 ? names : @[@"remoteplay-60fps", @"Original Remote Play (same machine)"];
    if (getenv("SMOOTH_DUMP")) {
        _dumpDirectory = @(getenv("SMOOTH_DUMP"));
        _dumpQueue = dispatch_queue_create("smooth.dump", DISPATCH_QUEUE_SERIAL);
    }
    _device = MTLCreateSystemDefaultDevice();
    _commands = [_device newCommandQueue];
    CVMetalTextureCacheCreate(NULL, NULL, _device, NULL, &_textures);
    CVMetalTextureCacheCreate(NULL, NULL, _device, NULL, &_presentTextures);
    return self;
}

// The output is set up on the main thread and the flow warp on the frame queue, so the library is compiled under a lock.
- (id<MTLRenderPipelineState>)pipeline:(NSString *)fragment format:(MTLPixelFormat)format {
    NSError *error = nil;
    @synchronized (self) {
        if (!_library) _library = [_device newLibraryWithSource:kShaders options:nil error:&error];
    }
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [_library newFunctionWithName:@"fullscreen"];
    descriptor.fragmentFunction = [_library newFunctionWithName:fragment];
    descriptor.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> pipeline = _library ? [_device newRenderPipelineStateWithDescriptor:descriptor error:&error] : nil;
    if (!pipeline) fprintf(stderr, "smooth: cannot set up the %s pass: %s\n", fragment.UTF8String, error.localizedDescription.UTF8String);
    return pipeline;
}

- (BOOL)startInterpolatorWidth:(NSInteger)width height:(NSInteger)height {
    VTLowLatencyFrameInterpolationConfiguration *config =
        [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:width frameHeight:height numberOfInterpolatedFrames:1];
    VTFrameProcessor *processor = [VTFrameProcessor new];
    NSError *error = nil;
    if (!config || ![processor startSessionWithConfiguration:config error:&error]) {
        fprintf(stderr, "smooth: interpolation at %ldx%ld unavailable: %s\n", (long)width, (long)height,
                error ? error.description.UTF8String : "size rejected");
        return NO;
    }
    _processor = processor;
    _middlePool = NewPool(config.destinationPixelBufferAttributes, kProcessFormat, width, height);
    // Built from the interpolator's own source attributes, which above 1280x720 can ask for padded buffers.
    if (width != kProcessWidth) _fullPool = NewPool(config.sourcePixelBufferAttributes, kProcessFormat, width, height);
    return YES;
}

- (void)stopInterpolator {
    [_processor endSession];
    _processor = nil;
    CVPixelBufferPoolRelease(_middlePool);
    _middlePool = NULL;
    CVPixelBufferPoolRelease(_fullPool);
    _fullPool = NULL;
}

// Optical flow on small copies, then the stream's own pixels moved half way along it: the middle keeps their texture,
// which the 1280x720 interpolation network loses.
- (void)startFlow {
    if (![VTOpticalFlowConfiguration isSupported]) return;
    VTOpticalFlowConfiguration *config = [[VTOpticalFlowConfiguration alloc] initWithFrameWidth:kFlowWidth frameHeight:kFlowHeight
        qualityPrioritization:VTOpticalFlowConfigurationQualityPrioritizationNormal revision:[VTOpticalFlowConfiguration defaultRevision]];
    VTFrameProcessor *flow = [VTFrameProcessor new];
    NSError *error = nil;
    if (!config || ![flow startSessionWithConfiguration:config error:&error]) {
        fprintf(stderr, "smooth: optical flow unavailable: %s\n", error ? error.description.UTF8String : "size rejected");
        return;
    }
    _shrinkPipeline = [self pipeline:@"shrink" format:MTLPixelFormatR8Unorm];
    _choosePipeline = [self pipeline:@"choose" format:MTLPixelFormatRGBA16Float];
    _settlePipeline = [self pipeline:@"settle" format:MTLPixelFormatRGBA16Float];
    _differPipeline = [self pipeline:@"differ" format:MTLPixelFormatR8Unorm];
    _warpLumaPipeline = [self pipeline:@"warp" format:MTLPixelFormatR8Unorm];
    _warpChromaPipeline = [self pipeline:@"warp" format:MTLPixelFormatRG8Unorm];
    _finishLumaPipeline = [self pipeline:@"finish" format:MTLPixelFormatR8Unorm];
    _finishChromaPipeline = [self pipeline:@"finish" format:MTLPixelFormatRG8Unorm];
    _aheadLumaPipeline = [self pipeline:@"ahead" format:MTLPixelFormatR8Unorm];
    _aheadChromaPipeline = [self pipeline:@"ahead" format:MTLPixelFormatRG8Unorm];
    if (!_shrinkPipeline || !_choosePipeline || !_settlePipeline || !_differPipeline || !_warpLumaPipeline || !_warpChromaPipeline
        || !_finishLumaPipeline || !_finishChromaPipeline || !_aheadLumaPipeline || !_aheadChromaPipeline) {
        [flow endSession];
        return;
    }
    NSDictionary *field = config.destinationPixelBufferAttributes;
    _flowInputPool = NewPool(nil, config.frameSupportedPixelFormats.firstObject.unsignedIntValue, kFlowWidth, kFlowHeight);
    _flowFieldPool = NewPool(nil, kCVPixelFormatType_TwoComponent16Half, [field[(id)kCVPixelBufferWidthKey] unsignedLongValue],
                                  [field[(id)kCVPixelBufferHeightKey] unsignedLongValue]);
    _flow = flow;
}

- (CVPixelBufferRef)flowInput:(CVPixelBufferRef)frame {
    CVPixelBufferRef input = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, _flowInputPool, &input);
    if (input && VTPixelTransferSessionTransferImage(_transfer, frame, input) != noErr) { CVPixelBufferRelease(input); input = NULL; }
    return input;
}

- (id<MTLTexture>)texture:(CVPixelBufferRef)buffer plane:(size_t)plane format:(MTLPixelFormat)format keep:(NSMutableArray *)keep {
    CVMetalTextureRef texture = NULL;
    BOOL planar = CVPixelBufferIsPlanar(buffer);
    size_t width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer);
    size_t height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer);
    CVMetalTextureCacheCreateTextureFromImage(NULL, _textures, buffer, NULL, format, width, height, plane, &texture);
    if (!texture) return nil;
    [keep addObject:(__bridge_transfer id)texture];
    return CVMetalTextureGetTexture((__bridge CVMetalTextureRef)keep.lastObject);
}

// Fills the two fields with the motion between the pair, in flow cells, measured on small RGB copies.
- (BOOL)measureFlowFrom:(CVPixelBufferRef)previous at:(double)previousTime to:(CVPixelBufferRef)current at:(double)currentTime
                forward:(CVPixelBufferRef)forward backward:(CVPixelBufferRef)backward {
    if (!_previousFlowInput) _previousFlowInput = [self flowInput:previous];
    CVPixelBufferRelease(_currentFlowInput);
    _currentFlowInput = [self flowInput:current];
    if (!_previousFlowInput || !_currentFlowInput || !forward || !backward) return NO;
    VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:_previousFlowInput presentationTimeStamp:HostTime(previousTime)];
    VTFrameProcessorFrame *next = [[VTFrameProcessorFrame alloc] initWithBuffer:_currentFlowInput presentationTimeStamp:HostTime(currentTime)];
    VTFrameProcessorOpticalFlow *field = [[VTFrameProcessorOpticalFlow alloc] initWithForwardFlow:forward backwardFlow:backward];
    VTOpticalFlowParameters *parameters = (source && next && field) ?
        [[VTOpticalFlowParameters alloc] initWithSourceFrame:source nextFrame:next submissionMode:VTOpticalFlowParametersSubmissionModeRandom
                                      destinationOpticalFlow:field] : nil;
    NSError *error = nil;
    if (parameters && [_flow processWithParameters:parameters error:&error]) return YES;
    if (_failed++ == 0) fprintf(stderr, "smooth: optical flow failed: %s\n", error ? error.description.UTF8String : "frames rejected");
    return NO;
}

// The textures the warp passes write into, remade when the stream's size changes.
- (BOOL)sizeWarpTexturesWidth:(size_t)width height:(size_t)height {
    if (_chosen && _chosen.width == width / 4 && _chosen.height == height / 4) return YES;
    id<MTLTexture> (^make)(MTLPixelFormat, size_t, size_t) = ^(MTLPixelFormat format, size_t textureWidth, size_t textureHeight) {
        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:textureWidth height:textureHeight mipmapped:NO];
        descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        descriptor.storageMode = MTLStorageModePrivate;
        return [self->_device newTextureWithDescriptor:descriptor];
    };
    _quarterFirst = make(MTLPixelFormatR8Unorm, width / 4, height / 4);
    _quarterSecond = make(MTLPixelFormatR8Unorm, width / 4, height / 4);
    _quarterCrisp = make(MTLPixelFormatR8Unorm, width / 4, height / 4);
    _quarterRough = make(MTLPixelFormatR8Unorm, width / 4, height / 4);
    _apart = make(MTLPixelFormatR8Unorm, width / 4, height / 4);
    _chosen = make(MTLPixelFormatRGBA16Float, width / 4, height / 4);
    _settled = make(MTLPixelFormatRGBA16Float, width / 4, height / 4);
    _crispLuma = make(MTLPixelFormatR8Unorm, width, height);
    _crispChroma = make(MTLPixelFormatRG8Unorm, width / 2, height / 2);
    return _quarterFirst && _quarterSecond && _quarterCrisp && _quarterRough && _apart && _chosen && _settled && _crispLuma && _crispChroma;
}

// A buffer like `frame` for the middle, from a pool remade when the stream's size or format changes.
- (CVPixelBufferRef)warpBufferLike:(CVPixelBufferRef)frame {
    OSType format = CVPixelBufferGetPixelFormatType(frame);
    size_t width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame);
    if (_warpPool) {
        NSDictionary *made = (__bridge NSDictionary *)CVPixelBufferPoolGetPixelBufferAttributes(_warpPool);
        if ([made[(id)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue] != format || [made[(id)kCVPixelBufferWidthKey] unsignedLongValue] != width
            || [made[(id)kCVPixelBufferHeightKey] unsignedLongValue] != height) { CVPixelBufferPoolRelease(_warpPool); _warpPool = NULL; }
    }
    if (!_warpPool) _warpPool = NewPool(nil, format, width, height);
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, _warpPool, &buffer);
    return buffer;
}

// Moves the pair's pixels half way along the chosen motions into a new buffer, taking `rough` (the network's frame, or
// NULL) where that breaks.
- (CVPixelBufferRef)warpFrom:(CVPixelBufferRef)previous to:(CVPixelBufferRef)current forward:(CVPixelBufferRef)forward
                    backward:(CVPixelBufferRef)backward rough:(CVPixelBufferRef)rough ahead:(BOOL)ahead {
    size_t width = CVPixelBufferGetWidth(current), height = CVPixelBufferGetHeight(current);
    CVPixelBufferRef destination = [self warpBufferLike:current];
    NSMutableArray *keep = [NSMutableArray array];
    id<MTLTexture> forwardTexture = [self texture:forward plane:0 format:MTLPixelFormatRG16Float keep:keep];
    id<MTLTexture> backwardTexture = [self texture:backward plane:0 format:MTLPixelFormatRG16Float keep:keep];
    id<MTLTexture> firstLuma = nil, secondLuma = nil;
    id<MTLCommandBuffer> commands = [_commands commandBuffer];
    BOOL drawn = destination && forwardTexture && backwardTexture && [self sizeWarpTexturesWidth:width height:height];
    float pixelsPerCell = forwardTexture ? (float)width / (float)forwardTexture.width : 0;
    for (size_t plane = 0; plane < 2 && drawn; plane++) {
        MTLPixelFormat planeFormat = plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm;
        id<MTLTexture> first = [self texture:previous plane:plane format:planeFormat keep:keep];
        id<MTLTexture> second = [self texture:current plane:plane format:planeFormat keep:keep];
        id<MTLTexture> target = [self texture:destination plane:plane format:planeFormat keep:keep];
        id<MTLTexture> roughPlane = rough ? [self texture:rough plane:plane format:planeFormat keep:keep] : nil;
        id<MTLTexture> crisp = plane ? _crispChroma : _crispLuma;
        // The network's frame is video range; a full-range stream needs it stretched before the two are mixed.
        float range = (rough && CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? (plane ? 2 : 1) : 0;
        drawn = first && second && target;
        if (!drawn) break;
        if (plane == 0) {
            firstLuma = first;
            secondLuma = second;
            [self draw:_shrinkPipeline into:_quarterFirst from:@[first] value:0 commands:commands];
            [self draw:_shrinkPipeline into:_quarterSecond from:@[second] value:0 commands:commands];
            [self draw:_choosePipeline into:_chosen from:@[_quarterFirst, _quarterSecond, forwardTexture, backwardTexture] value:pixelsPerCell commands:commands];
            [self draw:_settlePipeline into:_settled from:@[_chosen] value:0 commands:commands];
        }
        if (ahead) {
            [self draw:(plane ? _aheadChromaPipeline : _aheadLumaPipeline) into:target
                  from:@[first, second, _settled, forwardTexture, backwardTexture, firstLuma, secondLuma] value:pixelsPerCell commands:commands];
            continue;
        }
        [self draw:(plane ? _warpChromaPipeline : _warpLumaPipeline) into:crisp
              from:@[first, second, _settled, forwardTexture, backwardTexture, firstLuma, secondLuma] value:pixelsPerCell commands:commands];
        if (plane == 0) {
            [self draw:_shrinkPipeline into:_quarterCrisp from:@[crisp] value:0 commands:commands];
            if (roughPlane) [self draw:_shrinkPipeline into:_quarterRough from:@[roughPlane] value:0 commands:commands];
            [self draw:_differPipeline into:_apart from:@[_quarterCrisp, roughPlane ? _quarterRough : _quarterCrisp] value:range commands:commands];
        }
        [self draw:(plane ? _finishChromaPipeline : _finishLumaPipeline) into:target from:@[crisp, roughPlane ?: crisp, _settled, _apart]
             value:range commands:commands];
    }
    if (!drawn) {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    CVBufferPropagateAttachments(current, destination);
    // The frame is shown through the same command queue, which runs these passes first, so nothing waits for them here
    // (4.6 ms a frame); only a dump reads the buffer from the CPU. Every buffer the passes touch is held until they end.
    NSArray *held = @[(__bridge id)previous, (__bridge id)current, (__bridge id)forward, (__bridge id)backward, (__bridge id)destination,
                      rough ? (__bridge id)rough : NSNull.null];
    [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)held;
        (void)keep;
        if (done.status != MTLCommandBufferStatusCompleted && self->_failed++ == 0) {
            fprintf(stderr, "smooth: flow warp failed: %s\n", done.error.localizedDescription.UTF8String);
        }
    }];
    [commands commit];
    if (_dumpDirectory) [commands waitUntilCompleted];
    return destination;
}

// The middle of a pair from the optical flow. `rough` receives the interpolation network's frame for the same pair,
// made meanwhile on another thread from the small copies; the caller owns it and shows it if this returns NULL.
- (CVPixelBufferRef)flowMiddleFrom:(CVPixelBufferRef)previous at:(double)previousTime to:(CVPixelBufferRef)current at:(double)currentTime
                     smallPrevious:(CVPixelBufferRef)smallPrevious smallCurrent:(CVPixelBufferRef)smallCurrent rough:(CVPixelBufferRef *)roughOut {
    __block CVPixelBufferRef rough = NULL;
    dispatch_group_t network = dispatch_group_create();
    if (smallPrevious && smallCurrent && !_predict) dispatch_group_async(network, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        rough = [self interpolateFrom:smallPrevious at:previousTime to:smallCurrent at:currentTime];
    });
    CVPixelBufferRef middle = NULL;
    BOOL alike = CVPixelBufferGetPixelFormatType(previous) == CVPixelBufferGetPixelFormatType(current)
        && CVPixelBufferGetWidth(previous) == CVPixelBufferGetWidth(current) && CVPixelBufferGetHeight(previous) == CVPixelBufferGetHeight(current);
    if (alike) {
        CVPixelBufferRef forward = NULL, backward = NULL;
        CVPixelBufferPoolCreatePixelBuffer(NULL, _flowFieldPool, &forward);
        CVPixelBufferPoolCreatePixelBuffer(NULL, _flowFieldPool, &backward);
        BOOL measured = [self measureFlowFrom:(smallPrevious ?: previous) at:previousTime to:(smallCurrent ?: current) at:currentTime
                                      forward:forward backward:backward];
        dispatch_group_wait(network, DISPATCH_TIME_FOREVER);
        if (measured) middle = [self warpFrom:previous to:current forward:forward backward:backward rough:rough ahead:_predict];
        CVPixelBufferRelease(forward);
        CVPixelBufferRelease(backward);
    }
    dispatch_group_wait(network, DISPATCH_TIME_FOREVER);
    if (roughOut) *roughOut = rough; else CVPixelBufferRelease(rough);
    return middle;
}

// Runs a few calls on blank frames so the first real ones are not slow, and returns the fastest warm call in seconds.
- (double)warmUp {
    CVPixelBufferPoolRef inputPool = _fullPool ?: _smallPool;
    CVPixelBufferRef blankA = NULL, blankB = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, inputPool, &blankA);
    CVPixelBufferPoolCreatePixelBuffer(NULL, inputPool, &blankB);
    double fastest = 0;
    for (int round = 0; round < 3 && blankA && blankB; round++) {
        double begin = HostNow();
        CVPixelBufferRef middle = [self interpolateFrom:blankA at:0 to:blankB at:1.0 / 30];
        double took = HostNow() - begin;
        if (round > 0 && (fastest == 0 || took < fastest)) fastest = took;
        CVPixelBufferRef finished = [self finished:middle ?: blankB large:YES];
        CVPixelBufferRelease(finished);
        CVPixelBufferRelease(middle);
    }
    CVPixelBufferRelease(blankA);
    CVPixelBufferRelease(blankB);
    return fastest;
}

- (void)startScaler {
    if (![VTLowLatencySuperResolutionScalerConfiguration isSupported]) return;
    NSArray<NSNumber *> *factors = [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:kProcessWidth frameHeight:kProcessHeight];
    if (![factors containsObject:@1.5f]) return;
    VTLowLatencySuperResolutionScalerConfiguration *config =
        [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:kProcessWidth frameHeight:kProcessHeight scaleFactor:1.5f];
    VTFrameProcessor *scaler = [VTFrameProcessor new];
    if (![scaler startSessionWithConfiguration:config error:nil]) return;
    _scaler = scaler;
    _scaledPool = NewPool(config.destinationPixelBufferAttributes, kProcessFormat, kProcessWidth * 3 / 2, kProcessHeight * 3 / 2);
}

// The same for the flow path with the network running beside it; returns the fastest warm call in seconds.
- (double)warmUpFlow {
    CVPixelBufferPoolRef inputPool = _fullPool ?: _smallPool;
    CVPixelBufferRef blankA = NULL, blankB = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, inputPool, &blankA);
    CVPixelBufferPoolCreatePixelBuffer(NULL, inputPool, &blankB);
    double fastest = 0;
    for (int round = 0; round < 3 && blankA && blankB; round++) {
        double begin = HostNow();
        CVPixelBufferRelease([self flowMiddleFrom:blankA at:0 to:blankB at:1.0 / 30 smallPrevious:blankA smallCurrent:blankB rough:NULL]);
        if (round > 0 && (fastest == 0 || HostNow() - begin < fastest)) fastest = HostNow() - begin;
        CVPixelBufferRelease(_previousFlowInput);
        _previousFlowInput = NULL;
    }
    CVPixelBufferRelease(_currentFlowInput);
    _currentFlowInput = NULL;
    CVPixelBufferRelease(blankA);
    CVPixelBufferRelease(blankB);
    return fastest;
}

- (void)prepare {
    if (_prepared) return;
    _prepared = YES;
    BOOL supported = [VTLowLatencyFrameInterpolationConfiguration isSupported];
    // Above 1280x720's pixels the interpolator switches to a slower network whose middle frames are closer to the real ones.
    if (supported) [self startInterpolatorWidth:kFullWidth height:kFullHeight];
    if (supported && !_processor) [self startInterpolatorWidth:kProcessWidth height:kProcessHeight];
    [self startScaler];
    VTPixelTransferSessionCreate(NULL, &_transfer);
    _smallPool = NewPool(nil, kProcessFormat, kProcessWidth, kProcessHeight);

    double call = [self warmUp];
    // A slower Mac (an M1 takes about 100 ms at 1080p) would miss nearly every middle frame, so it keeps 1280x720.
    if (_fullPool && call > kFullCallLimit) {
        fprintf(stderr, "smooth: interpolation at 1920x1080 takes %.0f ms on this Mac, using 1280x720\n", call * 1000);
        [self stopInterpolator];
        if (supported) [self startInterpolatorWidth:kProcessWidth height:kProcessHeight];
        call = [self warmUp];
    }
    // Every Mac makes the middle the same way: the stream's own pixels moved along the optical flow, which keeps their
    // texture, with the network's picture where that breaks. Only the network differs, and the 1920x1080 one must
    // also fit beside the flow.
    [self startFlow];
    double flowCall = _flow ? [self warmUpFlow] : 0;
    if (_flow && _fullPool && flowCall > kFullCallLimit) {
        fprintf(stderr, "smooth: the flow with interpolation at 1920x1080 takes %.0f ms on this Mac, using 1280x720\n", flowCall * 1000);
        [self stopInterpolator];
        if (supported) [self startInterpolatorWidth:kProcessWidth height:kProcessHeight];
        call = [self warmUp];
        flowCall = [self warmUpFlow];
    }
    if (_debug) fprintf(stderr, "smooth: interpolating at %s, %.1f ms a call\n", _fullPool ? "1920x1080" : "1280x720", call * 1000);
    if (_debug && _flow) fprintf(stderr, "smooth: middle frames from optical flow, %.1f ms a call\n", flowCall * 1000);
    if (_debug && _flow && _predict) fprintf(stderr, "smooth: predicting the frame after each real one instead of the one before it\n");
    _failed = 0;
    _scaleSum = 0;
    _scaled = 0;
}

- (CVPixelBufferRef)interpolateFrom:(CVPixelBufferRef)previous at:(double)previousTime to:(CVPixelBufferRef)current at:(double)currentTime {
    if (!_processor) return NULL;
    CVPixelBufferRef destination = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, _middlePool, &destination);
    if (!destination) return NULL;
    CVBufferPropagateAttachments(current, destination);
    VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:current presentationTimeStamp:HostTime(currentTime)];
    VTFrameProcessorFrame *reference = [[VTFrameProcessorFrame alloc] initWithBuffer:previous presentationTimeStamp:HostTime(previousTime)];
    VTFrameProcessorFrame *output = [[VTFrameProcessorFrame alloc] initWithBuffer:destination presentationTimeStamp:HostTime((previousTime + currentTime) / 2)];
    VTLowLatencyFrameInterpolationParameters *parameters = (source && reference && output) ?
        [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:source previousFrame:reference
                                                           interpolationPhase:@[@0.5f] destinationFrames:@[output]] : nil;
    NSError *error = nil;
    if (!parameters || ![_processor processWithParameters:parameters error:&error]) {
        if (_failed++ == 0) fprintf(stderr, "smooth: interpolation failed: %s\n", error ? error.description.UTF8String : "frames rejected");
        CVPixelBufferRelease(destination);
        return NULL;
    }
    return destination;
}

static void WriteNV12(CVPixelBufferRef buffer, NSString *path) {
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    FILE *file = fopen(path.fileSystemRepresentation, "wb");
    if (file) {
        size_t width = CVPixelBufferGetWidth(buffer);
        for (size_t plane = 0; plane < 2; plane++) {
            const uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
            size_t rows = CVPixelBufferGetHeightOfPlane(buffer, plane);
            for (size_t row = 0; row < rows; row++) fwrite(base + row * stride, 1, width, file);
        }
        fclose(file);
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
}

- (void)dumpPrevious:(CVPixelBufferRef)previous middle:(CVPixelBufferRef)middle current:(CVPixelBufferRef)current
       nativePrevious:(CVPixelBufferRef)nativePrevious nativeCurrent:(CVPixelBufferRef)nativeCurrent {
    int index = _dumpCount++;
    double mean = _lastMean;
    NSString *directory = _dumpDirectory;
    CVPixelBufferRetain(previous);
    CVPixelBufferRetain(middle);
    CVPixelBufferRetain(current);
    CVPixelBufferRetain(nativePrevious);
    CVPixelBufferRetain(nativeCurrent);
    dispatch_async(_dumpQueue, ^{
        NSString *size = [NSString stringWithFormat:@"%zux%zu", CVPixelBufferGetWidth(middle), CVPixelBufferGetHeight(middle)];
        WriteNV12(previous, [directory stringByAppendingFormat:@"/%02d_a_%@.nv12", index, size]);
        WriteNV12(middle, [directory stringByAppendingFormat:@"/%02d_m_%@.nv12", index, size]);
        WriteNV12(current, [directory stringByAppendingFormat:@"/%02d_b_%@.nv12", index, size]);
        if (nativePrevious && nativePrevious != previous) {
            NSString *nativeSize = [NSString stringWithFormat:@"%zux%zu", CVPixelBufferGetWidth(nativeCurrent), CVPixelBufferGetHeight(nativeCurrent)];
            WriteNV12(nativePrevious, [directory stringByAppendingFormat:@"/%02d_na_%@.nv12", index, nativeSize]);
            WriteNV12(nativeCurrent, [directory stringByAppendingFormat:@"/%02d_nb_%@.nv12", index, nativeSize]);
        }
        fprintf(stderr, "smooth: dumped %02d (mean %.2f, %s)\n", index, mean, size.UTF8String);
        CVPixelBufferRelease(nativePrevious);
        CVPixelBufferRelease(nativeCurrent);
        CVPixelBufferRelease(previous);
        CVPixelBufferRelease(middle);
        CVPixelBufferRelease(current);
    });
}

- (CVPixelBufferRef)finished:(CVPixelBufferRef)buffer large:(BOOL)large {
    double begin = HostNow();
    CVPixelBufferRef result = CVPixelBufferRetain(buffer);
    if (large && _scaler && CVPixelBufferGetWidth(buffer) == (size_t)kProcessWidth) {
        CVPixelBufferRef destination = NULL;
        CVPixelBufferPoolCreatePixelBuffer(NULL, _scaledPool, &destination);
        if (destination) {
            CVBufferPropagateAttachments(buffer, destination);
            VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:buffer presentationTimeStamp:HostTime(begin)];
            VTFrameProcessorFrame *output = [[VTFrameProcessorFrame alloc] initWithBuffer:destination presentationTimeStamp:HostTime(begin)];
            VTLowLatencySuperResolutionScalerParameters *parameters = (source && output) ?
                [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:source destinationFrame:output] : nil;
            if (parameters && [_scaler processWithParameters:parameters error:nil]) {
                CVPixelBufferRelease(result);
                result = destination;
            } else {
                CVPixelBufferRelease(destination);
            }
        }
    }
    if (result != buffer) { _scaleSum += HostNow() - begin; _scaled++; }
    return result;
}

- (void)attach {
    NSWindow *host = nil;
    for (NSWindow *window in NSApp.windows) {
        if (!window.isVisible || [window isKindOfClass:NSPanel.class] || !window.contentView) continue;
        if (!host || window.frame.size.width * window.frame.size.height > host.frame.size.width * host.frame.size.height) host = window;
    }
    if (!host) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self attach]; });
        return;
    }
    NSRect content = [host convertRectToScreen:host.contentLayoutRect];
    NSPanel *child = [[NSPanel alloc] initWithContentRect:content styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered defer:NO];
    child.backgroundColor = NSColor.blackColor;
    child.ignoresMouseEvents = YES;
    child.hasShadow = NO;
    child.hidesOnDeactivate = NO;
    child.releasedWhenClosed = NO;
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, content.size.width, content.size.height)];
    view.wantsLayer = YES;
    view.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    child.contentView = view;
    [host addChildWindow:child ordered:NSWindowAbove];
    _host = host;
    _child = child;
    if (_hidden) [child orderOut:nil];
    for (NSNotificationName name in @[NSWindowDidResizeNotification, NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification,
                                      NSWindowDidChangeScreenNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:host queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [child setFrame:[host convertRectToScreen:host.contentLayoutRect] display:YES];
        }];
    }
    for (NSNotificationName name in @[NSWindowDidResizeNotification, NSWindowDidChangeBackingPropertiesNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:child queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [self updateOutputSize];
        }];
    }
    [self startOutputIn:view];
    [self updateOutputSize];
}

- (void)updateOutputSize {
    CGFloat scale = _child.backingScaleFactor;
    NSSize size = _child.contentView.bounds.size;
    // Captions sit in the top left corner of each 16:9 picture of the comparison view.
    CGFloat pairWidth = MIN(size.width, size.height * 8.0 / 9.0), pairHeight = pairWidth * 9.0 / 8.0;
    CGFloat textSize = MAX(11.0, pairHeight * 0.02);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger index = 0; index < _compareLabels.count; index++) {
        CATextLayer *label = _compareLabels[index];
        label.fontSize = textSize;
        label.contentsScale = scale;
        CGSize fit = [label preferredFrameSize];
        label.frame = CGRectMake((size.width - pairWidth) / 2 + textSize * 0.6,
                                 (size.height + pairHeight) / 2 - index * pairHeight / 2 - textSize * 0.6 - fit.height, fit.width, fit.height);
    }
    [CATransaction commit];
    @synchronized (_presentLock) {
        _viewPixelWidth = (size_t)lround(size.width * scale);
        _viewPixelHeight = (size_t)lround(size.height * scale) / (_compare ? 2 : 1);
    }
}

- (void)startOutputIn:(NSView *)view {
    _presentPipeline = [self pipeline:_deband ? @"ycbcr" : @"ycbcrBanded" format:MTLPixelFormatBGRA8Unorm];
    if (!_presentPipeline) return;
    if (_compare && !(_plainPipeline = [self pipeline:@"ycbcrPlain" format:MTLPixelFormatBGRA8Unorm])) _compare = NO;
    _sharpenPipeline = [self pipeline:@"sharpen" format:MTLPixelFormatBGRA8Unorm];
    _enlargePipeline = [self pipeline:@"enlarge" format:MTLPixelFormatBGRA8Unorm];
    if (!_sharpenPipeline || !_enlargePipeline) _upscale = NO;

    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = _device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.displaySyncEnabled = YES;
    layer.maximumDrawableCount = 3;
    layer.allowsNextDrawableTimeout = YES;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
    layer.colorspace = colorSpace;
    CGColorSpaceRelease(colorSpace);
    layer.frame = view.bounds;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    layer.contentsGravity = kCAGravityResizeAspect;
    layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    layer.drawableSize = CGSizeMake(kProcessWidth * 3 / 2, kProcessHeight * 3 / 2);
    [view.layer addSublayer:layer];
    @synchronized (_presentLock) { _layer = layer; }
    if (_compare) {
        NSMutableArray<CATextLayer *> *labels = [NSMutableArray array];
        for (NSString *name in _compareNames) {
            CATextLayer *label = [CATextLayer layer];
            label.string = [NSString stringWithFormat:@" %@ ", name];
            label.font = (__bridge CFTypeRef)[NSFont boldSystemFontOfSize:12];
            label.foregroundColor = CGColorGetConstantColor(kCGColorWhite);
            label.backgroundColor = [NSColor colorWithWhite:0 alpha:0.55].CGColor;
            label.cornerRadius = 4;
            [view.layer addSublayer:label];
            [labels addObject:label];
        }
        _compareLabels = labels;
    }

    CADisplayLink *link = [view displayLinkWithTarget:self selector:@selector(refresh:)];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        [link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
        [NSRunLoop.currentRunLoop run];
    }];
    thread.name = @"smooth.display";
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];
}

- (void)hide {
    _hidden = YES;
    [_child orderOut:nil];
}

- (void)unhide {
    if (!_hidden) return;
    _hidden = NO;
    if (_child && !_child.parentWindow) [_host addChildWindow:_child ordered:NSWindowAbove];
    [_child orderFront:nil];
}

- (BOOL)isDuplicate:(CVPixelBufferRef)buffer received:(double)received {
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    const uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), step = 8;
    size_t count = (width / step) * (height / step);
    BOOL comparable = _previousSamples && _sampleCount == count;
    if (!comparable) { free(_previousSamples); _previousSamples = malloc(count); _sampleCount = count; }
    uint64_t total = 0;
    int strong = 0;
    size_t index = 0;
    for (size_t y = 0; y < height / step; y++) {
        const uint8_t *row = base + y * step * stride;
        for (size_t x = 0; x < width / step; x++, index++) {
            uint8_t value = row[x * step];
            int difference = comparable ? abs((int)value - (int)_previousSamples[index]) : 0;
            total += (uint64_t)difference;
            if (difference >= 8) strong++;
            _previousSamples[index] = value;
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    double mean = (double)total / (double)count;
    _lastMean = mean;
    double now = HostNow();
    if (now - _lastNewTime > 0.15) _lastNewMean = 0;
    double diagNew = _lastNewMean, diagRepeat = _lastRepeatMean;
    int diagRun = _repeatsInRow;
    BOOL identical = mean < 0.01 && strong == 0;
    BOOL refinement = NO;
    if (_repeatsInRow == 0) refinement = mean < kRepeatRatio * _lastNewMean;
    else if (_repeatsInRow == 1) refinement = mean < MAX(2.5 * _lastRepeatMean, 0.08 * _lastNewMean);
    BOOL duplicate = comparable && (identical || refinement);
    _repeatsInRow = duplicate ? _repeatsInRow + 1 : 0;
    if (duplicate) _lastRepeatMean = mean; else { _lastNewMean = mean; _lastNewTime = now; }
    _sceneCut = comparable && !duplicate && mean > 12.0 && mean > 2.5 * _motionLevel;
    if (!duplicate) _motionLevel += 0.2 * (mean - _motionLevel);
    if (_debugDiff) fprintf(stderr, "diff t %.4f mean %.3f strong %d last_new %.3f last_repeat %.3f run %d %s\n", received, mean, strong,
                            diagNew, diagRepeat, diagRun, duplicate ? "repeat" : _sceneCut ? "cut" : "new");
    return duplicate;
}

- (void)show:(CVPixelBufferRef)buffer target:(double)target middle:(BOOL)middle {
    NSArray *item = @[(__bridge id)buffer, @(target), @(middle)];
    @synchronized (_pending) {
        if (target > _slotVsync + _period / 2) {
            NSUInteger index = _pending.count;
            while (index > 0 && [_pending[index - 1][1] doubleValue] > target) index--;
            [_pending insertObject:item atIndex:index];
            while (_pending.count > 6) { [_pending removeObjectAtIndex:0]; _missed++; }
            return;
        }
        BOOL inTime = !_slotFilled && target > _slotVsync - _period / 2 && _slotVsync - HostNow() > _lead - 0.001;
        if (!inTime) {
            if (_pending.count == 0) [_pending addObject:@[(__bridge id)buffer, @(_slotVsync + _period), @(middle)]];
            else _missed++;
            return;
        }
        _slotFilled = YES;
        _shown++;
    }
    [self present:item];
}

- (void)refresh:(CADisplayLink *)link {
    NSArray *next = nil;
    @synchronized (_pending) {
        double target = link.targetTimestamp;
        if (target - link.timestamp > 0.002) _period = target - link.timestamp;
        while (_pending.count && [_pending.firstObject[1] doubleValue] < target - _period / 2) { [_pending removeObjectAtIndex:0]; _missed++; }
        if (_pending.count && [_pending.firstObject[1] doubleValue] < target + _period / 2) {
            next = _pending.firstObject;
            [_pending removeObjectAtIndex:0];
            _shown++;
        }
        _slotFilled = next != nil;
        _slotVsync = target;
    }
    if (next) [self present:next];
}

// Fits the frame into the view's pixels and sets the drawable's size to that; returns NO when MetalFX is off or would
// not enlarge the frame. MetalFX itself goes to 2x at most, and `_sharpened` then exists for the stretch beyond it.
- (BOOL)prepareUpscaleWidth:(size_t)width height:(size_t)height output:(CGSize *)output {
    if (!_upscale || !_viewPixelWidth || !_viewPixelHeight) return NO;
    size_t fitWidth = _viewPixelWidth, fitHeight = _viewPixelWidth * height / width;
    if (fitHeight > _viewPixelHeight) { fitHeight = _viewPixelHeight; fitWidth = _viewPixelHeight * width / height; }
    if (fitWidth <= width || fitHeight <= height) return NO;
    *output = CGSizeMake(fitWidth, fitHeight);
    // Past 2x MetalFX adds no detail, and at a 6016-pixel-wide backing it took 8–13 ms a frame next to the interpolator.
    size_t scaledWidth = MIN(fitWidth, 2 * width), scaledHeight = MIN(fitHeight, 2 * height);
    BOOL stretch = fitWidth > scaledWidth;
    if (_upscaler && _upscaler.inputWidth == width && _upscaler.inputHeight == height
        && _upscaler.outputWidth == scaledWidth && _upscaler.outputHeight == scaledHeight && stretch == (_sharpened != nil)) return YES;
    MTLFXSpatialScalerDescriptor *descriptor = [MTLFXSpatialScalerDescriptor new];
    descriptor.inputWidth = width;
    descriptor.inputHeight = height;
    descriptor.outputWidth = scaledWidth;
    descriptor.outputHeight = scaledHeight;
    descriptor.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
    descriptor.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    descriptor.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    _upscaler = [descriptor newSpatialScalerWithDevice:_device];
    if (!_upscaler) {
        fprintf(stderr, "smooth: MetalFX cannot scale %zux%zu to %zux%zu, using plain scaling\n", width, height, scaledWidth, scaledHeight);
        _upscale = NO;
        return NO;
    }
    MTLTextureDescriptor *texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
    texture.usage = _upscaler.colorTextureUsage | MTLTextureUsageRenderTarget;
    texture.storageMode = MTLStorageModePrivate;
    _converted = [_device newTextureWithDescriptor:texture];
    texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:scaledWidth height:scaledHeight mipmapped:NO];
    texture.usage = _upscaler.outputTextureUsage | MTLTextureUsageShaderRead;
    texture.storageMode = MTLStorageModePrivate;
    _upscaled = [_device newTextureWithDescriptor:texture];
    texture.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _sharpened = stretch ? [_device newTextureWithDescriptor:texture] : nil;
    if (_debug) fprintf(stderr, "smooth: MetalFX scaling %zux%zu to %zux%zu, shown at %zux%zu, sharpen %.2f, grain %.2f, deband %s\n", width, height,
                        scaledWidth, scaledHeight, fitWidth, fitHeight, _sharpen, _grain * 10, _deband ? "on" : "off");
    return YES;
}

- (void)draw:(id<MTLRenderPipelineState>)pipeline into:(id<MTLTexture>)target from:(NSArray<id<MTLTexture>> *)sources
       value:(float)value commands:(id<MTLCommandBuffer>)commands {
    [self draw:pipeline into:target from:sources values:simd_make_float4(value, 0, 0, 0) commands:commands];
}

- (void)draw:(id<MTLRenderPipelineState>)pipeline into:(id<MTLTexture>)target from:(NSArray<id<MTLTexture>> *)sources
      values:(simd_float4)values commands:(id<MTLCommandBuffer>)commands {
    [self draw:pipeline into:target half:0 from:sources values:values commands:commands];
}

// `half` 1 draws into the top half of the target and 2 into the bottom half, keeping the top.
- (void)draw:(id<MTLRenderPipelineState>)pipeline into:(id<MTLTexture>)target half:(int)half from:(NSArray<id<MTLTexture>> *)sources
      values:(simd_float4)values commands:(id<MTLCommandBuffer>)commands {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = half == 2 ? MTLLoadActionLoad : MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    if (half) [encoder setViewport:(MTLViewport){0, half == 2 ? target.height / 2.0 : 0, target.width, target.height / 2.0, 0, 1}];
    for (NSUInteger index = 0; index < sources.count; index++) [encoder setFragmentTexture:sources[index] atIndex:index];
    [encoder setFragmentBytes:&values length:sizeof(values) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}

- (void)present:(NSArray *)item {
    @synchronized (_pending) {
        if (_resync) { _resync = NO; _resynced++; return; }
    }
    @synchronized (_presentLock) {
        if (!_layer) return;
        CVPixelBufferRef buffer = (__bridge CVPixelBufferRef)item[0];
        size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer);
        if (!CVPixelBufferIsPlanar(buffer)) return;
        CGSize output = CGSizeMake(width, height);
        BOOL upscale = [self prepareUpscaleWidth:width height:height output:&output];
        CGSize whole = CGSizeMake(output.width, output.height * (_compare ? 2 : 1));
        if (!CGSizeEqualToSize(_layer.drawableSize, whole)) _layer.drawableSize = whole;
        CVMetalTextureRef luma = NULL, chroma = NULL;
        CVMetalTextureCacheCreateTextureFromImage(NULL, _presentTextures, buffer, NULL, MTLPixelFormatR8Unorm, width, height, 0, &luma);
        CVMetalTextureCacheCreateTextureFromImage(NULL, _presentTextures, buffer, NULL, MTLPixelFormatRG8Unorm, width / 2, height / 2, 1, &chroma);
        // The comparison view's lower picture is the last real frame, held through the generated one as a 30 fps player would.
        CVMetalTextureRef plainLuma = NULL, plainChroma = NULL;
        if (_compare) {
            if (![item[2] boolValue] || !_compareReal) { CVPixelBufferRelease(_compareReal); _compareReal = CVPixelBufferRetain(buffer); }
            size_t plainWidth = CVPixelBufferGetWidth(_compareReal), plainHeight = CVPixelBufferGetHeight(_compareReal);
            CVMetalTextureCacheCreateTextureFromImage(NULL, _presentTextures, _compareReal, NULL, MTLPixelFormatR8Unorm, plainWidth, plainHeight, 0, &plainLuma);
            CVMetalTextureCacheCreateTextureFromImage(NULL, _presentTextures, _compareReal, NULL, MTLPixelFormatRG8Unorm, plainWidth / 2, plainHeight / 2, 1, &plainChroma);
        }
        id<CAMetalDrawable> drawable = (luma && chroma && (!_compare || (plainLuma && plainChroma))) ? [_layer nextDrawable] : nil;
        if (!drawable) {
            if (luma) CFRelease(luma);
            if (chroma) CFRelease(chroma);
            if (plainLuma) CFRelease(plainLuma);
            if (plainChroma) CFRelease(plainChroma);
            return;
        }
        int half = _compare ? 1 : 0;
        double target = [item[1] doubleValue];
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            double presented = shown.presentedTime;
            @synchronized (self->_pending) {
                if (presented == 0) { self->_dropped++; return; }
                // A steady offset is compositor latency; judder is the offset changing between frames.
                int offset = (int)MAX(0, MIN(3, lround((presented - target) / self->_period)));
                self->_glass[offset]++;
                if (offset != self->_lastOffset) self->_shifts++;
                self->_lastOffset = offset;
                // After one late frame the layer keeps an extra drawable queued and every later frame arrives a refresh
                // late until a present is left out; half a second of that asks for one.
                self->_lateRun = offset >= 2 ? self->_lateRun + 1 : 0;
                if (self->_lateRun >= 30) { self->_lateRun = 0; self->_resync = YES; }
            }
        }];
        id<MTLCommandBuffer> commands = [_commands commandBuffer];
        float fullRange = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 1 : 0;
        NSArray *planes = @[CVMetalTextureGetTexture(luma), CVMetalTextureGetTexture(chroma)];
        // Grain goes on last, at the size of a source pixel, with a new pattern every frame.
        _grainSeed = fmodf(_grainSeed + 0.6180340f, 64.0f);
        simd_float4 last = simd_make_float4(0, _grain, _grainSeed, (float)width / (float)output.width);
        if (upscale) {
            [self draw:_presentPipeline into:_converted from:planes values:simd_make_float4(fullRange, 0, _grainSeed, 0) commands:commands];
            _upscaler.colorTexture = _converted;
            _upscaler.outputTexture = _upscaled;
            _upscaler.inputContentWidth = width;
            _upscaler.inputContentHeight = height;
            [_upscaler encodeToCommandBuffer:commands];
            if (_sharpened) {
                [self draw:_sharpenPipeline into:_sharpened from:@[_upscaled] value:_sharpen commands:commands];
                [self draw:_enlargePipeline into:drawable.texture half:half from:@[_sharpened] values:last commands:commands];
            } else {
                last.x = _sharpen;
                [self draw:_sharpenPipeline into:drawable.texture half:half from:@[_upscaled] values:last commands:commands];
            }
        } else {
            last.x = fullRange;
            [self draw:_presentPipeline into:drawable.texture half:half from:planes values:last commands:commands];
        }
        if (_compare) {
            float plainRange = CVPixelBufferGetPixelFormatType(_compareReal) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 1 : 0;
            [self draw:_plainPipeline into:drawable.texture half:2 from:@[CVMetalTextureGetTexture(plainLuma), CVMetalTextureGetTexture(plainChroma)]
                values:simd_make_float4(plainRange, 0, 0, 0) commands:commands];
        }
        [commands presentDrawable:drawable];
        double committed = HostNow();
        [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
            (void)item;
            CFRelease(luma);
            CFRelease(chroma);
            if (plainLuma) CFRelease(plainLuma);
            if (plainChroma) CFRelease(plainChroma);
            double took = done.GPUEndTime - done.GPUStartTime;
            // Rises at once with the slowest frame and comes down slowly; a middle frame's warp runs ahead of its present.
            double needed = MIN(0.020, MAX(0.005, done.GPUEndTime - committed + kLeadMargin));
            @synchronized (self->_pending) {
                self->_presentSum += took;
                self->_presentCount++;
                self->_lead = needed > self->_lead ? needed : self->_lead + 0.02 * (needed - self->_lead);
            }
        }];
        [commands commit];
    }
}

- (double)refreshAtOrAfter:(double)time {
    double period, grid;
    @synchronized (_pending) { period = _period; grid = _slotVsync; }
    return grid + ceil((time - grid) / period - 1e-6) * period;
}

- (double)earliestRefresh {
    double lead;
    @synchronized (_pending) { lead = _lead; }
    return [self refreshAtOrAfter:HostNow() + lead];
}

- (void)showRest {
    if (!_restFrame) return;
    double target = MAX(_lastTarget + _period, [self earliestRefresh]);
    [self show:_restNative target:target middle:NO];
    _lastTarget = target;
    [self rememberInput:_restFrame native:_restNative flowInput:NULL at:_restTime];
    CVPixelBufferRelease(_restFrame);
    _restFrame = NULL;
    CVPixelBufferRelease(_restNative);
    _restNative = NULL;
}

// Keeps what the next pair needs of the frame just shown; `flowInput`, if any, is taken over.
- (void)rememberInput:(CVPixelBufferRef)input native:(CVPixelBufferRef)native flowInput:(CVPixelBufferRef)flowInput at:(double)time {
    CVPixelBufferRetain(input);
    CVPixelBufferRelease(_previousFrame);
    _previousFrame = input;
    _previousTime = time;
    CVPixelBufferRef kept = (_dumpDirectory || _flow) ? CVPixelBufferRetain(native) : NULL;
    CVPixelBufferRelease(_previousNative);
    _previousNative = kept;
    CVPixelBufferRelease(_previousFlowInput);
    _previousFlowInput = flowInput;
}

- (BOOL)wantsDump {
    return _dumpDirectory && _lastMean > 6.0 && _dumpCount < 15 && _dumpCandidates++ % 10 == 0;
}

// The middle frame between the previous frame and this one, ready to show, or NULL.
- (CVPixelBufferRef)middleTo:(CVPixelBufferRef)native input:(CVPixelBufferRef)input received:(double)received {
    double begin = HostNow();
    CVPixelBufferRef middle = NULL, rough = NULL;
    if (_flow && _previousNative) {
        middle = [self flowMiddleFrom:_previousNative at:_previousTime to:native at:received smallPrevious:_previousFrame smallCurrent:input rough:&rough];
        if (middle) { CVPixelBufferRelease(rough); rough = NULL; }
    } else {
        rough = [self interpolateFrom:_previousFrame at:_previousTime to:input at:received];
    }
    _interpSum += HostNow() - begin;
    if (!middle && !rough) return NULL;
    _interpolated++;
    if (middle) {
        if ([self wantsDump]) [self dumpPrevious:_previousNative middle:middle current:native nativePrevious:NULL nativeCurrent:NULL];
        return middle;
    }
    // The network's frame alone: brought up to the stream's size if it was made at 1280x720.
    if ([self wantsDump]) [self dumpPrevious:_previousFrame middle:rough current:input nativePrevious:_previousNative nativeCurrent:native];
    BOOL large = CVPixelBufferGetWidth(native) == (size_t)kProcessWidth * 3 / 2 && CVPixelBufferGetHeight(native) == (size_t)kProcessHeight * 3 / 2;
    middle = [self finished:rough large:large];
    CVPixelBufferRelease(rough);
    return middle;
}

// SMOOTH_PREDICT: the real frame goes out at once and the generated one follows it, predicted from the last two.
- (void)predictFrom:(CVPixelBufferRef)native input:(CVPixelBufferRef)input received:(double)received paired:(BOOL)paired
               step:(double)step gap:(double)gap {
    double period;
    @synchronized (_pending) { period = _period; }
    double afterPrevious = _lastTarget + step;
    double earliest = [self earliestRefresh], lead;
    @synchronized (_pending) { lead = _lead; }
    // The real frame waits a refresh if the predicted one could not be ready for the refresh after it.
    if (paired) earliest = MAX(earliest, [self refreshAtOrAfter:received + _makeTime + lead] - step);
    if (afterPrevious > earliest + 2 * step + period / 2) afterPrevious = earliest;
    double target = MAX(afterPrevious, earliest);
    BOOL held = target > afterPrevious + period / 2;
    if (held && _lastTarget > 0 && gap < 0.100) _holds += (int)llround((target - afterPrevious) / step);
    [self show:native target:target middle:NO];
    _delaySum += target - received;
    _delayCount++;
    // Late frames push the schedule back a refresh at a time. Once two seconds of frames would all have made the
    // refresh before theirs with 3 ms over, one predicted frame is left out and the schedule moves up by it.
    double needed = MAX(HostNow() + lead, received + _makeTime + lead - step);
    _spare = (paired && !held && _spareCount > 0) ? MIN(_spare, afterPrevious - needed) : afterPrevious - needed;
    _spareCount = (paired && !held) ? _spareCount + 1 : 0;
    if (_spareCount >= 60) {
        if (_spare > step + 0.003) { paired = NO; _skipped++; }
        _spareCount = 0;
    }
    CVPixelBufferRef ahead = paired ? [self middleTo:native input:input received:received] : NULL;
    double took = HostNow() - received;
    if (ahead) _makeTime = MIN(0.030, took > _makeTime ? took : _makeTime + 0.02 * (took - _makeTime));
    if (ahead && [self earliestRefresh] < target + step + period / 2) {
        target += step;
        [self show:ahead target:target middle:YES];
    } else if (ahead) {
        _skipped++;
    }
    CVPixelBufferRelease(ahead);
    _lastTarget = target;
    [self rememberInput:input native:native flowInput:_currentFlowInput at:received];
    _currentFlowInput = NULL;
}

- (void)handle:(CVPixelBufferRef)native small:(CVPixelBufferRef)small input:(CVPixelBufferRef)input received:(double)received {
    if (_statsStart == 0) _statsStart = received;
    _received++;
    NSUInteger generation = ++_generation;
    CVPixelBufferRelease(_restFrame);
    _restFrame = NULL;
    CVPixelBufferRelease(_restNative);
    _restNative = NULL;

    if ([self isDuplicate:small received:received]) {
        _restFrame = CVPixelBufferRetain(input);
        _restNative = CVPixelBufferRetain(native);
        _restTime = received;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), _queue, ^{
            if (self->_generation == generation) [self showRest];
        });
    } else {
        _unique++;
        if (_sceneCut) _cuts++;
        double gap = _previousFrame ? received - _previousTime : 0;
        if (gap > 0.025 && gap < 0.045) _sourceInterval += 0.1 * (gap - _sourceInterval);
        double period;
        @synchronized (_pending) { period = _period; }
        double step = MAX(1.0, round(_sourceInterval / 2 / period)) * period;

        BOOL paired = _previousFrame && gap > 1.5 * step && gap < 0.100 && !_sceneCut;
        if (_predict && _flow) {
            [self predictFrom:native input:input received:received paired:paired step:step gap:gap];
            if (received - _statsStart >= 2.0) [self report:received];
            return;
        }
        CVPixelBufferRef middleOut = NULL;
        if (paired) middleOut = [self middleTo:native input:input received:received];

        double afterPrevious = _lastTarget + step;
        double earliest = [self earliestRefresh];
        if (afterPrevious > earliest + 2 * step + period / 2) afterPrevious = earliest;
        // The earliest refresh the frame can make: a fixed slot after arrival held it back and added holds near a boundary.
        double first = MAX(afterPrevious, earliest);
        if (middleOut && first - received > 3 * step + period / 2) {
            CVPixelBufferRelease(middleOut);
            middleOut = NULL;
            _skipped++;
        }
        if (_lastTarget > 0 && gap < 0.100 && first > afterPrevious + period / 2) _holds += (int)llround((first - afterPrevious) / step);
        if (middleOut) {
            [self show:middleOut target:first middle:YES];
            CVPixelBufferRelease(middleOut);
            first += step;
        }
        first = MAX(first, [self earliestRefresh]);
        [self show:native target:first middle:NO];
        _lastTarget = first;
        _delaySum += first - received;
        _delayCount++;
        [self rememberInput:input native:native flowInput:_currentFlowInput at:received];
        _currentFlowInput = NULL;
    }
    if (received - _statsStart >= 2.0) [self report:received];
}

// Prints (with SMOOTH_DEBUG) and resets the counters of the last two seconds.
- (void)report:(double)received {
    double elapsed = received - _statsStart;
    if (_debug) {
        int shown, missed, dropped, shifts, resynced, glass[4];
        double present, lead;
        @synchronized (_pending) {
            shown = _shown;
            missed = _missed;
            dropped = _dropped;
            shifts = _shifts;
            resynced = _resynced;
            memcpy(glass, _glass, sizeof(glass));
            memset(_glass, 0, sizeof(_glass));
            present = _presentCount ? _presentSum / _presentCount : 0;
            lead = _lead;
            _shown = _missed = _dropped = _shifts = _resynced = _presentCount = 0;
            _presentSum = 0;
        }
        fprintf(stderr, "smooth: in %.1f fps (unique %.1f) | out %.1f fps | held %d, skipped %d, missed %d, cuts %d | "
                "on glass +0/+1/+2/+3 %d/%d/%d/%d, shifts %d, dropped %d, resynced %d | "
                "interp %.1f ms, upscale %.1f ms, present %.1f ms GPU, lead %.1f ms | delay %.1f ms\n",
                _received / elapsed, _unique / elapsed, shown / elapsed, _holds, _skipped, missed, _cuts,
                glass[0], glass[1], glass[2], glass[3], shifts, dropped, resynced,
                _interpolated ? _interpSum / _interpolated * 1000 : 0, _scaled ? _scaleSum / _scaled * 1000 : 0, present * 1000, lead * 1000,
                _delayCount ? _delaySum / _delayCount * 1000 : 0);
    } else {
        @synchronized (_pending) { _shown = _missed = _dropped = _shifts = _resynced = _presentCount = 0; _presentSum = 0; memset(_glass, 0, sizeof(_glass)); }
    }
    _statsStart = received;
    _received = _unique = _interpolated = _scaled = _cuts = _holds = _skipped = _delayCount = 0;
    _interpSum = _scaleSum = _delaySum = 0;
}

- (void)submit:(CVPixelBufferRef)frame {
    double received = HostNow();
    CVPixelBufferRetain(frame);
    if (!_attached) {
        _attached = YES;
        dispatch_async(dispatch_get_main_queue(), ^{ [self attach]; });
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self unhide]; });
    dispatch_async(_queue, ^{
        [self prepare];
        OSType format = CVPixelBufferGetPixelFormatType(frame);
        BOOL showable = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
        BOOL fits = format == kProcessFormat && CVPixelBufferGetWidth(frame) == (size_t)kProcessWidth && CVPixelBufferGetHeight(frame) == (size_t)kProcessHeight;
        CVPixelBufferRef small = NULL;
        if (fits) {
            small = CVPixelBufferRetain(frame);
        } else {
            CVPixelBufferPoolCreatePixelBuffer(NULL, self->_smallPool, &small);
            if (small && VTPixelTransferSessionTransferImage(self->_transfer, frame, small) != noErr) { CVPixelBufferRelease(small); small = NULL; }
        }
        CVPixelBufferRef full = NULL;
        if (small && self->_fullPool) {
            CVPixelBufferPoolCreatePixelBuffer(NULL, self->_fullPool, &full);
            if (full) CVBufferPropagateAttachments(frame, full);
            if (full && VTPixelTransferSessionTransferImage(self->_transfer, frame, full) != noErr) { CVPixelBufferRelease(full); full = NULL; }
        }
        if (small) [self handle:(showable ? frame : small) small:small input:(full ?: small) received:received];
        CVPixelBufferRelease(full);
        CVPixelBufferRelease(small);
        CVPixelBufferRelease(frame);
    });
}
@end

static Smoother *Shared(void) {
    static Smoother *smoother;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ smoother = [Smoother new]; });
    return smoother;
}

void SmoothSubmit(CVPixelBufferRef frame) {
    [Shared() submit:frame];
}

void SmoothHide(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [Shared() hide]; });
}
