import CoreGraphics

/// Adaptive sizing from the safe area's actual dimensions, excluding the
/// bottom navigation and exterior padding. Values only add space; compact
/// layouts keep their intrinsic control sizes and remain scrollable.
enum NaiseScreenLayout {
    static func homeHeroHeight(availableHeight: CGFloat, hasVideo: Bool, hasDiagnostic: Bool) -> CGFloat {
        let metadata: CGFloat = hasVideo ? 181 : 134
        let diagnostic: CGFloat = hasDiagnostic ? 44 : 0
        return max(0, availableHeight - 44 - 24 - metadata - diagnostic)
    }

    static func enhanceRowExtra(availableHeight: CGFloat, wide: Bool, processing: Bool) -> CGFloat {
        guard !wide else { return 0 }
        let baseline: CGFloat = processing ? 637 : 611
        return min(10, max(0, (availableHeight - baseline) / 7))
    }

    static func qualityControlWidth(availableWidth: CGFloat, wide: Bool) -> CGFloat {
        let column = wide ? (availableWidth - 10) / 2 : availableWidth
        return min(182, max(132, column - 140))
    }
}
