import CoreGraphics

/// A single automatic compression policy; image dimensions and film texture stay in the graph.
/// HEVC naturally spends more bytes on complex scenes. We do not infer scene complexity from
/// the camera's compressed source, or repeatedly encode a full-resolution image to hit a byte cap.
enum PhotoEncodingPolicy {
    enum Codec: String, CaseIterable, Sendable {
        case heif10
        case heif8
        case jpeg
    }

    enum Mode: String, Sendable {
        case automatic
        case quality
        case fineGrain = "fine_grain"
        case legacy

        static func capture(grain: FilmGrainParameters, intensity: Float) -> Self {
            guard intensity > 0, grain.isEnabled else { return .quality }
            switch grain.response {
            case .fujifilmFine, .fujifilmFineFiltered: return .fineGrain
            default: return .quality
            }
        }
    }

    struct Decision: Equatable, Sendable {
        let codec: Codec
        let quality: CGFloat
        let mode: Mode
    }

    static func decision(for codec: Codec, legacyQuality: CGFloat? = nil, mode: Mode = .automatic) -> Decision {
        // Existing capture journals retain their frozen recipe. New captures pass nil.
        if let legacyQuality, legacyQuality.isFinite {
            return Decision(codec: codec, quality: min(max(legacyQuality, 0), 1), mode: .legacy)
        }
        let resolvedMode: Mode = mode == .legacy ? .automatic : mode
        let quality: CGFloat
        // The finer grain needs one extra quality step on encoders that smooth flat midtones.
        switch codec {
        case .heif10, .heif8: quality = resolvedMode == .fineGrain ? 0.86 : 0.85
        case .jpeg: quality = resolvedMode == .automatic ? 0.9 : 0.97
        }
        return Decision(codec: codec, quality: quality, mode: resolvedMode)
    }
}
