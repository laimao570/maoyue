import Foundation

enum CodaPaths {
    static var applicationSupport: URL {
        #if DEBUG
        if let path = Bundle.main.object(forInfoDictionaryKey: "CodaTestingDirectory") as? String {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace, isDirectory: true)
    }

    static var imageCache: URL {
        #if DEBUG
        if isOfflineUITest { return applicationSupport.appendingPathComponent("images", isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/images", isDirectory: true)
    }

    static var isOfflineUITest: Bool {
        #if DEBUG
        return Bundle.main.object(forInfoDictionaryKey: "CodaTestingDirectory") is String
            && Bundle.main.object(forInfoDictionaryKey: "CodaOfflineUITest") as? Bool == true
        #else
        return false
        #endif
    }

    static var networkCache: URL {
        if isOfflineUITest { return applicationSupport.appendingPathComponent("network-cache") }
        let identifier = CodaIdentity.namespace
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(identifier, isDirectory: true)
    }

    /// Downloaded motion-cover videos, one per matched album.
    static var motionCovers: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/motion-covers", isDirectory: true)
    }

    /// Rendered spatial-scene sweep videos, one per album.
    static var spatialCovers: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/spatial-covers", isDirectory: true)
    }

    /// Rendered element-motion loop videos, one per album.
    static var elementMotionCovers: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/element-motion-covers", isDirectory: true)
    }

    /// AI dynamic covers: prebuilt-library downloads + user-key generations.
    static var aiCovers: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/ai-covers", isDirectory: true)
    }

    static var storageRoots: [URL] {
        if isOfflineUITest { return [applicationSupport] }
        #if os(iOS)
        // These are inside this app's sandbox, including preferences,
        // URLSession data and any update IPA saved to Files.
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
            + FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            + [FileManager.default.temporaryDirectory]
        #else
        return [applicationSupport, networkCache]
        #endif
    }
}
