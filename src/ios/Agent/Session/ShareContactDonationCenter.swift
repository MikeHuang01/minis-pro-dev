import Foundation
import Intents
import UIKit

/// Donates the assistant's Soul identity for iOS share-sheet contact ranking.
/// Uses assistant metadata (not the user's profile); disabling removes the
/// donations this center created and enabling donates again unless the
/// identity is unchanged. Each donated interaction's own `identifier` is
/// recorded so disabling calls `INInteraction.delete(with:completion:)` only
/// for our identifiers. A blanket delete-all is never called: it cannot be
/// limited to the legacy untracked interaction and could remove donations made
/// by this center later.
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
            // Revoke only the interaction identifiers this center recorded.
            // iOS may briefly retain an already-ranked share-sheet suggestion
            // in its cache even after the donation is deleted.
            Self.revokeOwnDonations(defaults: defaults)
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
        // Identity changed: retire the previously tracked donation(s) first,
        // then donate under a freshly recorded identifier. The identifier is
        // persisted BEFORE `donate` so a crash right after hand-off can still
        // find and remove exactly this interaction.
        let previousIdentifiers = Self.recordedIdentifiers(defaults)
        if !previousIdentifiers.isEmpty {
            Self.delete(identifiers: previousIdentifiers, defaults: defaults)
        }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.identifier = Self.interactionIdentifierPrefix + UUID().uuidString
        let newIdentifier = interaction.identifier
        let tracked = previousIdentifiers + [newIdentifier]
        defaults.set(tracked, forKey: Self.identifiersKey)
        defaults.set(signature, forKey: Self.signatureKey)
        interaction.donate { error in
            guard error != nil else { return }
            // Donation failed: forget the new id and its signature so the next
            // active/enable retries; any older tracked ids stay for retry too.
            Task { @MainActor in
                let remaining = Self.recordedIdentifiers(defaults).filter { $0 != newIdentifier }
                if defaults.string(forKey: Self.signatureKey) == signature {
                    defaults.removeObject(forKey: Self.signatureKey)
                }
                if remaining.isEmpty {
                    defaults.removeObject(forKey: Self.identifiersKey)
                } else {
                    defaults.set(remaining, forKey: Self.identifiersKey)
                }
            }
        }
    }

    private static let signatureKey = "soul.shareContactDonation.signature.v1"
    private static let identifiersKey = "soul.shareContactDonation.identifiers.v1"
    private static let interactionIdentifierPrefix = "minis.soul.share-contact."

    private static func recordedIdentifiers(_ defaults: UserDefaults) -> [String] {
        (defaults.stringArray(forKey: identifiersKey) ?? []).filter { !$0.isEmpty }
    }

    /// Delete only the recorded identifiers. The list is cleared on success;
    /// on error it is kept so the next app-active/disable pass retries.
    private static func delete(identifiers: [String], defaults: UserDefaults) {
        guard !identifiers.isEmpty else { return }
        INInteraction.delete(with: identifiers) { error in
            guard error == nil else { return }
            let remaining = recordedIdentifiers(defaults).filter { !identifiers.contains($0) }
            if remaining.isEmpty {
                defaults.removeObject(forKey: identifiersKey)
                defaults.removeObject(forKey: signatureKey)
            } else {
                defaults.set(remaining, forKey: identifiersKey)
            }
        }
    }

    /// Disabling path. Every donation made by this build is tracked by its own
    /// identifier and removed by id. An install upgraded from the old build
    /// may have a signature but no recorded id (old code never saved the
    /// auto-generated identifier); Intents has no API to enumerate the app's
    /// donations or delete one by an unknown id, so we only drop that stale
    /// bookkeeping marker rather than issuing a blanket delete-all (which could
    /// delete unrelated/newer donations). Such a legacy interaction expires
    /// with the system's share-sheet ranking cache and is never swept by us.
    private static func revokeOwnDonations(defaults: UserDefaults) {
        let tracked = recordedIdentifiers(defaults)
        if !tracked.isEmpty {
            delete(identifiers: tracked, defaults: defaults)
            return
        }
        if defaults.object(forKey: signatureKey) != nil {
            defaults.removeObject(forKey: signatureKey)
            defaults.removeObject(forKey: identifiersKey)
        }
    }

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
