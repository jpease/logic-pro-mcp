@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// `insert_plugin` with `menu_path`: a third-party Audio Unit named by its path under the insert
/// menu's Audio Units item. Driven with the AX fakes and an injected menu walk; nothing here ran
/// against a live Logic.
@Suite("insert_plugin names an Audio Unit by its menu path", .serialized)
struct InsertAudioUnitByMenuPathTests {
    private static let auPath = ["Audio Units", "Measured Defaults", "Frequency Selective Pan"]

    private final class Chain: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let strip: AXUIElement
        let runtime: AXLogicProElements.Runtime
        private var nextID = 4000

        init(_ names: [String?]) {
            let app = builder.element(950)
            let window = builder.element(951)
            let mixer = builder.element(952)
            strip = builder.element(953)
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            builder.setChildren(window, [mixer])
            builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
            builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
            builder.setChildren(mixer, [strip])
            builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            addPluginTrackAssociation(builder, window: window, strip: strip)
            runtime = builder.makeLogicRuntime(appElement: app)
            set(names)
        }

        /// One row per slot, top-down: a name is an occupied slot, nil an empty one.
        func set(_ names: [String?]) {
            var rows: [AXUIElement] = []
            for (row, name) in names.enumerated() {
                nextID += 10
                let slot = builder.element(nextID)
                if let name {
                    let bypass = builder.element(nextID + 1)
                    let open = builder.element(nextID + 2)
                    builder.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
                    builder.setAttribute(slot, kAXDescriptionAttribute as String, name)
                    builder.setChildren(slot, [bypass, open])
                    builder.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                    builder.setAttribute(bypass, kAXDescriptionAttribute as String, "Bypass")
                    builder.setAttribute(bypass, kAXValueAttribute as String, 0)
                    builder.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
                    builder.setAttribute(open, kAXDescriptionAttribute as String, "Open")
                } else {
                    builder.setAttribute(slot, kAXRoleAttribute as String, kAXButtonRole as String)
                    builder.setAttribute(slot, kAXDescriptionAttribute as String, "Audio Plugin")
                    builder.setAttribute(slot, kAXHelpAttribute as String, "Audio effect slot. Insert an audio effect.")
                }
                builder.setAttribute(slot, kAXPositionAttribute as String, axPoint(100, 300 + CGFloat(row) * 20))
                builder.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
                rows.append(slot)
            }
            builder.setChildren(strip, rows)
        }
    }

    private final class SpecBox: @unchecked Sendable {
        var specs: [AccessibilityChannel.PluginInsertSpec] = []
        var rolledBack = false
    }

    private func insert(
        _ chain: Chain, params: [String: String], after: [String?]
    ) async -> (ok: Bool, json: [String: Any], box: SpecBox) {
        var all = ["track": "0"]
        all.merge(params) { _, new in new }
        let box = SpecBox()
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: all,
            runtime: chain.runtime,
            selectPlugin: { spec, _, _, _ in
                box.specs.append(spec)
                chain.set(after)
                return .selected(.pressed(leaf: "Stereo"))
            },
            rollback: {
                box.rolledBack = true
                return true
            },
            readbackTimeoutMs: 50
        )
        let json = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
        return (result.isSuccess, json, box)
    }

    private static func encoded(_ path: [String]) -> String { AccessibilityChannel.encodeMenuPath(path) }

    // MARK: - Channel

    @Test("an Audio Units path walks that path plus each localized Stereo and reads the slot back under its last segment")
    func acceptedAudioUnitPath() async {
        let chain = Chain(["Channel EQ", nil])
        let r = await insert(
            chain, params: ["menu_path": Self.encoded(Self.auPath)],
            after: ["Channel EQ", "Frequency Selective Pan"]
        )
        let spec = r.box.specs.first
        #expect(spec?.canonicalName == "Frequency Selective Pan")
        #expect(spec?.menuPaths == AXLocalePolicy.pluginFormatStereo.labels.map { Self.auPath + [$0] })
        #expect(r.ok)
        #expect(r.json["state"] as? String == "A")
        #expect(r.json["slot"] as? Int == 1)
        #expect(r.json["menu_path"] as? [String] == Self.auPath)
        #expect(r.json["observed_plugin_name"] as? String == "Frequency Selective Pan")
        #expect(!r.box.rolledBack)
    }

    @Test("a '>'-joined path is the same path, and a matching plugin_name is taken")
    func joinedPathWithMatchingPluginName() async {
        let chain = Chain([nil])
        let r = await insert(
            chain,
            params: ["menu_path": "Audio Units > Measured Defaults > Frequency Selective Pan",
                     "plugin_name": "Frequency Selective Pan"],
            after: ["Frequency Selective Pan"]
        )
        #expect(r.box.specs.first?.menuPaths.first == Self.auPath + ["Stereo"])
        #expect(r.json["state"] as? String == "A")
    }

    @Test("a slot that prints a different label is State A only when the caller named that label")
    func slotNameAliasMatchesReadBack() async {
        let named = await insert(
            Chain([nil]), params: ["menu_path": Self.encoded(Self.auPath), "slot_name": "FSPan"],
            after: ["FSPan"]
        )
        #expect(named.json["state"] as? String == "A")
        #expect(named.json["observed_plugin_name"] as? String == "FSPan")
        #expect(named.json["accepted_slot_names"] as? [String] == ["Frequency Selective Pan", "FSPan"])

        let unnamed = await insert(
            Chain([nil]), params: ["menu_path": Self.encoded(Self.auPath)], after: ["FSPan"]
        )
        #expect(unnamed.json["state"] as? String == "B")
        #expect(unnamed.json["reason"] as? String == "readback_mismatch")
        #expect(unnamed.box.rolledBack)
    }

    @Test("a slot label cut to the slot width matches an Audio Unit, a stock spec still needs the whole name",
          arguments: ["Frequency S", "Frequency", "Frequency Sel…"])
    func truncatedSlotLabelMatchesAudioUnit(label: String) async {
        let r = await insert(Chain([nil]), params: ["menu_path": Self.encoded(Self.auPath)], after: [label])
        #expect(r.json["state"] as? String == "A")
        #expect(r.json["observed_plugin_name"] as? String == label)
        #expect(!r.box.rolledBack)

        let stock = AccessibilityChannel.PluginInsertSpec(
            canonicalName: "Channel EQ", aliases: ["Channel EQ"], menuPaths: []
        )
        #expect(!stock.matches("Channel"))
    }

    @Test("a cut label shorter than the minimum, or not a leading part of the name, does not match")
    func shortOrForeignLabelDoesNotMatch() async {
        for label in ["Fre", "Selective"] {
            let r = await insert(Chain([nil]), params: ["menu_path": Self.encoded(Self.auPath)], after: [label])
            #expect(r.json["state"] as? String == "B", "\(label)")
            #expect(r.json["reason"] as? String == "readback_mismatch", "\(label)")
        }
    }

    @Test("a path that does not start at Audio Units is refused before anything is pressed",
          arguments: [
              ["Utility", "Gain"] + ["x"],
              ["EQ", "Channel EQ", "x"],
              ["音訊單元：Apple", "AUPeakLimiter", "x"],
          ])
    func nonAudioUnitsPathRefused(path: [String]) async {
        let chain = Chain([nil])
        let r = await insert(chain, params: ["menu_path": Self.encoded(path)], after: ["x"])
        #expect(!r.ok)
        #expect(r.json["state"] as? String == "C")
        #expect(r.json["write_attempted"] as? Bool == false)
        let expected = path[0].hasPrefix("音訊單元")
            ? "audio_units_flat_manufacturer_items_unsupported" : "menu_path_not_audio_units"
        #expect(r.json["menu_path_refusal"] as? String == expected)
        #expect(r.box.specs.isEmpty)
        #expect(chain.builder.actionCalls.isEmpty)
    }

    @Test("a plugin_name that is not the path's last segment is refused before anything is pressed")
    func pluginNameMismatchRefused() async {
        let chain = Chain([nil])
        let r = await insert(
            chain, params: ["menu_path": Self.encoded(Self.auPath), "plugin_name": "Gain"], after: ["Gain"]
        )
        #expect(r.json["state"] as? String == "C")
        #expect(r.json["menu_path_refusal"] as? String == "plugin_name_menu_path_mismatch")
        #expect(r.box.specs.isEmpty)
        #expect(chain.builder.actionCalls.isEmpty)
    }

    @Test("a path ending in a channel configuration, or too short, is refused")
    func malformedPathsRefused() async {
        let configured = await insert(
            Chain([nil]), params: ["menu_path": Self.encoded(Self.auPath + ["Stereo"])], after: []
        )
        #expect(configured.json["menu_path_refusal"] as? String == "menu_path_names_channel_configuration")
        let short = await insert(
            Chain([nil]), params: ["menu_path": Self.encoded(["Audio Units", "Measured Defaults"])], after: []
        )
        #expect(short.json["menu_path_refusal"] as? String == "menu_path_malformed")
        #expect(configured.box.specs.isEmpty && short.box.specs.isEmpty)
    }

    @Test("slot_name without menu_path is refused; the stock path builds the spec it always did")
    func stockPathUnchanged() async {
        let refused = await insert(Chain([nil]), params: ["plugin_name": "Gain", "slot_name": "Gain"], after: [])
        #expect(refused.json["state"] as? String == "C")
        #expect(refused.box.specs.isEmpty)

        let r = await insert(Chain([nil]), params: ["plugin_name": "Gain"], after: ["Gain"])
        #expect(r.json["state"] as? String == "A")
        #expect(r.json["menu_path"] == nil)
        let spec = r.box.specs.first
        let stock = AccessibilityChannel.pluginInsertSpec(named: "Gain")
        #expect(spec?.canonicalName == stock?.canonicalName)
        #expect(spec?.menuPaths == stock?.menuPaths)
        #expect(spec?.menuPaths.first?.first == "Utility")
    }

    @Test("a menu with no Audio Units item says so in the refusal")
    func audioUnitsItemAbsentIsNamed() async {
        let chain = Chain([nil])
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "0", "menu_path": Self.encoded(Self.auPath)],
            runtime: chain.runtime,
            selectPlugin: { spec, _, _, _ in
                .noPathWalked(spec.menuPaths.map { _ in .segmentMissing("Audio Units") })
            },
            rollback: { true },
            readbackTimeoutMs: 50
        )
        let json = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
        #expect(json["state"] as? String == "C")
        #expect(json["audio_units_item_found"] as? Bool == false)
        #expect(json["menu_path"] as? [String] == Self.auPath)
        #expect(((json["hint"] as? String) ?? "").contains("zh_TW"))
    }

    // MARK: - Dispatcher

    private func dispatch(_ params: [String: Value]) async -> (result: CallTool.Result, ops: [(String, [String: String])]) {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility)
        await router.register(ax)
        var all: [String: Value] = ["track": .int(3), "confirmed": .bool(true)]
        all.merge(params) { _, new in new }
        let result = await MixerDispatcher.handle(command: "insert_plugin", params: all, router: router, cache: StateCache())
        return (result, await ax.executedOps)
    }

    @Test("the dispatcher forwards an array or joined menu_path and slot_name to the channel")
    func dispatcherRoutesMenuPath() async {
        let wire = AccessibilityChannel.encodeMenuPath(Self.auPath)
        for menuPath: Value in [.array(Self.auPath.map { .string($0) }),
                                .string("Audio Units > Measured Defaults > Frequency Selective Pan")] {
            let (result, ops) = await dispatch(["menu_path": menuPath, "slot_name": .string("FSPan")])
            #expect(!(result.isError ?? false))
            #expect(ops.count == 1)
            #expect(ops.first?.0 == "plugin.insert")
            #expect(ops.first?.1 == [
                "track": "3", "plugin_name": "Frequency Selective Pan", "menu_path": wire, "slot_name": "FSPan",
            ])
        }
    }

    @Test("the dispatcher refuses a non-Audio-Units path, a mismatched name and an orphan slot_name before routing")
    func dispatcherRefusesBeforeRoute() async {
        let refusals: [[String: Value]] = [
            ["menu_path": .array([.string("Utility"), .string("Gain"), .string("x")])],
            ["menu_path": .array(Self.auPath.map { .string($0) }), "plugin_name": .string("Gain")],
            ["plugin_name": .string("Gain"), "slot_name": .string("Gain")],
            ["menu_path": .int(7)],
        ]
        for params in refusals {
            let (result, ops) = await dispatch(params)
            #expect(result.isError ?? false)
            #expect(sharedToolText(result).contains("invalid_params"), "\(params)")
            #expect(ops.isEmpty)
        }
    }
}
