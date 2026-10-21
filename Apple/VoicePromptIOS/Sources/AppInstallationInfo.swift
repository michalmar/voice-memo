import Foundation

struct AppInstallationInfo {
    struct State: Equatable {
        let timestamp: TimeInterval
        let buildIdentity: String
    }

    static func currentBuildIdentity(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "unknown"
        guard
            let executableURL = bundle.executableURL,
            let values = try? executableURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        else {
            return version
        }

        let modificationTime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        let fileSize = values.fileSize ?? 0
        return "\(version)-\(modificationTime)-\(fileSize)"
    }

    static func refreshedState(
        timestamp: TimeInterval,
        buildIdentity: String,
        currentBuildIdentity: String,
        now: Date = .now
    ) -> State {
        guard timestamp > 0, buildIdentity == currentBuildIdentity else {
            return State(timestamp: now.timeIntervalSince1970, buildIdentity: currentBuildIdentity)
        }

        return State(timestamp: timestamp, buildIdentity: buildIdentity)
    }
}
