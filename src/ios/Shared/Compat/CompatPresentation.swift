//
//  CompatPresentation.swift
//  Minis
//
//  Source-compatible sheet detents and drag indicator for iOS 16+.
//
//  `presentationDetents` / `presentationDragIndicator` are iOS 16; call sites
//  keep the compat names and reach the native modifiers directly.
//

import SwiftUI

// MARK: - Detents

/// Stand-in for iOS 16's `PresentationDetent`.
enum CompatPresentationDetent: Hashable {
    case medium
    case large
    case fraction(CGFloat)
    case height(CGFloat)

    var native: PresentationDetent {
        switch self {
        case .medium: return .medium
        case .large: return .large
        case .fraction(let value): return .fraction(value)
        case .height(let value): return .height(value)
        }
    }
}

extension View {
    /// `presentationDetents(_:)` (iOS 16).
    func compatDetents(_ detents: [CompatPresentationDetent]) -> some View {
        self.presentationDetents(Set(detents.map { $0.native }))
    }

    /// `presentationDetents(_:selection:)` (iOS 16).
    func compatDetents(
        _ detents: [CompatPresentationDetent],
        selection: Binding<CompatPresentationDetent>
    ) -> some View {
        self.presentationDetents(
            Set(detents.map { $0.native }),
            selection: Binding<PresentationDetent>(
                get: { selection.wrappedValue.native },
                set: { newValue in
                    if let match = detents.first(where: { $0.native == newValue }) {
                        selection.wrappedValue = match
                    }
                }
            )
        )
    }

    /// `presentationDragIndicator(_:)` (iOS 16).
    func compatDragIndicator(_ visibility: Compat14Visibility) -> some View {
        self.presentationDragIndicator(visibility.nativeVisibility)
    }
}

// `Compat14Visibility.nativeVisibility` is declared once, in
// Compat/CompatToolbar.swift; this file only consumes it.
