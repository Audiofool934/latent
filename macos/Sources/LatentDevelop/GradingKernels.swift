import CoreImage

/// Latent's own tone and colour step, applied after Apple's RAW engine.
///
/// The input is Core Image's extended linear sRGB with highlights above 1 still present. The
/// steps run in linear Display P3, so colours outside sRGB stay positive and keep their hue.
enum GradingKernels {
    struct Set {
        let logLuma: CIColorKernel
        let square: CIColorKernel
        let guideCoefficients: CIColorKernel
        let grade: CIColorKernel
        let edgeMask: CIColorKernel
    }

    /// Compiling from source needs no separate Metal build step in SwiftPM. It runs once.
    static let shared: Result<Set, any Error> = Result {
        let kernels = try CIKernel.kernels(withMetalString: source)
        func kernel(_ name: String) throws -> CIColorKernel {
            guard let kernel = kernels.first(where: { $0.name == name }) as? CIColorKernel else {
                throw DevelopError.graphicsUnavailable
            }
            return kernel
        }
        return Set(logLuma: try kernel("latentLogLuma"), square: try kernel("latentSquare"),
                   guideCoefficients: try kernel("latentGuideCoefficients"), grade: try kernel("latentGrade"),
                   edgeMask: try kernel("latentEdgeMask"))
    }

    private static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    constant float3 lumaP3 = float3(0.22897, 0.69174, 0.07929);

    static float3 toP3(float3 c) {
        return float3(dot(c, float3(0.82246197, 0.17753803, -0.00000000)),
                      dot(c, float3(0.03319420, 0.96680580, -0.00000000)),
                      dot(c, float3(0.01708263, 0.07239744, 0.91051993)));
    }

    static float3 fromP3(float3 c) {
        return float3(dot(c, float3(1.22494018, -0.22494018, -0.00000000)),
                      dot(c, float3(-0.04205695, 1.04205695, 0.00000000)),
                      dot(c, float3(-0.01963755, -0.07863605, 1.09827360)));
    }

    static float logLuma(float3 rgb) { return log2(max(dot(rgb, lumaP3), 0.0) + 0.0005); }

    // A guided filter finds the brightness of a region without crossing strong edges, so
    // highlight and shadow changes keep local contrast and leave no halo.
    [[stitchable]] float4 latentLogLuma(coreimage::sample_t s) {
        return float4(logLuma(toP3(s.rgb)), 0.0, 0.0, 1.0);
    }

    [[stitchable]] float4 latentSquare(coreimage::sample_t s) {
        return float4(s.r, s.r * s.r, 0.0, 1.0);
    }

    [[stitchable]] float4 latentGuideCoefficients(coreimage::sample_t mean) {
        float variance = max(mean.g - mean.r * mean.r, 0.0);
        float a = variance / (variance + 0.35);
        return float4(a, mean.r * (1.0 - a), 0.0, 1.0);
    }

    // The screen's ten-bit format keeps only four levels of alpha.
    [[stitchable]] float4 latentEdgeMask(coreimage::sample_t s) {
        return float4(round(saturate(s.a) * 3.0) / 3.0);
    }

    // Matches the highlight roll-off Apple applies to its standard-range output.
    static float shoulder(float x) {
        return x <= 0.45 ? x : 0.45 + 0.55 * tanh((x - 0.45) / 0.55);
    }

    static float encode(float x) { return pow(max(x, 0.0), 1.0 / 2.2); }
    static float decode(float x) { return pow(max(x, 0.0), 2.2); }

    static float toneCurve(float x, float contrast, float whites, float blacks) {
        x = max(x, 0.0);
        x = 0.18 * pow(x / 0.18, contrast);
        float q = encode(x);
        q += whites * 0.16 * q * q * smoothstep(0.25, 1.0, q);
        float dark = 1.0 - min(q, 1.0);
        q += blacks * 0.09 * dark * dark * dark * dark;
        return shoulder(decode(q));
    }

