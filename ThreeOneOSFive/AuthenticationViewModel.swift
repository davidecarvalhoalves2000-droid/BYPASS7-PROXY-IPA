import Foundation
import Combine
import CryptoKit
import SwiftUI

@MainActor
class AuthenticationViewModel: ObservableObject {
    @Published var isAuthenticated: Bool = false
    @Published var isLoading: Bool = false
    @Published var showError: Bool = false
    @Published var errorMessage: String = ""
    @Published var enteredKey: String = ""

    private enum StorageKeys: String {
        case hwid = "com.bypass7.proxy.hwid"
        case isLoggedIn = "com.bypass7.proxy.loggedIn"
    }

    private var storedHWID: String {
        get { UserDefaults.standard.string(forKey: StorageKeys.hwid.rawValue) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: StorageKeys.hwid.rawValue) }
    }

    private var hasValidSession: Bool {
        get { UserDefaults.standard.bool(forKey: StorageKeys.isLoggedIn.rawValue) }
        set { UserDefaults.standard.set(newValue, forKey: StorageKeys.isLoggedIn.rawValue) }
    }

    private let applicationId = "356795dd-c0df-4509-a846-47f74a08bdcc"
    private let endpoint = URL(string: "https://kaygen-final.vercel.app/api/public/validate")!

    init() {
        if hasValidSession && !storedHWID.isEmpty {
            isAuthenticated = true
        }
    }

    var deviceHWID: String {
        if !storedHWID.isEmpty { return storedHWID }
        let hwID = generateDeviceHWID()
        storedHWID = hwID
        return hwID
    }

    private func generateDeviceHWID() -> String {
        let identifiers = [
            ProcessInfo.processInfo.operatingSystemVersionString,
            ProcessInfo.processInfo.hostName,
            Locale.current.identifier,
            UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        ]
        let combined = identifiers.joined(separator: "|")
        let digest = SHA256.hash(data: Data(combined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func login() async {
        let trimmed = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Por favor, digite sua key"
            showError = true
            return
        }

        isLoading = true
        defer { isLoading = false }

        let body: [String: Any] = [
            "key": trimmed,
            "hwid": deviceHWID,
            "application_id": applicationId
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            if let urlError = error as? URLError {
                switch urlError.code {
                case .notConnectedToInternet, .networkConnectionLost:
                    errorMessage = "Sem conexão com a internet. Verifique sua rede."
                case .timedOut:
                    errorMessage = "Timeout na conexão. Tente novamente."
                default:
                    errorMessage = "Erro de rede: \(urlError.localizedDescription)"
                }
            } else {
                errorMessage = "Erro ao conectar: \(error.localizedDescription)"
            }
            showError = true
            return
        }

        guard let http = response as? HTTPURLResponse else {
            errorMessage = "Erro de conexão com o servidor"
            showError = true
            return
        }

        let payload = Self.parseJSONObject(data)

        switch http.statusCode {
        case 200...299:
            handleSuccess(payload)
        case 400:
            let raw = Self.stringFromPayload(payload, keys: ["error", "message"])
            errorMessage = raw.isEmpty ? "Requisição inválida. Verifique sua key." : raw
            showError = true
        case 401:
            errorMessage = "Autenticação falhou. Verifique sua key."
            showError = true
        case 403:
            errorMessage = "Acesso negado. Key bloqueada ou HWID incompatível."
            showError = true
        case 404:
            let code = Self.stringFromPayload(payload, keys: ["code"])
            if code.uppercased() == "LICENSE_NOT_FOUND" {
                errorMessage = "Chave não encontrada. Verifique sua key."
            } else {
                let raw = Self.stringFromPayload(payload, keys: ["error", "message"])
                errorMessage = raw.isEmpty
                    ? "Código de resposta inesperado: 404"
                    : raw
            }
            showError = true
        case 429:
            errorMessage = "Muitas requisições. Tente novamente mais tarde."
            showError = true
        case 500...599:
            errorMessage = "Erro no servidor. Tente novamente."
            showError = true
        default:
            let raw = Self.stringFromPayload(payload, keys: ["error", "message"])
            errorMessage = raw.isEmpty
                ? "Código de resposta inesperado: \(http.statusCode)"
                : raw
            showError = true
        }
    }

    private func handleSuccess(_ payload: [String: Any]) {
        // Unlock condition: the API returns { "status": "success", ... } on valid license activation.
        // The ONLY confirmed success signal is the string "success" in the "status" field.
        // HTTP 200 alone does NOT authenticate. No aliases, no boolean fallbacks.
        guard (payload["status"] as? String) == "success" else {
            denyLogin(with: payload)
            return
        }

        isAuthenticated = true
        hasValidSession = true
        enteredKey = ""
    }

    private func denyLogin(with payload: [String: Any]) {
        let reason = Self.stringFromPayload(payload, keys: ["message", "error", "reason"]).lowercased()

        if Self.isJSONTrue(payload["expired"]) || reason.contains("expir") {
            errorMessage = "A key expirou. Por favor, solicite uma nova key."
        } else if Self.isJSONTrue(payload["blocked"]) || reason.contains("block") {
            errorMessage = "A key foi bloqueada. Contate o suporte."
        } else if Self.isJSONTrue(payload["hwid_mismatch"]) || reason.contains("hwid") {
            errorMessage = "HWID incompatível. Esta key foi gerada para outro dispositivo."
        } else {
            let raw = Self.stringFromPayload(payload, keys: ["message", "error", "reason"])
            errorMessage = raw.isEmpty ? "Key inválida. Verifique e tente novamente." : raw
        }
        showError = true
        enteredKey = ""
    }

    func logout() {
        isAuthenticated = false
        hasValidSession = false
        storedHWID = ""
        enteredKey = ""
    }

    private static func parseJSONObject(_ data: Data) -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private static func stringFromPayload(_ payload: [String: Any], keys: [String]) -> String {
        for key in keys {
            if let str = payload[key] as? String, !str.isEmpty {
                return str
            }
            if let num = payload[key] as? NSNumber {
                return num.stringValue
            }
        }
        return ""
    }

    /// Returns true only for the JSON boolean literal `true`.
    /// Rejects: missing, NSNull, NSNumber numbers (0/1/2...), strings ("true"/"false").
    private static func isJSONTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return false
        }
        return number.boolValue
    }
}
