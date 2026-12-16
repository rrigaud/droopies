//
//  NextcloudAuthManager.swift
//  Droopies
//
//  Gestionnaire d'authentification natif pour Nextcloud et Nuage (Éducation nationale).
//  Supporte :
//  1. Nextcloud Login Flow v2 via ASWebAuthenticationSession (compatible SSO académique / Nuage)
//  2. Connexion manuelle via Identifiant + Mot de passe d'application (solution de secours)
//

import Foundation
import AuthenticationServices

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Résultat d'une authentification Nextcloud / Nuage réussie
public struct NextcloudAuthSession: Sendable {
    public let serverURL: String
    public let loginName: String
    public let appPassword: String
    public let displayName: String
    public let email: String
}

/// Gestionnaire d'authentification Nextcloud / Nuage Éducation
@MainActor
public final class NextcloudAuthManager: NSObject, ASWebAuthenticationPresentationContextProviding {
    public static let shared = NextcloudAuthManager()

    private var activeAuthSession: ASWebAuthenticationSession?
    private var authCancelledByUser: Bool = false
    private var finishedPolling: Bool = false
    private nonisolated let postRedirectSession = URLSession(
        configuration: .default,
        delegate: PostRedirectPreservingDelegate(),
        delegateQueue: nil
    )

    private override init() {
        super.init()
    }

    // MARK: - ASWebAuthenticationPresentationContextProviding

