import Foundation

struct APIError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class VaultAPI {
    private(set) var credentials: Credentials?
    private let keychain: SessionKeychain
    private let session: URLSession

    init(keychain: SessionKeychain = SessionKeychain(), configuration: URLSessionConfiguration = .ephemeral) throws {
        self.keychain = keychain
        credentials = try keychain.load()
        let config = configuration
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 300
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    // Calls are serialized by AppModel.perform, including refresh and sign-out.
    private func raw(base: URL, path: String, token: String? = nil,
                     body: [String: Any]? = nil, method: String = "GET") async throws -> Data {
        var request = URLRequest(url: base.appendingPathComponent("api/mobile/v1/" + path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AppFailure("The server returned an invalid response.") }
        guard (200...299).contains(http.statusCode) else {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw APIError(status: http.statusCode, message: json?["message"] as? String ?? "The server returned \(http.statusCode).")
        }
        return data
    }

    func login(base: String, email: String, password: String) async throws {
        let origin = try validatedOrigin(base)
        let data = try await raw(base: origin, path: "session", body: [
            "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": password, "device_name": "EMDuah Mac"
        ], method: "POST")
        try storeCredentials(data, base: origin.absoluteString)
    }

    private func storeCredentials(_ data: Data, base: String) throws {
        struct TokenResponse: Decodable {
            var token: String
            var refreshToken: String
            var sessionId: String
            var name: String
        }
        let value = try JSONDecoder().decode(TokenResponse.self, from: data)
        let updated = Credentials(baseURL: base, token: value.token, refreshToken: value.refreshToken,
                                  sessionId: value.sessionId, name: value.name)
        // Keep the rotated pair in memory even if Keychain becomes temporarily unavailable.
        credentials = updated
        try keychain.save(updated)
    }

    func request<T: Decodable>(_ path: String, body: [String: Any]? = nil, method: String = "GET") async throws -> T {
        guard let current = credentials else { throw AppFailure("Sign in to connect to MediaVault.") }
        let base = try validatedOrigin(current.baseURL)
        let data: Data
        do {
            data = try await raw(base: base, path: path, token: current.token, body: body, method: method)
        } catch let error as APIError where error.status == 401 {
            let refreshed: Data
            do {
                refreshed = try await raw(base: base, path: "session/refresh",
                                          body: ["refresh_token": current.refreshToken], method: "POST")
            } catch let failure as APIError where failure.status == 401 || failure.status == 403 {
                try clearSession()
                throw AppFailure("Your session expired. Sign in again to resume rotation.")
            }
            try storeCredentials(refreshed, base: current.baseURL)
            do {
                data = try await raw(base: base, path: path, token: credentials!.token, body: body, method: method)
            } catch let failure as APIError where failure.status == 401 {
                try clearSession()
                throw AppFailure("Your session was revoked. Sign in again to continue.")
            }
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func selection(profile: Profile, current: CurrentMedia?) async throws -> Selection {
        struct Envelope: Decodable { var data: Selection }
        let result: Envelope = try await request("wallpaper/next", body: profile.selectionFilters(current: current), method: "POST")
        guard profile.media.accepts(result.data.wallpaperType) else {
            throw AppFailure("MediaVault returned a file that doesn’t match the selected media type.")
        }
        guard profile.sort != "random" || result.data.seed == profile.seed else {
            throw AppFailure("The server’s shuffle contract differs from this app. Check the MediaVault API deployment.")
        }
        return result.data
    }

    func signOut() async throws {
        struct Reply: Decodable { var revoked: Bool }
        let _: Reply = try await request("session/revoke", body: [:], method: "POST")
        try clearSession()
    }

    func revoke(_ id: String) async throws {
        struct Reply: Decodable { var revoked: Bool }
        let _: Reply = try await request("sessions/\(id)", method: "DELETE")
    }

    func recoveryLink(base: String) async throws -> URL {
        struct Links: Decodable { var passwordResetUrl: URL }
        let links = try JSONDecoder().decode(Links.self, from: await raw(base: validatedOrigin(base), path: "auth/links"))
        guard links.passwordResetUrl.scheme == "https", links.passwordResetUrl.user == nil,
              links.passwordResetUrl.password == nil else { throw AppFailure("The server returned an invalid recovery link.") }
        return links.passwordResetUrl
    }

    func clearSession() throws {
        try keychain.clear()
        credentials = nil
    }
}

// A separate ephemeral session never receives account tokens, cookies, or storage credentials.
struct MediaDownload {
    static func fetch(_ url: URL, to destination: URL, maxBytes: Int,
                      configuration: URLSessionConfiguration = .ephemeral,
                      permitted: @escaping @Sendable () async -> Bool) async throws {
        guard url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw AppFailure("Media downloads must use HTTPS.")
        }
        let config = configuration
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard await permitted() else { throw AppFailure("Waiting for your network connection.") }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw AppFailure("The media download failed. Try again.")
        }
        guard response.expectedContentLength <= Int64(maxBytes) else { throw AppFailure("This image exceeds your download limit.") }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var chunk = Data()
        chunk.reserveCapacity(65536)
        var count = 0
        for try await byte in bytes {
            try Task.checkCancellation()
            count += 1
            guard count <= maxBytes else { throw AppFailure("This image exceeds your download limit.") }
            chunk.append(byte)
            if chunk.count == 65536 {
                guard await permitted() else { throw AppFailure("Download paused because your network changed.") }
                try handle.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        guard count > 0, await permitted() else { throw AppFailure("The download is empty or your network is unavailable.") }
        try handle.write(contentsOf: chunk)
    }
}
