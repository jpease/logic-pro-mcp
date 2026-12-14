import ApplicationServices
import Foundation

/// Writes one Controls-view row of a plug-in that has no `VerifiedPluginCatalog`
/// id, addressed by its row label, for `logic_plugins.set_host_parameter`.
///
/// The row is bound through the same producer `get_host_parameter_manifest`
/// reads (`ControlsViewParameterEnumerator.enumerate`) in the same acquired
/// window, so the gate below is the manifest's own classification of that row.
/// Two row shapes are accepted:
///
/// - `single_slider`: the row's one supported control is an AXSlider and the
///   manifest reports `value_is_settable: true`.
/// - `display_slider_pair`: the stock Controls composite measured on
///   2026-09-02 (an AXGroup-wrapped AXSlider, a bare AXSlider and its
///   AXValueIndicator in the label's cell). The manifest classifies it
///   `refused_ambiguous_control_AXSlider,AXSlider` because it never chooses a
///   control. This writer chooses by AX facts, never by traversal position:
///   the only slider whose AXValue is settable or, when both are, the only
///   slider that carries an AXValueDescription. Its read-back is the existing
///   `ControlsViewParameterReader` `.numericDisplay` observation, which
///   requires every raw value in the row to agree.
///
/// `value` is the slider's raw AXValue (a number), never its display text; the
/// display is returned beside it. State A needs the read-back within
/// `tolerance` of the request: 1e-4 of the slider's AXMinValue..AXMaxValue span,
/// or 1e-4 of max(1, |value|) when AX exposes no usable range. Audio Unit
/// parameters are Float32, so a faithful write moves a value by about 1e-7 of
/// its magnitude; 1e-4 admits that rounding while still exposing any coarser
/// quantisation (fewer than 10,000 steps across the range) as State B with the
/// observed value.
///
/// The 2026-09-02 measurement found a stock Controls-view slider inert under
/// an AXValue write that reported success. Nothing here treats a write status
/// as evidence; only the re-read row decides the outcome.
enum ControlsViewHostParameterWriter {
    static let toleranceFraction = 1e-4
    static let readbackTimeout: TimeInterval = 0.75
    static let readbackPollInterval: TimeInterval = 0.05

    enum RowShape: String, Sendable {
        case singleSlider = "single_slider"
        case displaySliderPair = "display_slider_pair"
    }

    struct Sample: Equatable {
        let raw: Double
        let display: String?
    }

    enum SampleResult: Equatable {
        case read(Sample)
        case unavailable(String)
    }

    struct Target {
        let observedLabel: String
        let rowIndex: Int
        let classification: String
        let shape: RowShape
        let control: AXUIElement
        let before: Sample
        let minValue: Double?
        let maxValue: Double?
        let tolerance: Double
        let toleranceBasis: String

        var evidence: [String: Any] {
            [
                "observed_row_label": observedLabel,
                "row_index": rowIndex,
                "row_classification": classification,
                "row_shape": shape.rawValue,
                "before_raw_value": before.raw,
                "before_value_description": before.display ?? NSNull(),
                "slider_min_value": minValue ?? NSNull(),
                "slider_max_value": maxValue ?? NSNull(),
                "tolerance": tolerance,
                "tolerance_basis": toleranceBasis,
            ]
        }
    }

    /// A pre-write refusal. Nothing has been written when one is returned.
    struct Refusal: Error {
        let error: HonestContract.FailureError
        let reason: String
        let observation: String
        var extras: [String: Any] = [:]
    }

    struct Outcome {
        enum Verdict: Equatable {
            case matched
            case mismatched
            case unreadable(String)
            case contextEnded
        }

        let verdict: Verdict
        let writeStatusAccepted: Bool
        let observed: Sample?
        let sampleCount: Int
        let waitedMilliseconds: Int
    }

    // MARK: - Binding

