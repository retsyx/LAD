import SwiftUI

extension Palette {
    /// The agent's color, as the viewport draws its highlight.
    static let agent = Color(nsColor: CADAgentHighlight.color)
    /// Icons drawn on the agent color.
    static let onAgent = Color(red: 0.027, green: 0.137, blue: 0.169)
}

/// "N steps · m:ss" for a multi-step demonstration.
enum ProjectDemonstrationText {
    static func duration(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded()))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    static func summary(_ demonstration: ProjectDemonstration) -> String {
        "\(demonstration.steps.count) steps · \(duration(demonstration.duration))"
    }
}

/// The demonstration control inside the assistant message that carries it.
/// A multi-step demonstration plays and pauses; a single step toggles.
struct ProjectDemonstrationResponseControl: View {
    let state: AppState
    let messageID: UUID
    let demonstration: ProjectDemonstration

    private var single: Bool { demonstration.steps.count == 1 }

    var body: some View {
        let display = state.demonstrationDisplay.flatMap { $0.responseMessageID == messageID ? $0 : nil }
        let live = state.isDemonstrationLive(responseMessageID: messageID)
        let playing = display?.isPlaying == true
        let enabled = live || state.canStartDemonstration(responseMessageID: messageID)
        let shape = RoundedRectangle(cornerRadius: 9)
        HStack(spacing: 6) {
            Button {
                if !live { state.startDemonstration(responseMessageID: messageID) }
                else if single { state.endDemonstrationPlayback() }
                else { state.toggleDemonstrationPlayback() }
            } label: {
                HStack(spacing: 10) {
                    icon(live: live, playing: playing)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(demonstration.title)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Color(white: 0.93))
                            .lineLimit(1).truncationMode(.tail)
                        if !single {
                            Text(ProjectDemonstrationText.summary(demonstration))
                                .font(.system(size: 10)).monospacedDigit().foregroundStyle(Palette.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .help(demonstration.title)
            .accessibilityLabel(single ? "Show demonstration" : playing ? "Pause demonstration" : "Play demonstration")
            .accessibilityValue(single ? (live ? "\(demonstration.title), shown" : demonstration.title)
                                : "\(demonstration.title), \(ProjectDemonstrationText.summary(demonstration))")
            if live {
                Button { state.endDemonstrationPlayback() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Stop demonstration")
                .accessibilityLabel("Stop demonstration")
            }
        }
        .padding(.leading, 7).padding(.trailing, 6)
        .frame(height: single ? 32 : 40)
        .background(live ? Palette.agent.opacity(0.07) : Color.white.opacity(0.03), in: shape)
        .overlay(alignment: .bottomLeading) {
            if !single, let display, display.demonstration.duration > 0 {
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
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstration")
    }

    @ViewBuilder
    private func icon(live: Bool, playing: Bool) -> some View {
        if single {
            Circle()
                .fill(live ? Palette.agent : .clear)
                .overlay(Circle().strokeBorder(Palette.agent, lineWidth: 1.5))
                .frame(width: 11, height: 11)
                .background(Circle().fill(Palette.agent.opacity(live ? 0.22 : 0)).frame(width: 17, height: 17))
                .padding(.leading, 4).padding(.trailing, 2)
        } else {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.system(size: 10))
                .foregroundStyle(live ? Palette.onAgent : Palette.agent)
                .frame(width: 26, height: 26)
                .background(Circle().fill(live ? Palette.agent : Palette.agent.opacity(0.14)))
        }
    }
}

/// The demonstration dock at the bottom of the viewport: a play pill for
/// the latest response's demonstration while nothing shows, or the shown
/// demonstration's controls.
struct ProjectDemonstrationDock: View {
    let state: AppState
    /// Keep This View; turns Section View on or off to match a scripted cut.
    var onKeepView: (Bool?) -> Void = { _ in }

    var body: some View {
        if let display = state.demonstrationDisplay {
            if display.demonstration.steps.count > 1 { transport(display) } else { liveControls(display) }
        } else if let responseID = state.latestResponseDemonstrationID,
                  state.canShowDemonstration(responseMessageID: responseID),
                  let demonstration = state.demonstration(forResponse: responseID) {
            Button { state.startDemonstration(responseMessageID: responseID) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(Palette.agent)
                    title(demonstration.title)
                }
                .fixedSize()
                .padding(.leading, 10).padding(.trailing, 13)
                .frame(height: 30)
                .background(Palette.panel.opacity(0.93), in: RoundedRectangle(cornerRadius: 15))
                .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Palette.agent.opacity(0.45), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 15))
            }
            .buttonStyle(.plain)
            .help(demonstration.title)
            .accessibilityLabel("Play demonstration")
            .accessibilityValue(demonstration.title)
        }
    }

    @ViewBuilder
    private func liveControls(_ display: ProjectDemonstrationDisplay) -> some View {
        HStack(spacing: 9) {
            Circle().fill(Palette.agent).frame(width: 9, height: 9)
                .background(Circle().fill(Palette.agent.opacity(0.22)).frame(width: 15, height: 15))
                .accessibilityHidden(true)
            title(display.demonstration.title)
            stopButton
        }
        .fixedSize()
        .padding(.leading, 11).padding(.trailing, 6)
        .frame(height: 30)
        .background(Palette.panel.opacity(0.95), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Palette.agent.opacity(0.75), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstration")
    }

    /// Caption, previous, play, next, one segment per step, the step count,
    /// the title revealing the response, Keep This View and stop.
    private func transport(_ display: ProjectDemonstrationDisplay) -> some View {
        let demonstration = display.demonstration
        let count = demonstration.steps.count
        let step = display.frame.step
        let ended = display.isAtEnd && !display.isPlaying
        return VStack(spacing: 9) {
            Text(display.frame.caption ?? "")
                .font(.system(size: 13)).foregroundStyle(Color(white: 0.95))
                .multilineTextAlignment(.center).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 18)
                .padding(.horizontal, 6)
                .accessibilityLabel("Caption")
                .accessibilityValue(display.frame.caption ?? "")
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
                HStack(spacing: 4) {
                    ForEach(0..<count, id: \.self) { index in
                        let filled = index < step ? 1 : index == step ? display.frame.stepProgress : 0
                        Button { state.showDemonstrationStep(index) } label: {
                            Capsule().fill(Color.white.opacity(0.16))
                                .overlay(alignment: .leading) {
                                    GeometryReader { bar in
                                        Capsule().fill(Palette.agent).frame(width: bar.size.width * filled)
                                    }
                                }
                                .frame(height: 3)
                                .frame(minWidth: 4, maxWidth: 40, minHeight: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Step \(index + 1)")
                        .accessibilityAddTraits(index == step ? .isSelected : [])
                    }
                }
                .padding(.leading, 10).padding(.trailing, 8)
                .layoutPriority(1)
                Text("\(step + 1) / \(count)")
                    .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Palette.muted)
                    .fixedSize()
                    .padding(.leading, 2).padding(.trailing, 6)
                    .accessibilityLabel("Step \(step + 1) of \(count)")
                Button { state.revealDemonstrationResponse() } label: {
                    Text(demonstration.title).font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show response")
                .accessibilityLabel("Show response")
                .accessibilityValue(demonstration.title)
                transportButton("pin.fill", label: "Keep this view") { onKeepView(state.keepDemonstrationView()) }
                stopButton
            }
        }
        .padding(.horizontal, 12).padding(.top, 11).padding(.bottom, 9)
        .frame(maxWidth: 620)
        .background(Color(red: 0.094, green: 0.106, blue: 0.125).opacity(0.96), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Palette.agent.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 15, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Demonstration")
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
