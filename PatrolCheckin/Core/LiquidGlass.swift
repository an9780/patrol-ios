import QuickLook
import SwiftUI
import UIKit

// MARK: - Dual-Generation Native iOS Design System
// - iOS 26 / iOS 27: Genuine Apple Liquid Glass (`.glassEffect`, `GlassEffectContainer`, `.scrollEdgeEffectStyle(.soft)`, `.buttonStyle(.glass)`).
// - iOS 15 – 25: Authentic classic Apple iOS 15–18 design language (docked frosted bars, frameless bar buttons,
//   crisp rounded search inputs, classic gray-track segmented controls, subtle hairline borders, tactile press).

/// Central iOS generation switch:
/// - Release builds compile purely to `#available(iOS 26.0, *)` with zero overhead.
/// - Debug UI tests can pass `--legacy-ios-ui-preview` to force the exact iOS 15–18 `#else`
///   rendering paths on an iOS 26 simulator so legacy chrome can be visually inspected pixel-for-pixel.
enum AppDesignSystem {
    #if DEBUG
    static let forceLegacyChrome: Bool = ProcessInfo.processInfo.arguments.contains("--legacy-ios-ui-preview")
    #endif

    static var usesLiquidGlass: Bool {
        #if DEBUG
        if forceLegacyChrome { return false }
        #endif
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// True on real iOS 15 (where UISegmentedControl & Menu have layout bugs) AND in `--legacy-ios-ui-preview`
    /// debug runs so CI visually verifies the exact iOS 15 segmented-bar & compose-button fallback views.
    static var usesLegacyIOS15Fallbacks: Bool {
        #if DEBUG
        if forceLegacyChrome { return true }
        #endif
        if #available(iOS 16.0, *) { return false }
        return true
    }
}

/// Coordinates adjacent Liquid Glass controls on iOS 26+ so their edges fluidly blend and share one lensing pass.
/// Zero-overhead pass-through container on iOS 15–25.
struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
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
/// Respects `accessibilityReduceMotion` and disabled state across all iOS versions.
struct AdaptivePressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    var pressedScale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            configuration.label
        } else {
            let pressed = configuration.isPressed && isEnabled
            configuration.label
                .scaleEffect(pressed && !reduceMotion ? pressedScale : 1.0)
                .opacity(pressed ? 0.84 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: pressed)
        }
    }
}

/// Hardware-accelerated elevated content card:
/// - Light Mode: crisp surface + primitive path shadow + subtle hairline border.
/// - Dark Mode: skips invisible black drop-shadows on flat list cards while keeping subtle depth on floating modal cards (`shadowRadius >= 16`).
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
                    if shadowRadius >= 16 {
                        shape
                            .fill(fill)
                            .shadow(color: Color.black.opacity(min(0.45, shadowOpacity * 1.8)), radius: shadowRadius, x: 0, y: shadowY)
                    } else {
                        shape.fill(fill)
                    }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    var pressedScale: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? pressedScale : 1.0)
            .opacity(pressed ? 0.86 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
    }
}

/// Floating Liquid Glass chrome on iOS 26/27; crisp native Apple material surface on iOS 15–25.
private struct LiquidGlassChromeModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let tint: Color?
    let interactive: Bool
    let clear: Bool
    let shadowOpacity: Double

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            let base: Glass = {
                if reduceTransparency {
                    return Glass.regular.tint(isDark ? Color(white: 0.16) : Color(white: 0.96))
                }
                return clear ? .clear : .regular
            }()
            let tinted: Glass = reduceTransparency ? base : (tint.map { base.tint($0) } ?? base)
            let configured: Glass = (interactive && isEnabled) ? tinted.interactive() : tinted
            content
                .glassEffect(configured, in: shape)
        } else {
            let resolvedSurface: Color = isDark ? Color(hex: 0x1E1F24) : .white
            content
                .background {
                    Group {
                        if reduceTransparency {
                            ZStack {
                                shape.fill(resolvedSurface)
                                if let tint {
                                    shape.fill(tint.opacity(0.28))
                                }
                            }
                        } else {
                            ZStack {
                                if clear {
                                    shape.fill(.ultraThinMaterial)
                                } else {
                                    shape.fill(.regularMaterial)
                                }
                                shape.fill(resolvedSurface.opacity(clear ? 0.10 : (isDark ? 0.24 : 0.18)))
                                if let tint {
                                    shape.fill(tint.opacity(0.32))
                                }
                            }
                        }
                    }
                    .shadow(
                        color: Color.black.opacity(isDark ? min(0.34, shadowOpacity * 2.2) : shadowOpacity),
                        radius: isDark ? 12 : 10,
                        x: 0,
                        y: 4
                    )
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [Color.white.opacity(0.20), Color.white.opacity(0.08)]
                                : [Color.white.opacity(0.75), Color.black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                }
        }
    }
}

/// Search field surface: Crisp capsule across iOS 15–27 with refined hairline border & Light Mode lift.
/// Adapts seamlessly to Light & Dark Mode with zero live backdrop shader overhead.
private struct AdaptiveSearchFieldModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            content
                .background(C.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(C.controlBorder, lineWidth: 0.7))
        } else {
            let shape = Capsule()
            content
                .background {
                    if colorScheme == .dark {
                        shape.fill(C.surface)
                    } else {
                        shape
                            .fill(C.surface)
                            .shadow(color: Color.black.opacity(0.035), radius: 4, x: 0, y: 1.5)
                    }
                }
                .overlay {
                    shape.strokeBorder(C.cardHairline, lineWidth: 0.75)
                }
        }
    }
}

/// Input/Picker button chrome (DateRangeBar, Alarm/Monitoring dropdowns):
/// Lightweight adaptive surface honoring caller shape across iOS 15–27 with crisp Light/Dark borders.
private struct AdaptiveInputControlModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let shape: S
    let legacyCornerRadius: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            content
                .background(C.surface, in: shape)
                .overlay(shape.strokeBorder(C.controlBorder, lineWidth: 0.7))
        } else {
            content
                .background {
                    if colorScheme == .dark {
                        shape.fill(C.surface)
                    } else {
                        shape
                            .fill(C.surface)
                            .shadow(color: Color.black.opacity(0.035), radius: 3.5, x: 0, y: 1.5)
                    }
                }
                .overlay {
                    shape.strokeBorder(C.cardHairline, lineWidth: 0.75)
                }
                .contentShape(shape)
        }
    }
}

/// Media overlay controls (live camera HUDs):
/// iOS 26/27 uses Apple's dark frosted `.regular` Liquid Glass (clean diffusion without harsh wavy distortion over high-contrast CCTV lines);
/// iOS 15–25 uses authentic dark frosted AVPlayer glass with proper Reduce Transparency opaque compositing.
private struct LiquidGlassMediaModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let tint: Color?
    let interactive: Bool
    let fallbackFill: Color?

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            let resolvedTint: Color = tint ?? Color.black.opacity(0.55)
            let tinted: Glass = reduceTransparency
                ? Glass.regular.tint(tint ?? Color(white: 0.14))
                : Glass.regular.tint(resolvedTint)
            let configured: Glass = (interactive && isEnabled) ? tinted.interactive() : tinted
            content
                .glassEffect(configured, in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            let resolvedFill = fallbackFill ?? Color.black.opacity(0.56)
            content
                .background {
                    if reduceTransparency {
                        ZStack {
                            shape.fill(Color(white: 0.13))
                            if let fallbackFill {
                                shape.fill(fallbackFill)
                            } else if let tint {
                                shape.fill(tint.opacity(0.32))
                            }
                        }
                    } else {
                        ZStack {
                            shape.fill(.ultraThinMaterial)
                                .environment(\.colorScheme, .dark)
                            shape.fill(resolvedFill)
                            if fallbackFill == nil, let tint {
                                shape.fill(tint.opacity(0.28))
                            }
                        }
                    }
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(reduceTransparency ? 0.34 : 0.26),
                                Color.white.opacity(0.08)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                }
                .environment(\.colorScheme, .dark)
        }
    }
}

