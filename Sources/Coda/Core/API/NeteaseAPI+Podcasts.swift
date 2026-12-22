import Foundation

/// NetEase DJ radio (podcast) endpoints, ported from MeloX's
/// `NeteaseAPI+Podcasts.swift`. Each route and parameter mirrors the
/// corresponding @neteaseapireborn/api dj_* module, which uses weapi.
/// NetEase-only: every call requires the NetEase platform.
extension NeteaseAPI {
    private struct PodcastCategoriesResponse: Decodable {
        let code: Int
        let categories: [PodcastCategory]
        let message: String?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            code = (try? c.decode(Int.self, forKey: .code)) ?? 200
            categories = (try? c.decode([PodcastCategory].self, forKey: .categories)) ?? []
            message = try? c.decode(String.self, forKey: .message)
        }

        private enum CodingKeys: String, CodingKey { case code, categories, message }
    }

    private struct PodcastCollectionResponse: Decodable {
        let code: Int
        let podcasts: [Podcast]
        let hasMore: Bool?
        let count: Int?
        let message: String?

        private enum CodingKeys: String, CodingKey {
            case code
            case podcasts = "djRadios"
            case hasMore, count, message
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            code = (try? c.decode(Int.self, forKey: .code)) ?? 200
            podcasts = (try? c.decode([Podcast].self, forKey: .podcasts)) ?? []
            hasMore = try? c.decode(Bool.self, forKey: .hasMore)
            count = try? c.decode(Int.self, forKey: .count)
            message = try? c.decode(String.self, forKey: .message)
        }
    }

    private struct PodcastPersonalizedResponse: Decodable {
        let code: Int
        let podcasts: [Podcast]
        let message: String?

        private enum CodingKeys: String, CodingKey {
            case code
            case podcasts = "data"
            case message
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            code = (try? c.decode(Int.self, forKey: .code)) ?? 200
            podcasts = (try? c.decode([Podcast].self, forKey: .podcasts)) ?? []
            message = try? c.decode(String.self, forKey: .message)
        }
    }

    private struct PodcastDetailResponse: Decodable {
        let code: Int
        let podcast: Podcast?
        let message: String?

        private enum CodingKeys: String, CodingKey {
            case code
            case podcast = "data"
            case message
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            code = (try? c.decode(Int.self, forKey: .code)) ?? 200
            podcast = try? c.decode(Podcast.self, forKey: .podcast)
            message = try? c.decode(String.self, forKey: .message)
        }
    }

    private struct PodcastProgramsResponse: Decodable {
        let code: Int
        let programs: [PodcastProgram]
        let count: Int
        let more: Bool?
        let message: String?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            code = (try? c.decode(Int.self, forKey: .code)) ?? 200
            programs = (try? c.decode([PodcastProgram].self, forKey: .programs)) ?? []
            count = (try? c.decode(Int.self, forKey: .count)) ?? 0
            more = try? c.decode(Bool.self, forKey: .more)
            message = try? c.decode(String.self, forKey: .message)
        }

        private enum CodingKeys: String, CodingKey { case code, programs, count, more, message }
    }

    /// weapi first; a few weapi routes come back HTTP 200 with an empty body
    /// over CFNetwork, so a decode failure retries the same route over eapi.
    /// Same fallback MeloX uses in its podcastRequest.
    private static func podcastRequest<T: Decodable>(_ type: T.Type, _ path: String,
                                                     _ payload: [String: Any] = [:]) async throws -> T {
        try MusicProviderContext.shared.requireNetease()
        let ticket = MusicProviderContext.shared.ticket
        do {
            let data = try await NeteaseClient.shared.weapi(path, payload)
            try MusicProviderContext.shared.check(ticket)
            return try NeteaseClient.shared.decoded(type, from: data)
        } catch NeteaseAPIError.decoding {
            let data = try await NeteaseClient.shared.eapi(path, payload)
            try MusicProviderContext.shared.check(ticket)
            return try NeteaseClient.shared.decoded(type, from: data)
        }
    }

    static func podcastCategories() async throws -> [PodcastCategory] {
        let response: PodcastCategoriesResponse = try await podcastRequest(
            PodcastCategoriesResponse.self, "/api/djradio/category/get")
        return response.categories.filter { $0.id > 0 }
    }

    static func featuredPodcasts() async throws -> [Podcast] {
        let response: PodcastCollectionResponse = try await podcastRequest(
            PodcastCollectionResponse.self, "/api/djradio/recommend/v1")
        return response.podcasts
    }

    static func personalizedPodcasts(limit: Int = 12) async throws -> [Podcast] {
        let response: PodcastPersonalizedResponse = try await podcastRequest(
            PodcastPersonalizedResponse.self, "/api/djradio/personalize/rcmd",
            ["limit": max(limit, 1)])
        return response.podcasts
    }

    static func podcasts(categoryID: Int, offset: Int = 0, limit: Int = 30) async throws -> PodcastPage {
        let response: PodcastCollectionResponse = try await podcastRequest(
            PodcastCollectionResponse.self, "/api/djradio/hot",
            ["cateId": categoryID, "limit": min(max(limit, 1), 50), "offset": max(offset, 0)])
        return PodcastPage(
            podcasts: response.podcasts,
            hasMore: response.hasMore ?? (offset + response.podcasts.count < (response.count ?? 0)),
            totalCount: response.count)
    }

    static func podcast(id: Int) async throws -> Podcast {
        let response: PodcastDetailResponse = try await podcastRequest(
            PodcastDetailResponse.self, "/api/djradio/v2/get", ["id": id])
        guard let podcast = response.podcast else {
            throw NeteaseAPIError.business(code: -1, message: String(localized: "播客不存在或已下架"))
        }
        return podcast
    }

    static func podcastPrograms(radioID: Int, offset: Int = 0, limit: Int = 30,
                                ascending: Bool = false) async throws -> PodcastProgramPage {
        let response: PodcastProgramsResponse = try await podcastRequest(
            PodcastProgramsResponse.self, "/api/dj/program/byradio",
            ["radioId": radioID, "limit": min(max(limit, 1), 50),
             "offset": max(offset, 0), "asc": ascending])
        let nextOffset = max(offset, 0) + response.programs.count
        return PodcastProgramPage(
            programs: response.programs,
            hasMore: response.more ?? (!response.programs.isEmpty && nextOffset < response.count),
            totalCount: response.count)
    }

    static func subscribedPodcasts(offset: Int = 0, limit: Int = 50) async throws -> PodcastPage {
        let response: PodcastCollectionResponse = try await podcastRequest(
            PodcastCollectionResponse.self, "/api/djradio/get/subed",
            ["limit": min(max(limit, 1), 100), "offset": max(offset, 0), "total": true])
        return PodcastPage(
            podcasts: response.podcasts,
            hasMore: response.hasMore ?? (max(offset, 0) + response.podcasts.count < (response.count ?? 0)),
            totalCount: response.count)
    }

    static func setPodcastSubscribed(id: Int, isSubscribed: Bool) async throws {
        let path = isSubscribed ? "/api/djradio/sub" : "/api/djradio/unsub"
        _ = try await podcastRequest(CodeOnly.self, path, ["id": id])
    }
}
