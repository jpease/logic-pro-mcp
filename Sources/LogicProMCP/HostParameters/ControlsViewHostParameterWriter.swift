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
/// - `numeric_scrubber`: the Logic 13.0 numeric cell
///   (`ControlsViewParameterEnumerator.NumericScrubber`): a direct-child
///   AXSlider beside an AXShowMenu AXGroup that holds a stepper AXSlider and
///   whose AXValue is the display text. Measured live 2026-12-14: an AXValue
///   write to the direct-child slider lands exactly; the same write to the
///   stepper moves the value one step. The direct-child slider is written.
///   State A needs it to read back the request rounded to its integer step,
///   with the stepper agreeing; the group's text is the display.
///
/// Any other multi-slider row stays refused, as the manifest classifies it.
///
/// `value` is the slider's raw AXValue (a number), never its display text; the
/// display is returned beside it. A `single_slider` row reaches State A with
/// the read-back within `tolerance` of the request: 1e-4 of the slider's AXMinValue..AXMaxValue span,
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
        case numericScrubber = "numeric_scrubber"
    }

    struct Sample: Equatable {
        let raw: Double
        let display: String?
        /// A numeric scrubber's stepper AXValue; nil for a single slider.
        var stepperRaw: Double? = nil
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

        /// The raw value a faithful write of `requested` reads back as: a
        /// numeric scrubber's slider moves in integer steps.
        func expectedValue(for requested: Double) -> Double {
            shape == .numericScrubber ? requested.rounded() : requested
        }

        func matches(_ observed: Sample, requested: Double) -> Bool {
            let expected = expectedValue(for: requested)
            guard abs(observed.raw - expected) <= tolerance else { return false }
            guard shape == .numericScrubber else { return true }
            return observed.stepperRaw == observed.raw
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

        // A two-control slider row is a parameter only as a numeric scrubber;
        // its write target is the direct-child slider, never the stepper.
        let shape: RowShape = row.controlRoles.count == 2 ? .numericScrubber : .singleSlider
        let control: AXUIElement
        switch shape {
        case .numericScrubber:
            guard let scrubber = ControlsViewParameterEnumerator.numericScrubber(
                rowLabel: label, in: window, runtime: runtime
            ) else {
                return .failure(Refusal(
                    error: .paramControlNotFound,
                    reason: "row_shape_changed",
                    observation: "the row no longer has the numeric_scrubber shape the manifest observed",
                    extras: rowEvidence
                ))
            }
            control = scrubber.slider
        case .singleSlider:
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
            guard let roles = roles(of: controls, runtime: runtime), isSingleSlider(roles) else {
                return .failure(Refusal(
                    error: .paramControlNotFound,
                    reason: "row_shape_changed",
                    observation: "the row's controls no longer have the single_slider shape the manifest observed",
                    extras: rowEvidence
                ))
            }
            control = controls[0]
        }
        guard AXHelpers.isAttributeSettable(control, kAXValueAttribute as String, runtime: runtime) == true else {
            return .failure(Refusal(
                error: .unsupportedParamReadback,
                reason: "row_value_not_settable",
                observation: "the row's AXSlider does not report a settable AXValue",
                extras: rowEvidence
            ))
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
        var tolerance: Double
        var basis: String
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
        if shape == .numericScrubber {
            tolerance = 0
            basis = "exact after rounding the value to the slider's integer step, with the group's stepper slider agreeing"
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
            if case let .read(observed) = current, target.matches(observed, requested: requested) {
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
        case .numericScrubber:
            guard let scrubber = ControlsViewParameterEnumerator.numericScrubber(
                rowLabel: label, in: window, runtime: runtime
            ) else { return .unavailable("control_shape_unconfirmed") }
            guard let raw = number(scrubber.slider, kAXValueAttribute as String, runtime: runtime),
                  let stepper = number(scrubber.stepper, kAXValueAttribute as String, runtime: runtime) else {
                return .unavailable("absent")
            }
            return .read(Sample(
                raw: raw,
                display: ControlsViewParameterEnumerator.scrubberDisplay(of: scrubber, runtime: runtime),
                stepperRaw: stepper
            ))
        case .singleSlider:
            let controls: [AXUIElement]
            switch ControlsViewBooleanParameterWriter.rowControls(label: label, in: window, runtime: runtime) {
            case let .success(found): controls = found
            case let .failure(failure): return .unavailable(failure.rawValue)
            }
            guard let roles = roles(of: controls, runtime: runtime) else { return .unavailable("unreadable") }
            guard isSingleSlider(roles) else { return .unavailable("control_shape_unconfirmed") }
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

    private static func isSingleSlider(_ roles: [String]) -> Bool {
        roles == [kAXSliderRole as String]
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
