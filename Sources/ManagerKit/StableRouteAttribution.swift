import Foundation
import CoreFoundation

enum SharingObservation: String { case unknown, seen, unseen }
enum AppliedRouteMatch: String { case unknown, match, mismatch }

/// Deliberately recognizes only the route shape this helper provisions. Unknown
/// expressions or options cannot be used as evidence that the route matched.
struct StableRouteExpectation {
    let host: String
    let service: String
    let caPath: String

    func compare(_ value: Any?) -> AppliedRouteMatch {
        guard let raw = value as? String, raw.utf8.count <= 48 * 1024,
              let data = raw.data(using: .utf8),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rules = config["ingress"] as? [[String: Any]], !rules.isEmpty, rules.count <= 128,
              Set(config.keys).isSubset(of: ["ingress", "originRequest", "warp-routing"]) else { return .unknown }
        let global: [String: Any]
        if let value = config["originRequest"] {
            guard let object = value as? [String: Any] else { return .unknown }
            global = object
        } else { global = [:] }
        for rule in rules {
            guard Set(rule.keys).isSubset(of: ["hostname", "path", "service", "originRequest"]),
                  let service = rule["service"] as? String else { return .unknown }
            let hostname: String
            if let value = rule["hostname"] {
                guard let text = value as? String else { return .unknown }
                hostname = text
            } else { hostname = "" }
            if hostname.contains("*") { return .unknown }
            // cloudflared normalizes IDNA/case before matching. Only skip a
            // literal nonmatch within the canonical ASCII subset we support.
            if !hostname.isEmpty {
                guard hostname.utf8.count <= 253,
                      hostname.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                          !$0.hasPrefix("xn--") && $0.utf8.count <= 63 && $0.range(of: "^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$",
                                                       options: .regularExpression) != nil
                      }) else { return .unknown }
            }
            if !hostname.isEmpty && hostname != host { continue }
            if let path = rule["path"] {
                guard let text = path as? String, text.isEmpty else { return .unknown }
            }
            if hostname.isEmpty {
                // A proven catch-all selected before the intended host.
                return service == "http_status:404" ? .mismatch : .unknown
            }
            guard let last = rules.last, last.count == 1,
                  last["service"] as? String == "http_status:404" else { return .unknown }
            var options = global
            if let value = rule["originRequest"] {
                guard let object = value as? [String: Any] else { return .unknown }
                options.merge(object) { _, local in local }
            }
            guard Set(options.keys).isSubset(of: ["originServerName", "caPool", "httpHostHeader",
                "noTLSVerify", "matchSNItoHost", "http2Origin"]),
                  let name = options["originServerName"] as? String,
                  let ca = options["caPool"] as? String else { return .unknown }
            if let host = options["httpHostHeader"], !(host is String) { return .unknown }
            for key in ["noTLSVerify", "matchSNItoHost", "http2Origin"] {
                if let value = options[key] {
                    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return .unknown }
                    if number.boolValue { return .mismatch }
                }
            }
            return service == self.service && name == SharingIdentity.serverName &&
                ca == caPath && (options["httpHostHeader"] as? String ?? "").isEmpty ? .match : .mismatch
        }
        return .unknown
    }
}

struct AppliedRouteSnapshot: Equatable {
    let serial: UInt64
    let result: AppliedRouteMatch
    func ending(at completion: Self?) -> AppliedRouteMatch {
        self == completion ? result : .unknown
    }
}
