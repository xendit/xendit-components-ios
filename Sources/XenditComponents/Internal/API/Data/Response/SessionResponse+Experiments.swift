//
//  SessionResponse+Experiments.swift
//  XenditComponents
//

import Foundation

extension SessionResponse {
    struct Experiments: Decodable, Equatable {
        let streamSession: Bool?

        enum CodingKeys: String, CodingKey {
            case streamSession = "stream-session"
        }

        init(streamSession: Bool? = nil) {
            self.streamSession = streamSession
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Ignore non-Bool values (e.g. "true", 1) instead of failing SessionResponse decode.
            streamSession = try? container.decodeIfPresent(Bool.self, forKey: .streamSession)
        }
    }
}
