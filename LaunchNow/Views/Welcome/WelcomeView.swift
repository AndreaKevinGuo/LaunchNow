import AppKit
import SwiftUI

struct WelcomeView: View {
    @ObservedObject var appStore: AppStore

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "261216"
        return "v\(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 64, height: 64)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("LaunchNow")
                        .font(.largeTitle.bold())
                    Text(versionString)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 8)

            Divider()
                .padding(.horizontal)

            VStack(alignment: .leading, spacing: 10) {
                Text(NSLocalizedString("Scroll", comment: "scroll"))
                Text(NSLocalizedString("Drag", comment: "drag"))
                Text(NSLocalizedString("Hover", comment: "hover"))
                Text(NSLocalizedString("RunOnBackground", comment: "RunOnBackground"))
                Text(NSLocalizedString("Keyboard", comment: "Keyboard"))

                if let repoURL = URL(string: UpdaterService.repositoryURLString) {
                    Button {
                        AppDelegate.shared?.requestHideWindow {
                            NSWorkspace.shared.open(repoURL)
                        }
                    } label: {
                        Text(UpdaterService.repositoryURLString)
                            .foregroundStyle(Color.accentColor)
                            .underline()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                }
            }
            .padding(.horizontal)

            Button {
                appStore.showWelcomeSheet = false
            } label: {
                Text(NSLocalizedString("StartNow", comment: "Start Now"))
                    .font(.title3)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
            }
            .keyboardShortcut(.defaultAction)
            .padding(.bottom, 8)
        }
        .padding()
        .frame(maxWidth: 520)
    }
}
