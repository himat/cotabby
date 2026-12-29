import CoreGraphics
import Foundation

/// Resolves the effective accept binding for the focused app. A matching per-app value wins;
/// otherwise the global binding is returned.
enum ShortcutResolver {
    struct ResolvedBinding: Equatable {
        let keyCode: CGKeyCode
        let modifiers: ShortcutModifierMask
        let label: String
    }

    static func acceptBinding(
        frontmostBundleIdentifier: String?,
        overrides: [PerAppShortcutOverride],
        globalKeyCode: CGKeyCode,
        globalModifiers: ShortcutModifierMask,
        globalLabel: String
    ) -> ResolvedBinding {
        resolve(
            \.acceptance,
            frontmostBundleIdentifier: frontmostBundleIdentifier,
            overrides: overrides,
            global: ResolvedBinding(keyCode: globalKeyCode, modifiers: globalModifiers, label: globalLabel)
        )
    }

    static func fullAcceptBinding(
        frontmostBundleIdentifier: String?,
        overrides: [PerAppShortcutOverride],
        globalKeyCode: CGKeyCode,
        globalModifiers: ShortcutModifierMask,
        globalLabel: String
    ) -> ResolvedBinding {
        resolve(
            \.fullAcceptance,
            frontmostBundleIdentifier: frontmostBundleIdentifier,
            overrides: overrides,
            global: ResolvedBinding(keyCode: globalKeyCode, modifiers: globalModifiers, label: globalLabel)
        )
    }

    /// Whether the focused app has at least one bound accept shortcut (word/phrase accept or
    /// one-press full accept).
    ///
    /// Double-tap full acceptance rides on the effective word/phrase accept key and stores
    /// `.unbound` in `globalFullAccept.keyBinding`, so it can only fire when the resolved word
    /// accept binding is itself bound. Checking that either resolved key binding is bound therefore
    /// handles global keys, per-app overrides, explicit Disable sentinels, and double-tap together.
    static func hasAcceptShortcut(
        frontmostBundleIdentifier: String?,
        overrides: [PerAppShortcutOverride],
        globalAccept: SuggestionShortcutBindingSettings,
        globalFullAccept: FullAcceptanceShortcut
    ) -> Bool {
        let accept = acceptBinding(
            frontmostBundleIdentifier: frontmostBundleIdentifier,
            overrides: overrides,
            globalKeyCode: globalAccept.keyCode,
            globalModifiers: globalAccept.modifiers,
            globalLabel: globalAccept.label
        )
        if accept.isBound {
            return true
        }
        let fullAccept = fullAcceptBinding(
            frontmostBundleIdentifier: frontmostBundleIdentifier,
            overrides: overrides,
            globalKeyCode: globalFullAccept.keyBinding.keyCode,
            globalModifiers: globalFullAccept.keyBinding.modifiers,
            globalLabel: globalFullAccept.keyBinding.label
        )
        return fullAccept.isBound
    }

    /// One precedence rule for both accept actions, so a per-app slot can never be honored for one
    /// action and ignored for the other.
    private static func resolve(
        _ slot: KeyPath<PerAppShortcutOverride, SuggestionShortcutBindingSettings?>,
        frontmostBundleIdentifier: String?,
        overrides: [PerAppShortcutOverride],
        global: ResolvedBinding
    ) -> ResolvedBinding {
        guard let binding = override(for: frontmostBundleIdentifier, in: overrides)?[keyPath: slot] else {
            return global
        }
        return ResolvedBinding(keyCode: binding.keyCode, modifiers: binding.modifiers, label: binding.label)
    }

    private static func override(
        for bundleIdentifier: String?,
        in overrides: [PerAppShortcutOverride]
    ) -> PerAppShortcutOverride? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }
        return overrides.first { $0.bundleIdentifier == bundleIdentifier }
    }
}
