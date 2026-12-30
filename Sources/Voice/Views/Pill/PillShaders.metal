// The pill's one body: a signed distance field of up to four rounded rectangles (the pill and the
// pieces that bud off it), blended with a smooth minimum so they melt into and out of each other.
//
// Geometry: `g` holds 6 floats per slot: x, y, width, height, corner radius, melt (0...1, see `pillSDF`).
// Coordinates are points in the view the shader is applied to (top-left origin).
//
// pillPlate  - flat skins: fill, thin edge, soft shadow, progress glow.
// pillGlass  - glass skins: refracts the layer (a capture of what is behind the pill) through a
//              bevelled body with chromatic dispersion, a little frost, a bright rim, a specular
//              band, an inner shade and a tint, plus the same shadow and progress glow.

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

static float sdRoundRect(float2 p, float2 centre, float2 halfSize, float radius) {
    float2 q = abs(p - centre) - halfSize + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

static float smin(float a, float b, float k) {
    if (k <= 0.0) return min(a, b);
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

/// Under a camera notch (`dock`: where the notch ends, its middle, how wide the part is that goes up into it, on):
/// the body hangs from the notch as one shape. As wide as the notch its sides run straight up into it; wider, it
/// steps out with a small round shoulder.
static float drawerSDF(float2 p, float4 body, float radius, float4 dock) {
    float shoulder = max(0.0, (body.z - dock.z) * 0.5);
    float2 halfSize = body.zw * 0.5, centre = body.xy + halfSize;
    float bottom = min(radius, min(halfSize.x, halfSize.y));
    float r = p.y > centre.y ? bottom : min(bottom, shoulder);
    float d = sdRoundRect(p, centre, halfSize, r);
    float2 neck = float2(dock.z * 0.5, (body.y + 60.0) * 0.5);
    return smin(d, sdRoundRect(p, float2(dock.y, body.y - neck.y), neck, 0.0), min(10.0, shoulder));
}

/// The sixth float of a piece is how much it may melt: 0 = not there, 1 = a piece on its own with the full neck,
/// almost 0 = taken in, so it only makes the pill longer.
static float pillSDF(float2 p, device const float *g, int count, float k, float4 dock) {
    float d = 1e5;
    int slots = count / 6;
    for (int i = 0; i < slots; i++) {
        float w = g[i * 6 + 2], h = g[i * 6 + 3], loose = g[i * 6 + 5];
        if (loose <= 0.002 || w < 0.25 || h < 0.25) continue;
        if (i == 0 && dock.w > 0.5) { d = drawerSDF(p, float4(g[0], g[1], w, h), g[4], dock); continue; }
        float2 halfSize = float2(w, h) * 0.5;
        float r = min(g[i * 6 + 4], min(halfSize.x, halfSize.y));
        float di = sdRoundRect(p, float2(g[i * 6], g[i * 6 + 1]) + halfSize, halfSize, r);
        d = d > 9e4 ? di : smin(d, di, k * (loose <= 0.011 ? 0.0 : loose));
    }
    return d;
}

static float2 pillNormal(float2 p, device const float *g, int count, float k, float4 dock) {
    float e = 0.75;
    float dx = pillSDF(p + float2(e, 0), g, count, k, dock) - pillSDF(p - float2(e, 0), g, count, k, dock);
    float dy = pillSDF(p + float2(0, e), g, count, k, dock) - pillSDF(p - float2(0, e), g, count, k, dock);
    float2 n = float2(dx, dy);
    float len = length(n);
    return len > 1e-4 ? n / len : float2(0, 0);
}

/// The progress glow: a bright rounded bar of light inside a dark track, with a soft bloom that bleeds
/// past the bar, lights the glass around it and spills a little outside the body.
/// `glow.x` = fill 0...1 (negative = off), `glow.y` = sheen phase 0...1, `glow.z` = completion flash
/// 0...1, `glow.w` = strength 0...1. The bar runs along the body's long side: left to right on a
/// wide body, bottom to top on a tall one (side docks).
struct GlowSample {
    float core;     // 0...1 coverage of the bright bar
    float lum;      // the bar's brightness where it covers (core, sheen)
    float halo;     // bloom light at this point (inside and outside the bar)
    float track;    // 0...1 coverage of the track the bar runs in
};

static GlowSample progressGlow(float2 p, device const float *g, float4 glow, float pixel, float soft) {
    GlowSample o = { 0.0, 0.0, 0.0, 0.0 };
    if (glow.x < 0.0 || glow.w <= 0.001) return o;
    float x = g[0], y = g[1], w = max(g[2], 1.0), h = max(g[3], 1.0);
    bool vertical = h > w * 1.15;
    float shortSide = vertical ? w : h;
    // Prompt polish (`soft`): colour poured through the whole body with a feathered front, not a capsule in a slot.
    float inset = soft > 0.5 ? 0.75 : clamp(shortSide * 0.1, 2.0, 3.5);
    float2 trackOrigin = float2(x + inset, y + inset);
    float2 trackSize = max(float2(w, h) - 2.0 * inset, float2(1.0));
    float trackRadius = min(max(g[4] - inset, 0.0), min(trackSize.x, trackSize.y) * 0.5);
    float2 trackHalf = trackSize * 0.5;
    float td = sdRoundRect(p, trackOrigin + trackHalf, trackHalf, trackRadius);
    o.track = smoothstep(pixel, -pixel, td);

    float f = clamp(glow.x, 0.0, 1.0);
    float2 fillSize, fillOrigin;
    float u;  // 0 at the start of the track, 1 at its end
    if (vertical) {
        fillSize = float2(trackSize.x, max(0.5, trackSize.y * f));
        fillOrigin = float2(trackOrigin.x, trackOrigin.y + trackSize.y - fillSize.y);
        u = (trackOrigin.y + trackSize.y - p.y) / trackSize.y;
    } else {
        fillSize = float2(max(0.5, trackSize.x * f), trackSize.y);
        fillOrigin = trackOrigin;
        u = (p.x - trackOrigin.x) / trackSize.x;
    }
    float2 fillHalf = fillSize * 0.5;
    float fillRadius = min(trackRadius, min(fillHalf.x, fillHalf.y));
    float fd = sdRoundRect(p, fillOrigin + fillHalf, fillHalf, fillRadius);
    // A very short bar is thin as well as short, so 2 % reads as a sliver of light, not a dot.
    float presence = smoothstep(0.0, 0.035, f);
    o.core = smoothstep(pixel, -pixel, fd) * presence;
    if (soft > 0.5) {
        float along = vertical ? trackSize.y : trackSize.x;
        float front = smoothstep(0.0, 1.0, (f - u) * along / min(34.0, max(f * along, 1.0)));
        o.core *= mix(front, 1.0, smoothstep(0.86, 1.0, f));
    }
    // Brightest along the bar's middle, a touch softer toward its sides; a sheen walks along it.
    float depth = clamp(-fd / max(min(fillHalf.x, fillHalf.y), 1.0), 0.0, 1.0);
    float band = (glow.y * 1.5 - 0.25) * max(f, 0.2);
    float sheen = exp(-pow((u - band) / 0.11, 2.0));
    o.lum = 0.86 + 0.1 * smoothstep(0.0, 0.55, depth) + 0.1 * sheen;
    // Bloom: a tight bright falloff and a wide soft one, both stronger at the leading edge.
    float outside = max(fd, 0.0);
    float lead = vertical ? smoothstep(fillOrigin.y + 6.0, fillOrigin.y - 4.0, p.y)
                          : smoothstep(fillOrigin.x + fillSize.x - 6.0, fillOrigin.x + fillSize.x + 4.0, p.x);
    float spread = 1.0 + 0.9 * glow.z;
    o.halo = (exp(-outside / (4.5 * spread)) * 0.85 + exp(-outside / (13.0 * spread)) * 0.42) * (1.0 + 0.25 * lead) * presence;
    return o;
}

/// Lights a pixel inside the body with the glow: darkens the track, lays the bloom over it, then the bar.
static float3 glowColor(float2 p, device const float *g, float potato, float fill) {
    if (potato < 0.5) return float3(1.0, 0.995, 0.985);
    // Prompt polish: deep indigo at the start, through azure, to a bright aqua leading edge.
    // Dark enough along its length for white ink; the bloom takes the same hue.
    // Measured along the filled part, so the bright end always sits at the leading edge.
    float t = saturate((p.x - g[0]) / max(g[2] * clamp(fill, 0.2, 1.0), 1.0));
    float3 c = mix(float3(0.36, 0.28, 0.96), float3(0.15, 0.47, 1.0), smoothstep(0.0, 0.55, t));
    c = mix(c, float3(0.20, 0.74, 1.0), smoothstep(0.45, 0.92, t));
    // A soft vertical falloff so the bar reads as lit glass, not a flat fill.
    float v = saturate((p.y - g[1]) / max(g[3], 1.0));
    return c * (1.06 - 0.16 * v);
}

static float3 applyGlow(float3 rgb, GlowSample gs, float4 glow, float3 lightColor) {
    float s = clamp(glow.w, 0.0, 1.0);
    float flash = clamp(glow.z, 0.0, 1.0);
    float3 white = lightColor;
    rgb = mix(rgb, float3(0.018, 0.018, 0.022), 0.82 * gs.track * s);
    float halo = gs.halo * (0.34 + 0.5 * flash) * s;
    rgb += white * halo * (1.0 - gs.core);
    rgb = mix(rgb, white * min(1.0, gs.lum + 0.2 * flash), gs.core * s);
    rgb += white * flash * 0.14 * s;
    return rgb;
}

/// The bloom that spills outside the body, as premultiplied white light.
static float outerGlow(GlowSample gs, float4 glow) {
    float s = clamp(glow.w, 0.0, 1.0);
    return clamp(gs.halo * (0.42 + 0.45 * clamp(glow.z, 0.0, 1.0)) * s, 0.0, 0.85);
}

[[ stitchable ]] half4 pillPlate(float2 p, half4 color,
                                 device const float *g, int count,
                                 float k, float pixel,
                                 half4 fill, half4 edge, float edgeWidth,
                                 half4 shadow, float shadowRadius, float shadowY,
                                 half4 light, float4 glow, float2 pointer, float hover, float potato, float4 dock) {
    float d = pillSDF(p, g, count, k, dock);
    float coverage = smoothstep(pixel, -pixel, d);
    // Soft shadow, under the body only.
    float ds = pillSDF(p - float2(0, shadowY), g, count, k, dock);
    float shadowAlpha = float(shadow.a) * (1.0 - smoothstep(-shadowRadius * 0.4, shadowRadius, ds)) * (1.0 - coverage);
    GlowSample gs = progressGlow(p, g, glow, pixel, potato);
    float3 accent = glowColor(p, g, potato, glow.x);
    // SwiftUI hands colours over premultiplied. Mixed in as they came, a white edge at 20 % drew as dark grey.
    float3 rimInk = float3(edge.rgb) / max(float(edge.a), 0.001);
    if (coverage <= 0.0) {
        float bloom = outerGlow(gs, glow);
        float sa = shadowAlpha * (1.0 - bloom);
        return half4(half3(accent * bloom + float3(shadow.rgb) * sa), half(bloom + sa));
    }

    float3 rgb = float3(fill.rgb);
    float alpha = float(fill.a);
    // A soft fall-off through the top of the body, a thin bevel just inside the rim, and a rim that is bright on top,
    // quiet on the sides and picks up a little again underneath. `light.a` is the strength, 0 leaves the plate flat.
    // Lighting only: nothing behind the pill is read, so it costs no screen capture.
    float gloss = float(light.a);
    float rimLight = 1.0;
    if (gloss > 0.001) {
        float size = min(g[2], g[3]);
        float scale = smoothstep(6.0, 26.0, size);
        float fall = max(0.0, p.y - g[1]) / 26.0;
        rgb += gloss * scale * (0.42 * exp(-fall * 2.2));
        rgb *= 1.0 - 0.25 * gloss * scale * smoothstep(0.0, 1.0, (p.y - g[1]) / max(g[3], 1.0));
        if (d > -5.0) {
            float2 n = pillNormal(p, g, count, k, dock);
            float top = max(0.0, -n.y), under = max(0.0, n.y);
            float bevel = smoothstep(-3.5, -0.5, d);
            rgb += gloss * scale * bevel * bevel * (0.3 * top + 0.08 * under);
            rimLight = 0.5 + 1.35 * top * top + 0.45 * under * under;
        }
    }
    if (hover > 0.0) {
        float spot = smoothstep(46.0, 0.0, length(p - pointer)) * 0.02 * hover;
        rgb += spot;
    }
    // One thin straight edge.
    float rim = smoothstep(-edgeWidth - pixel, -edgeWidth + pixel, d);
    float rimAlpha = min(1.0, float(edge.a) * rimLight);
    rgb = mix(rgb, rimInk, rim * rimAlpha);
    alpha = max(alpha, rim * rimAlpha);
    // The progress glow lights the plate (and makes it opaque where it shines).
    if (glow.x >= 0.0) {
        rgb = clamp(applyGlow(rgb, gs, glow, accent), 0.0, 1.0);
        alpha = mix(alpha, 1.0, clamp(glow.w, 0.0, 1.0) * 0.9);
    }
    float a = alpha * coverage;
    // Inside the antialiased rim the outer bloom still shows through.
    float bloom = outerGlow(gs, glow) * (1.0 - a);
    float s = max(0.0, shadowAlpha * (1.0 - a - bloom));
    return half4(half3(rgb * a + accent * bloom + float3(shadow.rgb) * s), half(a + bloom + s));
}

/// Keep the centre of the glass clear, with a small subpixel softening. The
/// earlier wide, sparse blur repeated fine background details as ghost outlines.
static float3 frosted(SwiftUI::Layer layer, float2 q, float r) {
    if (r <= 0.01) return float3(layer.sample(q).rgb);
    float distance = min(r * 0.15, 0.75);
    float2 dx = float2(distance, 0.0), dy = float2(0.0, distance);
    float3 color = float3(layer.sample(q).rgb) * 0.6;
    color += (float3(layer.sample(q + dx).rgb) + float3(layer.sample(q - dx).rgb)
            + float3(layer.sample(q + dy).rgb) + float3(layer.sample(q - dy).rgb)) * 0.1;
    return color;
}

struct ScreenBehind {
    SwiftUI::Layer layer;
    float3 at(float2 q, float r) const { return frosted(layer, q, r); }
};
struct ToneBehind {
    float3 tone;
    float3 at(float2, float) const { return tone; }
};

template <typename Behind>
static half4 glassBody(float2 p, Behind behind,
                                 device const float *g, int count,
                                 float k, float pixel,
                                 half4 tint, half4 rimColor, float bevel, float refraction,
                                 float dispersion, float frost, float magnify, float dark, float saturation,
                                 half4 shadow, float shadowRadius, float shadowY,
                                 half4 light, float4 glow, float2 pointer, float hover, float potato, float drift, float4 dock) {
    float d = pillSDF(p, g, count, k, dock);
    float coverage = smoothstep(pixel, -pixel, d);
    float ds = pillSDF(p - float2(0, shadowY), g, count, k, dock);
    float shadowAlpha = float(shadow.a) * (1.0 - smoothstep(-shadowRadius * 0.4, shadowRadius, ds)) * (1.0 - coverage);
    GlowSample gs = progressGlow(p, g, glow, pixel, potato);
    float3 accent = glowColor(p, g, potato, glow.x);
    if (coverage <= 0.0) {
        float bloom = outerGlow(gs, glow);
        float sa = shadowAlpha * (1.0 - bloom);
        return half4(half3(accent * bloom + float3(shadow.rgb) * sa), half(bloom + sa));
    }

    // Surface: a circular bevel `bevel` points wide, flat in the middle. `s` runs 0 (flat) to 1
    // (rim); `bend` is the bevel's slope, near zero inside and steep at the rim.
    float2 n = pillNormal(p, g, count, k, dock);
    float s = clamp(1.0 + d / bevel, 0.0, 1.0);
    float bend = 1.0 - sqrt(max(0.0, 1.0 - s * s));

    // A lens bend at the rim, frost and tint from the skin, the rim picking up the colour just outside it, one sharp
    // hairline of edge light, a faint prism only on the lit bevel. Cards (big bodies) frost and darken more so their
    // words always read.
    float2 centre = float2(g[0] + g[2] * 0.5, g[1] + g[3] * 0.5);
    float big = clamp((min(g[2], g[3]) - 60.0) / 70.0, 0.0, 1.0);
    float2 offset = (centre - p) * magnify * (1.0 - s) * (1.0 - big) - n * refraction * bend;
    float2 spread = n * dispersion * (0.2 + bend);
    float blur = frost + big * 9.0;
    float3 base = behind.at(p + offset, blur);
    float3 weights = float3(0.2126, 0.7152, 0.0722);
    float3 col = mix(float3(dot(base, weights)), base, saturation);
    // Keep the background monochrome when requested, but preserve the subtle
    // colour separation caused by light bending through the bevel itself.
    if (dispersion > 0.01 && s > 0.05) {
        float3 dispersed = base;
        dispersed.r = behind.at(p + offset - spread, blur).r;
        dispersed.b = behind.at(p + offset + spread, blur).b;
        float3 difference = dispersed - base;
        col += (difference - float3(dot(difference, weights))) * 0.25;
    }
    float3 tintRGB = mix(float3(tint.rgb), float3(0.03, 0.03, 0.04), big * 0.85);
    float tintAmount = mix(float(tint.a), max(float(tint.a), 0.8), big);
    col = mix(col, tintRGB, tintAmount * mix(0.85, 1.0, 1.0 - s));
    // `drift` is time / cycle seconds (0 at rest, so the sheen rests as a faint diagonal gradient instead of
    // switching off). Kept whisper-quiet: 0.028 in the flat middle, a touch more on the bevel.
    if (drift >= 0.0) {
        float span = max(g[2] + g[3], 1.0);
        float phase = fract(drift + (p.x - g[0] + p.y - g[1]) / span);
        float sheen = smoothstep(0.0, 0.35, phase) * smoothstep(1.0, 0.65, phase);
        col += sheen * 0.028 * (1.0 - big) * (0.6 + 0.4 * s);
    }

    float2 lightDir = normalize(float2(0.32, -0.95));
    float facing = max(0.0, dot(n, lightDir));
    float back = max(0.0, dot(n, -lightDir));
    float lit = pow(facing, 1.5) + 0.4 * pow(back, 2.0);
    // Environment light: the rim takes on what is just outside it.
    if (s > 0.55) {
        float3 env = behind.at(p + n * 22.0, 8.0);
        float envAmount = dark > 0.5 ? 0.25 : 0.32;
        col += env * envAmount * smoothstep(0.55, 1.0, s) * (0.35 + 0.65 * lit);
    }
    // Prism: a faint spectrum across the lit bevel only.
    float3 prism = 0.5 + 0.5 * cos(6.2831 * (s * 1.3 + float3(0.0, 0.33, 0.67)));
    col += (prism - 0.5) * dispersion * 0.012 * smoothstep(0.45, 0.9, s) * lit;
    // A whisper of light inside, brighter toward the top.
    float vertical = clamp((p.y - g[1]) / max(g[3], 1.0), 0.0, 1.0);
    col += (dark > 0.5 ? 0.03 : 0.05) * (1.0 - vertical) * (1.0 - vertical) * (1.0 - s);
    // Rim: thin Fresnel plus one sharp specular streak, then a crisp 1 px hairline of edge light.
    col += float3(rimColor.rgb) * (pow(s, 6.0) * 0.12 * (0.3 + lit) + pow(facing, 14.0) * smoothstep(0.75, 1.0, s) * 0.5)
        * float(rimColor.a);
    float hairline = smoothstep(-0.9 - pixel, -0.15, d) * (1.0 - smoothstep(-0.15, 0.4, d));
    col = mix(col, float3(rimColor.rgb), hairline * (0.22 + 0.48 * lit + 0.05 * hover) * float(rimColor.a));

    // The progress glow: a dark track, the bright bar and its bloom lighting the glass and the rim.
    (void)light;
    if (glow.x >= 0.0) col = applyGlow(col, gs, glow, accent);
    // Hover: no cursor-following spotlight beyond a faint lift.
    if (hover > 0.0) col += smoothstep(52.0, 0.0, length(p - pointer)) * 0.02 * hover;

    col = clamp(col, 0.0, 1.0);
    float a = coverage;
    float bloom = outerGlow(gs, glow) * (1.0 - a);
    float sh = max(0.0, shadowAlpha * (1.0 - a - bloom));
    return half4(half3(col * a + accent * bloom + float3(shadow.rgb) * sh), half(a + bloom + sh));
}

/// See-through glass: over a capture of what is behind the pill.
[[ stitchable ]] half4 pillGlass(float2 p, SwiftUI::Layer layer,
                                 device const float *g, int count,
                                 float k, float pixel,
                                 half4 tint, half4 rimColor, float bevel, float refraction,
                                 float dispersion, float frost, float magnify, float dark, float saturation,
                                 half4 shadow, float shadowRadius, float shadowY,
                                 half4 light, float4 glow, float2 pointer, float hover, float potato, float drift, float4 dock) {
    return glassBody(p, ScreenBehind{layer}, g, count, k, pixel, tint, rimColor, bevel, refraction, dispersion, frost, magnify, dark, saturation, shadow, shadowRadius, shadowY, light, glow, pointer, hover, potato, drift, dock);
}

/// Black glass: the same glass over one still tone, so no screen is captured and nothing behind it can show.
[[ stitchable ]] half4 pillSolidGlass(float2 p, half4 color, float tone,
                                 device const float *g, int count,
                                 float k, float pixel,
                                 half4 tint, half4 rimColor, float bevel, float refraction,
                                 float dispersion, float frost, float magnify, float dark, float saturation,
                                 half4 shadow, float shadowRadius, float shadowY,
                                 half4 light, float4 glow, float2 pointer, float hover, float potato, float drift, float4 dock) {
    return glassBody(p, ToneBehind{float3(tone)}, g, count, k, pixel, tint, rimColor, bevel, refraction, dispersion, frost, magnify, dark, saturation, shadow, shadowRadius, shadowY, light, glow, pointer, hover, potato, drift, dock);
}
