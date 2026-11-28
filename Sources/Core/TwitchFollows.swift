import Foundation

extension Result where Failure == Error {
    /// `Result(catching:)` for an async body.
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

/// The logged-in user's followed channels that are live now, from Twitch's GQL
/// API with the login's `auth-token`.
enum TwitchFollows {
    struct Channel: Identifiable, Equatable {
        var login: String
        var displayName: String
        var title: String?
        var game: String?
        var viewers: Int
        var profileImageURL: URL?

        var id: String { login }
        var url: String { "https://twitch.tv/\(login)" }
    }

    /// The token wasn't accepted (e.g. an expired login).
    struct LoginExpired: LocalizedError {
        var errorDescription: String? { "Twitch login expired; log in again in Settings" }
    }

    /// Live followed channels, most viewers first. Throws `LoginExpired` if
    /// the token isn't accepted.
    ///
    /// Uses twitch.tv's own persisted query (its Following page): Twitch
    /// answers follow fields in ad-hoc GQL queries with "service error".
    static func live(authToken: String) async throws -> [Channel] {
        var nodes: [Response.Node] = [], cursor: String?
        for _ in 0..<10 {   // 100 per page; 10 pages is far more than anyone has live
            var variables: [String: Any] = ["limit": 100, "imageWidth": 70,
                                             "includeIsDJ": false, "includeCostreaming": true]
            if let cursor { variables["cursor"] = cursor }
            let data: [String: Any]
            do {
                data = try await TwitchAPI.gql(persisted: "FollowingLive_CurrentUser",
                                               hash: "bbfa83064e90280dce3eaa9de3a18eb6647505546336313241afdf569b6b34b6",
                                               variables: variables, authToken: authToken)
            } catch let error as TwitchAPI.APIError where error.message.contains("Unauthorized") {
                throw LoginExpired()   // the token was rejected (HTTP 401)
            }
            let json = try JSONSerialization.data(withJSONObject: data)
            guard let user = try JSONDecoder().decode(Response.self, from: json).currentUser else {
                throw LoginExpired()
            }
            let page = user.followedLiveUsers
            nodes += page.edges.map(\.node)
            guard page.pageInfo?.hasNextPage == true, let next = page.edges.last?.cursor else { break }
            cursor = next
        }
        // Pages can overlap as viewer counts shift between requests.
        var seen = Set<String>()
        return nodes.compactMap { node in
            // A channel can go offline between the follow list and its stream.
            guard let stream = node.stream, seen.insert(node.login).inserted else { return nil }
            return Channel(login: node.login, displayName: node.displayName,
                           title: stream.title, game: stream.game?.displayName,
                           viewers: stream.viewersCount ?? 0,
                           profileImageURL: node.profileImageURL.flatMap(URL.init(string:)))
        }
        .sorted { $0.viewers > $1.viewers }
    }

    #if DEBUG
    static let mockChannels: [Channel] = [
        Channel(login: "examplestreamer", displayName: "ExampleStreamer",
                title: "Late night ranked grind, chill vibes — !socials", game: "Just Chatting", viewers: 48_213),
        Channel(login: "speedrunsample", displayName: "SpeedrunSample",
                title: "Any% world record attempts", game: "Celeste", viewers: 1_204),
        Channel(login: "quietcoder", displayName: "quietcoder", title: nil, game: nil, viewers: 7),
    ]
    #endif

    /// GQL `data`.
    private struct Response: Decodable {
        let currentUser: User?
        struct User: Decodable { let followedLiveUsers: Connection }
        struct Connection: Decodable {
            let edges: [Edge]
            let pageInfo: PageInfo?
        }
        struct PageInfo: Decodable { let hasNextPage: Bool }
        struct Edge: Decodable {
            let node: Node
            let cursor: String?
        }
        struct Node: Decodable {
            let login: String
            let displayName: String
            let profileImageURL: String?
            let stream: Stream?
        }
        struct Stream: Decodable {
            let title: String?
            let viewersCount: Int?
            let game: Game?
        }
        struct Game: Decodable { let displayName: String }
    }
}
