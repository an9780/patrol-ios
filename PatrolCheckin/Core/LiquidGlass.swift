import SwiftUI

// MARK: - Dual-Generation Native iOS Design System
// - iOS 26 / iOS 27: Genuine Apple Liquid Glass (`.glassEffect`, `GlassEffectContainer`, `.scrollEdgeEffectStyle(.soft)`, `.buttonStyle(.glass)`).
// - iOS 15 – 25: Authentic classic Apple iOS 15–18 design language (docked frosted bars, frameless bar buttons,
//   crisp rounded search inputs, classic gray-track segmented controls, subtle hairline borders, tactile press).

/// Coordinates adjacent Liquid Glass controls on iOS 26+ so their edges fluidly blend and share one lensing pass.
/// Zero-overhead pass-through container on iOS 15–25.
struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Provides native tactile spring-press feedback on iOS 15–25 while letting iOS 26/27 native
/// `.glassEffect(...interactive())` drive physical touch physics without competing animations.
struct AdaptivePressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26.0, *) {
            configuration.label
        } else {
            configuration.label
                .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
                .opacity(configuration.isPressed ? 0.84 : 1.0)
                .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
        }
    }
}

/// Hardware-accelerated elevated content card:
/// - Light Mode: crisp surface + primitive path shadow + subtle hairline border.
/// - Dark Mode: skips invisible black drop-shadows completely (zero GPU shadow pass!) and relies on crisp rim hairline (WeChat-grade OLED smoothness).
private struct ElevatedCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let fill: Color
    let cornerRadius: CGFloat
    let borderColor: Color
    let borderWidth: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if colorScheme == .dark {
                    shape.fill(fill)
                } else {
                    shape
                        .fill(fill)
                        .shadow(color: Color.black.opacity(shadowOpacity), radius: shadowRadius, x: 0, y: shadowY)
                }
            }
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: borderWidth)
            }
    }
}

/// Tactile press feedback across ALL iOS versions (15–27) for non-glass content cards,
/// list rows, and plain buttons placed inside a Liquid Glass container.
struct TactilePressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Floating Liquid Glass chrome on iOS 26/27; crisp native Apple material surface on iOS 15–25.
private struct LiquidGlassChromeModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let tint: Color?
    let interactive: Bool
    let clear: Bool
    let shadowOpacity: Double

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let base: Glass = clear ? .clear : .regular
            let tinted: Glass = tint.map { base.tint($0) } ?? base
            let configured: Glass = interactive ? tinted.interactive() : tinted
            content
                .glassEffect(configured, in: shape)
        } else {
            content
                .background {
                    Group {
                        if reduceTransparency {
                            shape.fill(tint ?? Color(uiColor: .secondarySystemBackground))
                        } else {
                            ZStack {
                                if clear {
                                    shape.fill(.ultraThinMaterial)
                                } else {
                                    shape.fill(.regularMaterial)
                                }
                                shape.fill(Color(uiColor: .systemBackground).opacity(clear ? 0.14 : 0.34))
                                if let tint {
                                    shape.fill(tint.opacity(0.16))
                                }
                            }
                        }
                    }
                    .shadow(color: Color.black.opacity(shadowOpacity), radius: 10, x: 0, y: 4)
                }
                .overlay {
                    shape.strokeBorder(C.cardHairline, lineWidth: 0.6)
                }
        }
    }
}

/// Search field surface: Crisp capsule on iOS 26/27; classic 12pt rounded field on iOS 15–25.
/// Adapts seamlessly to Light & Dark Mode with zero live backdrop shader overhead.
private struct AdaptiveSearchFieldModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .background(C.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.6))
        } else {
            content
                .background(
                    C.surface,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                )
        }
    }
}

/// Input/Picker button chrome (DateRangeBar, Alarm/Monitoring dropdowns):
/// Lightweight adaptive surface (zero backdrop refraction pass inside content areas).
private struct AdaptiveInputControlModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let shape: S
    let legacyCornerRadius: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .background(C.surface, in: shape)
                .overlay(shape.strokeBorder(C.cardHairline, lineWidth: 0.6))
        } else {
            let rounded = RoundedRectangle(cornerRadius: legacyCornerRadius, style: .continuous)
            content
                .background {
                    if colorScheme == .dark {
                        rounded.fill(C.surface)
                    } else {
                        rounded
                            .fill(C.surface)
                            .shadow(color: Color.black.opacity(0.03), radius: 2, x: 0, y: 1)
                    }
                }
                .overlay {
                    rounded.strokeBorder(C.cardHairline, lineWidth: 0.65)
                }
        }
    }
}

