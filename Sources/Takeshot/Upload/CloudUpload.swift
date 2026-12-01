import Foundation
import AppKit
import AuthenticationServices
import CryptoKit
import Security

/// Upload an exported video to the user's own cloud account and copy a share
/// link. Each service signs in with OAuth (PKCE, in the system's web sign-in
/// sheet); tokens are kept in the Keychain. The app IDs registered for
/// Takeshot with each service come from Info.plist (`GoogleOAuthClientID`,
/// `DropboxAppKey`); a service whose ID is empty shows as not set up.
enum CloudService: String, CaseIterable, Identifiable {
    case googleDrive, dropbox
    var id: String { rawValue }

    var label: String {
        switch self {
        case .googleDrive: return "Google Drive"
        case .dropbox: return "Dropbox"
        }
    }

    var icon: String {
        switch self {
        case .googleDrive: return "externaldrive.badge.icloud"
        case .dropbox: return "shippingbox"
        }
    }

    fileprivate var clientID: String? {
        let key = self == .dropbox ? "DropboxAppKey" : "GoogleOAuthClientID"
        let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        return value.isEmpty ? nil : value
    }

    /// False when this build has no app ID for the service.
    var isConfigured: Bool { clientID != nil }

    var isSignedIn: Bool { CloudKeychain.load(self) != nil }

    fileprivate var scope: String {
        switch self {
        case .googleDrive: return "https://www.googleapis.com/auth/drive.file"
        case .dropbox: return "files.content.write sharing.write"
        }
    }

    /// Custom-scheme redirect the service sends the sign-in result to.
    fileprivate var redirect: (scheme: String, uri: String)? {
        guard let id = clientID else { return nil }
        switch self {
        case .googleDrive:
            // Google's form for installed apps: the client ID reversed.
            let scheme = id.split(separator: ".").reversed().joined(separator: ".")
            return (scheme, "\(scheme):/oauth2redirect")
        case .dropbox:
            return ("db-\(id)", "db-\(id)://oauth")
        }
    }
}

struct CloudToken: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiry: Date
}

enum CloudError: LocalizedError {
    case notConfigured(CloudService)
    case cancelled
    case server(String)
    var errorDescription: String? {
        switch self {
        case .notConfigured(let s): return "\(s.label) isn't set up in this build of Takeshot."
        case .cancelled: return "Cancelled"
        case .server(let s): return s
        }
    }
}

// MARK: - Keychain

enum CloudKeychain {
    private static let serviceName = "com.touchdesign.takeshot.cloud"

    static func load(_ service: CloudService) -> CloudToken? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
                                    kSecAttrAccount as String: service.rawValue, kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(CloudToken.self, from: data)
    }

    static func save(_ token: CloudToken, for service: CloudService) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        delete(service)
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
                                   kSecAttrAccount as String: service.rawValue, kSecValueData as String: data,
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func delete(_ service: CloudService) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
                                    kSecAttrAccount as String: service.rawValue]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Sign-in