/// Controls over vivid brand blue headers / Login gradient:
/// Uses a zero-flicker static translucent specular glass surface across ALL iOS versions (15–27)
/// so NavigationStack push/pop transitions over static blue headers NEVER trigger iOS 26 live
/// `.glassEffect(.clear)` backdrop re-sampling cyan/white flashes.
private struct LiquidGlassVividHeaderModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let interactive: Bool
    let fillOpacity: Double
    let forceVividBackdrop: Bool
    let applyDarkSchemeToContent: Bool

    func body(content: Content) -> some View {
        let isDarkHeader = colorScheme == .dark && !forceVividBackdrop
        let baseFill = isDarkHeader ? min(fillOpacity, 0.12) : fillOpacity
        let topStroke = reduceTransparency ? 0.45 : (isDarkHeader ? 0.22 : 0.36)
        let bottomStroke = reduceTransparency ? 0.30 : (isDarkHeader ? 0.08 : 0.14)
        let styled = content
            .background {
                if reduceTransparency {
                    shape.fill(isDarkHeader ? Color(white: 0.22) : Color(hex: 0x1642B8))
                } else {
                    shape.fill(Color.white.opacity(baseFill))
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(topStroke),
                            Color.white.opacity(bottomStroke)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            }
        if applyDarkSchemeToContent {
            styled.environment(\.colorScheme, .dark)
        } else {
            styled
        }
    }
}

/// Lightweight translucent input field surface for scrolling forms over vivid brand gradients (e.g. LoginView).
/// Avoids live backdrop glass refraction inside scrolling content while maintaining crisp contrast & Reduce Transparency support.
private struct AdaptiveVividInputFieldModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let fillOpacity: Double

    func body(content: Content) -> some View {
        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(hex: 0x12398A))
                } else {
                    shape.fill(Color.white.opacity(fillOpacity))
                }
            }
            .overlay {
                shape.strokeBorder(
                    Color.white.opacity(reduceTransparency ? 0.48 : 0.28),
                    lineWidth: 0.75
                )
            }
            .environment(\.colorScheme, .dark)
    }
}

/// Interactive filter / preset pill chip inside scrollable content areas.
/// Uses crisp lightweight capsule fills (never live backdrop `.glassEffect` inside scroll rows)
/// so horizontal chip bars stay locked at 120fps on iOS 26/27 and iOS 15–25 alike.
private struct LiquidGlassChipModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let selected: Bool
    let tint: Color
    let unselectedFill: Color

    func body(content: Content) -> some View {
        content
            .background(
                selected ? tint.opacity(colorScheme == .dark ? 0.24 : 0.12) : unselectedFill,
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    selected
                        ? tint.opacity(colorScheme == .dark ? 0.56 : 0.42)
                        : C.controlBorder,
                    lineWidth: (selected && differentiateWithoutColor) ? 1.5 : (selected ? 0.9 : 0.7)
                )
            }
    }
}

/// Header pill button:
/// Unified crisp translucent specular glass capsule across ALL iOS versions (15–27) with zero flicker.
struct HeaderGlassPill<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    var interactive: Bool = true
    var subtlePillOnLegacy: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(minHeight: 32)
            .liquidGlassVividHeader(
                in: Capsule(),
                interactive: interactive && isEnabled,
                fillOpacity: subtlePillOnLegacy ? 0.12 : 0.16
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1.0 : 0.44)
    }
}

/// Header back/icon button:
/// Unified 36pt circular translucent specular glass button inside a 44×44 touch target across ALL iOS versions (15–27).
struct HeaderGlassCircleButton: View {
    @Environment(\.isEnabled) private var isEnabled
    let systemName: String
    let accessibilityLabel: String
    var fontSize: CGFloat = 16
    var hitWidth: CGFloat = 44
    var forceVividBackdrop: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .liquidGlassVividHeader(
                    in: Circle(),
                    interactive: isEnabled,
                    fillOpacity: 0.16,
                    forceVividBackdrop: forceVividBackdrop
                )
                .frame(width: hitWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
        .opacity(isEnabled ? 1.0 : 0.42)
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

    /// Crisp capsule search field on iOS 26/27; classic iOS 15–25 rounded surface search field (zero live glass inside scroll areas).
    func adaptiveSearchField() -> some View {
        modifier(AdaptiveSearchFieldModifier())
    }

    /// Lightweight adaptive surface for input/picker buttons (DateRangeBar, Alarm/Monitoring dropdowns).
    func adaptiveInputControl<S: InsettableShape>(in shape: S, legacyCornerRadius: CGFloat = 10) -> some View {
        modifier(AdaptiveInputControlModifier(shape: shape, legacyCornerRadius: legacyCornerRadius))
    }

    /// Static translucent input field surface for scrolling form inputs over vivid brand gradients (e.g. LoginView).
    func adaptiveVividInputField<S: InsettableShape>(in shape: S, fillOpacity: Double = 0.15) -> some View {
        modifier(AdaptiveVividInputFieldModifier(shape: shape, fillOpacity: fillOpacity))
    }

    /// Frosted dark Liquid Glass over dark/variable media on iOS 26/27; authentic dark frosted AVPlayer glass on iOS 15–25.
    func liquidGlassMedia<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = true,
        fallbackFill: Color? = nil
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
        fillOpacity: Double = 0.15,
        forceVividBackdrop: Bool = false,
        applyDarkSchemeToContent: Bool = true
    ) -> some View {
        modifier(LiquidGlassVividHeaderModifier(
            shape: shape,
            interactive: interactive,
            fillOpacity: fillOpacity,
            forceVividBackdrop: forceVividBackdrop,
            applyDarkSchemeToContent: applyDarkSchemeToContent
        ))
    }

    /// Reusable bottom fade scrim under iOS 26+ floating glass action bars (respects Reduce Transparency).
    func floatingBottomFadeScrim() -> some View {
        modifier(FloatingBottomFadeScrimModifier())
    }

    /// Crisp lightweight capsule filter chip (zero live backdrop refraction inside scroll views for locked 120fps).
    func liquidGlassChip(selected: Bool, tint: Color = C.barAccent, unselectedFill: Color = C.surface) -> some View {
        modifier(LiquidGlassChipModifier(selected: selected, tint: tint, unselectedFill: unselectedFill))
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

    /// Retained as a safe no-op: `MainTabView` places `NavigationStack` outside `TabView` (WeChat architecture),
    /// so pushed views organically slide over the root `UITabBarController` without triggering iOS 18–26
    /// `.toolbarVisibility(.hidden, for: .tabBar)` delayed pop-in glitches.
    func hideTabBar() -> some View {
        self
    }

    /// Consistently hides the system navigation bar using modern toolbar API on iOS 16–27
    /// and collapses the UINavigationBar completely on iOS 15 (eliminating the blank large-title top gap).
    @ViewBuilder
    func hideSystemNavBar() -> some View {
        if #available(iOS 18.0, *) {
            toolbarVisibility(.hidden, for: .navigationBar)
        } else if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .navigationBar)
        } else {
            navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarHidden(true)
                .background(
                    LegacyNavBarHider()
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
        }
    }

    /// Hides the default opaque `List`/`Form` backdrop on iOS 15–27 so custom grouped gray backgrounds show cleanly.
    @ViewBuilder
    func hideScrollBackground() -> some View {
        if #available(iOS 16.0, *) {
            scrollContentBackground(.hidden)
        } else {
            background(
                LegacyScrollBackgroundClearer()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
        }
    }

    /// Applies Apple's iOS 26+ soft scroll-edge transition so scrolling content flows smoothly behind floating glass chrome.
    @ViewBuilder
    func softScrollEdges(_ edges: Edge.Set = .vertical) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }

    /// Marks a button or card as the morph origin for an iOS 18+/26 Liquid Glass zoom sheet transition;
    /// applies explicit clip geometry and clear backdrop so UIKit never flashes rectangular shadow artifacts.
    @ViewBuilder
    func adaptiveZoomTransitionSource<ID: Hashable>(
        id: ID,
        in namespace: Namespace.ID,
        isCircle: Bool = false,
        cornerRadius: CGFloat = 14
    ) -> some View {
        if #available(iOS 18.0, *) {
            if isCircle {
                matchedTransitionSource(id: id, in: namespace) { config in
                    config
                        .clipShape(Circle())
                        .background(.clear)
                }
            } else {
                matchedTransitionSource(id: id, in: namespace) { config in
                    config
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .background(.clear)
                }
            }
        } else {
            self
        }
    }

    /// Presents a sheet using iOS 18+/26 Liquid Glass zoom morphing with opaque `C.bg` background
    /// (avoiding per-frame translucent recomposition and mid-zoom drag indicator pop-in);
    /// gracefully falls back to smooth native slide presentation on iOS 15–17.
    @ViewBuilder
    func adaptiveZoomSheetTransition<ID: Hashable>(sourceID: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            navigationTransition(.zoom(sourceID: sourceID, in: namespace))
                .presentationBackground(C.bg)
                .presentationDragIndicator(.hidden)
        } else if #available(iOS 16.0, *) {
            presentationDragIndicator(.visible)
        } else {
            self
        }
    }

    /// Smooth rolling numeric counter transition on iOS 16+; safe no-op on iOS 15.
    @ViewBuilder
    func adaptiveNumericTransition() -> some View {
        if #available(iOS 16.0, *) {
            contentTransition(.numericText())
        } else {
            self
        }
    }

    /// Applies Apple's native `.glass` / `.glassProminent` button style on iOS 26/27 and bordered fallback on iOS 15–25.
    @ViewBuilder
    func adaptiveGlassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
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

