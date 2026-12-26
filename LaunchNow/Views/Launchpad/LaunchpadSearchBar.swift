import SwiftUI

/// Isolated top search bar + settings button preserving LaunchNow's signature clean visual design,
/// enhanced with a subtle inline clear button when typing.
struct LaunchpadSearchBar: View {
    @Binding var searchText: String
    @Binding var isSetting: Bool
    var isFolderOpen: Bool
    var isSearchFieldFocused: FocusState<Bool>.Binding
    let onClearSearch: () -> Void
    let settingsSheetContent: () -> SettingsView

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField(NSLocalizedString("Search", comment: "Search"), text: $searchText)
                    .disabled(isFolderOpen)
                    .focused(isSearchFieldFocused)
                    .font(.title)
                    .textFieldStyle(.plain)

                if !searchText.isEmpty && !isFolderOpen {
                    Button(action: onClearSearch) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    .accessibilityLabel(Text(NSLocalizedString("ClearSearch", comment: "Clear search")))
                }

                Spacer(minLength: 8)

                Button {
                    isSetting = true
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title)
                        .foregroundStyle(.placeholder.opacity(0.6))
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $isSetting) {
                    settingsSheetContent()
                }
            }
            .padding(.top)
            .padding(.horizontal)
            .opacity(isFolderOpen ? 0.1 : 1)
            .allowsHitTesting(!isFolderOpen)
            .animation(LNAnimations.easeInOut, value: searchText.isEmpty)

            Divider()
                .foregroundStyle(.placeholder)
                .padding()
                .opacity(isFolderOpen ? 0.1 : 1)
        }
    }
}
