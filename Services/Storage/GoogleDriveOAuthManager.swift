//
//  GoogleDriveOAuthManager.swift
//  Droopies
//
//  Gestionnaire officiel de l'authentification native Google Drive via OAuth 2.0 PKCE.
//  Utilise AuthenticationServices (ASWebAuthenticationSession) avec le scope restreint
//  et rassurant `https://www.googleapis.com/auth/drive.file` (accès uniquement aux
//  fichiers et dossiers créés/ouverts par Droopies).
//

import Foundation
import AuthenticationServices
import CryptoKit

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Résultat d'une authentification Google Drive réussie
public struct GoogleDriveAuthSession: Sendable {
    public let displayName: String
    public let email: String
    public let accessToken: String
    public let refreshToken: String
    public let expiresIn: TimeInterval?
    public let clientID: String
}

/// Gestionnaire d'authentification OAuth 2.0 PKCE pour Google Drive (`drive.file`)
@MainActor
public final class GoogleDriveOAuthManager: NSObject, ASWebAuthenticationPresentationContextProviding {
    public static let shared = GoogleDriveOAuthManager()

    /// Client ID OAuth 2.0 iOS/macOS par défaut pour Droopies (`drive.file`).
    public nonisolated static let defaultClientID = "897259762600-siqtb8b8qui5v2ti4qmrac0ltebeij67.apps.googleusercontent.com"

    /// Scope non-sensible recommandé : accès limité aux fichiers/dossiers créés ou ouverts par Droopies.
    public nonisolated static let driveScope = "https://www.googleapis.com/auth/drive.file"

    private nonisolated static let kSavedClientID = "droopies_gdrive_client_id"

    private var activeAuthSession: ASWebAuthenticationSession?