// MARK: - Dual-Generation Work-Order Submit Controls

/// Primary submit button tailored to each iOS generation:
/// - iOS 26 / iOS 27: Pure translucent optical Liquid Glass capsule (`.glassEffect(.regular[.interactive()], in: Capsule())`)
///   with real optical refraction, crisp specular rim, brand-blue foreground in Light Mode and luminous white in Dark Mode.
/// - iOS 15 – 25: Polished classic native Apple rounded primary button (subtle brand depth gradient,
///   crisp inner top sheen, soft Light Mode lift shadow, refined disabled state, tactile spring press).
struct AdaptiveSubmitButton: View {
    @Environment(\.isEnabled) private var envEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let title: String
    var busy: Bool = false
    var busyTitle: String? = "提交中…"
    var disabled: Bool = false
    var height: CGFloat = 50
    var legacyHeight: CGFloat? = nil
    var font: Font = .headline
    var fullWidth: Bool = true
    var minWidth: CGFloat? = nil
    var horizontalPadding: CGFloat = 16
    var legacyCornerRadius: CGFloat = 12
    var legacyCapsule: Bool = false
    var tint: Color = C.bar
    var action: () -> Void

    private var effectiveEnabled: Bool { envEnabled && !disabled }
    private var isInteractive: Bool { effectiveEnabled && !busy }

    private var displayTitle: String {
        if busy {
            if title.hasSuffix("…") || title.hasSuffix("...") {
                return title
            }
            if let busyTitle, !busyTitle.isEmpty {
                return busyTitle
            }
        }
        return title
    }

