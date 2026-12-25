import SwiftUI

extension Palette {
    /// The agent's color, as the viewport draws its highlight.
    static let agent = Color(nsColor: CADAgentHighlight.color)
    /// Icons drawn on the agent color.
    static let onAgent = Color(red: 0.027, green: 0.137, blue: 0.169)
}

/// The demonstrations inside the assistant message that carries them: one
/// demonstration's control, or a compact row for each of several.
struct ProjectDemonstrationResponseControls: View {
    let state: AppState
    let messageID: UUID
    let demonstrations: [ProjectDemonstration]
    /// What the conversation's search found in their titles, by their place.
    var titleHighlights: [Int: ConversationSearchHighlights] = [:]

    private static let spacing: CGFloat = 4

    /// The height the controls of a number of demonstrations take.
    static func height(of count: Int) -> CGFloat {
        count == 1 ? ProjectDemonstrationResponseControl.height(compact: false)
            : CGFloat(count) * ProjectDemonstrationResponseControl.height(compact: true) + CGFloat(count - 1) * spacing
    }

    var body: some View {
        if demonstrations.count == 1 {
            ProjectDemonstrationResponseControl(state: state, messageID: messageID, demonstration: demonstrations[0],
                                                titleHighlights: titleHighlights[0])
        } else {
            VStack(spacing: Self.spacing) {
                ForEach(demonstrations.indices, id: \.self) { index in
                    ProjectDemonstrationResponseControl(state: state, messageID: messageID, index: index,
                                                        demonstration: demonstrations[index], compact: true,
                                                        titleHighlights: titleHighlights[index])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Demonstrations")
        }
    }
}

/// A demonstration's control inside the assistant message that carries it.
/// It starts from a play circle. While a multi-step demonstration plays or
/// pauses, the circle widens into a pill of pause or play with stop beside
/// it, and once the demonstration holds its last frame, play again with
/// stop. While a single step shows, it is a circle with stop alone. The
/// conversation's list of the demonstrations alone shows the same control,
/// with a button that shows its response.
struct ProjectDemonstrationResponseControl: View {
    let state: AppState
    let messageID: UUID
    /// Its place among the response's demonstrations.
    var index = 0
    let demonstration: ProjectDemonstration
    /// One of several stacked rows, with icons and titles aligned across rows.
    var compact = false
    /// What the conversation's search found in the title.
    var titleHighlights: ConversationSearchHighlights? = nil
    /// Shows its response, where it is listed apart from that response.
    var onShowResponse: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Phase { case idle, playing, paused, ended, shown }

    /// The leading controls' room: the pill's width, so the circle widens
    /// without moving the title.
    private static let controlsWidth: CGFloat = 42
    /// The button that shows the response, and its distance from the row's end.
    private static let showResponseWidth: CGFloat = 22
    private static let showResponseInset: CGFloat = 4

    static func height(compact: Bool) -> CGFloat { compact ? 30 : 32 }

    private var single: Bool { demonstration.steps.count == 1 }

    var body: some View {
        let display = state.demonstrationDisplay.flatMap { $0.responseMessageID == messageID && $0.index == index ? $0 : nil }
        let live = state.isDemonstrationLive(responseMessageID: messageID, index: index)
        let enabled = live || state.canStartDemonstration(responseMessageID: messageID, index: index)
        let phase: Phase = !live ? .idle : single ? .shown
            : display.map { $0.isPlaying ? .playing : $0.isAtEnd ? .ended : .paused } ?? .playing
        let shape = RoundedRectangle(cornerRadius: compact ? 8 : 9)
        HStack(spacing: compact ? 8 : 10) {
            controls(phase)
                .frame(width: Self.controlsWidth, alignment: .leading)
            Button { act(phase) } label: {
                ConversationSearchTitle(demonstration.title, highlights: titleHighlights)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Color(white: 0.93))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(demonstration.title)
            .accessibilityHidden(true)
            // Room for the button drawn over the row's end.
            if onShowResponse != nil { Color.clear.frame(width: Self.showResponseWidth) }
        }
        .disabled(!enabled)
        .padding(.leading, 5).padding(.trailing, onShowResponse == nil ? 10 : Self.showResponseInset)
        .frame(height: Self.height(compact: compact))
        .background(live ? Palette.agent.opacity(0.07) : Color.white.opacity(0.03), in: shape)
        .overlay(alignment: .bottomLeading) {
            if !single, let display, display.demonstration.duration > 0, display.demonstration.duration.isFinite {
                GeometryReader { geometry in
                    Rectangle().fill(Palette.agent)
                        .frame(width: geometry.size.width * min(max(display.time / display.demonstration.duration, 0), 1), height: 2)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(live ? Palette.agent.opacity(0.75) : Color.white.opacity(0.12), lineWidth: 1))
        .opacity(enabled ? 1 : 0.5)
        // Its response shows even while it cannot play, so this button is
        // neither disabled nor dimmed with the row.
        .overlay(alignment: .trailing) {
            if let onShowResponse {
                Button(action: onShowResponse) {
                    Image(systemName: "text.bubble").font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .frame(width: Self.showResponseWidth, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, Self.showResponseInset)
                .help("Show response")
                .accessibilityLabel("Show response")
                .accessibilityValue(demonstration.title)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: phase)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstration")
    }

    /// The leading button's action, which the title shares.
    private func act(_ phase: Phase) {
        switch phase {
        case .idle: state.startDemonstration(responseMessageID: messageID, index: index)
        case .playing, .paused, .ended: state.toggleDemonstrationPlayback()
        case .shown: state.endDemonstrationPlayback()
        }
    }

    private func controls(_ phase: Phase) -> some View {
        let (symbol, weight, label): (String, Font.Weight, String) = switch phase {
        case .idle, .paused: ("play.fill", .regular, "Play demonstration")
        case .playing: ("pause.fill", .regular, "Pause demonstration")
        case .ended: ("arrow.counterclockwise", .semibold, "Play demonstration again")
        case .shown: ("xmark", .semibold, "Stop demonstration")
        }
        return HStack(spacing: 0) {
            controlButton(symbol, weight: weight, label: label, width: 22) { act(phase) }
            if phase != .idle && phase != .shown {
                controlButton("xmark", weight: .semibold, label: "Stop demonstration", width: 20) {
                    state.endDemonstrationPlayback()
                }
                    .transition(.opacity)
            }
        }
        .background(Capsule().fill(Palette.agent.opacity(phase == .idle ? 0.14 : 0.22)))
    }

    private func controlButton(_ symbol: String, weight: Font.Weight, label: String, width: CGFloat,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: weight)).foregroundStyle(Palette.agent)
                .frame(width: width, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(demonstration.title)
    }
}

/// The demonstration dock at the bottom of the viewport: a play pill for
/// the latest response's demonstrations while nothing shows, or the shown
/// demonstration's controls. Where a response has several, its title is a
/// menu of theirs.
struct ProjectDemonstrationDock: View {
    let state: AppState
    /// Keep This View; turns Section View on or off to match a scripted cut.
    var onKeepView: (Bool?) -> Void = { _ in }

    /// The pills' shape. Continuous corners as round as the pill draw stray
    /// ticks at its ends.
    private static let pill = RoundedRectangle(cornerRadius: 15, style: .circular)

    var body: some View {
        if let display = state.demonstrationDisplay {
            if display.demonstration.steps.count > 1 { transport(display) } else { liveControls(display) }
        } else if let responseID = state.latestResponseDemonstrationID,
                  state.canShowDemonstration(responseMessageID: responseID),
                  let demonstration = state.demonstration(forResponse: responseID) {
            let demonstrations = state.demonstrations(forResponse: responseID)
            if demonstrations.count > 1 {
                idleChoices(responseID, demonstrations)
            } else {
                Button { state.startDemonstration(responseMessageID: responseID) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(Palette.agent)
                        title(demonstration.title)
                    }
                    .fixedSize()
                    .padding(.leading, 10).padding(.trailing, 13)
                    .frame(height: 30)
                    .background(Palette.panel.opacity(0.93), in: Self.pill)
                    .overlay(Self.pill.strokeBorder(Palette.agent.opacity(0.45), lineWidth: 1))
                    .contentShape(Self.pill)
                }
                .buttonStyle(.plain)
                .help(demonstration.title)
                .accessibilityLabel("Play demonstration")
                .accessibilityValue(demonstration.title)
            }
        }
    }

    /// The play pill for the first of several demonstrations, with a menu of them all.
    private func idleChoices(_ responseID: UUID, _ demonstrations: [ProjectDemonstration]) -> some View {
        let first = demonstrations[0]
        return HStack(spacing: 0) {
            Button { state.startDemonstration(responseMessageID: responseID) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(Palette.agent)
                    title(first.title)
                }
                .padding(.leading, 10).padding(.trailing, 9)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(first.title)
            .accessibilityLabel("Play demonstration")
            .accessibilityValue(first.title)
            Rectangle().fill(Palette.agent.opacity(0.3)).frame(width: 1, height: 16)
                .accessibilityHidden(true)
            choices(responseID, demonstrations, live: nil) {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(white: 0.82))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .help("Demonstrations")
            .accessibilityLabel("Choose demonstration")
        }
        .fixedSize()
        .background(Palette.panel.opacity(0.93), in: Self.pill)
        .overlay(Self.pill.strokeBorder(Palette.agent.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstrations")
    }

    /// A native menu of a response's demonstrations by title that starts the
    /// one chosen. While one of them shows, it is checked and the menu also
    /// reveals the response.
    private func choices<Label: View>(_ responseID: UUID, _ demonstrations: [ProjectDemonstration], live: Int?,
                                      @ViewBuilder label: () -> Label) -> some View {
        Menu {
            if let live {
                Picker("Demonstration", selection: Binding(get: { live }, set: { index in
                    if index != live { state.startDemonstration(responseMessageID: responseID, index: index) }
                })) {
                    ForEach(demonstrations.indices, id: \.self) { index in Text(demonstrations[index].title).tag(index) }
                }
                .pickerStyle(.inline).labelsHidden()
                Divider()
                Button("Show Response") { state.revealDemonstrationResponse() }
            } else {
                ForEach(demonstrations.indices, id: \.self) { index in
                    Button(demonstrations[index].title) { state.startDemonstration(responseMessageID: responseID, index: index) }
                }
            }
        } label: {
            label()
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }

    /// Whether the shown demonstration's response has others to choose from.
    private func hasSiblings(_ display: ProjectDemonstrationDisplay) -> Bool {
        state.demonstrations(forResponse: display.responseMessageID).count > 1
    }

    /// The shown demonstration's title as a menu of its response's demonstrations.
    private func titleMenu(_ display: ProjectDemonstrationDisplay, font: Font, color: Color) -> some View {
        let title = display.demonstration.title
        return choices(display.responseMessageID, state.demonstrations(forResponse: display.responseMessageID),
                       live: display.index) {
            HStack(spacing: 4) {
                Text(title).font(font).foregroundStyle(color)
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(color)
            }
            .contentShape(Rectangle())
        }
        .help("Demonstrations")
        .accessibilityLabel("Demonstration")
        .accessibilityValue(title)
    }

    /// A single step's title and stop, below its caption when it has one.
    @ViewBuilder
    private func liveControls(_ display: ProjectDemonstrationDisplay) -> some View {
        let controls = HStack(spacing: 9) {
            Circle().fill(Palette.agent).frame(width: 9, height: 9)
                .background(Circle().fill(Palette.agent.opacity(0.22)).frame(width: 15, height: 15))
                .accessibilityHidden(true)
            if hasSiblings(display) {
                titleMenu(display, font: .system(size: 12), color: Color(white: 0.91)).frame(maxWidth: 360)
            } else {
                title(display.demonstration.title)
            }
            stopButton
        }
        .fixedSize()
        if let caption = display.frame.caption {
            panel(caption: caption) { controls }
        } else {
            controls
                .padding(.leading, 11).padding(.trailing, 6)
                .frame(height: 30)
                .background(Palette.panel.opacity(0.95), in: Self.pill)
                .overlay(Self.pill.strokeBorder(Palette.agent.opacity(0.75), lineWidth: 1))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Demonstration")
        }
    }

    /// Caption, previous, play, next, one segment per step, the step count,
    /// the title revealing the response, Keep This View and stop.
    private func transport(_ display: ProjectDemonstrationDisplay) -> some View {
        let demonstration = display.demonstration
        let count = demonstration.steps.count
        let step = display.frame.step
        let ended = display.isAtEnd && !display.isPlaying
        return panel(caption: display.frame.caption ?? "") {
            HStack(spacing: 4) {
                transportButton("backward.end.fill", label: "Previous step") { state.stepDemonstration(by: -1) }
                Button { state.toggleDemonstrationPlayback() } label: {
                    Image(systemName: display.isPlaying ? "pause.fill" : ended ? "arrow.counterclockwise" : "play.fill")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.onAgent)
                        .frame(width: 30, height: 26)
                        .background(Palette.agent, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help(display.isPlaying ? "Pause" : ended ? "Play again" : "Play")
                .accessibilityLabel(display.isPlaying ? "Pause" : ended ? "Play again" : "Play")
                transportButton("forward.end.fill", label: "Next step") { state.stepDemonstration(by: 1) }
                // Steps too many for a bar each share one.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        steps(display) { index in
                            bar(filled: index < step ? 1 : index == step ? display.frame.stepProgress : 0)
                                .frame(minWidth: 4, idealWidth: 4, maxWidth: 40, minHeight: 16)
                        }
                    }
                    bar(filled: (Double(step) + display.frame.stepProgress) / Double(count))
                        .frame(minHeight: 16)
                        .overlay { HStack(spacing: 0) { steps(display) { _ in Color.clear } } }
                }
                .padding(.leading, 10).padding(.trailing, 8)
                // The title menu of several demonstrations shares the room.
                .layoutPriority(hasSiblings(display) ? 0 : 1)
                // As wide as at the last step, so the steps keep their places.
                Text("\(count) / \(count)").hidden()
                    .overlay(alignment: .trailing) {
                        Text("\(step + 1) / \(count)").accessibilityLabel("Step \(step + 1) of \(count)")
                    }
                    .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Palette.muted)
                    .fixedSize()
                    .padding(.leading, 2).padding(.trailing, 6)
                if hasSiblings(display) {
                    titleMenu(display, font: .system(size: 11), color: Palette.muted)
                        .frame(minWidth: Self.minimumTitleWidth, maxWidth: .infinity, alignment: .leading)
                } else {
                    Button { state.revealDemonstrationResponse() } label: {
                        Text(demonstration.title).font(.system(size: 11)).foregroundStyle(Palette.muted)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(minWidth: Self.minimumTitleWidth, maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show response")
                    .accessibilityLabel("Show response")
                    .accessibilityValue(demonstration.title)
                }
                transportButton("pin.fill", label: "Keep this view") { onKeepView(state.keepDemonstrationView()) }
                stopButton
            }
        }
    }

    /// What the title keeps beside the steps, however many there are.
    private static let minimumTitleWidth: CGFloat = 70

    /// A button for each of the demonstration's steps, drawn as `label`.
    private func steps<Label: View>(_ display: ProjectDemonstrationDisplay, @ViewBuilder label: @escaping (Int) -> Label) -> some View {
        ForEach(0..<display.demonstration.steps.count, id: \.self) { index in
            Button { state.showDemonstrationStep(index) } label: { label(index).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel("Step \(index + 1)")
                .accessibilityAddTraits(index == display.frame.step ? .isSelected : [])
        }
    }

    /// A thin bar filled from its leading end.
    private func bar(filled: Double) -> some View {
        Capsule().fill(Color.white.opacity(0.16))
            .overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule().fill(Palette.agent).frame(width: bar.size.width * filled)
                }
            }
            .frame(height: 3)
    }

    /// A step's caption over the demonstration's controls, as wide as they
    /// need up to a limit.
    private func panel<Controls: View>(caption: String, @ViewBuilder controls: () -> Controls) -> some View {
        VStack(spacing: 9) {
            Text(caption)
                .font(.system(size: 13)).foregroundStyle(Color(white: 0.95))
                .multilineTextAlignment(.center).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 18)
                .padding(.horizontal, 6)
                .accessibilityLabel("Caption")
                .accessibilityValue(caption)
            controls()
        }
        .padding(.horizontal, 12).padding(.top, 11).padding(.bottom, 9)
        .background(Color(red: 0.094, green: 0.106, blue: 0.125).opacity(0.96), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Palette.agent.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 15, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstration")
        .frame(maxWidth: 620)
    }

    private func transportButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .foregroundStyle(Color(red: 0.81, green: 0.84, blue: 0.87))
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Color(white: 0.91))
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: 360)
    }

    private var stopButton: some View {
        Button { state.endDemonstrationPlayback() } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(white: 0.82))
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Stop demonstration")
        .accessibilityLabel("Stop demonstration")
    }
}
