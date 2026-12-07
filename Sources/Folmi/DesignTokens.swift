import SwiftUI

// Shared motion and size values. Views pick a named token instead of writing their own duration or spacing, so the
// whole app moves and lines up the same way, and a change here retunes every place at once.

/// Shared timing for feedback, content changes and deliberate changes to the layout.
///
/// Which token a change takes, by what changed rather than by which control it is:
/// - `hover` / `press`: the pointer's own feedback, the fastest, since it repeats all the time.
/// - `state`: a value or selection flips in place (a tab, a toggle, a count, an icon); a tab's highlight slides with it.
/// - `reveal`: rows or a panel open and close under something the person clicked (folders, file sections).
/// - `layout`: whole cards and columns arrive, leave or change size.
/// - `pulse`: a badge acknowledging that its count moved; the only token that bounces.
/// The others are critically damped (`smooth`, no bounce), so a change that is interrupted turns around from where it is.
enum Motion {
    static let hoverDuration = 0.12
    static let hover = Animation.easeOut(duration: hoverDuration)
    static let press = Animation.smooth(duration: 0.14)
    static let state = Animation.smooth(duration: 0.16)
    static let reveal = Animation.smooth(duration: 0.20)
    static let layout = Animation.smooth(duration: 0.24)
    /// The one change allowed a little overshoot: a count that just took something in. Never on a control the person
    /// is driving, so it never fights the next click.
    static let pulse = Animation.spring(duration: 0.24, bounce: 0.28)
    /// The most rows a disclosure animates. Past this a folder opens at once: hundreds of rows moving cost frames
    /// and explain nothing more than a few do.
    static let disclosureRowLimit = 80
    /// The short dissolve used for feedback that can also play under Reduce Motion.
    static let fade = Animation.easeOut(duration: 0.10)
    /// Keeping a list's selection in view while arrowing through it.
    static let scroll = Animation.easeOut(duration: 0.1)

    /// The animation, or none when the person asked the system to reduce motion.
    static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation? { reduceMotion ? nil : animation }
    static var systemReducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// Sizes the cards and controls share.
enum Metrics {
    /// The gap between cards, which doubles as their resize handle.
    static let paneGap: CGFloat = 10
    /// A card's title strip.
    static let paneHeader: CGFloat = 38
    /// Square icon buttons in title strips and toolbars.
    static let iconButton: CGFloat = 24
    static let iconSize: CGFloat = 11
    /// Inner padding of a card's own content.
    static let contentInset: CGFloat = 10
    /// How far a pressed control shrinks, and a pressed full-width row.
    static let pressScale: CGFloat = 0.98
    static let rowPressScale: CGFloat = 0.99
}

private struct MotionAnimation<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    let fadesUnderReduceMotion: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.animation(reduceMotion ? (fadesUnderReduceMotion ? Motion.fade : nil) : animation, value: value)
    }
}

private struct MotionContent<Value: Equatable>: ViewModifier {
    let value: Value
    let transition: ContentTransition
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .contentTransition(reduceMotion ? .opacity : transition)
            .dissolve(value: value, animation: Motion.state)
    }
}

/// Animates changes to a value that has already been shown in the same scope: the first value (a list filling in at
/// launch, or after switching projects) lands at once, so starting up never waits on motion nobody asked for.
private struct MotionAfterFirst<Value: Equatable, Scope: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value?
    let scope: Scope
    /// The value last built, in a box: remembering it must not cost the list another update.
    @State private var shown = Shown()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private final class Shown { var value: Value?; var scope: Scope? }

    func body(content: Content) -> some View {
        let animates = !reduceMotion && value != nil && shown.value != nil && shown.scope == scope
        if shown.value != value || shown.scope != scope { shown.value = value; shown.scope = scope }
        return content.animation(animates ? animation : nil, value: value)
    }
}

extension View {
    func motionAfterFirst<Value: Equatable, Scope: Equatable>(_ animation: Animation, value: Value?, scope: Scope) -> some View {
        modifier(MotionAfterFirst(animation: animation, value: value, scope: scope))
    }