    #if os(macOS)
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? NSWindow()
    }
    #elseif os(iOS)
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            return keyWindow
        }
        if let firstWindow = scenes.flatMap({ $0.windows }).first {
            return firstWindow
        }
        return UIWindow()
    }
    #endif

    // MARK: - Normalisation d'URL de serveur Nextcloud / Nuage

    /// Normalise l'adresse saisie (ex: "nuage03.apps.education.fr/apps/files/" -> "https://nuage03.apps.education.fr").
    public nonisolated static func normalizeServerURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }

        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        components.scheme = scheme
        components.host = host.lowercased()
        components.query = nil
        components.fragment = nil

        // Si l'utilisateur a collé un lien profond (ex. /apps/files/ ou /remote.php/dav/...),
        // ne conserver que la racine de l'instance (ou un éventuel sous-dossier de montage).
        let markers = ["/index.php", "/remote.php", "/apps/", "/login", "/settings", "/ocs/"]
        var path = components.path
        for marker in markers {
            if let range = path.range(of: marker, options: .caseInsensitive) {
                path = String(path[..<range.lowerBound])
            }
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path

        return components.url
    }

    // MARK: - 1. Login Flow v2 (Recommandé — compatible SSO Nuage Éducation & 2FA)

    private struct LoginFlowV2InitResponse: Decodable {
        struct Poll: Decodable {
            let token: String
            let endpoint: String
        }
        let poll: Poll
        let login: String
    }

    private struct LoginFlowV2PollResponse: Decodable {
        let server: String
        let loginName: String
        let appPassword: String
    }

    /// Lance le Nextcloud Login Flow v2 dans une fenêtre web sécurisée puis interroge `/login/v2/poll`.
    public func signInWithNextcloud(
        serverURL rawServer: String,
        forceAccountPrompt: Bool = false
    ) async throws -> NextcloudAuthSession {
        guard let baseURL = Self.normalizeServerURL(rawServer) else {
            throw StorageError.unknown("Adresse de serveur Nextcloud invalide (ex. https://nuage03.apps.education.fr).")
        }

        let initInfo = try await initializeLoginFlowV2(baseURL: baseURL)
        guard let loginURL = URL(string: initInfo.login),
              let pollURL = URL(string: initInfo.poll.endpoint) else {
            throw StorageError.unknown("Réponse d'authentification invalide du serveur Nextcloud.")
        }

        self.authCancelledByUser = false
        self.finishedPolling = false

        let webSession = ASWebAuthenticationSession(
            url: loginURL,
            callbackURLScheme: "droopiesnextcloud"
        ) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.activeAuthSession = nil
                if !self.finishedPolling {
                    self.authCancelledByUser = true
                }
            }
        }
        webSession.presentationContextProvider = self
        webSession.prefersEphemeralWebBrowserSession = forceAccountPrompt
        self.activeAuthSession = webSession

        let started = webSession.start()
        if !started {
            self.activeAuthSession = nil
            throw StorageError.unknown("Impossible d'ouvrir la page de connexion Nextcloud.")
        }

        // Interrogation régulière de l'endpoint poll pendant que l'utilisateur s'identifie (SSO Nuage ou Nextcloud)
        for _ in 0..<180 {
            try Task.checkCancellation()
            if self.authCancelledByUser {
                throw ASWebAuthenticationSessionError(.canceledLogin)
            }

            if let credentials = try await pollLoginFlowV2(endpoint: pollURL, token: initInfo.poll.token) {
                self.finishedPolling = true
                self.activeAuthSession?.cancel()
                self.activeAuthSession = nil

                let normalizedFinal = Self.normalizeServerURL(credentials.server)?.absoluteString
                    ?? baseURL.absoluteString

                let profile = await fetchUserProfile(
                    serverURL: normalizedFinal,
                    loginName: credentials.loginName,
                    appPassword: credentials.appPassword
                )

                return NextcloudAuthSession(
                    serverURL: normalizedFinal,
                    loginName: credentials.loginName,
                    appPassword: credentials.appPassword,
                    displayName: profile.displayName,
                    email: profile.email
                )
            }

            try await Task.sleep(nanoseconds: 1_200_000_000)
        }

        self.activeAuthSession?.cancel()
        self.activeAuthSession = nil
        throw StorageError.unknown("Délai d'authentification Nextcloud dépassé. Veuillez réessayer.")
    }

    // MARK: - 2. Connexion manuelle (Identifiant + Mot de passe d'application)

    public func verifyManualCredentials(
        serverURL rawServer: String,
        loginName rawLogin: String,
        appPassword rawPassword: String
    ) async throws -> NextcloudAuthSession {
        guard let baseURL = Self.normalizeServerURL(rawServer) else {
            throw StorageError.unknown("Adresse de serveur Nextcloud invalide (ex. https://nuage03.apps.education.fr).")
        }
        let login = rawLogin.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = rawPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty, !password.isEmpty else {
            throw StorageError.unknown("Veuillez renseigner votre identifiant et votre mot de passe d'application.")
        }

        let serverString = baseURL.absoluteString
        let provider = NextcloudStorageProvider(
            serverURL: serverString,
            loginName: login,
            appPassword: password
        )
        let info = try await provider.testConnection()

        return NextcloudAuthSession(
            serverURL: serverString,
            loginName: login,
            appPassword: password,
            displayName: info.name,
            email: info.email
        )
    }

    // MARK: - Helpers HTTP Login Flow v2 & OCS Profil

    private nonisolated func initializeLoginFlowV2(baseURL: URL) async throws -> LoginFlowV2InitResponse {
        let candidates = [
            baseURL.appendingPathComponent("index.php/login/v2"),
            baseURL.appendingPathComponent("login/v2")
        ]

        var lastError: Error = StorageError.unknown("Le serveur ne répond pas sur Login Flow v2.")

        for candidateURL in candidates {
            var request = URLRequest(url: candidateURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("Droopies (Apple iPadOS/macOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            do {
                let (data, response) = try await postRedirectSession.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode >= 200 && http.statusCode < 300 {
                    return try JSONDecoder().decode(LoginFlowV2InitResponse.self, from: data)
                }
                let text = String(data: data, encoding: .utf8) ?? ""
                lastError = StorageError.serverError(statusCode: http.statusCode, message: text)
            } catch {
                lastError = error
            }
        }

        throw lastError
    }

    private nonisolated func pollLoginFlowV2(endpoint: URL, token: String) async throws -> LoginFlowV2PollResponse? {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Droopies (Apple iPadOS/macOS)", forHTTPHeaderField: "User-Agent")

        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await postRedirectSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }

        if http.statusCode == 200 {
            return try JSONDecoder().decode(LoginFlowV2PollResponse.self, from: data)
        }
        // 404 est attendu tant que l'utilisateur n'a pas terminé l'authentification dans le navigateur
        if http.statusCode == 404 {
            return nil
        }
        let body = String(data: data, encoding: .utf8) ?? ""
        throw StorageError.serverError(statusCode: http.statusCode, message: body)
    }

    private nonisolated func fetchUserProfile(
        serverURL: String,
        loginName: String,
        appPassword: String
    ) async -> (displayName: String, email: String) {
        let provider = NextcloudStorageProvider(
            serverURL: serverURL,
            loginName: loginName,
            appPassword: appPassword
        )
        if let info = try? await provider.testConnection() {
            return (info.name, info.email)
        }
        return (loginName, "")
    }
}

/// Préserve la méthode HTTP `POST` et son corps lors d'une redirection 301/302/303/307/308
/// (indispensable pour les instances Nuage Éducation dont les URL `nuageXX` redirigent vers `nuage.apps.education.fr`).
private final class PostRedirectPreservingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest,
              original.httpMethod?.uppercased() == "POST" else {
            completionHandler(request)
            return
        }

        var preserved = request
        preserved.httpMethod = "POST"
        preserved.httpBody = original.httpBody
        for (field, value) in original.allHTTPHeaderFields ?? [:] where preserved.value(forHTTPHeaderField: field) == nil {
            preserved.setValue(value, forHTTPHeaderField: field)
        }
        completionHandler(preserved)
    }
}
