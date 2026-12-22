//
//  RemoteAnisetteDataProvider.swift
//  SideSign
//
//  Created by Magesh K on 07/09/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Foundation
import AnisetteKit

public struct RemoteAnisetteDataProvider: AnisetteDataProvider, Sendable {
    public var requiresLocalLibraries: Bool { false }

    public let serverURL: URL

    private final class ProvisioningSessionManager: @unchecked Sendable {
        private let lock = NSLock()
        private var counter: UInt32 = 0
        private var activeSessions: [UInt32: URLSessionWebSocketTask] = [:]

        func store(_ task: URLSessionWebSocketTask) -> UInt32 {
            lock.withLock {
                counter &+= 1
                if counter == 0 { counter = 1 }
                activeSessions[counter] = task
                return counter
            }
        }

        func retrieve(for session: UInt32) -> URLSessionWebSocketTask? {
            lock.withLock {
                activeSessions.removeValue(forKey: session)
            }
        }

        func cancelAll() {
            lock.withLock {
                for task in activeSessions.values {
                    task.cancel(with: .normalClosure, reason: nil)
                }
                activeSessions.removeAll()
            }
        }
    }

    private static let sessionManager = ProvisioningSessionManager()

    public init(serverURL: URL) {
        self.serverURL = serverURL
    }

    // SignKeeper 0.3.5：identifier 是 16 字节原始值，服务端期望 base64
    // （上游 hex 串会被 anisette-v3-server 当成另一台设备/直接拒）。
    private func encodedIdentifier(_ identifier: [UInt8]) -> String {
        Data(identifier).base64EncodedString()
    }