    func motion<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(MotionAnimation(animation: animation, value: value, fadesUnderReduceMotion: false))
    }

    /// Use on leaves whose feedback changes only opacity, fill or content.
    func dissolve<Value: Equatable>(value: Value, animation: Animation = Motion.reveal) -> some View {
        modifier(MotionAnimation(animation: animation, value: value, fadesUnderReduceMotion: true))
    }

    func motionContent<Value: Equatable>(_ value: Value, transition: ContentTransition = .opacity) -> some View {
        modifier(MotionContent(value: value, transition: transition))
    }
}

/// The disclosure triangle of a folder, a file section or a call tree. One chevron turns a quarter, so opening and
/// closing read as the same motion played forwards and back, in step with the rows it reveals.
struct DisclosureChevron: View {
    let expanded: Bool
    var size: CGFloat = 9
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: size, weight: .semibold))
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .motion(Motion.reveal, value: expanded)
    }
}

extension AnyTransition {
    /// A row that a disclosure reveals or hides: it fades where it stands while the rows below slide. Leaving is
    /// quicker than arriving, so a closing folder's rows are gone before the rows below slide over them.
    static var disclosureRow: AnyTransition {
        .asymmetric(insertion: .opacity, removal: .opacity.animation(Motion.fade))
    }

    /// A whole page replacing another in the same card: a plain dissolve, the page left behind going first. Large
    /// pages do not drift; moving a full card of text reads as scrolling.
    static var page: AnyTransition {
        .asymmetric(insertion: .opacity, removal: .opacity.animation(Motion.fade))
    }

    /// The content behind a tab arriving: a short dissolve with a few points of drift from the side the chosen tab
    /// sits on, so it reads as the tab's own page rather than a reload. The page it replaces only fades.
    static func tabContent(fromTrailing: Bool) -> AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(x: fromTrailing ? 8 : -8)),
                    removal: .opacity.animation(Motion.fade))
    }
}

/// Runs a change with a motion token, or without animation under Reduce Motion.
@MainActor
func withMotion<Result>(_ animation: Animation, _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(Motion.resolved(animation, reduceMotion: Motion.systemReducesMotion), body)
}

/// A plain button that answers a click. In the pixel theme it presses down like a hardware key.
struct PressableButtonStyle: ButtonStyle {
    enum Kind { case control, row }
    var kind: Kind = .control

    func makeBody(configuration: Configuration) -> some View {
        PressableLabel(label: configuration.label, pressed: configuration.isPressed, kind: kind)
    }

    private struct PressableLabel<Label: View>: View {
        let label: Label
        let pressed: Bool
        let kind: Kind
        @Environment(\.folmiTheme) private var theme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            let pixel = theme.style.isSquare
            let scale = kind == .row ? Metrics.rowPressScale : Metrics.pressScale
            label
                .opacity(pressed ? 0.86 : 1)
                .scaleEffect(pressed && !pixel && !reduceMotion ? scale : 1)
                .offset(x: pressed && pixel && !reduceMotion ? 1 : 0, y: pressed && pixel && !reduceMotion ? 1 : 0)
                .dissolve(value: pressed, animation: Motion.press)
                .pointerCursor()
        }
    }
}

/// The pointing hand over an enabled button, so a click target reads as one; a disabled button keeps the arrow.
private struct PointerCursor: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in update(inside && enabled) }
            .onChange(of: enabled) { _, now in if !now { update(false) } }
            .onDisappear { update(false) }
    }

    private func update(_ show: Bool) {
        guard show != pushed else { return }
        pushed = show
        if show { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
}

extension View {
    func pointerCursor() -> some View { modifier(PointerCursor()) }
}

/// A text link in the theme's own link color. The system `.link` style always draws in the system blue, which
/// ignored every theme (石墨 included) that picks another link color.
struct ThemedLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ThemedLink(configuration: configuration) }

    private struct ThemedLink: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .foregroundStyle(enabled ? AnyShapeStyle(ThemeColor(token: .link)) : AnyShapeStyle(.tertiary))
                .underline(hovering && enabled)
                .opacity(configuration.isPressed ? 0.86 : 1)
                .dissolve(value: configuration.isPressed, animation: Motion.press)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .pointerCursor()
        }
    }
}

extension ButtonStyle where Self == ThemedLinkButtonStyle {
    static var themedLink: ThemedLinkButtonStyle { ThemedLinkButtonStyle() }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
    static var pressableRow: PressableButtonStyle { PressableButtonStyle(kind: .row) }
}
