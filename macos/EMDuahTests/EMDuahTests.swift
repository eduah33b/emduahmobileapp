import XCTest
import AppKit
@testable import EMDuah

final class WallpaperPolicyTests: XCTestCase {
    func testOriginRejectsCredentialsPathsAndInsecureServers() throws {
        for value in ["http://vault.example", "https://user:secret@vault.example", "https://vault.example/api", "https://vault.example?token=x", "https://vault.example/#fragment"] {
            XCTAssertThrowsError(try validatedOrigin(value), value)
        }
        XCTAssertEqual(try validatedOrigin(" https://vault.example/ ").host, "vault.example")
    }

    func testFiltersExpandRatingAndProtectSelectionFields() throws {
        var profile = Profile()
        profile.minimumRating = 3
        profile.extraJSON = "{\"status\":[\"keep\"],\"path_mode\":\"and\"}"
        let current = CurrentMedia(id: 42, name: "image", file: "a.jpg", changedAt: Date(), nextPosition: 7)
        let filters = try profile.selectionFilters(current: current)
        XCTAssertEqual(filters["rating"] as? [Int], [3, 4, 5])
        XCTAssertEqual(filters["type"] as? String, "image")
        XCTAssertEqual(filters["trash"] as? Bool, false)
        XCTAssertEqual(filters["after_id"] as? Int64, 42)
        XCTAssertEqual(filters["position"] as? Int, 7)
        XCTAssertEqual(filters["max_bytes"] as? Int, 125829120)
        XCTAssertEqual(filters["status"] as? [String], ["keep"])
        for key in Profile.managedKeys {
            profile.extraJSON = "{\"\(key)\":1}"
            XCTAssertThrowsError(try profile.filters(), key)
        }
    }

    func testDateRangesAndLimits() throws {
        var profile = Profile()
        profile.dateTo = "2026-12-04"
        XCTAssertNoThrow(try profile.filters())
        profile.dateFrom = "2026-12-05"
        XCTAssertThrowsError(try profile.filters())
        profile.dateFrom = "2026-02-30"
        XCTAssertThrowsError(try profile.filters())
        profile.dateFrom = ""
        profile.minutes = 0
        XCTAssertThrowsError(try profile.filters())
        profile.minutes = 1
        XCTAssertNoThrow(try profile.filters())
        profile.minutes = 10080
        profile.maxDownloadMB = 1025
        XCTAssertThrowsError(try profile.filters())
        profile.maxDownloadMB = 1024
        XCTAssertNoThrow(try profile.filters())
    }


