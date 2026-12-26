import AppKit
import Carbon
import SwiftUI

/// Clean native macOS shortcut recorder button used in SettingsView to configure a global hotkey.
struct HotKeyRecorderView: View {
    @Binding var shortcut: HotKeyShortcut?

    @State private var isRecording = false
    @State private var eventMonitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                Text(displayLabel)
                    .font(.system(.callout, design: .rounded).weight(.medium))
                    .foregroundStyle(isRecording ? Color.accentColor : (shortcut == nil ? .secondary : .primary))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(minWidth: 110)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(isRecording ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(isRecording ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)

            if shortcut != nil && !isRecording {
                Button {
                    shortcut = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("ClearShortcut", comment: "Clear shortcut"))
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private var displayLabel: String {
        if isRecording {
            return NSLocalizedString("PressShortcut", comment: "Press shortcut...")
        }
        return shortcut?.displayString ?? NSLocalizedString("RecordShortcut", comment: "Record Shortcut")
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        // Temporarily unregister active global hotkey while recording a new one.
        GlobalHotKeyManager.shared.unregisterAll()

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            let code = UInt32(event.keyCode)

            // Esc cancels recording without modifying current shortcut.
            if code == 53 {
                stopRecording()
                return nil
            }

            // Backspace/Delete without modifiers clears shortcut.
            let modifiers = HotKeyShortcut.carbonModifiers(from: event.modifierFlags)
            if (code == 51 || code == 117) && modifiers == 0 {
                shortcut = nil
                stopRecording()
                return nil
            }

            // Require at least one modifier key (⌘, ⌥, ⌃, ⇧) OR a standalone Function key (F1–F20).
            guard modifiers != 0 || HotKeyShortcut.isFunctionKey(code) else {
                NSSound.beep()
                return nil
            }

            shortcut = HotKeyShortcut(keyCode: code, carbonModifiers: modifiers)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        if isRecording {
            isRecording = false
            // Ensure current shortcut (even if cancelled/unchanged) is active again.
            if let existing = shortcut {
                GlobalHotKeyManager.shared.register(shortcut: existing) {
                    AppDelegate.shared?.windowController?.toggleWindow()
                }
            }
        }
    }
}