/// Media overlay controls (live camera HUDs):
/// iOS 26/27 uses Apple's dark frosted `.regular` Liquid Glass (clean diffusion without harsh wavy distortion over high-contrast CCTV lines);
/// iOS 15–25 uses authentic dark frosted AVPlayer glass.
private struct LiquidGlassMediaModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let tint: Color?
    let interactive: Bool
    let fallbackFill: Color

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let base: Glass = .regular
            let tinted: Glass = tint.map { base.tint($0) } ?? base
            let configured: Glass = interactive ? tinted.interactive() : tinted
            content
                .glassEffect(configured, in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            content
                .background {
                    if reduceTransparency {
                        shape.fill(fallbackFill.opacity(0.92))
                    } else {
                        ZStack {
                            shape.fill(.ultraThinMaterial)
                                .environment(\.colorScheme, .dark)
                            shape.fill(fallbackFill)
                        }
                    }
                }
                .overlay {
                    shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.55)
                }
        }
    }
}

/// Controls over vivid brand blue headers / Login gradient:
/// iOS 26/27 renders optical `.clear` Liquid Glass; iOS 15–25 renders crisp classic translucent frosting.
private struct LiquidGlassVividHeaderModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let interactive: Bool
    let fillOpacity: Double

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let base: Glass = .clear
            let configured: Glass = interactive ? base.interactive() : base
            content
                .glassEffect(configured, in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            content
                .background {
                    shape.fill(Color.white.opacity(reduceTransparency ? max(fillOpacity, 0.22) : fillOpacity))
                }
                .overlay {
                    shape.strokeBorder(Color.white.opacity(0.28), lineWidth: 0.7)
                }
        }
    }
}

/// Interactive filter / preset pill chip inside scrollable content areas.
/// Uses crisp lightweight capsule fills (never live backdrop `.glassEffect` inside scroll rows)
/// so horizontal chip bars stay locked at 120fps on iOS 26/27 and iOS 15–25 alike.
private struct LiquidGlassChipModifier: ViewModifier {
    let selected: Bool
    let tint: Color

    func body(content: Content) -> some View {
        content
            .background(selected ? tint : C.surface, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    selected ? Color.clear : C.cardHairline,
                    lineWidth: 0.65
                )
            }
    }
}

/// Header pill button:
/// - iOS 26/27: Optical `.clear` Liquid Glass capsule.
/// - iOS 15–25: Classic frameless native iOS bar button text by default, or subtle translucent pill for dropdown switchers.
struct HeaderGlassPill<Content: View>: View {
    var interactive: Bool = true
    var subtlePillOnLegacy: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            content()
                .liquidGlassVividHeader(in: Capsule(), interactive: interactive, fillOpacity: 0.16)
        } else if subtlePillOnLegacy {
            content()
                .background(Color.white.opacity(0.15), in: Capsule())
        } else {
            content()
        }
    }
}

