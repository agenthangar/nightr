#if os(macOS)
import AppKit
import SwiftUI
import NightrCore

extension Color {
    static let nightrAmber = Color(nsColor: .nightrAccent)
    static let nightrButtonAmber = Color(red: 242/255, green: 169/255, blue: 59/255)
    static let nightrStatusGreen = Color(nsColor: .nightrStatusGreen)
    static let nightrSurface = Color(nsColor: .nightrSurface)
    static let nightrInk = Color(nsColor: .nightrInk)
    static let nightrMuted = Color(nsColor: .nightrMuted)
    static let nightrError = Color(nsColor: .nightrError)
    static let nightrLine = Color(nsColor: .nightrLine)
}
extension NSColor {
    // Approved native preview tokens. Opaque surfaces give the same contrast
    // regardless of the wallpaper beneath a Settings window or popover.
    static let nightrSurface = adaptive(light: 0xf6f5f2, dark: 0x27292e)
    static let nightrInk = adaptive(light: 0x202228, dark: 0xf3f3f5)
    static let nightrMuted = adaptive(light: 0x51565f, dark: 0xaaaeb7)
    static let nightrError = adaptive(light: 0xac241f, dark: 0xff8178)
    static let nightrLine = adaptive(light: 0x000000, dark: 0xffffff, lightAlpha: 0.086, darkAlpha: 0.09)
    static let nightrCPU = adaptive(light: 0x086869, dark: 0x40d8db)
    static let nightrSelectedFill = adaptive(light: 0xe7e4de, dark: 0x808080, darkAlpha: 0.098)
    static let nightrSelectedBorder = adaptive(light: 0xd5d1c8, dark: 0x808080, darkAlpha: 0.145)
    private static func adaptive(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
    static let nightrAccent = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 219/255, green: 168/255, blue: 77/255, alpha: 1)
        }
        return NSColor(srgbRed: 117/255, green: 82/255, blue: 30/255, alpha: 1)
    }
    static let nightrStatusGreen = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 149/255, green: 206/255, blue: 166/255, alpha: 1)
        }
        return NSColor(srgbRed: 40/255, green: 116/255, blue: 66/255, alpha: 1)
    }
}

/// A reported state has one foreground for both its glyph and its text.
struct NightrStatusLabel: View {
    enum Tone { case confirmed, checking, neutral }
    let text: String
    let tone: Tone
    var neutralSymbol: String? = nil

    private var symbol: String? {
        switch tone {
        case .confirmed: return "checkmark.circle"
        case .checking: return "clock"
        case .neutral: return neutralSymbol
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            Text(text)
        }
        .foregroundStyle(tone == .confirmed ? Color.nightrStatusGreen : tone == .checking ? .nightrAmber : .nightrInk)
        .accessibilityElement(children: .combine)
    }
}

enum SettingsLayout {
    static let contentInset: CGFloat = 20
    static let labelWidth: CGFloat = 160
    static let formInset: CGFloat = 22
    static let width: CGFloat = 470
    @MainActor static var bodyHeight: CGFloat { min(630, NSScreen.main?.visibleFrame.height ?? 630) }
}

/// Keep the approved fills and contrast when Settings is inactive as well as
/// active; SwiftUI's standard macOS prominent style becomes gray when inactive.
struct SettingsActionStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: primary ? .semibold : .regular))
            .foregroundStyle(primary && enabled ? Color(red: 40/255, green: 28/255, blue: 13/255) : enabled ? Color.nightrInk : Color.nightrMuted)
            .padding(.horizontal, 15).frame(height: 30)
            .background(enabled && primary ? Color(red: 227/255, green: 173/255, blue: 77/255) : scheme == .light ? Color.white : Color.nightrSurface,
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(primary && enabled ? Color(red: 203/255, green: 150/255, blue: 60/255) : scheme == .light ? Color(red: 191/255, green: 192/255, blue: 196/255) : Color.nightrLine))
            .opacity(configuration.isPressed ? 0.75 : enabled ? 1 : 0.65)
    }
}

/// AppKit text field keeps the native title typography while centering it
/// independently of the close button and selected Settings section.
struct SettingsWindowTitle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSTextField {
        let title = NSTextField(labelWithString: "Nightr Settings")
        title.alignment = .center
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .nightrInk
        title.setAccessibilityRole(.staticText)
        title.setAccessibilityIdentifier("settings-window-title")
        return title
    }
    func updateNSView(_ title: NSTextField, context: Context) {}
}

