import Foundation

/// Identity rules for a plug-in with no `VerifiedPluginCatalog` id, whose only
/// identity is the label Logic draws.
///
/// Logic 13.0 (7801) cuts a long Audio Unit name to the insert slot's width,
/// and the cut moves while the strip redraws ("Frequency S", then
/// "Frequency"), while the editor header draws the full name ("Frequency
/// Selective Pan"). An occupied-insert reference stores whichever cut the
/// inventory saw, so exact comparison refuses the plug-in it names.
///
/// Both rules compare trimmed, lower-cased labels with a trailing "…" removed,
/// and accept a leading part only when it has at least
/// `PluginInsertSpec.minimumTruncatedLabelLength` characters, the rule
/// `insert_plugin` uses for the same cut. Catalog plug-ins keep exact matching.
///
/// Limitation: a leading part cannot tell apart plug-ins that share it. A slot
/// cut to "Frequency S" matches both "Frequency Selective Pan" and
/// "Frequency Shifter"; the track title and the occupied slot element, which
/// every caller also binds, are what separate two such plug-ins.
enum ObservedPluginLabel {
    /// Whether an editor header text names the plug-in whose stored identity is
    /// `identity`: equal, or starting with it when `identity` is non-catalog.
    static func header(_ headerText: String, showsIdentity identity: String) -> Bool {
        let header = normalized(headerText)
        let stored = normalized(identity)
        if header == stored { return true }
        guard VerifiedPluginCatalog.canonicalPluginID(from: identity) == nil,
              stored.count >= minimumLength else { return false }
        return header.hasPrefix(stored)
    }

    /// Whether two slot labels name the same non-catalog plug-in: equal, or one
    /// is a leading part of the other and both are long enough. A catalog label
    /// on either side keeps exact matching.
    static func sameSlotPlugin(_ first: String, _ second: String) -> Bool {
        let a = normalized(first)
        let b = normalized(second)
        if a == b { return true }
        guard VerifiedPluginCatalog.canonicalPluginID(from: first) == nil,
              VerifiedPluginCatalog.canonicalPluginID(from: second) == nil,
              a.count >= minimumLength, b.count >= minimumLength else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    private static var minimumLength: Int {
        AccessibilityChannel.PluginInsertSpec.minimumTruncatedLabelLength
    }

    private static func normalized(_ label: String) -> String {
        var value = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix("…") {
            value = String(value.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value.lowercased()
    }
}
