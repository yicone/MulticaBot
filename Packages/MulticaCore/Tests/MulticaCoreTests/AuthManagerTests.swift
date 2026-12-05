import Foundation
import XCTest
@testable import MulticaCore

final class AuthManagerTests: XCTestCase {
    func testProfileManagementAndActiveSelection() async throws {
        let manager = AuthManager.inMemory()

        let initialProfiles = await manager.listProfiles()
        XCTAssertTrue(initialProfiles.isEmpty)
        let initialActive = await manager.activeProfile()
        XCTAssertNil(initialActive)

        let cloud = ServerProfile.cloud(
            name: "Multica Cloud",
            workspaceId: "ws-cloud"
        )
        let selfHosted = ServerProfile.selfHosted(
            name: "Internal Lab",
            baseURL: URL(string: "https://multica.internal.example/app")!,
            workspaceId: "ws-self"
        )

        try await manager.upsertProfile(cloud, token: "cloud-test-token")
        try await manager.upsertProfile(selfHosted, token: "self-hosted-test-token")

        let profiles = await manager.listProfiles()
        XCTAssertEqual(profiles.count, 2)
        // Stored profile metadata must never expose plaintext tokens.
        XCTAssertTrue(profiles.allSatisfy { $0.apiToken.isEmpty })

        // First inserted profile becomes active by default.
        let activeCloud = try await manager.activeProfileWithToken()
        XCTAssertEqual(activeCloud?.id, cloud.id)
        XCTAssertEqual(activeCloud?.apiToken, "cloud-test-token")

        // Switch active profile to self-hosted.
        _ = try await manager.selectActiveProfile(id: selfHosted.id)
        let activeSelfHosted = try await manager.activeProfileWithToken()
        XCTAssertEqual(activeSelfHosted?.id, selfHosted.id)
        XCTAssertEqual(activeSelfHosted?.baseURL.absoluteString, "https://multica.internal.example/app")
        XCTAssertEqual(activeSelfHosted?.apiToken, "self-hosted-test-token")

        // Update token for self-hosted.
        try await manager.updateToken("rotated-token-value", for: selfHosted.id)
        let rotated = try await manager.token(for: selfHosted.id)
        XCTAssertEqual(rotated, "rotated-token-value")

        // Removing active profile deletes its token and falls back to remaining profile.
        try await manager.removeProfile(id: selfHosted.id)
        let remaining = await manager.listProfiles()
        XCTAssertEqual(remaining.map(\.id), [cloud.id])
        let fallbackActive = try await manager.activeProfileWithToken()
        XCTAssertEqual(fallbackActive?.id, cloud.id)
        XCTAssertEqual(fallbackActive?.apiToken, "cloud-test-token")
    }

    func testTokenValidationAndMissingProfileErrors() async throws {
        let manager = AuthManager.inMemory()
        let profile = ServerProfile.cloud(workspaceId: "ws-1")

        do {
            try await manager.upsertProfile(profile, token: "   ")
            XCTFail("Expected emptyToken error")
        } catch let error as AuthError {
            XCTAssertEqual(error, .emptyToken)
        }

        let unknownId = UUID()
        do {
            _ = try await manager.selectActiveProfile(id: unknownId)
            XCTFail("Expected profileNotFound error")
        } catch let error as AuthError {
            XCTAssertEqual(error, .profileNotFound(unknownId))
        }

        try await manager.upsertProfile(profile, token: "initial-token")
        try await manager.deleteToken(for: profile.id)
        let deletedToken = try await manager.token(for: profile.id)
        XCTAssertNil(deletedToken)
    }

    func testUserDefaultsProfileStorePersistsMetadataWithoutTokens() async throws {
        let suiteName = "dev.multica.bot.tests.\(UUID().uuidString)"
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let tokenStore = InMemoryAuthTokenStore()
        let profileStore = UserDefaultsProfileStore(suiteName: suiteName)
        let manager1 = AuthManager(tokenStore: tokenStore, profileStore: profileStore)

        let p1 = ServerProfile.cloud(name: "Cloud", workspaceId: "ws-a")
        let p2 = ServerProfile.selfHosted(
            name: "Self",
            baseURL: URL(string: "https://self.example.com")!,
            workspaceId: "ws-b"
        )

        try await manager1.upsertProfile(p1, token: "tok-a")
        try await manager1.upsertProfile(p2, token: "tok-b")
        _ = try await manager1.selectActiveProfile(id: p2.id)

        // Verify raw UserDefaults data contains no token strings.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storedData = try XCTUnwrap(defaults.data(forKey: "dev.multica.bot.serverProfiles"))
        let rawJSON = String(decoding: storedData, as: UTF8.self)
        XCTAssertFalse(rawJSON.contains("tok-a"))
        XCTAssertFalse(rawJSON.contains("tok-b"))

        // Rehydrate in a fresh AuthManager instance backed by the same stores.
        let manager2 = AuthManager(tokenStore: tokenStore, profileStore: profileStore)
        let restoredProfiles = await manager2.listProfiles()
        XCTAssertEqual(restoredProfiles.count, 2)
        let restoredActive = try await manager2.activeProfileWithToken()
        XCTAssertEqual(restoredActive?.id, p2.id)
        XCTAssertEqual(restoredActive?.apiToken, "tok-b")
    }

    func testKeychainAuthManagerRejectsEmptyToken() async {
        let keychain = KeychainAuthManager(service: "dev.multica.bot.unit-test")
        do {
            try await keychain.saveToken("", for: "multica.server.empty")
            XCTFail("Expected AuthError.emptyToken")
        } catch let error as AuthError {
            XCTAssertEqual(error, .emptyToken)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testGitHubPATAndWorkspaceSlugPersistence() async throws {
        let suiteName = "dev.multica.bot.tests.gh.\(UUID().uuidString)"
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let tokenStore = InMemoryAuthTokenStore()
        let profileStore = UserDefaultsProfileStore(suiteName: suiteName)
        let manager = AuthManager(tokenStore: tokenStore, profileStore: profileStore)

        let profile = ServerProfile.cloud(
            name: "Core Team",
            workspaceId: "ws-uuid-99",
            workspaceSlug: "core-team"
        )
        try await manager.upsertProfile(profile, token: "mul_pat_123")
        try await manager.saveGitHubToken("ghp_readonly_999")

        let loadedGH = try await manager.githubToken()
        XCTAssertEqual(loadedGH, "ghp_readonly_999")

        let rehydrated = AuthManager(tokenStore: tokenStore, profileStore: profileStore)
        let restored = try await rehydrated.activeProfileWithToken()
        XCTAssertEqual(restored?.workspaceSlug, "core-team")
        XCTAssertEqual(restored?.baseURL, ServerProfile.defaultCloudBaseURL)
        XCTAssertEqual(restored?.apiToken, "mul_pat_123")

        try await rehydrated.deleteGitHubToken()
        let clearedGH = try await rehydrated.githubToken()
        XCTAssertNil(clearedGH)
    }
}
