import Foundation
import Testing
@testable import VoicePromptIOS

struct AppInstallationInfoTests {
    private let now = Date(timeIntervalSince1970: 2_000)

    @Test func recordsCurrentTimeForFirstLaunch() {
        let state = AppInstallationInfo.refreshedState(
            timestamp: 0,
            buildIdentity: "",
            currentBuildIdentity: "build-2",
            now: now
        )

        #expect(state == .init(timestamp: 2_000, buildIdentity: "build-2"))
    }

    @Test func preservesTimestampForSameInstalledBuild() {
        let state = AppInstallationInfo.refreshedState(
            timestamp: 1_000,
            buildIdentity: "build-1",
            currentBuildIdentity: "build-1",
            now: now
        )

        #expect(state == .init(timestamp: 1_000, buildIdentity: "build-1"))
    }

    @Test func refreshesTimestampForNewlyInstalledBuild() {
        let state = AppInstallationInfo.refreshedState(
            timestamp: 1_000,
            buildIdentity: "build-1",
            currentBuildIdentity: "build-2",
            now: now
        )

        #expect(state == .init(timestamp: 2_000, buildIdentity: "build-2"))
    }
}
