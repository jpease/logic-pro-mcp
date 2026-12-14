import Testing
@testable import LogicProMCP

/// #2152: Logic 13.0 cuts a long Audio Unit name to the slot width and moves
/// the cut while the strip redraws, while the editor header draws the full name.
@Suite("Non-catalog plug-in label identity")
struct ObservedPluginLabelTests {
    @Test("an editor header names a cut slot identity when it starts with it")
    func headerStartsWithTheCutIdentity() {
        // The measured live pair (Logic 13.0, 7801).
        #expect(ObservedPluginLabel.header("Frequency Selective Pan", showsIdentity: "Frequency"))
        #expect(ObservedPluginLabel.header("Frequency Selective Pan", showsIdentity: "Frequency S"))
        #expect(ObservedPluginLabel.header("Frequency Selective Pan", showsIdentity: "Frequency S…"))
        #expect(ObservedPluginLabel.header("Frequency Selective Pan", showsIdentity: "Frequency Selective Pan"))
    }

    @Test("a header that does not start with the identity, or a too-short identity, does not match")
    func headerMustStartWithTheIdentity() {
        #expect(!ObservedPluginLabel.header("Freq Shifter", showsIdentity: "Frequency"))
        #expect(!ObservedPluginLabel.header("Selective Pan", showsIdentity: "Frequency"))
        #expect(!ObservedPluginLabel.header("Frequency Selective Pan", showsIdentity: "Fre"))
        #expect(!ObservedPluginLabel.header("Frequency Selective Pan", showsIdentity: "Fre…"))
    }

    @Test("a catalog identity keeps exact header matching")
    func catalogHeaderIsExact() {
        #expect(ObservedPluginLabel.header("Compressor", showsIdentity: "Compressor"))
        #expect(!ObservedPluginLabel.header("Compressor X", showsIdentity: "Compressor"))
    }

    @Test("two slot labels are one non-catalog plug-in when one is a leading part of the other")
    func slotLabelsWhoseCutMoved() {
        #expect(ObservedPluginLabel.sameSlotPlugin("Frequency", "Frequency S"))
        #expect(ObservedPluginLabel.sameSlotPlugin("Frequency S", "Frequency"))
        #expect(ObservedPluginLabel.sameSlotPlugin("Frequency S…", "Frequency Selective Pan"))
        #expect(!ObservedPluginLabel.sameSlotPlugin("Frequency", "Freq Shifter"))
        #expect(!ObservedPluginLabel.sameSlotPlugin("Fre", "Frequency"))
    }

    @Test("catalog labels keep exact slot matching")
    func catalogSlotIsExact() {
        #expect(ObservedPluginLabel.sameSlotPlugin("logic.stock.effect.compressor", "logic.stock.effect.compressor"))
        #expect(!ObservedPluginLabel.sameSlotPlugin("Channel EQ", "Channel EQ Pro"))
        #expect(!ObservedPluginLabel.sameSlotPlugin("Compressor", "Compressor X"))
    }

    /// Documented limitation: a leading part cannot separate two plug-ins that
    /// share it. "Frequency S" is a leading part of both of these names.
    @Test("a shared leading part cannot separate two plug-ins")
    func sharedLeadingPartIsALimitation() {
        #expect(ObservedPluginLabel.sameSlotPlugin("Frequency S", "Frequency Shifter"))
        #expect(ObservedPluginLabel.header("Frequency Shifter", showsIdentity: "Frequency S"))
    }
}
