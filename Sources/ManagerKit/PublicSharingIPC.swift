import Foundation
import CoreFoundation

enum PublicSharingMode: String, CaseIterable {
    case instant, stable
}

struct PublicSharingCapability: Equatable {
    let instance: String
    let modes: Set<PublicSharingMode>

    init?(status: [String: Any]) {
        guard Self.flag(status["ready"]), status["lifecycle"] as? String == "open",
              let bridge = status["sharingBridge"] as? [String: Any],
              let core = status["sharing"] as? [String: Any],
              Self.isV2(bridge), Self.isV2(core),
              core["ingress"] as? String == "loopback-tls",
              core["proof"] as? String == "manager-https-v2",
              let instance = core["instance"] as? String, !instance.isEmpty,
              let modes = core["modes"] as? [String] else { return nil }
        self.instance = instance
        self.modes = Set(modes.compactMap(PublicSharingMode.init(rawValue:)))
    }

    private static func isV2(_ fields: [String: Any]) -> Bool {
        guard let protocolNumber = fields["protocol"] as? NSNumber,
              CFGetTypeID(protocolNumber) != CFBooleanGetTypeID() else { return false }
        return protocolNumber.doubleValue == 2 && flag(fields["priorityStop"])
    }

    private static func flag(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }
}

struct PublicSharingReply: Decodable, Sendable {
    struct URLs: Decodable, Sendable {
        let web: String
        let api: String
        let mcp: String
    }

    let state: String?
    let generation: String?
    let mode: String?
    let urls: URLs?
    let ingressUrl: String?
    let fingerprint256: String?
    let probeUrl: String?
    let expectedResponse: String?
    let expiresAt: Double?
    let proofRequestSeen: Bool?
    // Stamped locally when the matching private reply is received. Never trust
    // a later epoch read after a waiting task resumes.
    var transportEpoch: UUID? = nil
    var transportSubmissionEpoch: UUID? = nil
}

enum PublicSharingIPCError: Error, Equatable {
    case unavailable, interrupted, timeout, rejected, stableEndpointRecoveryRequired
}

@MainActor final class PublicSharingIPC {
    private(set) var epoch = UUID()
    private(set) var capability: PublicSharingCapability?
    private var requests: [String: (continuation: CheckedContinuation<PublicSharingReply, Error>, epoch: UUID)] = [:]

    func update(status: [String: Any]) {
        let next = PublicSharingCapability(status: status)
        if capability != next { invalidate() }
        capability = next
    }

    func invalidate() {
        capability = nil
        interruptRequests()
    }

    private func interruptRequests() {
        epoch = UUID()
        let pending = requests
        requests.removeAll()
        for request in pending.values { request.continuation.resume(throwing: PublicSharingIPCError.interrupted) }
    }

    func send(operation: String, mode: PublicSharingMode? = nil, parameters: [String: String] = [:],
              write: ([String: Any]) -> Bool) async throws -> PublicSharingReply {
        try Task.checkCancellation()
        guard let capability, mode.map(capability.modes.contains) ?? true else {
            throw PublicSharingIPCError.unavailable
        }
        let submissionEpoch = epoch
        if ["stop", "revoke", "suspend"].contains(operation) { interruptRequests() }
        let id = UUID().uuidString
        var payload: [String: Any] = parameters
        payload["operation"] = operation
        payload["mode"] = mode?.rawValue
        payload["protocol"] = 2
        payload["instance"] = capability.instance
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                requests[id] = (continuation, submissionEpoch)
                let written = write(["action": "public-sharing", "requestId": id, "payload": payload])
                if !written {
                    requests.removeValue(forKey: id)?.continuation.resume(throwing: PublicSharingIPCError.unavailable)
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    self?.requests.removeValue(forKey: id)?.continuation.resume(throwing: PublicSharingIPCError.timeout)
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.requests.removeValue(forKey: id)?.continuation.resume(throwing: PublicSharingIPCError.interrupted)
            }
        }
    }

    func receive(_ message: [String: Any]) {
        guard let id = message["requestId"] as? String, let request = requests.removeValue(forKey: id) else { return }
        if message["error"] != nil {
            let code = message["code"] as? String
            request.continuation.resume(throwing: code == "stable_endpoint_recovery_required"
                           ? PublicSharingIPCError.stableEndpointRecoveryRequired : PublicSharingIPCError.rejected)
        } else {
            do {
                let bytes = try JSONSerialization.data(withJSONObject: message)
                var reply = try JSONDecoder().decode(PublicSharingReply.self, from: bytes)
                reply.transportEpoch = epoch
                reply.transportSubmissionEpoch = request.epoch
                request.continuation.resume(returning: reply)
            } catch {
                request.continuation.resume(throwing: PublicSharingIPCError.rejected)
            }
        }
    }
}
