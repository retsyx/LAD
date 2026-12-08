import SwiftUI

struct LADHelpView: View {
    var body: some View {
        Form {
            Section("Viewport controls") {
                control("Left-click", "Selection or deselect a vertex, edge, or face")
                control("Option-left-click", "Select or deselect a part")
                control("Command-left-drag", "Move a mechanism part within its mates and travel limits")
                control("Right-click", "Context menu")
                control("Right-drag", "Orbit")
                control("Scroll", "Zoom")
                control("Middle-drag / Control-right-drag / Control-scroll", "Pan")
                control("Double-click empty space", "Deselect all and stop demonstration")
                control("F", "Fit design")
                control("Space", "Play or pause demonstration")
                control("Left Arrow / Right Arrow", "Previous or next demonstration step")
                control("Escape", "Stop demonstration, or hide the pointer until the next mouse action")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 480)
    }

    private func control(_ key: String, _ action: String) -> some View {
        LabeledContent(key) { Text(action).foregroundStyle(.secondary) }.font(.caption)
    }
}
