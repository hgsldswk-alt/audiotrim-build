import Foundation

struct Milestone: Codable, Equatable, Sendable {
    var count: Int
    var seconds: Double
}

struct SharingProgress: Codable, Sendable {
    private(set) var clipped: [String: Double] = [:]
    private var effectiveExports: Int?
    private(set) var reviewedVersions: Set<String> = []
    var coreReviewProgress: CoreReviewProgress?
    private(set) var shownMilestones: Set<Int> = []

    private var milestoneSnapshots: [Milestone]?
    var unlocked: [Milestone] {
        shownMilestones.sorted().map { count in
            milestoneSnapshots?.first { $0.count == count }
                ?? Milestone(count: count, seconds: count == clipped.count ? clipped.values.reduce(0, +) : 0)
        }
    }

    mutating func record(source: SourceAsset, spec: ExportSpec) -> Milestone? {
        guard spec.frames < source.frames else { return nil }
        guard clipped[source.hash] == nil else { return nil }
        clipped[source.hash] = Double(spec.frames) / Double(source.rate)
        let count = clipped.count
        guard [5, 20, 50].contains(count), shownMilestones.insert(count).inserted else { return nil }
        let milestone = Milestone(count: count, seconds: clipped.values.reduce(0, +))
        milestoneSnapshots = (milestoneSnapshots ?? []) + [milestone]
        return milestone
    }

    mutating func claimReview(version: String) -> Bool {
        guard eligibleForReview(version: version) else { return false }
        reviewedVersions.insert(version)
        return true
    }

    func eligibleForReview(version: String) -> Bool {
        (coreReviewProgress?.isEligible == true || (effectiveExports ?? 0) >= 1)
            && !reviewedVersions.contains(version)
    }
}
