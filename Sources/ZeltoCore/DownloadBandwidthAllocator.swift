import Foundation

/// Computes fair per-download bandwidth budgets from an estimated aggregate
/// capacity. This is a policy primitive; a transport adapter must enforce the
/// returned budgets before they can affect real network throughput.
public enum DownloadBandwidthAllocator {
    /// Divides available throughput evenly across active downloads, optionally
    /// capping each download at a requested target speed.
    ///
    /// If capacity is 800 KB/s and two downloads request 400 KB/s each, both
    /// receive 400 KB/s. If capacity is only 600 KB/s, both receive 300 KB/s.
    public static func allocations(
        for activeIDs: [UUID],
        estimatedAvailableBytesPerSecond: Double,
        perDownloadTargetBytesPerSecond: Double? = nil
    ) -> [UUID: Double] {
        let uniqueIDs = Array(Set(activeIDs))
        guard !uniqueIDs.isEmpty else { return [:] }

        let capacity = estimatedAvailableBytesPerSecond.isFinite
            ? max(0, estimatedAvailableBytesPerSecond)
            : 0
        let fairShare = capacity / Double(uniqueIDs.count)

        let target: Double? = perDownloadTargetBytesPerSecond.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        }
        let allocation = target.map { min(fairShare, $0) } ?? fairShare

        return Dictionary(uniqueKeysWithValues: uniqueIDs.map { ($0, allocation) })
    }
}