/// Native buttons preserve normal Tab/Space behavior. Arrow/Home/End moves both
/// selection and focus within this one toolbar, without intercepting field keys.
struct SettingsToolbar: View {
    @Binding var selection: NightrSettingsSection
    var body: some View {
        NativeSettingsToolbar(selection: $selection)
            .frame(height: 56.5)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SettingsLayout.contentInset)
            .padding(.top, 16)
            .padding(.bottom, 11)
            .background(Color.nightrSurface)
    }
}
private struct NativeSettingsToolbar: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    @Binding var selection: NightrSettingsSection
    func makeNSView(context: Context) -> NSStackView {
        let stack = NSStackView(); stack.orientation = .horizontal; stack.spacing = 2
        stack.alignment = .centerY; stack.distribution = .fillEqually
        for (index, section) in NightrSettingsSection.allCases.enumerated() {
            let button = SectionButton()
            let cell = SectionButtonCell(textCell: section.rawValue)
            button.cell = cell
            button.target = context.coordinator; button.action = #selector(Coordinator.select(_:))
            button.tag = index; button.imagePosition = .imageAbove; button.isBordered = false
            button.font = .systemFont(ofSize: 11); button.imageScaling = .scaleProportionallyDown
            let symbol: String, size: CGFloat
            switch section {
            case .general: symbol = "gearshape"; size = 13; cell.centerY = 21
            case .protection: symbol = "moon"; size = 16; cell.centerY = 19.5
            case .connectivity: symbol = "wifi"; size = 18; cell.centerY = 18.5
            case .advanced: symbol = "slider.horizontal.3"; size = 19; cell.centerY = 18.5
            }
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
            button.setAccessibilityLabel(section.rawValue + " settings")
            button.setAccessibilityRole(.radioButton)
            button.heightAnchor.constraint(equalToConstant: 56.5).isActive = true
            button.navigate = { [weak stack] target in
                guard let buttons = stack?.arrangedSubviews as? [SectionButton] else { return }
                let next = (target + buttons.count) % buttons.count
                buttons.forEach { $0.selectedSection = $0.tag == next }
                context.coordinator.choose(next)
                buttons[next].window?.makeFirstResponder(buttons[next])
            }
            stack.addArrangedSubview(button)
        }
        return stack
    }
    func updateNSView(_ stack: NSStackView, context: Context) {
        context.coordinator.parent = self
        for case let button as SectionButton in stack.arrangedSubviews {
            button.isEnabled = enabled
            button.selectedSection = NightrSettingsSection.allCases[button.tag] == selection
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject {
        var parent: NativeSettingsToolbar
        init(_ parent: NativeSettingsToolbar) { self.parent = parent }
        @objc func select(_ sender: NSButton) { choose(sender.tag) }
        func choose(_ index: Int) { parent.selection = NightrSettingsSection.allCases[index] }
    }
}
private final class SectionButtonCell: NSButtonCell {
    var centerY: CGFloat = 18.5
    override func drawInterior(withFrame frame: NSRect, in view: NSView) {
        // Position the symbol and title independently of the native bezel's
        // imageAbove metrics, matching the approved compact Settings header.
        if let image {
            let rect = NSRect(x: frame.midX - image.size.width / 2,
                              y: frame.minY + centerY - image.size.height / 2,
                              width: image.size.width, height: image.size.height)
            drawImage(image, withFrame: rect, in: view)
        }
        _ = drawTitle(attributedTitle, withFrame: NSRect(x: frame.minX, y: frame.minY + 34.5,
                                                       width: frame.width, height: 15), in: view)
    }
}
private final class SectionButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { .init(top: 0, left: 0, bottom: 0, right: 0) }
    var navigate: ((Int) -> Void)?
    var selectedSection = false { didSet {
        contentTintColor = selectedSection ? NSColor.nightrAccent : .nightrMuted
        needsDisplay = true; setAccessibilityValue(selectedSection ? 1 : 0)
    } }
    override var acceptsFirstResponder: Bool { selectedSection && isEnabled }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 126: navigate?(tag - 1)
        case 124, 125: navigate?(tag + 1)
        case 115: navigate?(0)
        case 119: navigate?(NightrSettingsSection.allCases.count - 1)
        default: super.keyDown(with: event)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        if selectedSection {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 0), xRadius: 8, yRadius: 8)
            NSColor.nightrSelectedFill.setFill(); shape.fill()
            NSColor.nightrSelectedBorder.setStroke(); shape.stroke()
        }
        super.draw(dirtyRect)
    }
}
#endif
