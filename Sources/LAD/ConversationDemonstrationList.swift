import Observation
import SwiftUI

/// Whether a design window's conversation lists the design's demonstrations
/// alone. Like the conversation's search it is transient: never saved with
/// the design, and off for each design the window shows.
@MainActor @Observable
final class ConversationDemonstrationFilter {
    var isOn = false
}

/// The conversation header's button that lists the demonstrations alone, in
/// the look of the header's other buttons. A design without demonstrations
/// has nothing to list, so it is disabled and the filter is off.
struct ConversationDemonstrationFilterButton: View {
    let state: AppState
    let filter: ConversationDemonstrationFilter

    var body: some View {
        let available = !state.demonstrationCatalog.isEmpty
        Button { filter.isOn.toggle() } label: {
            Image(systemName: "play.square.stack")
                .foregroundStyle(filter.isOn ? Palette.accent : Palette.muted)
                // The symbol is taller than the header's others, which set the header's height.
                .frame(height: 14)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .opacity(available ? 1 : 0.5)
        .help(filter.isOn ? "Show whole conversation" : "Show only demonstrations")
        .accessibilityLabel("Demonstrations Only").accessibilityValue(filter.isOn ? "On" : "Off")
        .onChange(of: available, initial: true) { _, available in
            if !available { filter.isOn = false }
        }
        .onChange(of: filter.isOn) { _, isOn in
            if isOn, !available { filter.isOn = false }
        }
    }
}

/// A version's name as the conversation's requests carry it.
struct ProjectRevisionChip: View {
    let name: String
    /// The chip also restores a selection.
    var hasSelection = false

    var body: some View {
        HStack(spacing: 3) {
            if hasSelection { Image(systemName: "scope").font(.system(size: 8, weight: .semibold)) }
            Text(name).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 9, weight: .medium, design: .monospaced))
        .foregroundStyle(Palette.accent)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Palette.accent.opacity(0.1), in: Capsule())
    }
}

/// The design's demonstrations alone, as the conversation lists them while
/// its filter is on: under each version's name, which shows that version,
/// the demonstrations that show it, each the control its response carries
/// with a button that shows that response.
struct ConversationDemonstrationList: View {
    let state: AppState
    let catalog: ProjectDemonstrationCatalog
    /// What the conversation's search found in the titles.
    var titleHighlights: [ProjectDemonstrationCatalog.Entry.ID: ConversationSearchHighlights] = [:]
    let onShowResponse: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(catalog.versions) { version in
                VStack(alignment: .leading, spacing: 8) {
                    versionButton(version)
                    VStack(spacing: 4) {
                        ForEach(version.entries) { entry in
                            ProjectDemonstrationResponseControl(
                                state: state, messageID: entry.responseMessageID, index: entry.index,
                                demonstration: entry.demonstration, compact: true, titleHighlights: titleHighlights[entry.id],
                                onShowResponse: { onShowResponse(entry.responseMessageID) })
                                // Search scrolls to the row.
                                .id(entry.id)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstrations")
    }

    /// Shows the version, staying among the demonstrations. Like a
    /// request's chip it waits while the agent works, since selecting a
    /// version ends running work.
    private func versionButton(_ version: ProjectDemonstrationCatalog.Version) -> some View {
        Button {
            if !state.isWorking { state.selectRevision(version.revisionID) }
        } label: {
            ProjectRevisionChip(name: version.name).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(state.isWorking)
        .opacity(state.isWorking ? 0.5 : 1)
        .help("Show \(version.name)")
        .accessibilityLabel("Show version \(version.name)")
    }
}
