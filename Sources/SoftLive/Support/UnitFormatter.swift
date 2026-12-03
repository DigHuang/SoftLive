import Foundation

/// Shared percentage and binary byte formatting helpers across Monitor, Cleaner, and UI.
nonisolated enum UnitFormatter {
    enum ByteStyle: Sendable {
        /// Megabyte-minimum display for system memory and disk capacity (`0 MB`, `512 MB`, `20.0 GB`).
        case wholeMegabytes
        /// Sub-megabyte KB/decimal-MB precision for caches, files, and app bundles (`0 KB`, `512 KB`, `2.5 MB`, `12 MB`, `2.0 GB`).
        case fileSizes
    }

    static func formatPercentage(_ fraction: Double) -> String {
        let clamped = min(max(fraction, 0), 1)
        return "\(Int((clamped * 100).rounded()))%"
    }

    static func formatBytes(_ bytes: UInt64, style: ByteStyle = .wholeMegabytes) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }

        switch style {
        case .wholeMegabytes:
            let mb = Double(bytes) / 1_048_576
            if mb >= 1.0 {
                return String(format: "%.0f MB", mb)
            }
            return "0 MB"
        case .fileSizes:
            if bytes == 0 {
                return "0 KB"
            }
            let kb = Double(bytes) / 1024.0
            if kb < 1024.0 {
                return "\(max(Int(kb.rounded()), 1)) KB"
            }
            let mb = kb / 1024.0
            if mb < 10.0 {
                return String(format: "%.1f MB", mb)
            }
            return "\(Int(mb.rounded())) MB"
        }
    }
}
