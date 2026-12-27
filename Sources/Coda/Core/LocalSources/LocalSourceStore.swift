// SPDX-License-Identifier: AGPL-3.0-or-later
// Local files + WebDAV library for Meowlody. Net-disk services without a
// public API （阿里云盘 / 百度网盘 etc.) are deliberately not integrated;
// any NAS or net-disk that exposes WebDAV works through the server path.

import AVFoundation
import Foundation

/// One entry in a WebDAV directory listing.
struct WebDAVEntry: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let fileSize: Int64
    var id: String { url.absoluteString }
    var isAudio: Bool { !isDirectory && LocalAudioFiles.isAudio(fileName: name) }
}

enum LocalSourceError: LocalizedError {
    case serverRejected(Int)
    case invalidAddress
    case unreadableFile(String)

    var errorDescription: String? {
        switch self {
        case .serverRejected(let code):
            return String(localized: "服务器返回 \(code)，请检查地址、账号与密码")
        case .invalidAddress:
            return String(localized: "地址无效，请填写完整的 http(s) 地址")
        case .unreadableFile(let name):
            return String(localized: "无法读取「\(name)」")
        }
    }
}

/// Owns the user-owned library: files copied into the app and tracks on
/// WebDAV servers the user added. Metadata lives in one JSON file;
/// WebDAV passwords live only in the Keychain (see
/// `WebDAVCredentialStore`).
@MainActor
final class LocalSourceStore: ObservableObject {
    static let shared = LocalSourceStore()

    @Published private(set) var records: [LocalTrackRecord] = []
    @Published private(set) var servers: [WebDAVServer] = []

    private struct Library: Codable {
        var records: [LocalTrackRecord] = []
        var servers: [WebDAVServer] = []
    }

    private let directory: URL
    private var mediaDirectory: URL { directory.appendingPathComponent("media", isDirectory: true) }
    private var artworkDirectory: URL { directory.appendingPathComponent("artwork", isDirectory: true) }
    private var libraryURL: URL { directory.appendingPathComponent("library.json") }

    init(directory: URL? = nil) {
        self.directory = directory ?? CodaPaths.applicationSupport
            .appendingPathComponent("local-sources", isDirectory: true)
        if let data = try? Data(contentsOf: libraryURL),
           let library = try? JSONDecoder().decode(Library.self, from: data) {
            records = library.records
            servers = library.servers
        }
    }

    var tracks: [Track] { records.map(\.track) }

    func record(forTrackID id: Int) -> LocalTrackRecord? {
        records.first { $0.trackID == id }
    }

    func isLocal(_ track: Track) -> Bool {
        track.isLocalSourceTrack && record(forTrackID: track.id) != nil
    }

    /// Playback URL for a local-source track, resolved before any
    /// platform request. WebDAV credentials are embedded only in the
    /// returned URL and never persisted.
    func playbackURL(for track: Track) -> URL? {
        guard let record = record(forTrackID: track.id) else { return nil }
        switch record.kind {
        case .importedFile:
            let url = mediaDirectory.appendingPathComponent(record.locator)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .webDAV:
            guard let url = URL(string: record.locator),
                  let serverID = record.serverID,
                  let server = servers.first(where: { $0.id == serverID })
            else { return nil }
            return url.embeddingCredentials(
                username: server.username,
                password: WebDAVCredentialStore.password(serverID: serverID) ?? ""
            )
        }
    }