    var body: some View {
        Button(action: action) {
            if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
                let isDark = colorScheme == .dark
                let fg: Color = {
                    if isDark {
                        return busy
                            ? Color.white.opacity(0.92)
                            : (effectiveEnabled ? Color.white : Color.white.opacity(0.56))
                    } else {
                        return busy
                            ? tint.opacity(0.88)
                            : (effectiveEnabled ? tint : C.sub)
                    }
                }()
                let spinnerTint: Color = isDark ? .white : tint
                let glassBase: Glass = {
                    if reduceTransparency {
                        return (effectiveEnabled || busy)
                            ? Glass.regular.tint(tint.opacity(isDark ? 0.78 : 0.88))
                            : Glass.regular.tint(isDark ? Color(white: 0.22) : Color(white: 0.88))
                    }
                    return (effectiveEnabled || busy)
                        ? Glass.regular.tint(tint.opacity(isDark ? 0.34 : 0.16))
                        : Glass.regular
                }()
                let resolvedFg: Color = (reduceTransparency && (effectiveEnabled || busy)) ? .white : fg
                let resolvedSpinnerTint: Color = (reduceTransparency && (effectiveEnabled || busy)) ? .white : spinnerTint
                let glass: Glass = isInteractive ? glassBase.interactive() : glassBase

                HStack(spacing: 8) {
                    if busy {
                        ProgressView()
                            .tint(resolvedSpinnerTint)
                            .scaleEffect(height <= 38 ? 0.76 : 0.90)
                    }
                    Text(displayTitle)
                        .font(font)
                        .lineLimit(1)
                        .minimumScaleFactor(0.80)
                }
                .foregroundStyle(resolvedFg)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, height <= 38 ? 6 : 10)
                .frame(minWidth: minWidth, maxWidth: fullWidth ? .infinity : nil, minHeight: height)
                .contentShape(Capsule())
                .glassEffect(glass, in: Capsule())
                .frame(minHeight: max(44, height))
                .contentShape(Capsule())
            } else {
                let resolvedHeight = legacyHeight ?? (height >= 44 ? max(44, height - 2) : max(36, height - 2))
                let labelColor: Color = (effectiveEnabled || busy)
                    ? .white
                    : (colorScheme == .dark ? Color.white.opacity(0.56) : Color(hex: 0x4B5563))

                HStack(spacing: 8) {
                    if busy {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(resolvedHeight <= 38 ? 0.76 : 0.88)
                    }
                    Text(displayTitle)
                        .font(font)
                        .lineLimit(1)
                        .minimumScaleFactor(0.80)
                }
                .foregroundStyle(labelColor)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, resolvedHeight <= 38 ? 6 : 10)
                .frame(minWidth: minWidth, maxWidth: fullWidth ? .infinity : nil, minHeight: resolvedHeight)
                .background {
                    legacyButtonBackground
                }
                .overlay {
                    legacyButtonBorder
                }
                .contentShape(
                    RoundedRectangle(
                        cornerRadius: legacyCapsule ? resolvedHeight / 2 : legacyCornerRadius,
                        style: .continuous
                    )
                )
                .frame(minHeight: max(44, resolvedHeight))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.97))
        .disabled(!isInteractive)
    }

    @ViewBuilder
    private var legacyButtonBackground: some View {
        let activeFill = LinearGradient(
            colors: [tint, tint.opacity(colorScheme == .dark ? 0.90 : 0.93)],
            startPoint: .top,
            endPoint: .bottom
        )
        // Opaque high-contrast disabled/busy fills prevent scrolled content bleed-through over frosted iOS 15–18 footers.
        let disabledFill: Color = colorScheme == .dark
            ? Color(hex: 0x2C2C2E)
            : Color(hex: 0xE5E7EB)
        let busyFill: Color = colorScheme == .dark
            ? Color(hex: 0x1E3A8A)
            : tint.opacity(0.92)

        if legacyCapsule {
            if busy {
                Capsule().fill(busyFill)
            } else if effectiveEnabled {
                if colorScheme == .dark {
                    Capsule().fill(activeFill)
                } else {
                    Capsule()
                        .fill(activeFill)
                        .shadow(color: tint.opacity(0.24), radius: 6, x: 0, y: 2.5)
                }
            } else {
                Capsule().fill(disabledFill)
            }
        } else {
            let shape = RoundedRectangle(cornerRadius: legacyCornerRadius, style: .continuous)
            if busy {
                shape.fill(busyFill)
            } else if effectiveEnabled {
                if colorScheme == .dark {
                    shape.fill(activeFill)
                } else {
                    shape
                        .fill(activeFill)
                        .shadow(color: tint.opacity(0.24), radius: 6, x: 0, y: 3)
                }
            } else {
                shape.fill(disabledFill)
            }
        }
    }

    @ViewBuilder
    private var legacyButtonBorder: some View {
        if effectiveEnabled || busy {
            let sheen = LinearGradient(
                colors: [
                    Color.white.opacity(colorScheme == .dark ? 0.20 : 0.30),
                    Color.white.opacity(0.04)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            if legacyCapsule {
                Capsule().strokeBorder(sheen, lineWidth: 0.6)
            } else {
                RoundedRectangle(cornerRadius: legacyCornerRadius, style: .continuous)
                    .strokeBorder(sheen, lineWidth: 0.6)
            }
        } else {
            if legacyCapsule {
                Capsule().strokeBorder(C.cardHairline, lineWidth: 0.5)
            } else {
                RoundedRectangle(cornerRadius: legacyCornerRadius, style: .continuous)
                    .strokeBorder(C.cardHairline, lineWidth: 0.5)
            }
        }
    }
}

private struct FloatingBottomFadeScrimModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background(alignment: .bottom) {
            if reduceTransparency {
                C.bg
                    .overlay(alignment: .top) {
                        Rectangle().fill(C.line).frame(height: 0.5)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)
            } else {
                LinearGradient(
                    stops: [
                        .init(color: C.bg.opacity(0), location: 0),
                        .init(color: C.bg.opacity(colorScheme == .dark ? 0.90 : 0.84), location: 0.34),
                        .init(color: C.bg, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            }
        }
    }
}

/// Shared keyboard visibility tracker: selector-based observers avoid Swift Concurrency
/// `MainActor.assumeIsolated` SIGTRAP on iOS 15–16 and convert screen coordinates cleanly.
@MainActor
final class KeyboardVisibilityObserver: NSObject, ObservableObject {
    static let shared = KeyboardVisibilityObserver()
    @Published private(set) var isVisible = false

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleWillShow(_:)), name: UIResponder.keyboardWillShowNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    @objc nonisolated private func handleWillShow(_ note: Notification) {
        dispatchKeyboard(note, defaultVisible: true)
    }

    @objc nonisolated private func handleWillHide(_ note: Notification) {
        dispatchKeyboard(note, defaultVisible: false)
    }

    @objc nonisolated private func handleWillChangeFrame(_ note: Notification) {
        dispatchKeyboard(note, defaultVisible: nil)
    }

    nonisolated private func dispatchKeyboard(_ note: Notification, defaultVisible: Bool?) {
        let userInfo = note.userInfo
        let endFrame = userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        let duration = userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double
        // Always hop asynchronously to MainActor instead of calling `MainActor.assumeIsolated`,
        // which triggers EXC_BREAKPOINT (SIGTRAP) on iOS 15–16 UIKit NotificationCenter callbacks.
        Task { @MainActor [weak self] in
            self?.handleKeyboard(endFrame: endFrame, duration: duration, defaultVisible: defaultVisible)
        }
    }

    private func handleKeyboard(endFrame: CGRect?, duration: Double?, defaultVisible: Bool?) {
        let nextVisible: Bool
        if let endFrame,
           let window = UIApplication.shared.connectedScenes
               .compactMap({ $0 as? UIWindowScene })
               .flatMap({ $0.windows })
               .first(where: { $0.isKeyWindow }) {
            let localFrame = window.convert(endFrame, from: window.screen.coordinateSpace)
            let intersection = window.bounds.intersection(localFrame)
            nextVisible = !intersection.isNull && intersection.height > 60
        } else if let defaultVisible {
            nextVisible = defaultVisible
        } else {
            return
        }
        guard isVisible != nextVisible else { return }
        if UIAccessibility.isReduceMotionEnabled {
            isVisible = nextVisible
        } else {
            let resolvedDuration = duration ?? 0.22
            withAnimation(.easeOut(duration: max(0.12, min(0.32, resolvedDuration)))) {
                isVisible = nextVisible
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

/// Dual-generation bottom submit bar for all work-order and form screens:
/// - iOS 26 / iOS 27: Floating optical Liquid Glass submit capsule over a subtle bottom `C.bg` fade scrim
///   (eliminates Dark Mode bleed-through behind floating glass) + keyboard-compact spacing.
/// - iOS 15 – 25: Classic docked frosted native footer with crisp 0.5pt hairline divider,
///   in-footer error/hint text, and polished rounded primary submit button.
struct WorkOrderSubmitBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var keyboard = KeyboardVisibilityObserver.shared

    let title: String
    var busy: Bool = false
    var busyTitle: String? = "提交中…"
    var disabled: Bool = false
    var notice: String? = nil
    var noticeIsError: Bool = true
    var noticeActionTitle: String? = nil
    var noticeAction: (() -> Void)? = nil
    var action: () -> Void

    private var trimmedNotice: String? {
        guard let notice else { return nil }
        let cleaned = notice.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private var isCompactBar: Bool {
        keyboard.isVisible || verticalSizeClass == .compact
    }

    private var shouldShowNoticeBanner: Bool {
        if noticeActionTitle != nil && noticeAction != nil { return true }
        guard trimmedNotice != nil else { return false }
        // 键盘弹出时隐藏非错误的常规填表提示，避免在小屏 iPhone SE 上把表单压缩到 <170pt
        if keyboard.isVisible && !noticeIsError { return false }
        return true
    }

    var body: some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            AdaptiveGlassContainer(spacing: isCompactBar ? 6 : 8) {
                VStack(spacing: isCompactBar ? 6 : 8) {
                    if shouldShowNoticeBanner {
                        VStack(spacing: 4) {
                            if let message = trimmedNotice {
                                HStack(alignment: .firstTextBaseline, spacing: 5) {
                                    if noticeIsError {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(C.dangerRed)
                                            .accessibilityHidden(true)
                                    }
                                    Text(message)
                                        .font(.footnote.weight(noticeIsError ? .medium : .regular))
                                        .foregroundStyle(noticeIsError ? C.dangerRed : Color.secondary)
                                        .multilineTextAlignment(.center)
                                        .lineLimit(isCompactBar ? 2 : 3)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            if let noticeActionTitle, let noticeAction {
                                Button(action: noticeAction) {
                                    Text(noticeActionTitle)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(C.barAccent)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(C.barAccent.opacity(0.14), in: Capsule())
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, isCompactBar ? 6 : 9)
                        .liquidGlassChrome(
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                            tint: noticeIsError ? C.dangerRed.opacity(0.10) : nil,
                            interactive: false,
                            shadowOpacity: 0.08
                        )
                    }

                    AdaptiveSubmitButton(
                        title: title,
                        busy: busy,
                        busyTitle: busyTitle,
                        disabled: disabled,
                        height: isCompactBar ? 44 : 50,
                        action: action
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, isCompactBar ? 4 : 8)
            .padding(.bottom, isCompactBar ? 6 : 8)
            .floatingBottomFadeScrim()
        } else {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(C.line)
                    .frame(height: 0.5)

                VStack(spacing: isCompactBar ? 6 : 8) {
                    if shouldShowNoticeBanner {
                        VStack(spacing: 4) {
                            if let message = trimmedNotice {
                                HStack(alignment: .firstTextBaseline, spacing: 5) {
                                    if noticeIsError {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(C.dangerRed)
                                            .accessibilityHidden(true)
                                    }
                                    Text(message)
                                        .font(.footnote)
                                        .foregroundStyle(noticeIsError ? C.dangerRed : Color.secondary)
                                        .multilineTextAlignment(.center)
                                        .lineLimit(isCompactBar ? 2 : 3)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            if let noticeActionTitle, let noticeAction {
                                Button(action: noticeAction) {
                                    Text(noticeActionTitle)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(C.barAccent)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(C.barAccent.opacity(0.12), in: Capsule())
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, isCompactBar ? 6 : 8)
                        .background(
                            (noticeIsError ? C.dangerRed.opacity(colorScheme == .dark ? 0.18 : 0.08) : C.cardBg),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(noticeIsError ? C.dangerRed.opacity(0.26) : C.cardHairline, lineWidth: 0.6)
                        )
                    }

                    AdaptiveSubmitButton(
                        title: title,
                        busy: busy,
                        busyTitle: busyTitle,
                        disabled: disabled,
                        height: isCompactBar ? 44 : 50,
                        action: action
                    )
                }
                .padding(.horizontal, 16)
                .padding(.top, isCompactBar ? 6 : 10)
                .padding(.bottom, isCompactBar ? 6 : 10)
            }
            .background {
                if reduceTransparency {
                    C.surface.ignoresSafeArea(.container, edges: .bottom)
                } else {
                    ZStack {
                        Rectangle().fill(.regularMaterial)
                        Rectangle().fill(C.surface.opacity(colorScheme == .dark ? 0.30 : 0.24))
                    }
                    .ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
    }
}

extension View {
    /// Dual-generation bottom submit bar docking:
    /// - iOS 16–27: native `.safeAreaInset(edge: .bottom, spacing: 0)` for smooth scroll-under & iOS 26 Liquid Glass floating scrim.
    /// - iOS 15: direct `VStack(spacing: 0)` sibling below `Form`/`List` so `UITableView` keyboard insets & conditional mount NEVER hide bottom fields or buttons.
    @ViewBuilder
    func adaptiveBottomSubmitBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(iOS 16.0, *) {
            self.safeAreaInset(edge: .bottom, spacing: 0) {
                bar()
            }
        } else {
            VStack(spacing: 0) {
                self
                bar()
            }
        }
    }

    /// Form-safe `.refreshable`: enabled on iOS 16+ (`UICollectionView`-backed `Form`);
    /// disabled on iOS 15 (`UITableView`-backed `Form`) where `UIRefreshControl` + `tableHeaderView` triggers vertical bouncing loops.
    @ViewBuilder
    func formRefreshable(_ action: @escaping @Sendable () async -> Void) -> some View {
        if #available(iOS 16.0, *) {
            self.refreshable {
                await action()
            }
        } else {
            self
        }
    }
}

// MARK: - Shared Apple-Grade Utilities (Numeric Parser, Pop Guard, Pagination Footer, QuickLook)

/// Normalizes Chinese IME fullwidth digits, Unicode minus signs, decimal dots, and commas
/// while rejecting NaN, infinity, and hexadecimal literals across all numeric forms.
enum NumericInputParser {
    nonisolated static func normalize(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19: // Fullwidth 0-9
                if let ascii = UnicodeScalar(scalar.value - 0xFEE0) {
                    out.unicodeScalars.append(ascii)
                }
            case 0xFF0E, 0x3002: // Fullwidth dot / Chinese period
                out.append(".")
            case 0xFF0D, 0x2212, 0x2013, 0x2014: // Fullwidth / Unicode minus / dashes
                out.append("-")
            case 0xFF0B: // Fullwidth plus
                out.append("+")
            case 0xFF0C, 0x002C, 0x3000, 0x00A0: // Commas / ideographic & non-breaking spaces
                continue
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func isValidDecimalLiteral(_ s: String, allowNegative: Bool) -> Bool {
        guard !s.isEmpty else { return false }
        let lower = s.lowercased()
        if lower.contains("x") || lower.contains("nan") || lower.contains("inf") || lower.contains("e") {
            return false
        }
        var seenDot = false
        var seenDigit = false
        for (index, ch) in s.enumerated() {
            if ch == "-" {
                guard index == 0, allowNegative else { return false }
            } else if ch == "+" {
                guard index == 0 else { return false }
            } else if ch == "." {
                guard !seenDot else { return false }
                seenDot = true
            } else if ch >= "0" && ch <= "9" {
                seenDigit = true
            } else {
                return false
            }
        }
        return seenDigit
    }

    /// Parses a finite signed decimal threshold (e.g., SCADA alarm bounds, coordinates).
    nonisolated static func parseSignedBound(_ raw: String) -> Double? {
        let normalized = normalize(raw)
        guard isValidDecimalLiteral(normalized, allowNegative: true),
              let value = Double(normalized), value.isFinite else { return nil }
        return value
    }

    /// Parses a non-negative monetary amount / quantity (`>= 0`).
    nonisolated static func parseNonNegativeCurrency(_ raw: String) -> Double? {
        let normalized = normalize(raw)
        guard isValidDecimalLiteral(normalized, allowNegative: false),
              let value = Double(normalized), value.isFinite, value >= 0 else { return nil }
        return value
    }

    /// Parses a non-negative integer (`>= 0`, including `"0"`).
    nonisolated static func parseNonNegativeInt(_ raw: String) -> Int? {
        let normalized = normalize(raw)
        guard !normalized.isEmpty else { return nil }
        let digitsOnly = normalized.hasPrefix("+") ? String(normalized.dropFirst()) : normalized
        guard !digitsOnly.isEmpty, digitsOnly.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        return Int(digitsOnly)
    }
}

/// Centralized per-`UIViewController` registry for swipe-back pop policies.
/// Fixes the classic SwiftUI bug where popping a guarded screen or pushing an unguarded child left
/// `interactivePopGestureRecognizer` / iOS 26 `interactiveContentPopGestureRecognizer` permanently disabled.
@MainActor
enum NavigationPopGuardRegistry {
    private final class PolicyBox {
        var entries: [UUID: (edge: Bool, content: Bool)] = [:]
    }

    private static let table = NSMapTable<UIViewController, PolicyBox>.weakToStrongObjects()

    static func update(host: UIViewController, token: UUID, disableEdge: Bool, disableContent: Bool) {
        let box = table.object(forKey: host) ?? {
            let created = PolicyBox()
            table.setObject(created, forKey: host)
            return created
        }()
        box.entries[token] = (disableEdge, disableContent)
    }

    static func remove(host: UIViewController, token: UUID) {
        guard let box = table.object(forKey: host) else { return }
        box.entries.removeValue(forKey: token)
        if box.entries.isEmpty {
            table.removeObject(forKey: host)
        }
    }

    static func policy(for viewController: UIViewController?) -> (disableEdge: Bool, disableContent: Bool) {
        guard let viewController, let box = table.object(forKey: viewController) else {
            return (false, false)
        }
        var edge = false
        var content = false
        for entry in box.entries.values {
            if entry.edge { edge = true }
            if entry.content { content = true }
        }
        return (edge, content)
    }

    static func reconcile(_ nav: UINavigationController) {
        let topPolicy = policy(for: nav.topViewController)
        nav.interactivePopGestureRecognizer?.isEnabled = !topPolicy.disableEdge
        if #available(iOS 26.0, *) {
            let contentPop: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
            contentPop?.isEnabled = !(topPolicy.disableEdge || topPolicy.disableContent)
        }
        if let coordinator = nav.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { [weak nav] _ in
                guard let nav else { return }
                let postPolicy = policy(for: nav.topViewController)
                nav.interactivePopGestureRecognizer?.isEnabled = !postPolicy.disableEdge
                if #available(iOS 26.0, *) {
                    let contentPop: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
                    contentPop?.isEnabled = !(postPolicy.disableEdge || postPolicy.disableContent)
                }
            }
        }
    }
}

/// Safely guards `UINavigationController` interactive swipe-back gestures ONLY while this screen is the active top controller,
/// and unconditionally reconciles the new top controller's policy on push/pop/dismissal.
struct NavigationPopGestureGuard: UIViewRepresentable {
    var disableEdgePop: Bool = false
    var disableContentPop: Bool = false

    final class ProbeView: UIView {
        let token = UUID()
        var disableEdgePop = false { didSet { syncPolicy() } }
        var disableContentPop = false { didSet { syncPolicy() } }
        private weak var attachedNav: UINavigationController?
        private weak var hostController: UIViewController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                resolveHierarchy()
                syncPolicy()
            } else if let nav = attachedNav {
                if let host = hostController, !nav.viewControllers.contains(where: { $0 === host }) {
                    NavigationPopGuardRegistry.remove(host: host, token: token)
                }
                NavigationPopGuardRegistry.reconcile(nav)
            }
        }

        private func resolveHierarchy() {
            guard attachedNav == nil || hostController == nil else { return }
            var responder: UIResponder? = self
            var nearestVC: UIViewController?
            while let current = responder {
                if let vc = current as? UIViewController {
                    if let nav = vc.navigationController {
                        attachedNav = nav
                        var directChild = vc
                        while let parent = directChild.parent, parent !== nav {
                            directChild = parent
                        }
                        hostController = directChild
                        return
                    }
                    if nearestVC == nil { nearestVC = vc }
                }
                responder = current.next
            }
            if let nav = nearestVC?.navigationController {
                attachedNav = nav
                hostController = nearestVC
            }
        }

        func syncPolicy() {
            resolveHierarchy()
            guard let nav = attachedNav else { return }
            if let host = hostController {
                NavigationPopGuardRegistry.update(
                    host: host,
                    token: token,
                    disableEdge: disableEdgePop,
                    disableContent: disableContentPop
                )
            }
            NavigationPopGuardRegistry.reconcile(nav)
        }

        func detachAndReconcile() {
            if let host = hostController {
                NavigationPopGuardRegistry.remove(host: host, token: token)
            }
            if let nav = attachedNav {
                NavigationPopGuardRegistry.reconcile(nav)
            }
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.disableEdgePop = disableEdgePop
        v.disableContentPop = disableContentPop
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        if uiView.disableEdgePop != disableEdgePop { uiView.disableEdgePop = disableEdgePop }
        if uiView.disableContentPop != disableContentPop { uiView.disableContentPop = disableContentPop }
        uiView.syncPolicy()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        uiView.detachAndReconcile()
    }
}

/// Direct dismissal hook injected into `.transparentFullScreenCover` content so closing a modal
/// `UIHostingController` ALWAYS dismisses immediately on the first tap and clears the presenter's `$item` binding.
private struct TransparentCoverDismissKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    var transparentCoverDismiss: (@MainActor () -> Void)? {
        get { self[TransparentCoverDismissKey.self] }
        set { self[TransparentCoverDismissKey.self] = newValue }
    }
}

/// iOS 15 UIKit bridge: guarantees `UINavigationController.setNavigationBarHidden(true, animated: false)`
/// so SwiftUI's `NavigationView` never leaves a ~96pt blank top gap above custom `BlueHeader` / `HeaderArtwork`.
private struct LegacyNavBarHider: UIViewControllerRepresentable {
    final class HiderVC: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enforceHidden()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enforceHidden()
        }

        func enforceHidden(asyncIfNeeded: Bool = false) {
            var cursor: UIViewController? = self
            while let vc = cursor {
                if let nav = vc.navigationController ?? (vc as? UINavigationController) {
                    nav.navigationBar.prefersLargeTitles = false
                    if !nav.isNavigationBarHidden {
                        if asyncIfNeeded {
                            DispatchQueue.main.async { [weak nav] in
                                guard let nav, !nav.isNavigationBarHidden, nav.transitionCoordinator == nil else { return }
                                nav.setNavigationBarHidden(true, animated: false)
                            }
                        } else if nav.transitionCoordinator == nil {
                            nav.setNavigationBarHidden(true, animated: false)
                        }
                    }
                    break
                }
                cursor = vc.parent
            }
        }
    }

    func makeUIViewController(context: Context) -> HiderVC {
        let vc = HiderVC()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: HiderVC, context: Context) {
        uiViewController.enforceHidden(asyncIfNeeded: true)
    }
}

/// iOS 15 UIKit bridge: clears default opaque `UITableView` / `UICollectionView` / `UITextView` backgrounds
/// when SwiftUI's iOS 16+ `.scrollContentBackground(.hidden)` is unavailable (clears ALL matching subviews cleanly).
private struct LegacyScrollBackgroundClearer: UIViewRepresentable {
    final class ProbeView: UIView {
        private var clearedTables = NSHashTable<UIView>.weakObjects()
        private var pendingPass = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            clearNearestScrollBackground()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
                clearedTables.removeAllObjects()
                clearNearestScrollBackground()
            }
        }

        private func clearAllMatching(in root: UIView, maxDepth: Int) -> Bool {
            var found = false
            if let table = root as? UITableView {
                if !clearedTables.contains(table) || table.backgroundColor != .clear || table.backgroundView != nil {
                    table.backgroundColor = .clear
                    table.backgroundView = nil
                    clearedTables.add(table)
                }
                found = true
            } else if let collection = root as? UICollectionView {
                if !clearedTables.contains(collection) || collection.backgroundColor != .clear || collection.backgroundView != nil {
                    collection.backgroundColor = .clear
                    collection.backgroundView = nil
                    clearedTables.add(collection)
                }
                found = true
            } else if let textView = root as? UITextView {
                if !clearedTables.contains(textView) || textView.backgroundColor != .clear {
                    textView.backgroundColor = .clear
                    clearedTables.add(textView)
                }
                found = true
            }
            guard maxDepth > 0 else { return found }
            for sub in root.subviews {
                if clearAllMatching(in: sub, maxDepth: maxDepth - 1) {
                    found = true
                }
            }
            return found
        }

        func clearNearestScrollBackground() {
            guard window != nil, !pendingPass else { return }
            let cached = clearedTables.allObjects
            if !cached.isEmpty, cached.allSatisfy({ view in
                guard view.window === window else { return false }
                if let t = view as? UITableView { return t.backgroundColor == .clear && t.backgroundView == nil }
                if let c = view as? UICollectionView { return c.backgroundColor == .clear && c.backgroundView == nil }
                return view.backgroundColor == .clear
            }) {
                return
            }
            pendingPass = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingPass = false
                guard self.window != nil else { return }
                var ancestor: UIView? = self.superview
                var depth = 0
                while let view = ancestor, depth < 5 {
                    if view is UIWindow { break }
                    if self.clearAllMatching(in: view, maxDepth: 4) {
                        return
                    }
                    ancestor = view.superview
                    depth += 1
                }
            }
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.clearNearestScrollBackground()
    }
}

/// iOS 15.0+ UIKit bridge configuring `UISheetPresentationController` detents & grabber on sheets
/// when SwiftUI's iOS 16+ `.presentationDetents` is unavailable (eliminating full-screen blank voids on iOS 15).
struct LegacySheetDetentConfigurator: UIViewControllerRepresentable {
    var prefersMedium: Bool = true
    var prefersGrabberVisible: Bool = true
    var cornerRadius: CGFloat = 20

    final class ConfigVC: UIViewController {
        var prefersMedium = true
        var prefersGrabberVisible = true
        var cornerRadius: CGFloat = 20
        private var hasAppliedInitialDetent = false
        private var lastPrefersMedium: Bool?
        private var lastGrabberVisible: Bool?
        private var lastCornerRadius: CGFloat?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applySheetConfig(isUpdate: false)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applySheetConfig(isUpdate: false)
        }

        func applySheetConfig(isUpdate: Bool) {
            var cursor: UIViewController? = self
            while let vc = cursor {
                if let sheet = vc.sheetPresentationController {
                    let changedMode = (lastPrefersMedium != prefersMedium)
                    let changedChrome = (lastGrabberVisible != prefersGrabberVisible) || (lastCornerRadius != cornerRadius)
                    guard !hasAppliedInitialDetent || changedMode || changedChrome else { return }
                    let applyBlock = { [weak self, weak sheet] in
                        guard let self, let sheet else { return }
                        if !self.hasAppliedInitialDetent || self.lastPrefersMedium != self.prefersMedium {
                            sheet.detents = self.prefersMedium ? [.medium(), .large()] : [.large()]
                            sheet.selectedDetentIdentifier = self.prefersMedium ? .medium : .large
                            self.lastPrefersMedium = self.prefersMedium
                        }
                        if self.lastGrabberVisible != self.prefersGrabberVisible {
                            sheet.prefersGrabberVisible = self.prefersGrabberVisible
                            self.lastGrabberVisible = self.prefersGrabberVisible
                        }
                        if self.lastCornerRadius != self.cornerRadius {
                            sheet.preferredCornerRadius = self.cornerRadius
                            self.lastCornerRadius = self.cornerRadius
                        }
                        sheet.prefersEdgeAttachedInCompactHeight = true
                        self.hasAppliedInitialDetent = true
                    }
                    if isUpdate && hasAppliedInitialDetent {
                        DispatchQueue.main.async {
                            sheet.animateChanges { applyBlock() }
                        }
                    } else {
                        applyBlock()
                    }
                    return
                }
                cursor = vc.parent
            }
        }
    }

    func makeUIViewController(context: Context) -> ConfigVC {
        let vc = ConfigVC()
        vc.prefersMedium = prefersMedium
        vc.prefersGrabberVisible = prefersGrabberVisible
        vc.cornerRadius = cornerRadius
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: ConfigVC, context: Context) {
        uiViewController.prefersMedium = prefersMedium
        uiViewController.prefersGrabberVisible = prefersGrabberVisible
        uiViewController.cornerRadius = cornerRadius
        uiViewController.applySheetConfig(isUpdate: true)
    }
}

/// Collapses excessive ~57pt default grouped `UITableView` top inset strictly on iOS 15
/// (iOS 16 uses `UICollectionView` where negative `contentInset.top` breaks `.refreshable`; iOS 17+ uses native `.contentMargins(.top, ...)`).
struct LegacyCompactListTopPaddingBridge: UIViewRepresentable {
    var topPadding: CGFloat = 6

    final class ProbeView: UIView {
        var topPadding: CGFloat = 6
        private weak var adjustedTable: UITableView?
        private var pendingPass = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            adjustNearestList()
        }

        private func walk(_ view: UIView, depth: Int) -> Bool {
            if let table = view as? UITableView {
                // Only adjust grouped/insetGrouped tables WITHOUT UIRefreshControl; mutating tableHeaderView on a
                // refreshable iOS 15 UITableView destabilizes UIRefreshControl adjustedContentInset and causes dancing loops.
                guard table.style == .grouped || table.style == .insetGrouped else { return false }
                guard table.refreshControl == nil else { return true }
                if adjustedTable !== table {
                    let targetH = max(1, topPadding)
                    let targetW = max(1, table.bounds.width)
                    UIView.performWithoutAnimation {
                        if table.sectionHeaderTopPadding != 0 {
                            table.sectionHeaderTopPadding = 0
                        }
                        if (table.tableHeaderView?.frame.height ?? 99) > targetH + 0.5 || table.tableHeaderView == nil {
                            table.tableHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                        }
                    }
                    adjustedTable = table
                }
                return true
            }
            guard depth > 0 else { return false }
            for sub in view.subviews {
                if walk(sub, depth: depth - 1) { return true }
            }
            return false
        }

        private func performAdjustment() -> Bool {
            guard window != nil else { return false }
            if let existing = adjustedTable, existing.window === window {
                return true
            }
            var ancestor: UIView? = superview
            var depth = 0
            while let view = ancestor, depth < 4 {
                if view is UIWindow { break }
                if walk(view, depth: 4) { return true }
                ancestor = view.superview
                depth += 1
            }
            return false
        }

        func adjustNearestList() {
            guard window != nil else { return }
            if performAdjustment() { return }
            guard !pendingPass else { return }
            pendingPass = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingPass = false
                _ = self.performAdjustment()
            }
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.topPadding = topPadding
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.topPadding = topPadding
        uiView.adjustNearestList()
    }
}

extension View {
    /// 收紧 Grouped List / Form 在 iOS 15 顶部多余的 ~57pt 留白，iOS 17+ 使用原生 `.contentMargins(.top, ...)`
    @ViewBuilder
    func compactFormTopPadding(_ top: CGFloat = 8) -> some View {
        if #available(iOS 17.0, *) {
            self.contentMargins(.top, top, for: .scrollContent)
        } else if #available(iOS 16.0, *) {
            self
        } else {
            self.background(
                LegacyCompactListTopPaddingBridge(topPadding: top)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
        }
    }
}

private final class TransparentCoverHostingController<Content: View>: UIHostingController<Content> {
    var onDidDismiss: (@MainActor () -> Void)?
    var pendingDismissAnimated: Bool?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.backgroundColor = .clear
        modalPresentationCapturesStatusBarAppearance = true
        setNeedsStatusBarAppearanceUpdate()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let anim = pendingDismissAnimated {
            pendingDismissAnimated = nil
            presentingViewController?.dismiss(animated: anim)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            let callback = onDidDismiss
            onDidDismiss = nil
            if let callback {
                DispatchQueue.main.async {
                    callback()
                }
            }
        }
    }
}

/// Presents a SwiftUI view inside an `.overFullScreen` transparent `UIHostingController` so
/// swipe-to-dismiss gestures fade the backdrop smoothly (`black.opacity(1 - progress)`) over the underlying page.
private struct TransparentFullScreenCoverHost<Item: Identifiable, CoverContent: View>: UIViewControllerRepresentable {
    @Binding var item: Item?
    let content: (Item) -> CoverContent

    @MainActor
    final class Coordinator {
        var presentedID: Item.ID?
        var pendingPresentationID: Item.ID?
        weak var presentedController: TransparentCoverHostingController<AnyView>?
        weak var dismissingController: TransparentCoverHostingController<AnyView>?
        var pendingAfterDismiss: (@MainActor () -> Void)?
        var isDismissing = false
    }

    @MainActor
    private final class HostRef {
        weak var controller: TransparentCoverHostingController<AnyView>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        return vc
    }

    @MainActor
    private static func dismissController(
        _ target: TransparentCoverHostingController<AnyView>,
        animated: Bool,
        coord: Coordinator
    ) {
        guard coord.dismissingController !== target else { return }
        target.onDidDismiss = nil
        if coord.presentedController === target {
            coord.presentedID = nil
            coord.pendingPresentationID = nil
            coord.presentedController = nil
        }
        coord.dismissingController = target
        coord.isDismissing = true

        let finishCleanup: @MainActor () -> Void = {
            if coord.dismissingController === target {
                coord.dismissingController = nil
            }
            coord.isDismissing = (coord.dismissingController != nil)
            if coord.dismissingController == nil, let next = coord.pendingAfterDismiss {
                coord.pendingAfterDismiss = nil
                next()
            }
        }

        let performDismiss: @MainActor () -> Void = {
            if let presenter = target.presentingViewController {
                // 在 presentingViewController 上执行 dismiss，确保同时关闭挂在 host 上的分享面板/弹窗，永不卡死
                presenter.dismiss(animated: animated) {
                    Task { @MainActor in finishCleanup() }
                }
            } else {
                finishCleanup()
            }
        }

        if target.isBeingPresented {
            if let tc = target.transitionCoordinator {
                tc.animate(alongsideTransition: nil) { _ in
                    Task { @MainActor in performDismiss() }
                }
            } else {
                target.pendingDismissAnimated = animated
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    if target.presentingViewController != nil {
                        target.pendingDismissAnimated = nil
                        performDismiss()
                    } else {
                        finishCleanup()
                    }
                }
            }
        } else {
            performDismiss()
        }
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        let coord = context.coordinator
        if let current = item {
            if coord.presentedID == current.id, let existing = coord.presentedController, coord.dismissingController !== existing {
                // Do NOT overwrite existing.rootView on unrelated parent redraws (e.g. background thumbnail progress ticks),
                // which would reset/interrupt active button taps or zoom gestures inside the gallery!
                if existing.presentingViewController != nil || existing.isBeingPresented || coord.pendingPresentationID == current.id {
                    return
                }
            }
            if let existing = coord.presentedController {
                Self.dismissController(existing, animated: false, coord: coord)
            }
            let expectedID = current.id
            let itemBinding = _item
            let hostRef = HostRef()
            let dismissAction: @MainActor () -> Void = {
                if itemBinding.wrappedValue?.id == expectedID {
                    itemBinding.wrappedValue = nil
                }
                if let target = hostRef.controller ?? coord.presentedController {
                    Self.dismissController(target, animated: true, coord: coord)
                }
            }
            let wrapped = AnyView(
                content(current)
                    .environment(\.transparentCoverDismiss, dismissAction)
            )
            let host = TransparentCoverHostingController(rootView: wrapped)
            hostRef.controller = host
            host.modalPresentationStyle = .overFullScreen
            host.modalTransitionStyle = .crossDissolve
            host.modalPresentationCapturesStatusBarAppearance = true
            host.onDidDismiss = { [weak host] in
                if coord.presentedID == expectedID {
                    coord.presentedID = nil
                    coord.pendingPresentationID = nil
                    coord.presentedController = nil
                }
                if let host, coord.dismissingController === host {
                    coord.dismissingController = nil
                }
                coord.isDismissing = (coord.dismissingController != nil)
                if itemBinding.wrappedValue?.id == expectedID {
                    itemBinding.wrappedValue = nil
                }
                if coord.dismissingController == nil, let next = coord.pendingAfterDismiss {
                    coord.pendingAfterDismiss = nil
                    next()
                }
            }
            coord.presentedID = expectedID
            coord.pendingPresentationID = expectedID
            coord.presentedController = host
            Task { @MainActor in
                guard coord.presentedID == expectedID, coord.presentedController === host else {
                    host.onDidDismiss = nil
                    return
                }
                var attachRetries = 0
                while uiViewController.viewIfLoaded?.window == nil && attachRetries < 3 {
                    attachRetries += 1
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    guard coord.presentedID == expectedID, coord.presentedController === host else {
                        host.onDidDismiss = nil
                        return
                    }
                }
                let rootAnchor = uiViewController.viewIfLoaded?.window?.rootViewController ?? uiViewController
                let presenter = Self.topPresenter(from: rootAnchor)
                guard presenter.viewIfLoaded?.window != nil else {
                    host.onDidDismiss = nil
                    if coord.presentedID == expectedID {
                        coord.presentedID = nil
                        coord.pendingPresentationID = nil
                        coord.presentedController = nil
                    }
                    if itemBinding.wrappedValue?.id == expectedID {
                        itemBinding.wrappedValue = nil
                    }
                    return
                }
                let attemptPresent: @MainActor () -> Void = {
                    guard coord.presentedID == expectedID, coord.presentedController === host else {
                        host.onDidDismiss = nil
                        return
                    }
                    let liveAnchor = uiViewController.viewIfLoaded?.window?.rootViewController ?? uiViewController
                    let livePresenter = Self.topPresenter(from: liveAnchor)
                    if let dismissingModal = livePresenter.presentedViewController, dismissingModal.isBeingDismissed {
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            guard coord.presentedID == expectedID, coord.presentedController === host else {
                                host.onDidDismiss = nil
                                return
                            }
                            let settledAnchor = uiViewController.viewIfLoaded?.window?.rootViewController ?? uiViewController
                            let settledPresenter = Self.topPresenter(from: settledAnchor)
                            guard settledPresenter.viewIfLoaded?.window != nil,
                                  settledPresenter.presentedViewController == nil,
                                  !settledPresenter.isBeingDismissed else {
                                host.onDidDismiss = nil
                                if coord.presentedID == expectedID {
                                    coord.presentedID = nil
                                    coord.pendingPresentationID = nil
                                    coord.presentedController = nil
                                }
                                if itemBinding.wrappedValue?.id == expectedID {
                                    itemBinding.wrappedValue = nil
                                }
                                return
                            }
                            coord.pendingPresentationID = nil
                            settledPresenter.present(host, animated: true)
                        }
                        return
                    }
                    guard livePresenter.viewIfLoaded?.window != nil,
                          livePresenter.presentedViewController == nil,
                          !livePresenter.isBeingDismissed else {
                        host.onDidDismiss = nil
                        if coord.presentedID == expectedID {
                            coord.presentedID = nil
                            coord.pendingPresentationID = nil
                            coord.presentedController = nil
                        }
                        if itemBinding.wrappedValue?.id == expectedID {
                            itemBinding.wrappedValue = nil
                        }
                        return
                    }
                    coord.pendingPresentationID = nil
                    livePresenter.present(host, animated: true)
                }
                if coord.dismissingController != nil {
                    coord.pendingAfterDismiss = attemptPresent
                } else if let transition = presenter.transitionCoordinator ?? presenter.presentedViewController?.transitionCoordinator {
                    transition.animate(alongsideTransition: nil) { _ in
                        Task { @MainActor in attemptPresent() }
                    }
                } else {
                    attemptPresent()
                }
            }
        } else if let existing = coord.presentedController {
            Self.dismissController(existing, animated: true, coord: coord)
        }
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.pendingAfterDismiss = nil
        if let existing = coordinator.presentedController {
            existing.onDidDismiss = nil
            if existing.isBeingPresented {
                existing.pendingDismissAnimated = false
            } else if let presenter = existing.presentingViewController {
                presenter.dismiss(animated: false)
            }
        }
        if let dismissing = coordinator.dismissingController {
            dismissing.onDidDismiss = nil
            if let presenter = dismissing.presentingViewController {
                presenter.dismiss(animated: false)
            }
        }
        coordinator.presentedID = nil
        coordinator.pendingPresentationID = nil
        coordinator.presentedController = nil
        coordinator.dismissingController = nil
        coordinator.isDismissing = false
    }

    @MainActor
    private static func topPresenter(from root: UIViewController) -> UIViewController {
        var top = root
        while let next = top.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }
}

