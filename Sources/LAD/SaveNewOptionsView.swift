import AppKit

/// Save New's choices. The open design keeps them for its next Save New.
@MainActor
final class SaveNewOptionsView: NSView {
    private let library = NSButton(checkboxWithTitle: "Copy library", target: nil, action: nil)

    var copiesLibrary: Bool { library.state == .on }

    init(copiesLibrary: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 34))
        library.state = copiesLibrary ? .on : .off
        library.translatesAutoresizingMaskIntoConstraints = false
        addSubview(library)
        NSLayoutConstraint.activate([
            library.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            library.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            library.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            library.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) { nil }
}
