import Foundation
import XCTest
@testable import CardLedger

final class ServiceClientTests: XCTestCase {
    @MainActor
    func testPasskeyEnrollmentSavesAndUsesReplacementSession() async throws {
        try await checkPasskeyEnrollment(host: "rotation.example.invalid", expectedRefresh: "new-refresh")
    }

    @MainActor
    func testPasskeyEnrollmentKeepsSessionWithOlderService() async throws {
        try await checkPasskeyEnrollment(host: "legacy.example.invalid", expectedRefresh: "old-refresh")
    }

    @MainActor
    private func checkPasskeyEnrollment(host: String, expectedRefresh: String) async throws {
        let previousItems = try [Keychain.Key.accountSession, .serviceCredential].map { ($0, try Keychain.read($0)) }
        defer {
            for (key, data) in previousItems {
                if let data { XCTAssertTrue(Keychain.set(data, for: key)) }
                else { Keychain.delete(key) }
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PasskeyServiceStub.self]
        let client = ServiceClient(configuration: configuration)
        let baseURL = try XCTUnwrap(URL(string: "https://\(host)"))
        try await client.completePasskeySignIn(baseURL: baseURL, environment: "mock", id: "login", credential: [:])

        let status = try await client.registerPasskey(id: "enrollment", credential: [:])
        XCTAssertEqual(status.passkeys.map(\.id), ["synthetic-passkey"])
        XCTAssertEqual(client.account?.refreshToken, expectedRefresh)
        let saved = try XCTUnwrap(try Keychain.read(.accountSession))
        XCTAssertEqual(try JSONDecoder().decode(AccountSession.self, from: saved), client.account)

        let reloadedStatus = try await client.securityStatus()
        XCTAssertEqual(reloadedStatus.passkeys.map(\.id), status.passkeys.map(\.id))
    }
}

private final class PasskeyServiceStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let rotates = url.host == "rotation.example.invalid"
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        let expectedAuthorization = rotates ? "Bearer new-access" : "Bearer old-access"
        let status: [String: Any] = [
            "totpEnabled": false, "passwordEnabled": false, "passkeysEnabled": true,
            "passkeys": [["id": "synthetic-passkey", "createdAt": "2026-11-28T00:00:00Z"]]
        ]
        let body: [String: Any]
        switch (request.httpMethod, url.path, authorization) {
        case ("POST", "/v1/auth/passkeys/verify", nil):
            body = tokens("old")
        case ("POST", "/v1/auth/passkeys/registration/verify", "Bearer old-access"):
            var enrollment = status
            if rotates { enrollment["tokens"] = tokens("new") }
            body = enrollment
        case ("GET", "/v1/auth/security", _) where authorization == expectedAuthorization:
            body = status
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: body)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func tokens(_ version: String) -> [String: Any] {
        ["accessToken": "\(version)-access", "refreshToken": "\(version)-refresh", "accessTokenExpiresIn": 900,
         "user": ["id": "synthetic-user", "email": "owner@example.invalid"]]
    }
}