    static float3 toOklab(float3 c) {
        float3 lms = float3(dot(c, float3(0.48137986, 0.46211837, 0.05650177)),
                            dot(c, float3(0.22883194, 0.65321682, 0.11795124)),
                            dot(c, float3(0.08394575, 0.22416527, 0.69188898)));
        lms = sign(lms) * pow(abs(lms), 1.0 / 3.0);
        return float3(dot(lms, float3(0.21045426, 0.79361779, -0.00407205)),
                      dot(lms, float3(1.97799850, -2.42859221, 0.45059371)),
                      dot(lms, float3(0.02590404, 0.78277172, -0.80867577)));
    }

    static float3 fromOklab(float3 c) {
        float3 lms = float3(c.x + 0.39633778 * c.y + 0.21580376 * c.z,
                            c.x - 0.10556135 * c.y - 0.06385417 * c.z,
                            c.x - 0.08948418 * c.y - 1.29148555 * c.z);
        lms = lms * lms * lms;
        return float3(dot(lms, float3(3.12776893, -2.25713571, 0.12936678)),
                      dot(lms, float3(-1.09100899, 2.41333167, -0.32232268)),
                      dot(lms, float3(-0.02601081, -0.50804131, 1.53405212)));
    }

    // tone: highlights, shadows, contrast exponent, whites. color: blacks, vibrance, saturation, active.
    [[stitchable]] float4 latentGrade(coreimage::sample_t s, coreimage::sample_t guide, float4 tone, float4 color) {
        float3 rgb = max(toP3(s.rgb), 0.0);

        float region = guide.r * logLuma(rgb) + guide.g;
        float p = encode(exp2(region));
        float bright = smoothstep(0.45, 1.0, p) + 0.5 * max(region, 0.0);
        float dark = 1.0 - smoothstep(0.08, 0.6, p);
        rgb *= exp2(tone.x * 1.25 * bright + tone.y * 1.5 * dark);

        // The curve runs on the largest and smallest channel, and the middle one keeps its
        // place between them. That keeps the hue when contrast changes.
        float high = max3(rgb.r, rgb.g, rgb.b);
        float low = min3(rgb.r, rgb.g, rgb.b);
        float newHigh = toneCurve(high, tone.z, tone.w, color.x);
        float newLow = toneCurve(low, tone.z, tone.w, color.x);
        float span = high - low;
        rgb = span > 1e-6 ? newLow + (newHigh - newLow) * (rgb - low) / span : float3(newHigh);

        if (color.w > 0.5) {
            float3 lab = toOklab(rgb);
            float chroma = length(lab.yz);
            // Vibrance reaches muted colours first and holds back on skin tones.
            float muted = 1.0 - smoothstep(0.02, 0.28, chroma);
            float hue = atan2(lab.z, lab.y);
            float skin = exp(-pow((hue - 0.85) / 0.35, 2.0));
            float amount = color.y * (color.y > 0.0 ? muted * (1.0 - 0.5 * skin) : 0.4 + 0.6 * muted);
            lab.yz *= max(0.0, (1.0 + 0.9 * amount) * (1.0 + color.z));
            rgb = fromOklab(lab);
            // Bring colours that left the display range back toward their own grey.
            float gray = clamp(dot(rgb, lumaP3), 0.0, 1.0);
            float top = max3(rgb.r, rgb.g, rgb.b);
            float bottom = min3(rgb.r, rgb.g, rgb.b);
            float keep = 1.0;
            if (top > 1.0) keep = min(keep, (1.0 - gray) / max(top - gray, 1e-6));
            if (bottom < 0.0) keep = min(keep, gray / max(gray - bottom, 1e-6));
            rgb = gray + (rgb - gray) * keep;
        }
        return float4(fromP3(clamp(rgb, 0.0, 1.0)), 1.0);
    }
    """
}
