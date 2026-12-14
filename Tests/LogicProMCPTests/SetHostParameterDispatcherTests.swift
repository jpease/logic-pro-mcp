import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #2152: `logic_plugins.set_host_parameter` refuses at the dispatcher, before
/// any channel runs, when the write is unconfirmed or its input is malformed.
/// The live-path outcomes (State A/B/C against a fake AX tree) are in
/// `PluginSetParamVerifiedLiveTests`.
@Suite("set_host_parameter dispatcher gate")
struct SetHostParameterDispatcherTests {
    private static func dispatch(_ params: [String: Value]) async -> (text: String, isError: Bool, channelRan: Bool) {
        let router = ChannelRouter()
        let accessibility = MockChannel(id: .accessibility)
        await router.register(accessibility)
        let result = await PluginsDispatcher.handle(
            verifiedGate: VerifiedOpGate(),
            command: "set_host_parameter",
            params: params,
            router: router,
            cache: StateCache(),
            targetRegistry: TargetRegistry()
        )
        return (sharedToolText(result), result.isError ?? false, !(await accessibility.executedOps.isEmpty))
    }

    private static let complete: [String: Value] = [
        "target_ref": .string("ins_00000000-0000-0000-0000-000000002152"),
        "row_label": .string("Low Pan"),
        "value": .double(0.55),
        "confirmed": .bool(true),
    ]

    @Test("an unconfirmed write is refused as confirmation_required before any channel runs")
    func unconfirmedWriteIsRefused() async {
        // `Value` is nil-literal convertible (JSON null), so absence is spelled
        // as removal rather than a nil element.
        for confirmation in [Value?.none, .some(.bool(false))] {
            var params = Self.complete
            if let confirmation { params["confirmed"] = confirmation } else { params.removeValue(forKey: "confirmed") }
            let outcome = await Self.dispatch(params)
            #expect(outcome.isError)
            #expect(outcome.text.contains("confirmation_required"), "\(outcome.text)")
            #expect(!outcome.channelRan)
        }
    }

    @Test("malformed input is refused as invalid_params before any channel runs")
    func malformedInputIsRefused() async {
        let malformed: [[String: Value?]] = [
            ["value": .string("loud")],
            ["value": nil],
            ["row_label": .string("  ")],
            ["target_ref": nil],
            ["confirmed": .string("yes")],
            ["param": .string("low_pan")],
        ]
        for change in malformed {
            var params = Self.complete
            for (key, value) in change { params[key] = value }
            let outcome = await Self.dispatch(params)
            #expect(outcome.isError)
            #expect(outcome.text.contains("invalid_params"), "\(change): \(outcome.text)")
            #expect(!outcome.channelRan)
        }
    }

    @Test("the registry requires confirmation and a physical insert reference, routed to Accessibility alone")
    func registryContract() throws {
        let spec = try #require(OperationRegistry.spec(tool: "logic_plugins", command: "set_host_parameter"))
        #expect(spec.id == .pluginsSetHostParameter)
        #expect(spec.mutability == Mutability.`mutating`)
        #expect(spec.confirmation == .l2)
        #expect(spec.indexBinding == .refRequired)
        #expect(spec.allowedParams == ["confirmed", "project_ref", "row_label", "target_ref", "value"])
        #expect(ChannelRouter.routingTable["plugin.set_host_parameter"] == [.accessibility])
    }
}
