import AppKit
import SwiftUI

struct WelcomeView: View {
    @ObservedObject var appStore: AppStore

    @State private var isHoveringWebsite = false

    private let websiteURLString = "https://andreakevinguo.github.io"

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "261216"
        return "v\(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .frame(width: 96, height: 96)
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                    .padding(.bottom, 16)
            }

            Text("LaunchNow")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.primary)

            Text(versionString)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)

            Text("by Kevin Guo")
                .font(.system(size: 14, weight: .regular, design: .serif).italic())
                .foregroundStyle(.secondary)
                .padding(.top, 10)

            Divider()
                .frame(width: 140)
                .opacity(0.5)
                .padding(.vertical, 18)

            if let websiteURL = URL(string: websiteURLString) {
                Button {
                    AppDelegate.shared?.requestHideWindow {
                        NSWorkspace.shared.open(websiteURL)
                    }
                } label: {
                    Text(websiteURLString)
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                        .underline(isHoveringWebsite)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .onHover { hovering in
                    isHoveringWebsite = hovering
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 36)
        .padding(.top, 40)
        .padding(.bottom, 32)
        .frame(width: 340)
        .overlay(alignment: .topTrailing) {
            Button {
                appStore.showWelcomeSheet = false
            } label: {
                Image(systemName: "xmark")
                    .font(.title2.bold())
                    .foregroundStyle(.placeholder)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .padding(16)
        }
    }
}
