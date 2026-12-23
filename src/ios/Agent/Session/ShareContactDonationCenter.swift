import Foundation
import Intents
import UIKit

/// Donates the assistant's Soul identity for iOS share-sheet contact ranking.
/// Uses assistant metadata (not the user's profile); disabled contacts are
/// withdrawn by donating a matching interaction only when enabled again.
final class ShareContactDonationCenter {
    static let shared = ShareContactDonationCenter()
    private init() {}

    func donateIfEnabled() {
        let defaults = UserDefaults(suiteName: "group.com.openminis.app") ?? .standard
        guard defaults.object(forKey: "soul.shareSheetContact") == nil || defaults.bool(forKey: "soul.shareSheetContact") else { return }
        let metadata = SoulStore.cachedMetadata
        let displayName = metadata.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Minis" : metadata.name
        let person = INPerson(personHandle: INPersonHandle(value: "minis", type: .unknown),
                              namePrefix: nil, givenName: displayName, middleName: nil,
                              familyName: nil, nameSuffix: nil, nickname: displayName,
                              phoneticGivenName: nil, phoneticMiddleName: nil,
                              phoneticFamilyName: nil, pronunciationHint: nil,
                              image: heroImage(metadata.icon), contactIdentifier: "minis", customIdentifier: "minis")
        let intent = INSendMessageIntent(recipients: [person], outgoingMessageType: .outgoingMessageText,
                                         content: nil, speakableGroupName: nil,
                                         conversationIdentifier: "minis-share", serviceName: nil, sender: nil)
        INInteraction(intent: intent, response: nil).donate()
    }

    private func heroImage(_ icon: String) -> INImage? {
        if let image = SoulIconImage.decode(icon), let data = image.pngData() {
            return INImage(imageData: data)
        }
        guard !icon.isEmpty, let data = icon.data(using: .utf8) else { return nil }
        return INImage(imageData: data)
    }
}
