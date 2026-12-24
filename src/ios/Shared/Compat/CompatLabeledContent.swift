//
//  CompatLabeledContent.swift
//  Minis
//
//  Source-compatible `LabeledContent` wrapper.
//
//  Renders the same shape as the system control: the label keeps its natural
//  width, the value is pushed to the trailing edge and drawn in the secondary
//  foreground style. SwiftUI's own version does the same thing with a leading
//  `.secondary` label and a trailing primary value; the app only ever uses it
//  inside `List`/`Form` rows, where the row separator and insets come from the
//  container, not from the control.
//

import SwiftUI
import UIKit

// MARK: - CompatLabeledContent

struct CompatLabeledContent<Label: View, Content: View>: View {
    private let label: Label
    private let content: Content

    init(@ViewBuilder content: () -> Content,
         @ViewBuilder label: () -> Label) {
        self.label = label()
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            label
            Spacer(minLength: 8)
            content
                .foregroundColor(Color(UIColor.secondaryLabel))
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Convenience initialisers

extension CompatLabeledContent where Label == Text {
    /// `LabeledContent("Name") { … }`
    init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {
        self.init(content: content, label: { Text(String(title)) })
    }
}

extension CompatLabeledContent where Label == Text, Content == Text {
    /// `LabeledContent("Name", value: "Value")`
    ///
    /// The system initialiser is constrained to `StringProtocol` on both sides,
    /// so this mirrors it exactly — call sites that pass a non-string value
    /// were already formatting it inline.
    init<S: StringProtocol, V: StringProtocol>(_ title: S, value: V) {
        self.init(content: { Text(String(value)) }, label: { Text(String(title)) })
    }
}

// MARK: - LocalizedStringKey initializer

extension CompatLabeledContent {
    /// `LabeledContent("Name", value: LocalizedStringKey)`-ish call sites: the
    /// SDK overloads on `LocalizedStringKey` too, and `AppLocalized`'s `LKey`
    /// adapter produces one.
    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) where Label == Text {
        self.init(content: content, label: { Text(title) })
    }
}