extension View {
    /// Protects the active screen against accidental interactive swipe-back gestures.
    func navigationPopGuard(disableEdgePop: Bool = false, disableContentPop: Bool = false) -> some View {
        background(
            NavigationPopGestureGuard(
                disableEdgePop: disableEdgePop,
                disableContentPop: disableContentPop
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
    }

    /// Transparent `.overFullScreen` cover so drag-to-dismiss galleries reveal the live underlying screen.
    func transparentFullScreenCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        background(
            TransparentFullScreenCoverHost(item: item, content: content)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }

    /// Constrains content width comfortably on wide/landscape viewports while remaining full-width on portrait phones.
    func adaptiveReadableWidth(maxWidth: CGFloat = 680) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
    }
}

/// Unified pagination footer for all infinite-scroll lists (never shows duplicate Retry + Load More buttons).
struct ListPaginationFooter: View {
    let loadingMore: Bool
    let hasMore: Bool
    let error: String?
    let count: Int
    var itemUnit: String = "条"
    let onLoadMore: () -> Void

    var body: some View {
        if loadingMore {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载更多…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        } else if let error, !error.isEmpty {
            VStack(spacing: 8) {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(C.dangerRed)
                    .multilineTextAlignment(.center)
                Button("重新加载", action: onLoadMore)
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.bordered)
                    .tint(C.barAccent)
                    .controlSize(.small)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
        } else if hasMore {
            Button(action: onLoadMore) {
                Text("加载更多")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(C.barAccent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 4)
        } else if count > 0 {
            Text("已显示全部 \(count) \(itemUnit)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(C.sub)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
    }
}

/// Dark-mode-aware QuickLook sheet wrapper that respects user appearance and dismisses cleanly.
struct DarkAdaptedQuickLookSheet: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(url: url, onDismiss: { dismiss() }) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        let nav = UINavigationController(rootViewController: controller)
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "关闭",
            style: .done,
            target: context.coordinator,
            action: #selector(Coordinator.closeTapped)
        )
        nav.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        nav.view.backgroundColor = C.bgUIColor
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
        uiViewController.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        if context.coordinator.currentURL() != url {
            context.coordinator.setURL(url)
            (uiViewController.topViewController as? QLPreviewController)?.reloadData()
        }
    }

