//
//  CompatToolbar.swift
//  Minis
//
//  Source-compatible toolbar and scroll modifiers for the iOS 16 floor.
//
//  Call sites keep the compat placement / visibility mirrors; each helper maps
//  straight to the native API. Only the iOS 26 `toolbarBackgroundVisibility`
//  capability check remains (a real OS difference on shipping devices).
//

import SwiftUI
import UIKit

// MARK: - ToolbarItemPlacement

extension ToolbarItemPlacement {
    /// `ToolbarItemPlacement.topBarTrailing` (iOS 16).
    static var compatTopBarTrailing: ToolbarItemPlacement {
        .topBarTrailing
    }

    /// `ToolbarItemPlacement.topBarLeading` (iOS 16).
    static var compatTopBarLeading: ToolbarItemPlacement {
        .topBarLeading
    }
}

// MARK: - ToolbarPlacement

/// Stand-in for iOS 16's `ToolbarPlacement` (the `for:` argument of
/// `toolbarBackground`). Only the cases the app actually names are modelled.
enum CompatToolbarPlacement {
    case automatic
    case navigationBar
    case tabBar
    case bottomBar

    var native: ToolbarPlacement {
        switch self {
        case .automatic: return .automatic
        case .navigationBar: return .navigationBar
        case .tabBar: return .tabBar
        case .bottomBar: return .bottomBar
        }
    }
}

// MARK: - toolbarBackground

extension View {
    /// `toolbarBackground(_:for:)` (iOS 16).
    func compatToolbarBackground<S: ShapeStyle>(
        _ style: S,
        for placement: CompatToolbarPlacement
    ) -> some View {
        self.toolbarBackground(style, for: placement.native)
    }

    /// `toolbarBackground(_:for:)` (iOS 16) with the `Visibility` argument.
    func compatToolbarBackground(
        _ visibility: Compat14Visibility,
        for placement: CompatToolbarPlacement
    ) -> some View {
        self.toolbarBackground(visibility.nativeVisibility, for: placement.native)
    }
}

// MARK: - toolbar(_:for:)

extension View {
    /// `toolbar(_:for:)` (iOS 16).
    func compatToolbar(
        _ visibility: Compat14Visibility,
        for placement: CompatToolbarPlacement
    ) -> some View {
        self.toolbar(visibility.nativeVisibility, for: placement.native)
    }
}

// MARK: - scrollIndicators

/// Stand-in for iOS 16's `ScrollIndicatorVisibility`.
enum CompatScrollIndicatorVisibility {
    case automatic
    case visible
    case hidden

    var native: ScrollIndicatorVisibility {
        switch self {
        case .automatic: return .automatic
        case .visible: return .visible
        case .hidden: return .hidden
        }
    }
}

extension View {
    /// `scrollIndicators(_:)` (iOS 16).
    func compatScrollIndicators(_ visibility: CompatScrollIndicatorVisibility) -> some View {
        self.scrollIndicators(visibility.native)
    }
}

// MARK: - Visibility bridge
//
// `Compat14Visibility` (Compat14/Compat14UI.swift) is the mirror call sites
// pass to `presentationDragIndicator` / `toolbarBackground` helpers.
extension Compat14Visibility {
    var nativeVisibility: Visibility {
        switch self {
        case .automatic: return .automatic
        case .visible: return .visible
        case .hidden: return .hidden
        }
    }
}