    func artworkURL(for record: LocalTrackRecord) -> URL? {
        guard let name = record.artworkFileName else { return nil }
        let url = artworkDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Import local files

    /// Copies picked files into the app and reads their metadata.
    /// Returns how many were imported; unreadable files are skipped and
    /// reported by name in `failures`.
    @discardableResult
    func importFiles(_ urls: [URL]) async -> (imported: Int, failures: [String]) {
        try? FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)
        var imported = 0
        var failures: [String] = []
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard LocalAudioFiles.isAudio(url: url) else {
                failures.append(url.lastPathComponent)
                continue
            }
            let recordID = UUID().uuidString
            let fileName = recordID + "." + url.pathExtension.lowercased()
            let destination = mediaDirectory.appendingPathComponent(fileName)
            do {
                try FileManager.default.copyItem(at: url, to: destination)
            } catch {
                failures.append(url.lastPathComponent)
                continue
            }
            let metadata = await Self.metadata(of: destination)
            var artworkFileName: String?
            if let artwork = metadata.artwork {
                let name = recordID + ".jpg"
                if (try? artwork.write(to: artworkDirectory.appendingPathComponent(name),
                                       options: .atomic)) != nil {
                    artworkFileName = name
                }
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]
                as? NSNumber)?.int64Value ?? 0
            records.append(LocalTrackRecord(
                id: recordID, kind: .importedFile,
                title: metadata.title ?? url.deletingPathExtension().lastPathComponent,
                artist: metadata.artist ?? "", album: metadata.album ?? "",
                duration: metadata.duration, locator: fileName, serverID: nil,
                artworkFileName: artworkFileName, fileSize: size, addedAt: Date()
            ))
            imported += 1
        }
        if imported > 0 { save() }
        return (imported, failures)
    }

    private struct FileMetadata {
        var title: String?
        var artist: String?
        var album: String?
        var duration: TimeInterval = 0
        var artwork: Data?
    }

    private static func metadata(of url: URL) async -> FileMetadata {
        let asset = AVURLAsset(url: url)
        var result = FileMetadata()
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            result.duration = CMTimeGetSeconds(duration)
        }
        let items = (try? await asset.load(.commonMetadata)) ?? []
        for item in items {
            guard let key = item.commonKey else { continue }
            switch key {
            case .commonKeyTitle: result.title = (try? await item.load(.stringValue)) ?? nil
            case .commonKeyArtist: result.artist = (try? await item.load(.stringValue)) ?? nil
            case .commonKeyAlbumName: result.album = (try? await item.load(.stringValue)) ?? nil
            case .commonKeyArtwork: result.artwork = (try? await item.load(.dataValue)) ?? nil
            default: break
            }
        }
        return result
    }

    // MARK: - WebDAV servers

    @discardableResult
    func addServer(name: String, address: String, username: String, password: String) throws -> WebDAVServer {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil
        else { throw LocalSourceError.invalidAddress }
        let server = WebDAVServer(
            id: UUID().uuidString,
            name: name.isEmpty ? (url.host ?? trimmed) : name,
            baseURLString: url.strippingCredentials.absoluteString,
            username: username, addedAt: Date()
        )
        servers.append(server)
        WebDAVCredentialStore.setPassword(password, serverID: server.id)
        save()
        return server
    }

    func removeServer(_ server: WebDAVServer) {
        servers.removeAll { $0.id == server.id }
        records.removeAll { $0.serverID == server.id }
        WebDAVCredentialStore.removePassword(serverID: server.id)
        save()
    }

    /// PROPFIND Depth:1 listing of one directory on a server.
    func browse(server: WebDAVServer, directory: URL? = nil) async throws -> [WebDAVEntry] {
        guard let base = directory ?? server.baseURL else { throw LocalSourceError.invalidAddress }
        var request = URLRequest(url: base)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>\
        <propfind xmlns="DAV:"><prop><displayname/><resourcetype/>\
        <getcontentlength/></prop></propfind>
        """.utf8)
        if !server.username.isEmpty {
            let password = WebDAVCredentialStore.password(serverID: server.id) ?? ""
            let token = Data("\(server.username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LocalSourceError.serverRejected(http.statusCode)
        }
        return WebDAVListingParser.parse(data: data, base: base)
            .filter { $0.url.absoluteString != base.absoluteString }
            .sorted { ($0.isDirectory ? 0 : 1, $0.name) < ($1.isDirectory ? 0 : 1, $1.name) }
    }

    /// Adds one WebDAV audio file to the library (idempotent per file).
    @discardableResult
    func addWebDAVTrack(server: WebDAVServer, entry: WebDAVEntry) -> LocalTrackRecord {
        let id = LocalSourceIdentity.webDAVRecordID(serverID: server.id, fileURL: entry.url)
        if let existing = records.first(where: { $0.id == id }) { return existing }
        let record = LocalTrackRecord(
            id: id, kind: .webDAV,
            title: (entry.name as NSString).deletingPathExtension,
            artist: "", album: server.name, duration: 0,
            locator: entry.url.strippingCredentials.absoluteString,
            serverID: server.id, artworkFileName: nil,
            fileSize: entry.fileSize, addedAt: Date()
        )
        records.append(record)
        save()
        return record
    }

    func remove(_ record: LocalTrackRecord) {
        records.removeAll { $0.id == record.id }
        if record.kind == .importedFile {
            try? FileManager.default.removeItem(
                at: mediaDirectory.appendingPathComponent(record.locator))
        }
        if let artwork = record.artworkFileName {
            try? FileManager.default.removeItem(
                at: artworkDirectory.appendingPathComponent(artwork))
        }
        save()
    }

    private func save() {
        let library = Library(records: records, servers: servers)
        guard let data = try? JSONEncoder().encode(library) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: libraryURL, options: .atomic)
    }
}

/// Minimal multistatus parser: href + collection marker + size per
/// response. Namespace prefixes vary by server, so matching is by local
/// element name only.
private final class WebDAVListingParser: NSObject, XMLParserDelegate {
    private var entries: [WebDAVEntry] = []
    private let base: URL
    private var href = ""
    private var isCollection = false
    private var size: Int64 = 0
    private var text = ""
    private var inResponse = false

    private init(base: URL) { self.base = base }

    static func parse(data: Data, base: URL) -> [WebDAVEntry] {
        let delegate = WebDAVListingParser(base: base)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        text = ""
        switch local {
        case "response": inResponse = true; href = ""; isCollection = false; size = 0
        case "collection": if inResponse { isCollection = true }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName: String?) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "href": href = value
        case "getcontentlength": size = Int64(value) ?? 0
        case "response":
            inResponse = false
            guard !href.isEmpty,
                  let url = URL(string: href, relativeTo: base)?.absoluteURL
            else { return }
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            entries.append(WebDAVEntry(url: url, name: name,
                                       isDirectory: isCollection, fileSize: size))
        default: break
        }
        text = ""
    }
}