@MainActor
final class CloudAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = CloudAuth()
    private var session: ASWebAuthenticationSession?

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor() }
    }

    func signOut(_ service: CloudService) {
        CloudKeychain.delete(service)
    }

    /// A valid access token: refreshed if it expired, else a new sign-in.
    func token(for service: CloudService) async throws -> String {
        if let saved = CloudKeychain.load(service) {
            if saved.expiry > Date().addingTimeInterval(60) { return saved.accessToken }
            if let refresh = saved.refreshToken, let renewed = try? await refreshToken(refresh, service: service) {
                return renewed.accessToken
            }
        }
        return try await signIn(service).accessToken
    }

    @discardableResult
    func signIn(_ service: CloudService) async throws -> CloudToken {
        guard let clientID = service.clientID, let redirect = service.redirect else { throw CloudError.notConfigured(service) }
        let verifier = Self.randomString(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var components: URLComponents
        switch service {
        case .googleDrive:
            components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            components.queryItems = [.init(name: "access_type", value: "offline"), .init(name: "prompt", value: "consent")]
        case .dropbox:
            components = URLComponents(string: "https://www.dropbox.com/oauth2/authorize")!
            components.queryItems = [.init(name: "token_access_type", value: "offline")]
        }
        components.queryItems! += [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect.uri),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: service.scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: components.url!, callbackURLScheme: redirect.scheme) { url, error in
                if let url { continuation.resume(returning: url) } else {
                    let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    continuation.resume(throwing: cancelled ? CloudError.cancelled : (error ?? CloudError.cancelled))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            session.start()
        }
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
            throw CloudError.server("Sign-in didn't return a code.")
        }
        let token = try await requestToken(service: service, form: [
            "grant_type": "authorization_code", "code": code, "client_id": clientID,
            "redirect_uri": redirect.uri, "code_verifier": verifier,
        ], keepRefresh: nil)
        CloudKeychain.save(token, for: service)
        return token
    }

    private func refreshToken(_ refresh: String, service: CloudService) async throws -> CloudToken {
        guard let clientID = service.clientID else { throw CloudError.notConfigured(service) }
        let token = try await requestToken(service: service, form: ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": clientID],
                                           keepRefresh: refresh)
        CloudKeychain.save(token, for: service)
        return token
    }

    private func requestToken(service: CloudService, form: [String: String], keepRefresh: String?) async throws -> CloudToken {
        let url = URL(string: service == .dropbox ? "https://api.dropboxapi.com/oauth2/token" : "https://oauth2.googleapis.com/token")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let json = try await CloudHTTP.json(request)
        guard let access = json["access_token"] as? String else { throw CloudError.server("Sign-in failed: \(json["error_description"] ?? json["error"] ?? "no token")") }
        let expires = (json["expires_in"] as? Double) ?? 3600
        return CloudToken(accessToken: access, refreshToken: (json["refresh_token"] as? String) ?? keepRefresh, expiry: Date().addingTimeInterval(expires))
    }

    private static func randomString(_ length: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }
}

// MARK: - Upload

/// One upload with progress; `link` is the share link once it's done.
@MainActor
final class CloudUploadJob: ObservableObject {
    enum Status: Equatable {
        case idle, signingIn, uploading, finished(String), failed(String)
    }
    @Published private(set) var status: Status = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var service: CloudService?
    private var task: Task<Void, Never>?

    var isBusy: Bool { status == .signingIn || status == .uploading }

