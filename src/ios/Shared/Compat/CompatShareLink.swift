//
//  CompatShareLink.swift
//  Minis
//
//  UIKit fallback for iOS 16.0–16.3, which are affected by the system AirDrop
//  activity icon crash. Native ShareLink is used on iOS 16.4+.
//

import SwiftUI
import UIKit

/// Minimal `ShareLink(item: URL)` replacement.
struct CompatShareLink: View {
    let url: URL
    var subject: String?
    var label: AnyView?

    @State private var isSharing = false

    /// `ShareLink(item:)` with the default label (the system share glyph).
    init(item url: URL, subject: String? = nil) {
        self.url = url
        self.subject = subject
        self.label = nil
    }

    /// `ShareLink(item:label:)`.
    init<Label: View>(item url: URL,
                      subject: String? = nil,
                      @ViewBuilder label: () -> Label) {
        self.url = url
        self.subject = subject
        self.label = AnyView(label())
    }

    @ViewBuilder
    var body: some View {
        // ShareLink on iOS 16.0.x can ask SharingUI to render AirDrop's
        // activity icon before the user makes a choice. Use the explicit
        // controller below on affected systems; it excludes AirDrop before
        // the sheet is presented. Newer systems retain native ShareLink.
        if #available(iOS 16.4, *) {
            if let label {
                ShareLink(item: url) { label }
            } else {
                ShareLink(item: url)
            }
        } else {
            Button {
                isSharing = true
            } label: {
                if let label {
                    label
                } else {
                    Image(systemName: CompatSymbol.resolve("square.and.arrow.up"))
                }
            }
            .sheet(isPresented: $isSharing) {
                CompatActivityView(items: [url])
            }
        }
    }
}

/// `UIActivityViewController` bridge used by the iOS 16.0–16.3 share fallback.
struct CompatActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = MinisSharePolicy.controller(items: items)
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
