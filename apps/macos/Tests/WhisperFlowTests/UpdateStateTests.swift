import Testing
@testable import WhisperFlow

@Suite("UpdateStateTests")
@MainActor
struct UpdateStateTests {
    @Test("Initial state reports up to date")
    func testInitialStateReportsUpToDate() {
        let state = UpdateState(
            currentVersion: "0.1.0",
            canCheckForUpdates: true,
            automaticallyChecksForUpdates: true
        )
        #expect(state.currentVersion == "0.1.0")
        #expect(state.availableVersion == nil)
        #expect(!state.hasAvailableUpdate)
        #expect(state.statusLabel == "Актуальная версия")
    }

    @Test("Mark and clear available update")
    func testMarkAndClearAvailableUpdate() {
        let state = UpdateState(currentVersion: "0.1.0")
        state.markUpdateAvailable(version: "0.2.0")
        #expect(state.hasAvailableUpdate)
        #expect(state.availableVersion == "0.2.0")
        #expect(state.statusLabel == "Доступна v0.2.0")

        state.clearAvailableUpdate()
        #expect(!state.hasAvailableUpdate)
        #expect(state.availableVersion == nil)
        #expect(state.statusLabel == "Актуальная версия")
    }

    @Test("Blank version is ignored")
    func testBlankVersionIsIgnored() {
        let state = UpdateState(currentVersion: "0.1.0")
        state.markUpdateAvailable(version: "   ")
        #expect(!state.hasAvailableUpdate)
        #expect(state.availableVersion == nil)
    }
}