    public var effectiveClientID: String {
        get {
            let saved = UserDefaults.standard.string(forKey: Self.kSavedClientID)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let saved, !saved.isEmpty {
                return saved
            }
            return Self.defaultClientID
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.kSavedClientID)
            } else {
                UserDefaults.standard.set(clean, forKey: Self.kSavedClientID)
            }
        }
    }

    public nonisolated static func callbackScheme(for clientID: String) -> String {
        let clean = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".apps.googleusercontent.com"
        if clean.hasSuffix(suffix) {
            let prefix = String(clean.dropLast(suffix.count))
            return "com.googleusercontent.apps.\(prefix)"
        }
        return "droopies"
    }

    public nonisolated static func redirectURI(for clientID: String) -> String {
        "\(callbackScheme(for: clientID)):/oauth2redirect"
    }

    private override init() {
        super.init()
    }

    // MARK: - ASWebAuthenticationPresentationContextProviding

    #if os(macOS)
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? NSWindow()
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

    // MARK: - PKCE Utilities

    private func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func generateCodeChallenge(from verifier: String) -> String {
        guard let data = verifier.data(using: .utf8) else { return "" }
        let hash = SHA256.hash(data: data)
        return Data(hash)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Flux de Connexion 1-Clic Google

    public func signInWithGoogle(
        customClientID: String? = nil,
        forceAccountPrompt: Bool = false,
        persistToLegacyDefaults: Bool = true
    ) async throws -> GoogleDriveAuthSession {
        let clientIDToUse = (customClientID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? customClientID!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (persistToLegacyDefaults ? effectiveClientID : Self.defaultClientID)

        guard !clientIDToUse.isEmpty else {
            throw StorageError.unknown("Client ID Google manquant. Renseignez votre Client ID OAuth Google Cloud Console dans Options avancées.")
        }

        let callbackScheme = Self.callbackScheme(for: clientIDToUse)
        let redirectURI = Self.redirectURI(for: clientIDToUse)
        let verifier = generateCodeVerifier()
        let challenge = generateCodeChallenge(from: verifier)

        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientIDToUse),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "\(Self.driveScope) openid email profile"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: forceAccountPrompt ? "select_account consent" : "consent")
        ]

        guard let authURL = components.url else {
            throw StorageError.unknown("Impossible de générer l'URL d'autorisation Google.")
        }

        // 1. Lancement de ASWebAuthenticationSession
        let callbackURL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: callbackScheme
            ) { url, error in
                if let error = error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let url = url else {
                    continuation.resume(throwing: StorageError.unknown("Aucune URL de retour Google reçue."))
                    return
                }
                continuation.resume(returning: url)
            }

            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeAuthSession = session

            guard session.start() else {
                continuation.resume(throwing: StorageError.unknown("Impossible de lancer la session d'authentification Safari."))
                return
            }
        }

        // 2. Extraction du code ou de l'erreur OAuth
        let urlComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
        if let oauthError = urlComponents?.queryItems?.first(where: { $0.name == "error" })?.value {
            let desc = urlComponents?.queryItems?.first(where: { $0.name == "error_description" })?.value
            throw StorageError.unknown("Autorisation Google refusée : \(desc ?? oauthError)")
        }

        guard let code = urlComponents?.queryItems?.first(where: { $0.name == "code" })?.value else {
            throw StorageError.unknown("Code d'autorisation Google introuvable dans le retour.")
        }

        // 3. Échange du code contre access_token + refresh_token
        var tokenRequest = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        tokenRequest.httpMethod = "POST"
        tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var bodyComponents = URLComponents()
        bodyComponents.queryItems = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "client_id", value: clientIDToUse),
            URLQueryItem(name: "code_verifier", value: verifier),
            URLQueryItem(name: "redirect_uri", value: redirectURI)
        ]
        tokenRequest.httpBody = bodyComponents.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: tokenRequest)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            let errString = String(data: data, encoding: .utf8) ?? "Erreur HTTP inconnue"
            throw StorageError.unknown("Échec d'échange du token Google : \(errString)")
        }

        struct TokenExchangeResponse: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: TimeInterval?
        }

        let tokenResult = try JSONDecoder().decode(TokenExchangeResponse.self, from: data)
        guard let refreshToken = tokenResult.refresh_token, !refreshToken.isEmpty else {
            throw StorageError.unknown("Aucun Refresh Token reçu de Google. Révoquez l'accès dans votre compte Google puis réessayez.")
        }

        // 4. Récupération du profil utilisateur
        let profile = await fetchAccountProfile(accessToken: tokenResult.access_token)

        // 5. Persistance locale des identifiants Google Drive (uniquement sur le slot historique si demandé)
        if persistToLegacyDefaults {
            effectiveClientID = clientIDToUse
            UserDefaults.standard.set(tokenResult.access_token, forKey: "droopies_gdrive_token")
            UserDefaults.standard.set(refreshToken, forKey: "droopies_gdrive_refresh_token")
            UserDefaults.standard.set(profile.name, forKey: "droopies_gdrive_account_name")
            UserDefaults.standard.set(profile.email, forKey: "droopies_gdrive_account_email")
            if let expiresIn = tokenResult.expires_in {
                UserDefaults.standard.set(Date().timeIntervalSince1970 + expiresIn, forKey: "droopies_gdrive_token_expires_at")
            } else {
                UserDefaults.standard.removeObject(forKey: "droopies_gdrive_token_expires_at")
            }
        }

        return GoogleDriveAuthSession(
            displayName: profile.name,
            email: profile.email,
            accessToken: tokenResult.access_token,
            refreshToken: refreshToken,
            expiresIn: tokenResult.expires_in,
            clientID: clientIDToUse
        )
    }

    private func fetchAccountProfile(accessToken: String) async -> (name: String, email: String) {
        var request = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return ("Enseignant Google Drive", "Compte actif")
        }

        struct UserInfoResponse: Decodable {
            let name: String?
            let email: String?
        }

        if let decoded = try? JSONDecoder().decode(UserInfoResponse.self, from: data) {
            let displayName = decoded.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = decoded.email?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (
                (displayName?.isEmpty == false) ? displayName! : (email ?? "Enseignant Google Drive"),
                (email?.isEmpty == false) ? email! : "Compte actif"
            )
        }
        return ("Enseignant Google Drive", "Compte actif")
    }
}