    func start(_ service: CloudService, file: URL, title: String) {
        guard !isBusy else { return }
        self.service = service
        progress = 0
        status = .signingIn
        task = Task {
            do {
                let token = try await CloudAuth.shared.token(for: service)
                status = .uploading
                let link = try await CloudUploader.upload(file: file, title: title, service: service, token: token) { p in
                    Task { @MainActor in self.progress = p }
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link, forType: .string)
                progress = 1
                status = .finished(link)
            } catch CloudError.cancelled {
                status = .idle
            } catch is CancellationError {
                status = .idle
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        status = .idle
    }
}

enum CloudUploader {
    static func upload(file: URL, title: String, service: CloudService, token: String,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> String {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let mime = file.pathExtension.lowercased() == "mov" ? "video/quicktime" : (file.pathExtension.lowercased() == "gif" ? "image/gif" : "video/mp4")
        switch service {
        case .googleDrive:
            // Resumable upload: create the session, then send the file.
            var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id")!)
            start.httpMethod = "POST"
            start.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            start.setValue(mime, forHTTPHeaderField: "X-Upload-Content-Type")
            start.setValue("\(size)", forHTTPHeaderField: "X-Upload-Content-Length")
            start.httpBody = try JSONSerialization.data(withJSONObject: ["name": file.lastPathComponent])
            let location = try await CloudHTTP.location(start)
            let created = try await CloudHTTP.uploadFile(file, to: location, method: "PUT", headers: ["Content-Type": mime], progress: progress)
            guard let id = created["id"] as? String else { throw CloudError.server("Google Drive didn't return the file.") }
            // Anyone with the link can view.
            var share = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)/permissions")!)
            share.httpMethod = "POST"
            share.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            share.setValue("application/json", forHTTPHeaderField: "Content-Type")
            share.httpBody = try JSONSerialization.data(withJSONObject: ["role": "reader", "type": "anyone"])
            _ = try await CloudHTTP.json(share)
            return "https://drive.google.com/file/d/\(id)/view"
        case .dropbox:
            // App-folder access: "/" is the app's own folder in the user's Dropbox (Apps/TakeshotApp).
            let path = "/\(file.lastPathComponent)"
            let chunk: Int64 = 64 * 1024 * 1024
            if size <= 140 * 1024 * 1024 {
                let arg = try jsonString(["path": path, "mode": "add", "autorename": true])
                let result = try await CloudHTTP.uploadFile(file, to: URL(string: "https://content.dropboxapi.com/2/files/upload")!, method: "POST",
                                                            headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/octet-stream",
                                                                      "Dropbox-API-Arg": arg], progress: progress)
                return try await dropboxLink(path: result["path_display"] as? String ?? path, token: token)
            }
            // Big files go up in parts (upload session).
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var offset: Int64 = 0
            var sessionID = ""
            while offset < size {
                try Task.checkCancellation()
                let data = try handle.read(upToCount: Int(chunk)) ?? Data()
                let url: URL
                let arg: String
                if offset == 0 {
                    url = URL(string: "https://content.dropboxapi.com/2/files/upload_session/start")!
                    arg = "{}"
                } else {
                    url = URL(string: "https://content.dropboxapi.com/2/files/upload_session/append_v2")!
                    arg = try jsonString(["cursor": ["session_id": sessionID, "offset": offset]])
                }
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
                request.httpBody = data
                let json = try await CloudHTTP.json(request)
                if offset == 0 { sessionID = json["session_id"] as? String ?? "" }
                offset += Int64(data.count)
                progress(Double(offset) / Double(max(1, size)))
            }
            var finish = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload_session/finish")!)
            finish.httpMethod = "POST"
            finish.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            finish.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            finish.setValue(try jsonString(["cursor": ["session_id": sessionID, "offset": offset],
                                            "commit": ["path": path, "mode": "add", "autorename": true]]), forHTTPHeaderField: "Dropbox-API-Arg")
            finish.httpBody = Data()
            let result = try await CloudHTTP.json(finish)
            return try await dropboxLink(path: result["path_display"] as? String ?? path, token: token)
        }
    }

    private static func dropboxLink(path: String, token: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/sharing/create_shared_link_with_settings")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["path": path])
        let json = try await CloudHTTP.json(request, allowError: true)
        if let url = json["url"] as? String { return url }
        // The file already has a link: fetch it.
        if let error = json["error"] as? [String: Any], let existing = error["shared_link_already_exists"] as? [String: Any],
           let metadata = existing["metadata"] as? [String: Any], let url = metadata["url"] as? String {
            return url
        }
        throw CloudError.server("Dropbox didn't return a share link.")
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8) ?? "{}"
    }
}

/// Small URLSession helpers with upload progress.
enum CloudHTTP {
    static func json(_ request: URLRequest, allowError: Bool = false) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode), !allowError {
            throw CloudError.server(message(json, data: data, status: http.statusCode))
        }
        return json
    }

    static func location(_ request: URLRequest) async throws -> URL {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.server("No response") }
        guard (200..<300).contains(http.statusCode), let value = http.value(forHTTPHeaderField: "Location"), let url = URL(string: value) else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            throw CloudError.server(message(json, data: data, status: http.statusCode))
        }
        return url
    }

    static func uploadFile(_ file: URL, to url: URL, method: String, headers: [String: String],
                           progress: @escaping @Sendable (Double) -> Void) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let delegate = ProgressDelegate(progress)
        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file, delegate: delegate)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CloudError.server(message(json, data: data, status: http.statusCode))
        }
        return json
    }

    private static func message(_ json: [String: Any], data: Data, status: Int) -> String {
        if let error = json["error"] as? [String: Any], let text = error["message"] as? String { return text }
        if let text = json["error_summary"] as? String { return text }
        if let text = json["error_description"] as? String { return text }
        return "The server answered \(status): \(String(data: data.prefix(200), encoding: .utf8) ?? "")"
    }

    private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            if totalBytesExpectedToSend > 0 { report(Double(totalBytesSent) / Double(totalBytesExpectedToSend)) }
        }
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private extension String {
    var formEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