    static func dismantleUIViewController(_ uiViewController: UINavigationController, coordinator: Coordinator) {
        if let preview = uiViewController.topViewController as? QLPreviewController {
            preview.dataSource = nil
            preview.delegate = nil
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        private let lock = NSLock()
        private var _url: URL
        private let onDismiss: @MainActor () -> Void

        init(url: URL, onDismiss: @escaping @MainActor () -> Void) {
            self._url = url
            self.onDismiss = onDismiss
        }

        func currentURL() -> URL {
            lock.lock(); defer { lock.unlock() }
            return _url
        }

        func setURL(_ next: URL) {
            lock.lock(); defer { lock.unlock() }
            _url = next
        }

        @objc func closeTapped() {
            let dismissAction = onDismiss
            Task { @MainActor in dismissAction() }
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            currentURL() as NSURL
        }
    }
}

// MARK: - Unified Frosted Overlay & Bottom-Chrome Surface Helpers (Zero Raw Material Leakage)

struct DarkVideoDrawerSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tintColor: Color
    let tintOpacity: Double
    let solidFallback: Color
    let showBorder: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if reduceTransparency {
                    if cornerRadius > 0 { shape.fill(solidFallback) } else { solidFallback }
                } else {
                    ZStack {
                        if cornerRadius > 0 {
                            shape.fill(.ultraThinMaterial)
                            shape.fill(tintColor.opacity(tintOpacity))
                        } else {
                            Rectangle().fill(.ultraThinMaterial)
                            tintColor.opacity(tintOpacity)
                        }
                    }
                }
            }
            .modifier(OptionalRoundedClipAndBorder(cornerRadius: cornerRadius, showBorder: showBorder))
            .environment(\.colorScheme, .dark)
    }
}

