import AppKit
import SwiftUI

enum LNAnimations {
    static var smooth: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .smooth(duration: 0.28)
    }

    static var easeInOut: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .easeInOut(duration: 0.22)
    }

    static var hover: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .spring(response: 0.24, dampingFraction: 0.82)
    }

    static var layout: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .spring(response: 0.30, dampingFraction: 0.86)
    }

    static var folder: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .smooth(duration: 0.32)
    }
}
