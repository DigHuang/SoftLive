import CoreGraphics
import Foundation
import VisionKit

/// Offline text recognition backed by macOS VisionKit Live Text (`ImageAnalyzer`).
enum ShotOCRService {
    static var isLiveTextSupported: Bool {
        ImageAnalyzer.isSupported
    }

    /// Analyzes `image` with macOS VisionKit Live Text for interactive on-screenshot text selection.
    /// Allocates `ImageAnalyzer` on demand so idle Shot sessions retain zero VisionKit resources.
    static func analyzeLiveText(in image: CGImage) async throws -> ImageAnalysis {
        let analyzer = ImageAnalyzer()
        var configuration = ImageAnalyzer.Configuration([.text])
        configuration.locales = ["zh-Hans", "zh-Hant", "en-US"]
        return try await analyzer.analyze(image, orientation: .up, configuration: configuration)
    }
}