    func testSavedSettingsWithLegacyWiFiPreferenceRemainReadable() throws {
        let original = SavedState()
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as! [String: Any]
        var profile = json["profile"] as! [String: Any]
        profile["wifiOnly"] = true
        profile["minutes"] = 45
        json["profile"] = profile
        let decoded = try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.profile.minutes, 45)
        XCTAssertNoThrow(try decoded.profile.filters())
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as! [String: Any]
        XCTAssertNil((encoded["profile"] as! [String: Any])["wifiOnly"])
    }

    func testWallpaperLayoutDefaultsToCoverAndPersistsChanges() throws {
        var profile = Profile()
        let saved = try JSONEncoder().encode(profile)
        let legacy = try JSONDecoder().decode(Profile.self, from: saved)
        XCTAssertEqual(legacy.layout, .cover)
        profile.layout = .tile
        let restored = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(restored.layout, .tile)
        XCTAssertEqual(WallpaperEngine.desktopOptions(.cover)[.allowClipping] as? Bool, true)
        XCTAssertEqual(WallpaperEngine.desktopOptions(.contain)[.allowClipping] as? Bool, false)
    }

    func testSavedStretchLayoutMigratesToDynamic() throws {
        var state = SavedState()
        state.profile.minutes = 45
        state.profile.layout = .dynamic
        let encoded = try JSONEncoder().encode(state)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(json.contains("\"dynamic\""))
        let oldJSON = json.replacingOccurrences(of: "\"dynamic\"", with: "\"stretch\"")
        let restored = try JSONDecoder().decode(SavedState.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(restored.profile.layout, .dynamic)
        XCTAssertEqual(restored.profile.minutes, 45)
        XCTAssertNil(WallpaperLayout(rawValue: "stretch"))
    }

    func testDynamicWallpaperLayoutUsesImageAndDisplayDimensions() {
        let display = CGSize(width: 1920, height: 1080)
        let cases: [(CGSize, WallpaperLayout)] = [
            (CGSize(width: 640, height: 360), .tile),
            (CGSize(width: 250, height: 100), .contain),
            (CGSize(width: 1600, height: 900), .center),
            (CGSize(width: 1920, height: 1080), .cover),
            (CGSize(width: 3200, height: 2000), .cover),
            (CGSize(width: 1080, height: 1920), .contain),
            (.zero, .contain)
        ]
        for (image, expected) in cases {
            XCTAssertEqual(WallpaperEngine.dynamicLayout(image: image, display: display), expected, "\(image)")
        }
        XCTAssertEqual(WallpaperEngine.dynamicLayout(image: CGSize(width: 1600, height: 900),
                                                     display: CGSize(width: 5120, height: 2880)), .tile)
    }

    func testTilingRepeatsSourcePixelsAcrossTheDisplay() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
        let tiled = try WallpaperEngine.tiledImage(XCTUnwrap(context.makeImage()), width: 5, height: 3)
        XCTAssertEqual(tiled.width, 5)
        XCTAssertEqual(tiled.height, 3)
        let pixels = try XCTUnwrap(tiled.dataProvider?.data) as Data
        func pixel(_ x: Int, _ y: Int) -> Data {
            let offset = y * tiled.bytesPerRow + x * 4
            return pixels.subdata(in: offset..<(offset + 3))
        }
        XCTAssertNotEqual(pixel(0, 0), pixel(1, 0))
        XCTAssertEqual(pixel(0, 0), pixel(4, 2))
        XCTAssertEqual(pixel(1, 0), pixel(3, 2))
    }

    func testAtomicStateRoundTripRetainsScheduleAndCursor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try AppStorage(directory: directory)
        var state = SavedState()
        state.enabled = true
        state.nextAt = Date(timeIntervalSince1970: 1000)
        state.current = CurrentMedia(id: 93, name: "view", file: "wallpaper-test.jpg", changedAt: Date(), nextPosition: 9)
        try storage.save(state)
        let loaded = try storage.load()
        XCTAssertTrue(loaded.enabled)
        XCTAssertEqual(loaded.nextAt, state.nextAt)
        XCTAssertEqual(loaded.current?.id, 93)
        XCTAssertEqual(loaded.current?.nextPosition, 9)
        let json = try String(contentsOf: storage.stateURL, encoding: .utf8)
        XCTAssertFalse(json.contains("token"))
    }

    func testImageConversionRejectsInvalidDataAndBoundsDimensions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.png")
        let destination = directory.appendingPathComponent("output.jpg")
        try Data("invalid image".utf8).write(to: source)
        XCTAssertThrowsError(try WallpaperEngine.prepare(source: source, destination: destination))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 9000, pixelsHigh: 10,
                                                   bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)
        try WallpaperEngine.prepare(source: source, destination: destination)
        let output = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: destination)))
        XCTAssertLessThanOrEqual(output.pixelsWide, 8192)
    }
}

