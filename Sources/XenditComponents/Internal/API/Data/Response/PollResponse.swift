//
//  PollResponse.swift
//  XenditComponents
//
//  Created by Ahmad X on 04/04/2026.
//

import Foundation

struct PollResponse: Decodable {
    let session: SessionResponse.Session
    let paymentToken: PaymentTokenResponse?
    let paymentRequest: PaymentRequestResponse?
    let succeededChannel: SucceededChannel?
    let errorContent: ErrorContent?

    enum CodingKeys: String, CodingKey {
        case session
        case paymentToken = "payment_token"
        case paymentRequest = "payment_request"
        case succeededChannel = "succeeded_channel"
        case errorContent = "error_content"
    }

}

extension PollResponse {
    struct SucceededChannel: Decodable {
        let channelCode: String
        let logoUrl: String

        enum CodingKeys: String, CodingKey {
            case channelCode = "channel_code"
            case logoUrl = "logo_url"
        }
    }

    struct ErrorContent: Decodable {
        let title: String
        let message1: String
        let message2: String?

        enum CodingKeys: String, CodingKey {
            case title
            case message1 = "message_1"
            case message2 = "message_2"
        }
    }

    private static let fractionalISO8601Style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardISO8601Style = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func decode(from data: Data) -> PollResponse? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)

            if let date = APIClient.dateTimeFormatter.date(from: string)
                ?? (try? fractionalISO8601Style.parse(string))
                ?? (try? standardISO8601Style.parse(string)) {
                return date
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid date string: \(string)"
            )
        }
        return try? decoder.decode(PollResponse.self, from: data)
    }
}