/// Header back/icon button:
/// - iOS 26/27: 36pt circular optical Liquid Glass lens inside a 44×44 touch target.
/// - iOS 15–25: Crisp frameless native iOS chevron/icon button (44×44 touch target, tactile press).
struct HeaderGlassCircleButton: View {
    let systemName: String
    let accessibilityLabel: String
    var fontSize: CGFloat = 16
    var hitWidth: CGFloat = 44
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            if #available(iOS 26.0, *) {
                Image(systemName: systemName)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .liquidGlassVividHeader(in: Circle(), interactive: true, fillOpacity: 0.16)
                    .frame(width: hitWidth, height: 44)
                    .contentShape(Rectangle())
            } else {
                Image(systemName: systemName)
                    .font(.system(size: fontSize + 1.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: hitWidth, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
        .accessibilityLabel(accessibilityLabel)
    }
}

extension View {
    /// Floating Liquid Glass chrome on iOS 26/27; native frosted material on iOS 15–25.
    func liquidGlassChrome<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        clear: Bool = false,
        shadowOpacity: Double = 0.10
    ) -> some View {
        modifier(LiquidGlassChromeModifier(
            shape: shape,
            tint: tint,
            interactive: interactive,
            clear: clear,
            shadowOpacity: shadowOpacity
        ))
    }

    /// Capsule Liquid Glass search field on iOS 26/27; crisp classic iOS 15–25 rounded white search field.
    func adaptiveSearchField() -> some View {
        modifier(AdaptiveSearchFieldModifier())
    }

    /// Interactive Liquid Glass input/picker on iOS 26/27; classic crisp iOS 15–25 white bordered input button.
    func adaptiveInputControl<S: InsettableShape>(in shape: S, legacyCornerRadius: CGFloat = 10) -> some View {
        modifier(AdaptiveInputControlModifier(shape: shape, legacyCornerRadius: legacyCornerRadius))
    }

    /// Frosted dark Liquid Glass over dark/variable media on iOS 26/27; authentic dark frosted AVPlayer glass on iOS 15–25.
    func liquidGlassMedia<S: InsettableShape>(
        in shape: S,
        tint: Color? = Color.black.opacity(0.24),
        interactive: Bool = true,
        fallbackFill: Color = Color.black.opacity(0.46)
    ) -> some View {
        modifier(LiquidGlassMediaModifier(
            shape: shape,
            tint: tint,
            interactive: interactive,
            fallbackFill: fallbackFill
        ))
    }

    /// Crystal clear Liquid Glass over vivid blue headers / login gradients on iOS 26/27;
    /// clean translucent frosting on iOS 15–25.
    func liquidGlassVividHeader<S: InsettableShape>(
        in shape: S,
        interactive: Bool = true,
        fillOpacity: Double = 0.15
    ) -> some View {
        modifier(LiquidGlassVividHeaderModifier(
            shape: shape,
            interactive: interactive,
            fillOpacity: fillOpacity
        ))
    }

    /// Interactive Liquid Glass chip on iOS 26/27; crisp classic flat/bordered capsule chip on iOS 15–25.
    func liquidGlassChip(selected: Bool, tint: Color = C.bar) -> some View {
        modifier(LiquidGlassChipModifier(selected: selected, tint: tint))
    }

    /// Hardware-accelerated elevated content card: adapts cleanly to Light & Dark Mode
    /// and shadows ONLY the primitive rounded-rect fill inside `.background` (zero offscreen compositing).
    func elevatedCard(
        fill: Color = C.surface,
        cornerRadius: CGFloat = 14,
        borderColor: Color = C.cardHairline,
        borderWidth: CGFloat = 0.6,
        shadowOpacity: Double = 0.04,
        shadowRadius: CGFloat = 6,
        shadowY: CGFloat = 2
    ) -> some View {
        modifier(ElevatedCardModifier(
            fill: fill,
            cornerRadius: cornerRadius,
            borderColor: borderColor,
            borderWidth: borderWidth,
            shadowOpacity: shadowOpacity,
            shadowRadius: shadowRadius,
            shadowY: shadowY
        ))
    }

    /// Hides the native `TabView` tab bar on pushed detail destinations (iOS 16–27).
    @ViewBuilder
    func hideTabBar() -> some View {
        if #available(iOS 18.0, *) {
            toolbarVisibility(.hidden, for: .tabBar)
        } else if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .tabBar)
        } else {
            self
        }
    }

    /// Explicitly marks root tab views as showing the native `TabView` tab bar (prevents iOS 18–27 Liquid Glass TabBar pop-back flicker/stuck-hidden bugs).
    @ViewBuilder
    func showTabBar() -> some View {
        if #available(iOS 18.0, *) {
            toolbarVisibility(.visible, for: .tabBar)
        } else if #available(iOS 16.0, *) {
            toolbar(.visible, for: .tabBar)
        } else {
            self
        }
    }

    /// Consistently hides the system navigation bar using modern toolbar API on iOS 16–27 (avoids mixing deprecated `.navigationBarHidden(true)` with `.toolbarVisibility` on iOS 26/27).
    @ViewBuilder
    func hideSystemNavBar() -> some View {
        if #available(iOS 18.0, *) {
            toolbarVisibility(.hidden, for: .navigationBar)
        } else if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .navigationBar)
        } else {
            navigationBarHidden(true)
        }
    }

    /// Hides the default opaque `List`/`Form` backdrop on iOS 16+ so custom grouped gray backgrounds show cleanly.
    @ViewBuilder
    func hideScrollBackground() -> some View {
        if #available(iOS 16.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    /// Applies Apple's iOS 26+ soft scroll-edge transition so scrolling content flows smoothly behind floating glass chrome.
    @ViewBuilder
    func softScrollEdges(_ edges: Edge.Set = .vertical) -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }

    /// Applies Apple's native `.glass` / `.glassProminent` button style on iOS 26/27 and bordered fallback on iOS 15–25.
    @ViewBuilder
    func adaptiveGlassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                if let tint {
                    buttonStyle(.glassProminent).tint(tint)
                } else {
                    buttonStyle(.glassProminent)
                }
            } else {
                if let tint {
                    buttonStyle(.glass).tint(tint)
                } else {
                    buttonStyle(.glass)
                }
            }
        } else {
            if prominent {
                if let tint {
                    buttonStyle(.borderedProminent).tint(tint)
                } else {
                    buttonStyle(.borderedProminent)
                }
            } else {
                if let tint {
                    buttonStyle(.bordered).tint(tint)
                } else {
                    buttonStyle(.bordered)
                }
            }
        }
    }
}
