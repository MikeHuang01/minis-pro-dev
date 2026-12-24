//
//  CompatNavigation.swift
//  Minis
//
//  Source-compatible navigation containers for the iOS 16 deployment floor.
//
//  Call sites keep `CompatNavigationStack` / `CompatValueNavigationLink` /
//  `compatNavigationDestination`; each forwards directly to the native iOS 16
//  API. The iOS 15 NavigationView fallback has been removed.

import SwiftUI

// MARK: - NavigationStack

/// Drop-in `NavigationStack` alias (without a path binding).
struct CompatNavigationStack<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        NavigationStack {
            content()
        }
    }
}

// MARK: - Value-driven links

/// `NavigationLink(value:)` alias. The destination closure remains in the
/// initializer for call-site compatibility and is not evaluated.
struct CompatValueNavigationLink<Value: Hashable, Destination: View, Label: View>: View {
    let value: Value
    private let label: () -> Label

    init(value: Value,
         @ViewBuilder destination: @escaping () -> Destination,
         @ViewBuilder label: @escaping () -> Label) {
        self.value = value
        self.label = label
    }

    var body: some View {
        NavigationLink(value: value) {
            label()
        }
    }
}

/// `navigationDestination(for:destination:)` alias.
extension View {
    func compatNavigationDestination<D: Hashable, C: View>(
        for data: D.Type,
        @ViewBuilder destination: @escaping (D) -> C
    ) -> some View {
        self.navigationDestination(for: data, destination: destination)
    }
}
