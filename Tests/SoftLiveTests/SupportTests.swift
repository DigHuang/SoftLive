import Foundation
import Testing
@testable import SoftLive

@Suite struct SupportTests {
    @Test func pathUtilitiesCanonicalizesTrailingSlashesAndAbbreviatesHomePaths() throws {
        #expect(PathUtilities.canonicalPath("/") == "/")
        #expect(PathUtilities.canonicalPath("/Users/alice/") == "/Users/alice")
        #expect(PathUtilities.canonicalPath("/Users/alice///") == "/Users/alice")
        #expect(PathUtilities.canonicalPath(URL(filePath: "/Users/alice/Desktop/", directoryHint: .isDirectory)) == "/Users/alice/Desktop")
        #expect(PathUtilities.canonicalPath(URL(filePath: "/", directoryHint: .isDirectory)) == "/")

        #expect(PathUtilities.abbreviatedPath("/Users/alice/", homePath: "/Users/alice/") == "~")
        #expect(PathUtilities.abbreviatedPath("/Users/alice/Desktop/", homePath: "/Users/alice/") == "~/Desktop")
        #expect(PathUtilities.abbreviatedPath("/Users/alice2/Desktop/", homePath: "/Users/alice/") == "/Users/alice2/Desktop")
        #expect(PathUtilities.abbreviatedPath("/tmp/shots/", homePath: "/Users/alice/") == "/tmp/shots")

        let homeURL = URL(filePath: "/Users/alice/", directoryHint: .isDirectory)
        let desktopURL = URL(filePath: "/Users/alice/Desktop/", directoryHint: .isDirectory)
        #expect(PathUtilities.abbreviatedPath(homeURL, homeDirectory: homeURL) == "~")
        #expect(PathUtilities.abbreviatedPath(desktopURL, homeDirectory: homeURL) == "~/Desktop")

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLivePathTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realDir = tempDir.appending(path: "real", directoryHint: .isDirectory)
        let linkDir = tempDir.appending(path: "link")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        #expect(PathUtilities.canonicalPath(linkDir) != PathUtilities.canonicalResolvedPath(linkDir))
        #expect(PathUtilities.canonicalResolvedPath(linkDir) == PathUtilities.canonicalResolvedPath(realDir))
    }

    @Test func unitFormatterPreservesMegabyteAndFileSizeSemantics() {
        #expect(UnitFormatter.formatPercentage(-0.2) == "0%")
        #expect(UnitFormatter.formatPercentage(0.184) == "18%")
        #expect(UnitFormatter.formatPercentage(0.836) == "84%")
        #expect(UnitFormatter.formatPercentage(1.2) == "100%")

        #expect(UnitFormatter.formatBytes(0, style: .wholeMegabytes) == "0 MB")
        #expect(UnitFormatter.formatBytes(512 * 1024, style: .wholeMegabytes) == "0 MB")
        #expect(UnitFormatter.formatBytes(512 * 1_048_576, style: .wholeMegabytes) == "512 MB")
        #expect(UnitFormatter.formatBytes(20 * 1_073_741_824, style: .wholeMegabytes) == "20.0 GB")

        #expect(UnitFormatter.formatBytes(0, style: .fileSizes) == "0 KB")
        #expect(UnitFormatter.formatBytes(1, style: .fileSizes) == "1 KB")
        #expect(UnitFormatter.formatBytes(512 * 1024, style: .fileSizes) == "512 KB")
        #expect(UnitFormatter.formatBytes(UInt64(2.5 * 1_048_576), style: .fileSizes) == "2.5 MB")
        #expect(UnitFormatter.formatBytes(12 * 1_048_576, style: .fileSizes) == "12 MB")
        #expect(UnitFormatter.formatBytes(2 * 1_073_741_824, style: .fileSizes) == "2.0 GB")
    }
}