    public func getAnisetteHeaders(
        libDir: String,
        provisioningDir: String,
        identifier: [UInt8],
        adiPb: [UInt8]
    ) async throws -> AnisetteDataResponse {
        // SignKeeper 0.3.5：只走 v3 get_headers，失败显式报错。
        // 上游失败时静默回退 v1 根路径 GET（共享设备身份）已删除——
        // 那会让登录在不知情下换身份，错误也无从定位。
        guard !adiPb.isEmpty else {
            throw AnisetteError.badServerResponse(
                statusCode: -1,
                payload: "远程节点缺少 adi blob（provisioning 未完成），无法取 anisette 头")
        }
        let baseURL = serverURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let v3HeadersURL = URL(string: "\(baseURL)/\(Constants.URLs.v3GetHeaders)") else {
            throw AnisetteError.invalidURL
        }
        var postReq = URLRequest(url: v3HeadersURL)
        postReq.timeoutInterval = Constants.Anisette.remoteRequestTimeout
        postReq.httpMethod = "POST"
        postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        postReq.cachePolicy = .reloadIgnoringLocalCacheData
        let payload: [String: String] = [
            "identifier": encodedIdentifier(identifier),
            "adi_pb": Data(adiPb).base64EncodedString()
        ]
        postReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: postReq)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        // GetHeadersError 不看 HTTP 状态都透传原文（如 -45061 blob 失效，
        // 上层据此清 blob 重新 provisioning 一次）。
        if let json, json["result"] == "GetHeadersError" {
            throw AnisetteError.badServerResponse(
                statusCode: status,
                payload: json["message"] ?? "GetHeadersError")
        }
        guard let httpResp = response as? HTTPURLResponse, httpResp.isSuccess, let json else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AnisetteError.badServerResponse(
                statusCode: status,
                payload: "节点 v3/get_headers 失败（HTTP \(status)）：\(body.prefix(200))")
        }
        return try AnisetteDataResponse(from: json)
    }

    public func startProvision(
        libDir: String,
        provisioningDir: String,
        identifier: [UInt8],
        spim: [UInt8]
    ) async throws -> (cpim: Data, session: UInt32) {
        let baseURL = serverURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let httpURL = URL(string: "\(baseURL)/\(Constants.URLs.v3ProvisioningSession)"),
              var webSocketComponents = URLComponents(url: httpURL, resolvingAgainstBaseURL: true) else {
            throw AnisetteError.invalidURL
        }
        webSocketComponents.scheme = (webSocketComponents.scheme == "http") ? "ws" : "wss"
        guard let webSocketURL = webSocketComponents.url else {
            throw AnisetteError.invalidURL
        }

        let webSocketTask = URLSession.shared.webSocketTask(with: webSocketURL)
        webSocketTask.resume()

        do {
            while true {
                let json = try await receiveWebSocketJSON(from: webSocketTask)
                guard let result = json["result"] as? String else {
                    throw AnisetteError.badServerResponse(statusCode: -1, payload: "Missing result in WebSocket response")
                }

                switch result {
                case "GiveIdentifier":
                    try await sendWebSocketJSON(["identifier": encodedIdentifier(identifier)], to: webSocketTask)

                case "GiveStartProvisioningData":
                    let spimBase64 = Data(spim).base64EncodedString()
                    try await sendWebSocketJSON(["spim": spimBase64], to: webSocketTask)

                case "GiveEndProvisioningData":
                    guard let cpimBase64 = json["cpim"] as? String,
                          let cpimData = Data(base64Encoded: cpimBase64) else {
                        throw AnisetteError.badServerResponse(statusCode: -1, payload: "Missing or invalid cpim in GiveEndProvisioningData")
                    }
                    let sessionKey = Self.sessionManager.store(webSocketTask)
                    return (cpimData, sessionKey)

                default:
                    let msg = json["message"] as? String ?? result
                    throw AnisetteError.badServerResponse(statusCode: -1, payload: "Unexpected remote provisioning step: \(msg)")
                }
            }
        } catch {
            webSocketTask.cancel(with: .normalClosure, reason: nil)
            throw error
        }
    }

    public func endProvision(
        libDir: String,
        provisioningDir: String,
        identifier: [UInt8],
        session: UInt32,
        ptm: [UInt8],
        tk: [UInt8]
    ) async throws -> Data {
        guard let webSocketTask = Self.sessionManager.retrieve(for: session) else {
            throw AnisetteError.badServerResponse(statusCode: -1, payload: "Active WebSocket session not found for id \(session)")
        }
        defer {
            webSocketTask.cancel(with: .normalClosure, reason: nil)
        }

        let ptmBase64 = Data(ptm).base64EncodedString()
        let tkBase64 = Data(tk).base64EncodedString()
        try await sendWebSocketJSON(["ptm": ptmBase64, "tk": tkBase64], to: webSocketTask)

        while true {
            let json = try await receiveWebSocketJSON(from: webSocketTask)
            guard let result = json["result"] as? String else {
                throw AnisetteError.badServerResponse(statusCode: -1, payload: "Missing result in WebSocket response")
            }

            switch result {
            case "ProvisioningSuccess":
                guard let adiPbStr = json["adi_pb"] as? String,
                      let adiPbData = Data(base64Encoded: adiPbStr), !adiPbData.isEmpty else {
                    throw AnisetteError.badServerResponse(statusCode: -1, payload: "Missing/invalid adi_pb in ProvisioningSuccess")
                }
                return adiPbData

            default:
                let msg = json["message"] as? String ?? result
                throw AnisetteError.badServerResponse(statusCode: -1, payload: "Remote provisioning end error: \(msg)")
            }
        }
    }

    private func sendWebSocketJSON(_ dict: [String: String], to webSocketTask: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: dict)
        guard let str = String(data: data, encoding: .utf8) else {
            throw AnisetteError.invalidAnisetteData
        }
        try await webSocketTask.send(.string(str))
    }

    private func receiveWebSocketJSON(from webSocketTask: URLSessionWebSocketTask) async throws -> [String: Any] {
        let msg = try await webSocketTask.receive()
        let str: String
        switch msg {
        case .string(let s):
            str = s
        case .data(let d):
            str = String(data: d, encoding: .utf8) ?? ""
        @unknown default:
            str = ""
        }
        guard let jsonData = str.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw AnisetteError.invalidAnisetteData
        }
        return json
    }
}