private struct OptionalRoundedClipAndBorder: ViewModifier {
    let cornerRadius: CGFloat
    let showBorder: Bool

    func body(content: Content) -> some View {
        if cornerRadius > 0 {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .clipShape(shape)
                .overlay {
                    if showBorder {
                        shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                    }
                }
        } else {
            content
        }
    }
}

struct LegacyFrostedChromeSurfaceModifier<S: Shape>: ViewModifier {
    let shape: S
    let tintOpacity: Double
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let resolvedSurface: Color = colorScheme == .dark ? Color(hex: 0x1E1F24) : .white
        let effectiveWash = min(tintOpacity, colorScheme == .dark ? 0.34 : 0.28)
        content
            .background {
                if reduceTransparency {
                    shape.fill(resolvedSurface)
                } else {
                    ZStack {
                        shape.fill(.regularMaterial)
                        shape.fill(resolvedSurface.opacity(effectiveWash))
                    }
                }
            }
    }
}

extension View {
    /// Unified dark frosted panel for landscape video drawers and camera pickers.
    func darkVideoDrawerSurface(
        cornerRadius: CGFloat = 18,
        tintColor: Color = Color(hex: 0x0D1117),
        tintOpacity: Double = 0.76,
        solidFallback: Color = Color(hex: 0x11151D),
        showBorder: Bool = true
    ) -> some View {
        modifier(DarkVideoDrawerSurfaceModifier(
            cornerRadius: cornerRadius,
            tintColor: tintColor,
            tintOpacity: tintOpacity,
            solidFallback: solidFallback,
            showBorder: showBorder
        ))
    }

    /// Unified frosted legacy chrome surface (< iOS 26) honoring Reduce Transparency.
    func legacyFrostedChromeSurface<S: Shape>(in shape: S, tintOpacity: Double = 0.56) -> some View {
        modifier(LegacyFrostedChromeSurfaceModifier(shape: shape, tintOpacity: tintOpacity))
    }
}

extension UIApplication {
    @MainActor
    func endEditing() {
        sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