    /// Bind `rowLabel` to one row of `observation` and its control in `window`,
    /// and read the value before any write. `rowLabel` matches a row's
    /// `observed_label` or that label without its trailing colon (the
    /// manifest's `parameters[].name`), exactly and case-sensitively.
    static func plan(
        rowLabel requestedLabel: String,
        requested: Double,
        observation: ControlsViewParameterEnumerator.Result,
        window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<Target, Refusal> {
        let wanted = requestedLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = observation.rowObservations
        let matches = rows.filter { row in
            guard let label = row.observedLabel else { return false }
            return label == wanted || colonStripped(label) == wanted
        }
        guard let row = matches.first else {
            return .failure(Refusal(
                error: .paramControlNotFound,
                reason: "row_absent",
                observation: "no Controls-view row is labelled '\(wanted)'",
                extras: ["observed_row_labels": rows.compactMap(\.observedLabel)]
            ))
        }
        // The control locator compares labels case-insensitively without a
        // trailing colon, so a second row equal under that rule would make it
        // refuse; report the ambiguity here instead of binding either row.
        let locatorPeers = rows.filter { normalized($0.observedLabel ?? "") == normalized(wanted) }
        guard matches.count == 1, locatorPeers.count == 1, let label = row.observedLabel else {
            return .failure(Refusal(
                error: .paramControlNotFound,
                reason: "row_ambiguous",
                observation: "\(max(matches.count, locatorPeers.count)) Controls-view rows carry the label '\(wanted)'"
            ))
        }
        let classification = row.classification.signatureState
        var rowEvidence: [String: Any] = [
            "observed_row_label": label,
            "row_index": row.rowIndex,
            "row_classification": classification,
            "control_roles": row.controlRoles,
            "value_is_settable": row.valueIsSettable.map { $0 as Any } ?? NSNull(),
        ]
        let shape: RowShape
        switch row.classification {
        case .parameter(.slider, _):
            guard row.valueIsSettable == true else {
                return .failure(Refusal(
                    error: .unsupportedParamReadback,
                    reason: "row_value_not_settable",
                    observation: "the manifest reports this row's AXSlider value as not settable",
                    extras: rowEvidence
                ))
            }
            shape = .singleSlider
        case let .refusedAmbiguousControl(roles) where roles == ["AXSlider", "AXSlider"]:
            shape = .displaySliderPair
        case let .parameter(role, _):
            return .failure(Refusal(
                error: .unsupportedParamReadback,
                reason: "unsupported_control_role",
                observation: "the row's control is \(role.rawValue); only an AXSlider row takes a numeric value",
                extras: rowEvidence
            ))
        default:
            return .failure(Refusal(
                error: .unsupportedParamReadback,
                reason: "row_refused_by_manifest",
                observation: "the manifest classifies this row as \(classification)",
                extras: rowEvidence
            ))
        }

        let controls: [AXUIElement]
        switch ControlsViewBooleanParameterWriter.rowControls(label: label, in: window, runtime: runtime) {
        case let .success(found): controls = found
        case let .failure(failure):
            return .failure(Refusal(
                error: .paramControlNotFound,
                reason: "row_controls_unresolved",
                observation: failure.observation,
                extras: rowEvidence
            ))
        }
        guard let roles = roles(of: controls, runtime: runtime),
              matchesShape(shape, roles: roles) else {
            return .failure(Refusal(
                error: .paramControlNotFound,
                reason: "row_shape_changed",
                observation: "the row's controls no longer have the \(shape.rawValue) shape the manifest observed",
                extras: rowEvidence
            ))
        }
        let sliders = zip(controls, roles).filter { $0.1 == (kAXSliderRole as String) }.map(\.0)
        let settable = sliders.filter {
            AXHelpers.isAttributeSettable($0, kAXValueAttribute as String, runtime: runtime) == true
        }
        let control: AXUIElement
        switch settable.count {
        case 1:
            control = settable[0]
        case 0:
            return .failure(Refusal(
                error: .unsupportedParamReadback,
                reason: "row_value_not_settable",
                observation: "no AXSlider in the row reports a settable AXValue",
                extras: rowEvidence
            ))
        default:
            let described = settable.filter { slider in
                guard case let .success(.some(text)) = AXHelpers.getAttributeResult(
                    slider, kAXValueDescriptionAttribute as String, runtime: runtime
                ) as Result<String?, AXHelpers.AXStatusError> else { return false }
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard described.count == 1 else {
                return .failure(Refusal(
                    error: .paramControlNotFound,
                    reason: "write_control_ambiguous",
                    observation: "\(settable.count) settable AXSliders share the row and \(described.count) carry a display; no slider is chosen by position",
                    extras: rowEvidence
                ))
            }
            control = described[0]
        }

        let before: Sample
        switch sample(shape: shape, label: label, in: window, runtime: runtime) {
        case let .read(observed): before = observed
        case let .unavailable(status):
            rowEvidence["parameter_read_status"] = status
            return .failure(Refusal(
                error: .readbackUnavailable,
                reason: "before_value_unreadable",
                observation: "the row's value could not be read before the write (\(status))",
                extras: rowEvidence
            ))
        }

        let minValue = number(control, kAXMinValueAttribute as String, runtime: runtime)
        let maxValue = number(control, kAXMaxValueAttribute as String, runtime: runtime)
        let tolerance: Double
        let basis: String
        if let minValue, let maxValue, maxValue > minValue {
            guard requested >= minValue, requested <= maxValue else {
                rowEvidence["slider_min_value"] = minValue
                rowEvidence["slider_max_value"] = maxValue
                return .failure(Refusal(
                    error: .invalidParams,
                    reason: "value_out_of_range",
                    observation: "value \(requested) is outside the slider's AXMinValue..AXMaxValue \(minValue)...\(maxValue)",
                    extras: rowEvidence
                ))
            }
            tolerance = toleranceFraction * (maxValue - minValue)
            basis = "1e-4 of the slider's AXMinValue..AXMaxValue span"
        } else {
            tolerance = toleranceFraction * max(1, abs(requested))
            basis = "1e-4 of max(1, |value|); the slider exposes no usable AXMinValue..AXMaxValue"
        }
        return .success(Target(
            observedLabel: label,
            rowIndex: row.rowIndex,
            classification: classification,
            shape: shape,
            control: control,
            before: before,
            minValue: minValue,
            maxValue: maxValue,
            tolerance: tolerance,
            toleranceBasis: basis
        ))
    }

    // MARK: - Write and read-back

    /// Write `requested` to the bound control's AXValue, then re-read the same
    /// row until it matches within tolerance (confirmed by a second sample) or
    /// `readbackTimeout` passes. `isCurrent` is asked before the write and
    /// before every sample; once it answers false no further AX is touched.
    static func writeAndReadBack(
        _ target: Target,
        requested: Double,
        in window: AXUIElement,
        runtime: AXHelpers.Runtime,
        isCurrent: () -> Bool
    ) -> Outcome {
        let accepted = AXHelpers.setAttribute(
            target.control,
            kAXValueAttribute as String,
            NSNumber(value: requested),
            runtime: runtime
        )
        let started = Date()
        let deadline = started.addingTimeInterval(readbackTimeout)
        var samples = 0
        var last: SampleResult?
        var previousSampleMatched = false
        func finish(_ verdict: Outcome.Verdict, _ observed: Sample?) -> Outcome {
            Outcome(
                verdict: verdict,
                writeStatusAccepted: accepted,
                observed: observed,
                sampleCount: samples,
                waitedMilliseconds: Int((Date().timeIntervalSince(started) * 1_000).rounded())
            )
        }
        while true {
            guard isCurrent() else { return finish(.contextEnded, nil) }
            let current = sample(shape: target.shape, label: target.observedLabel, in: window, runtime: runtime)
            samples += 1
            last = current
            if case let .read(observed) = current, abs(observed.raw - requested) <= target.tolerance {
                // One matching sample can be a transient during re-render; the
                // next one must match too before State A is claimed.
                if previousSampleMatched { return finish(.matched, observed) }
                previousSampleMatched = true
                continue
            }
            previousSampleMatched = false
            guard Date() < deadline else { break }
            Thread.sleep(forTimeInterval: readbackPollInterval)
        }
        switch last {
        case let .read(observed):
            return finish(.mismatched, observed)
        case let .unavailable(status):
            return finish(.unreadable(status), nil)
        case nil:
            return finish(.unreadable("not_sampled"), nil)
        }
    }

    /// One read of the row's numeric value and display, re-locating the row by
    /// its label so a re-rendered table is read as it now is.
    static func sample(
        shape: RowShape,
        label: String,
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> SampleResult {
        switch shape {
        case .displaySliderPair:
            switch ControlsViewParameterReader.observe(kind: .numericDisplay, label: label, in: window, runtime: runtime) {
            case let .read(raw, display):
                guard let value = raw as? Double, value.isFinite else { return .unavailable("malformed") }
                return .read(Sample(raw: value, display: display))
            case let .unavailable(status):
                return .unavailable(status)
            }
        case .singleSlider:
            let controls: [AXUIElement]
            switch ControlsViewBooleanParameterWriter.rowControls(label: label, in: window, runtime: runtime) {
            case let .success(found): controls = found
            case let .failure(failure): return .unavailable(failure.rawValue)
            }
            guard let roles = roles(of: controls, runtime: runtime) else { return .unavailable("unreadable") }
            guard matchesShape(.singleSlider, roles: roles) else { return .unavailable("control_shape_unconfirmed") }
            guard let raw = number(controls[0], kAXValueAttribute as String, runtime: runtime) else {
                return .unavailable("absent")
            }
            let display: String?
            switch AXHelpers.getAttributeResult(
                controls[0], kAXValueDescriptionAttribute as String, runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(text):
                let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                display = trimmed.isEmpty ? nil : trimmed
            case let .failure(error) where error.isDefinitiveAbsence:
                display = nil
            case .failure:
                return .unavailable("unreadable")
            }
            return .read(Sample(raw: raw, display: display))
        }
    }

    // MARK: - AX reads

    private static func matchesShape(_ shape: RowShape, roles: [String]) -> Bool {
        let sliders = roles.filter { $0 == (kAXSliderRole as String) }.count
        switch shape {
        case .singleSlider:
            return roles.count == 1 && sliders == 1
        case .displaySliderPair:
            return roles.count == 3 && sliders == 2
                && roles.filter { $0 == (kAXValueIndicatorRole as String) }.count == 1
        }
    }

    private static func roles(of controls: [AXUIElement], runtime: AXHelpers.Runtime) -> [String]? {
        var roles: [String] = []
        for control in controls {
            guard case let .success(.some(role)) = AXHelpers.getAttributeResult(
                control, kAXRoleAttribute as String, runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> else { return nil }
            roles.append(role)
        }
        return roles
    }

    private static func number(_ element: AXUIElement, _ attribute: String, runtime: AXHelpers.Runtime) -> Double? {
        guard case let .success(.some(raw)) = AXHelpers.getAttributeResult(
            element, attribute, runtime: runtime
        ) as Result<AnyObject?, AXHelpers.AXStatusError> else { return nil }
        let value: Double?
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.doubleValue
        } else if let text = raw as? String {
            value = Double(text)
        } else {
            value = nil
        }
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func colonStripped(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutColon = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : trimmed
        return withoutColon.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalized(_ label: String) -> String {
        colonStripped(label).lowercased()
    }
}