private final class StubProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, headers, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
final class VaultTransportTests: XCTestCase {
    private var keychain = SessionKeychain(service: "com.emduah.tests." + UUID().uuidString)
    private var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return config
    }
    private var credential: Credentials {
        Credentials(baseURL: "https://vault.example", token: "old-access", refreshToken: "old-refresh", sessionId: "family-1", name: "Test")
    }

    override func tearDown() {
        try? keychain.clear()
        StubProtocol.handler = nil
    }



    func testConfigurationPreservesAppliedImageAndResetsOnlySelectionCursor() async throws {
        try keychain.save(credential)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try AppStorage(directory: directory)
        var saved = SavedState()
        saved.enabled = true
        saved.current = CurrentMedia(id: 42, name: "existing", file: "wallpaper-original.jpg", changedAt: Date(), nextPosition: 7, sequenceId: 42)
        try storage.save(saved)
        let api = try VaultAPI(keychain: keychain, configuration: configuration)
        let model = AppModel(storage: storage, api: api, startServices: false)
        var edited = model.state.profile
        edited.minutes = 40
        try await model.saveProfile(edited)
        XCTAssertEqual(model.state.current?.nextPosition, 7)
        XCTAssertEqual(model.state.current?.sequenceId, 42)
        XCTAssertTrue(model.state.enabled)
        XCTAssertLessThanOrEqual(try XCTUnwrap(model.state.nextAt), Date())
        edited.layout = .contain
        try await model.saveProfile(edited)
        XCTAssertEqual(try storage.load().profile.layout, .contain)
        XCTAssertLessThanOrEqual(try XCTUnwrap(model.state.nextAt), Date())
        XCTAssertEqual(model.state.current?.sequenceId, 42)
        edited.path = "landscape"
        try await model.saveProfile(edited)
        XCTAssertEqual(model.state.current?.id, 42)
        XCTAssertEqual(model.state.current?.file, "wallpaper-original.jpg")
        XCTAssertEqual(model.state.current?.sequenceId, 0)
        XCTAssertEqual(model.state.current?.nextPosition, 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(storage.load().nextAt), Date())
        model.toggleRotation()
        XCTAssertFalse(try storage.load().enabled)
        edited.path = "coast"
        try await model.saveProfile(edited)
        let paused = try storage.load()
        XCTAssertFalse(paused.enabled)
        XCTAssertLessThanOrEqual(try XCTUnwrap(paused.nextAt), Date())
    }

    func testLoginUsesMacDeviceNameAndSavesItsOwnSession() async throws {
        let api = try VaultAPI(keychain: keychain, configuration: configuration)
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/mobile/v1/session")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let data: Data
            if let body = request.httpBody { data = body }
            else {
                let stream = try XCTUnwrap(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = stream.read(&buffer, maxLength: buffer.count)
                data = Data(buffer.prefix(max(0, count)))
            }
            let body = try JSONSerialization.jsonObject(with: data) as! [String: String]
            XCTAssertEqual(body["device_name"], "EMDuah Mac")
            XCTAssertEqual(body["email"], "test@example.com")
            return (200, [:], Data("{\"token\":\"access\",\"refreshToken\":\"refresh\",\"sessionId\":\"family\",\"name\":\"Test\"}".utf8))
        }
        try await api.login(base: "https://vault.example", email: " test@example.com ", password: "fixture-password")
        XCTAssertEqual(try keychain.load()?.sessionId, "family")
        XCTAssertEqual(api.credentials?.baseURL, "https://vault.example")
    }

    func testDeviceSessionsUseStableUUIDsAndRevokeTheSelectedDevice() async throws {
        try keychain.save(credential)
        let api = try VaultAPI(keychain: keychain, configuration: configuration)
        let identifier = "86a1dbe2-6597-4adc-9011-d6206ca74f44"
        StubProtocol.handler = { request in
            if request.httpMethod == "DELETE" {
                XCTAssertEqual(request.url?.lastPathComponent, identifier)
                return (200, [:], Data("{\"revoked\":true}".utf8))
            }
            return (200, [:], Data("{\"name\":\"Test\",\"email\":\"test@example.com\",\"sessions\":[{\"id\":\"\(identifier)\",\"deviceName\":\"Android\",\"current\":false}]}".utf8))
        }
        let result: SessionList = try await api.request("sessions")
        XCTAssertEqual(result.sessions.first?.id, identifier)
        try await api.revoke(result.sessions[0].id)
    }

    func testRefreshPersistsRotatedCredentialsBeforeRetry() async throws {
        try keychain.save(credential)
        let api = try VaultAPI(keychain: keychain, configuration: configuration)
        var calls = [String]()
        StubProtocol.handler = { request in
            let path = request.url!.lastPathComponent
            calls.append(path)
            if path == "refresh" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return (200, [:], Data("{\"token\":\"new-access\",\"refreshToken\":\"new-refresh\",\"sessionId\":\"family-1\",\"name\":\"Test\"}".utf8))
            }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer old-access" {
                return (401, [:], Data("{\"message\":\"Expired\"}".utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
            return (200, [:], Data("{\"name\":\"Test\",\"email\":\"test@example.com\",\"sessions\":[]}".utf8))
        }
        let result: SessionList = try await api.request("sessions")
        XCTAssertEqual(result.name, "Test")
        XCTAssertEqual(calls, ["sessions", "refresh", "sessions"])
        XCTAssertEqual(try keychain.load()?.refreshToken, "new-refresh")
    }

    func testRevokedRefreshClearsCredentials() async throws {
        try keychain.save(credential)
        let api = try VaultAPI(keychain: keychain, configuration: configuration)
        StubProtocol.handler = { _ in (401, [:], Data("{\"message\":\"Revoked\"}".utf8)) }
        do {
            let _: SessionList = try await api.request("sessions")
            XCTFail("A revoked session must fail")
        } catch {}
        XCTAssertNil(api.credentials)
        XCTAssertNil(try keychain.load())
    }

    func testShuffleRejectsIncompatibleServerBeforeDownload() async throws {
        try keychain.save(credential)
        let api = try VaultAPI(keychain: keychain, configuration: configuration)
        StubProtocol.handler = { _ in
            (200, [:], Data("{\"data\":{\"id\":1,\"name\":\"a\",\"type\":\"image\",\"downloadUrl\":\"https://storage.example/a\",\"nextPosition\":1,\"seed\":\"wrong\"}}".utf8))
        }
        do {
            _ = try await api.selection(profile: Profile(), current: nil)
            XCTFail("An incompatible shuffle seed must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("shuffle contract")) }
    }

    func testDownloadHasNoAccountCredentialsAndEnforcesUnknownLengthCap() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        StubProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (200, [:], Data(repeating: 7, count: 70000))
        }
        do {
            try await MediaDownload.fetch(URL(string: "https://storage.example/media?signature=private")!,
                                          to: destination, maxBytes: 68000, configuration: configuration, permitted: { true })
            XCTFail("An oversized chunked response must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("download limit")) }
        let size = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as! Int
        XCTAssertLessThanOrEqual(size, 68000)
    }

    func testDownloadStopsWhenNetworkRequirementsChange() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        StubProtocol.handler = { _ in (200, [:], Data(repeating: 7, count: 70000)) }
        let gate = NetworkGate()
        do {
            try await MediaDownload.fetch(URL(string: "https://storage.example/media")!, to: destination,
                                          maxBytes: 100000, configuration: configuration, permitted: { await gate.allowed() })
            XCTFail("The stream must stop when internet is lost")
        } catch { XCTAssertTrue(error.localizedDescription.contains("network changed")) }
    }

    func testDownloadRejectsInsecureOrCredentialBearingURL() async throws {
        for value in ["http://storage.example/file", "https://user:secret@storage.example/file"] {
            do {
                try await MediaDownload.fetch(URL(string: value)!, to: URL(fileURLWithPath: "/unused"), maxBytes: 100,
                                              configuration: configuration, permitted: { true })
                XCTFail("Invalid storage URL must fail")
            } catch { XCTAssertTrue(error.localizedDescription.contains("HTTPS")) }
        }
    }

    func testRedirectDelegateRejectsCredentialForwarding() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://vault.example")!)
        let response = HTTPURLResponse(url: URL(string: "https://vault.example")!, statusCode: 302,
                                       httpVersion: nil, headerFields: ["Location": "https://other.example"])!
        NoRedirects().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                  newRequest: URLRequest(url: URL(string: "https://other.example")!)) { redirected in
            XCTAssertNil(redirected)
        }
    }
}

private actor NetworkGate {
    private var calls = 0
    func allowed() -> Bool {
        calls += 1
        return calls == 1
    }
}
