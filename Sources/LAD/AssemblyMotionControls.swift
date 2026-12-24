import SwiftUI

struct AssemblyMotionControls: View {
    let state: AppState
    let motion: AssemblyMotion
    /// Each continuous revolute slider's current window center.
    @State private var revolutionCenters: [String: Double] = [:]
    @FocusState private var focusedJoint: String?
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("MOTION").font(.system(size: 9, weight: .semibold)).tracking(1.8).foregroundStyle(Palette.muted)
                Spacer()
                if state.isSolvingAssembly { ProgressView().controlSize(.mini) }
                Button("Reset") { state.resetAssemblyMotion(); revolutionCenters.removeAll() }
                    .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(Palette.muted)
                    .accessibilityLabel("Reset assembly motion")
            }
            ForEach(motion.joints.filter(\.isMovable)) { joint in
                if let driver = motion.driver(of: joint.id) {
                    // A coupled joint moves with its driver and is not set directly.
                    HStack(spacing: 4) {
                        Text(joint.name).lineLimit(2)
                        Spacer(minLength: 4)
                        Text(state.jointPosition(joint), format: .number.precision(.fractionLength(0...2)))
                            .monospacedDigit()
                        Text(joint.unit).foregroundStyle(Palette.muted)
                    }
                    .font(.system(size: 10))
                    .help("Follows \(driver.name)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(joint.name) position")
                    .accessibilityValue("\(state.jointPosition(joint).formatted()) \(joint.unit), follows \(driver.name)")
                } else {
                    control(joint)
                }
            }
            if let error = state.assemblyMotionError {
                Text(error).font(.system(size: 10)).foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // The 3D printing views show parts as built or placed for printing,
        // not by joint pose.
        // A demonstration scripting the pose shows its own, read-only.
        .disabled(state.isWorking || state.showsPrintView || state.demonstrationScriptedAspects.contains(.pose))
        .onChange(of: focusedJoint) { _, _ in state.applyJointPositionEdit() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Assembly motion")
    }

    private func control(_ joint: AssemblyJoint) -> some View {
        let isEdited = state.jointPositionEdit?.joint == joint.id
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(joint.name).lineLimit(2)
                Spacer(minLength: 4)
                TextField(joint.name, text: text(joint))
                    .textFieldStyle(.roundedBorder).frame(width: 64)
                    .focused($focusedJoint, equals: joint.id)
                    .onSubmit { state.applyJointPositionEdit() }
                    .onExitCommand(perform: isEdited ? { state.jointPositionEdit = nil } : nil)
                    .background {
                        if isEdited { ProjectRenameOutsideClickRegion(onCancel: state.applyJointPositionEdit) }
                        if focusedJoint == joint.id { FieldUndoObserver { text(joint).wrappedValue = $0 } }
                    }
                    .accessibilityLabel("\(joint.name) position")
                Text(joint.unit).foregroundStyle(Palette.muted)
            }.font(.system(size: 10))
            let bounds = Self.sliderRange(joint, current: state.jointPosition(joint), center: revolutionCenters[joint.id])
            if bounds.lowerBound < bounds.upperBound {
                Slider(value: position(joint), in: bounds, onEditingChanged: { editing in
                    guard joint.type == .revolute, joint.limits == nil else { return }
                    revolutionCenters[joint.id] = Self.revolutionCenter(current: state.jointPosition(joint),
                        held: revolutionCenters[joint.id], released: !editing)
                })
                    .controlSize(.mini).tint(Palette.accent)
                    .accessibilityLabel("\(joint.name) motion")
                    .accessibilityValue("\(state.jointPosition(joint).formatted()) \(joint.unit)")
            }
        }
    }

    private func position(_ joint: AssemblyJoint) -> Binding<Double> {
        Binding(get: { state.jointPosition(joint) }, set: { state.setJointPosition(joint.id, to: $0) })
    }

    /// What the joint's field shows: the text being typed, or the position to
    /// two decimals. The joint keeps its exact position until that text changes.
    private func text(_ joint: AssemblyJoint) -> Binding<String> {
        let shown = state.jointPosition(joint).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        func edited() -> String? { state.jointPositionEdit.flatMap { $0.joint == joint.id ? $0.text : nil } }
        return Binding(get: { edited() ?? shown }, set: { text in
            guard text != edited() ?? shown else { return }
            if edited() == nil { state.applyJointPositionEdit() }
            state.jointPositionEdit = .init(joint: joint.id, text: text, position: text == shown ? nil
                : Self.position(from: text, unit: joint.unit, locale: locale))
        })
    }

    /// A typed number in the user's notation or plain decimal notation, with or without the unit.
    static func position(from text: String, unit: String, locale: Locale) -> Double? {
        var number = text.trimmingCharacters(in: .whitespaces)
        if number.hasSuffix(unit) { number = String(number.dropLast(unit.count)).trimmingCharacters(in: .whitespaces) }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        return formatter.number(from: number)?.doubleValue ?? Double(number)
    }

    /// The nearest whole-turn angle to a revolute coordinate.
    static func turn(_ degrees: Double) -> Double { (degrees / 360).rounded() * 360 }

    /// A continuous revolute slider spans one revolution, while the coordinate
    /// itself keeps counting turns for couplings. Its window stays put while it
    /// contains the position, so the thumb does not jump. Releasing a drag at
    /// either end recenters it on the position, so the joint can keep turning
    /// either way. A position that leaves the window by other means shows
    /// within its nearest whole turn.
    static func revolutionCenter(current: Double, held: Double?, released: Bool = false) -> Double {
        guard let held, abs(current - held) <= 180 else { return turn(current) }
        return released && abs(current - held) >= 180 - 1e-6 ? current : held
    }

    /// Text entry remains unbounded when the joint has no travel limits.
    static func sliderRange(_ joint: AssemblyJoint, current: Double, center: Double?) -> ClosedRange<Double> {
        if let limits = joint.limits, limits.count == 2 { return limits[0]...limits[1] }
        if joint.type == .revolute {
            let center = revolutionCenter(current: current, held: center)
            return center - 180...center + 180
        }
        let extent = 100.0
        let center = (joint.position / extent).rounded(.towardZero) * extent
        return min(center - extent, current)...max(center + extent, current)
    }
}

/// Reports the text of the field in front of it after typing is undone or
/// redone, which SwiftUI does not.
private struct FieldUndoObserver: NSViewRepresentable {
    let onChange: (String) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(frame: .zero) }
    func updateNSView(_ view: ObserverView, context: Context) { view.onChange = onChange }

    final class ObserverView: NSView {
        var onChange: ((String) -> Void)?

        override init(frame: NSRect) {
            super.init(frame: frame)
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(readText), name: name, object: nil)
            }
        }

        required init?(coder: NSCoder) { return nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func readText(_ notification: Notification) {
            guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
                  let manager = notification.object as? UndoManager, editor.undoManager === manager else { return }
            onChange?(editor.string)
        }
    }
}
