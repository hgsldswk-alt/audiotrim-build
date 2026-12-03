import Foundation

struct CoreReviewProgress: Codable, Equatable, Sendable {
    private var count = 0

    private enum CodingKeys: String, CodingKey { case count }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        count = try values.decodeIfPresent(Int.self, forKey: .count) ?? 0
    }

    var isEligible: Bool { count >= 1 }

    static func recording(_ previous: Self?) -> Self {
        var progress = previous ?? Self()
        progress.count = max(1, progress.count)
        return progress
    }
}
