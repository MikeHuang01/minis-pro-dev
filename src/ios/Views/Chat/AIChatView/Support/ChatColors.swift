//
//  ChatColors.swift
//  Minis - chat page (AIChatView)
//
//  ChatColors: the chat UI's color palette (system colors, light / dark).
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Color Palette (clean light theme)

enum ChatColors {
    static let background = Color(UIColor.systemBackground)
    static let secondaryBg = Color(UIColor.secondarySystemBackground)
    static let inputIconBg = Color(UIColor.secondarySystemBackground)
    static let inputIconBorder = Color(UIColor { traits in
        if traits.accessibilityContrast == .high { return .secondaryLabel }
        return traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.35, alpha: 1)
            : UIColor(red: 0.22, green: 0.20, blue: 0.32, alpha: 0.22)
    })
    static let inputBg = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.12, alpha: 1) : .white })
    static let inputBorder = Color(UIColor.separator)
    static let primaryText = Color(UIColor.label)
    static let secondaryText = Color(UIColor.secondaryLabel)
    static let tertiaryText = Color(UIColor.tertiaryLabel)
    static let userBubble = Color(UIColor.tertiarySystemFill)
    static let toolBg = Color(UIColor.tertiarySystemGroupedBackground)
    static let toolBorder = Color(UIColor.separator).opacity(0.5)
    static let accent = Color(UIColor.label)
    static let sendButton = Color(UIColor.label)
    static let sendButtonDisabled = Color(UIColor.quaternaryLabel)

    // MARK: - Document / tool-output cards
    //
    // [T-tool-doc-contrast] The classic Minis Computer detail card used a
    // hardcoded `Color(white: 0.12)` in BOTH color schemes. In light mode the
    // document text (`.primary` = near black) sat on that near-black card, so
    // a README / failed tool output was unreadable. These tokens follow the
    // system appearance instead: light = soft light grey, dark = elevated
    // dark grey, with label text that flips with the scheme. Use them for
    // every tool-detail text/document card — never a literal white/black.
    static let documentCardBg = Color(UIColor.secondarySystemBackground)
    static let documentCardText = Color(UIColor.label)
    static let documentCardBorder = Color(UIColor.separator).opacity(0.35)
}
