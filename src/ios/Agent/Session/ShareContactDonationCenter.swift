import Foundation
import Intents
import UIKit

/// Donates the assistant's Soul identity for iOS share-sheet contact ranking.
/// Uses assistant metadata (not the user's profile); disabling removes the
/// donation and enabling donates again unless the identity is unchanged.
final class ShareContactDonationCenter {
    static let shared = ShareContactDonationCenter()
    private init() {}

    /// Callable from any thread; the Intents work hops to the main actor
    /// because `SoulStore.cachedMetadata` and the UIKit image renderer are
    /// main-actor state.
    func donateIfEnabled() {
        Task { @MainActor in self.performDonationIfEnabled() }
    }

    @MainActor
    private func performDonationIfEnabled() {
        let defaults = UserDefaults(suiteName: "group.com.openminis.app") ?? .standard
        guard defaults.object(forKey: "soul.shareSheetContact") == nil || defaults.bool(forKey: "soul.shareSheetContact") else {
            // Revoke our suggestion history. iOS may briefly retain an
            // already-ranked share-sheet suggestion in its cache.
            if defaults.object(forKey: Self.signatureKey) != nil {
                INInteraction.deleteAll(completion: nil)
                defaults.removeObject(forKey: Self.signatureKey)
            }
            return
        }
        let metadata = SoulStore.cachedMetadata
        let signature = "\(metadata.name)|\(metadata.icon.prefix(48))"
        if defaults.string(forKey: Self.signatureKey) == signature { return }
        let displayName = metadata.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Minis" : metadata.name
        var nameComponents = PersonNameComponents()
        nameComponents.givenName = displayName
        nameComponents.nickname = displayName
        let person = INPerson(personHandle: INPersonHandle(value: "minis", type: .unknown),
                              nameComponents: nameComponents, displayName: displayName,
                              image: heroImage(metadata.icon), contactIdentifier: "minis",
                              customIdentifier: "minis")
        let intent = INSendMessageIntent(recipients: [person], outgoingMessageType: .outgoingMessageText,
                                         content: nil, speakableGroupName: nil,
                                         conversationIdentifier: "minis-share", serviceName: nil, sender: nil)
        INInteraction(intent: intent, response: nil).donate()
        defaults.set(signature, forKey: Self.signatureKey)
    }

    private static let signatureKey = "soul.shareContactDonation.signature.v1"
    @MainActor
    private func heroImage(_ icon: String) -> INImage? {
        if let image = SoulIconImage.decode(icon), let data = image.pngData() {
            return INImage(imageData: data)
        }
        // Emoji avatars are short UTF-8 strings, not PNG bytes. Render them
        // so the suggested contact uses the same avatar as Soul settings.
        guard !icon.isEmpty else { return nil }
        let size = CGSize(width: 96, height: 96)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 68)
            ]
            let text = icon as NSString
            let bounds = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (size.width - bounds.width) / 2,
                                  y: (size.height - bounds.height) / 2),
                      withAttributes: attributes)
        }
        guard let data = image.pngData() else { return nil }
        return INImage(imageData: data)
    }
}
