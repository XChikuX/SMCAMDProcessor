//
//  PStateEditorView.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 3/10/20 (as PStateEditorViewController).
//
//  0.7.7 (FR-A12): The P-State editor in SwiftUI, shown as a sheet on the main window. The
//  table logic is the old controller's, unchanged: reserved bits come from the live table
//  (FR-A7), out-of-range values are refused instead of masked, Import validates the file,
//  and the driver's own checks (FR-K11) report through the same alerts.
//

import SwiftUI
import UniformTypeIdentifiers
import IOKit

@Observable
final class PStateEditorModel {

    /// One editable field of a PStateDef row, with its width (PStateDef layout, coreboot
    /// soc/amd/*/include/soc/msr.h). CpuVid is shown as 9 bits: VID[7:0] in bits 21:14 plus
    /// VID[8] in bit 32, which SVI3 parts use and SVI2 parts keep at zero.
    enum Field: String, CaseIterable, Identifiable {
        case iddDiv = "IddDiv", iddValue = "IddValue", cpuVid = "CpuVid", cpuDfsId = "CpuDfsId", cpuFid = "CpuFid"
        var id: String { rawValue }
        var maximum: UInt32 {
            switch self {
            case .iddDiv: return 0x3
            case .iddValue: return 0xff
            case .cpuVid: return 0x1ff
            case .cpuDfsId: return 0x3f
            case .cpuFid: return 0xff
            }
        }
    }

    struct Row: Identifiable, Equatable {
        let id: Int
        var enabled: Bool
        var values: [Field: UInt32]
        func value(_ field: Field) -> UInt32 { values[field] ?? 0 }
    }

    struct Alert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private(set) var rows: [Row] = []
    private(set) var changed = false
    var alert: Alert?

    /// 0.7.6 (FR-A7): The raw MSR values the rows were loaded from. Bits the editor does not
    /// show (reserved bits 62:33) are carried over from here instead of being written as zero.
    private var raw: [UInt64] = []
    private static let preservedMask: UInt64 = 0x7FFFFFFE00000000 // bits 62:33

    init() { loadFromDriver() }

    private func loadFromDriver() {
        raw = ProcessorModel.shared.getPStateDef()
        rows = raw.enumerated().map { Self.row(id: $0.offset, value: $0.element) }
    }

    static func row(id: Int, value v: UInt64) -> Row {
        Row(id: id, enabled: (v >> 63) == 1, values: [
            .iddDiv: UInt32((v >> 30) & 0x3),
            .iddValue: UInt32((v >> 22) & 0xff),
            .cpuVid: UInt32((v >> 14) & 0xff) | (UInt32((v >> 32) & 0x1) << 8),
            // CpuDfsId is bits [13:8] — six bits, same mask the kernel uses.
            .cpuDfsId: UInt32((v >> 8) & 0x3f),
            .cpuFid: UInt32(v & 0xff)
        ])
    }

    static func value(_ row: Row, base: UInt64 = 0) -> UInt64 {
        var r: UInt64 = base & preservedMask
        r |= (row.enabled ? 1 : 0) << 63
        r |= (UInt64(row.value(.iddDiv)) & 0x3) << 30
        r |= (UInt64(row.value(.iddValue)) & 0xff) << 22
        r |= (UInt64(row.value(.cpuVid)) & 0xff) << 14
        r |= ((UInt64(row.value(.cpuVid)) >> 8) & 0x1) << 32
        r |= (UInt64(row.value(.cpuDfsId)) & 0x3f) << 8
        r |= UInt64(row.value(.cpuFid)) & 0xff
        return r
    }

    private func rowValues() -> [UInt64] {
        rows.map { Self.value($0, base: $0.id < raw.count ? raw[$0.id] : 0) }
    }

    // Core frequency in MHz = 200 * CpuFid / CpuDfsId (families 17h/19h).
    func speed(_ row: Row) -> Float {
        let dfs = row.value(.cpuDfsId)
        guard dfs != 0 else { return 0 }
        return Float(row.value(.cpuFid)) / Float(dfs) * 200.0
    }

    func scale(_ row: Row) -> Float {
        guard let first = rows.first else { return 0 }
        let base = speed(first)
        return base > 0 ? speed(row) / base : 0
    }

    // MARK: - Editing

    func setEnabled(_ enabled: Bool, row: Int) {
        guard rows.indices.contains(row) else { return }
        rows[row].enabled = enabled
        changed = true
    }

    /// 0.7.6 (FR-A7): Values wider than the field are refused; they used to be masked
    /// silently, so a typo could write a completely different value. Returns false when the
    /// text was refused (the field then shows the old value again).
    @discardableResult
    func set(_ field: Field, row: Int, text: String) -> Bool {
        guard rows.indices.contains(row) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let value = UInt32(trimmed, radix: 16), value <= field.maximum else {
            alertInvalidInput(field)
            return false
        }
        if rows[row].values[field] != value {
            rows[row].values[field] = value
            changed = true
        }
        return true
    }

    /// Sets the row's speed as a multiple of P0's (row 0 itself is the reference).
    @discardableResult
    func setScale(row: Int, text: String) -> Bool {
        guard row > 0, rows.indices.contains(row), let first = rows.first,
              let scale = Float(text.trimmingCharacters(in: .whitespaces)), scale.isFinite, scale > 0 else { return false }
        let target = speed(first) * scale
        let speed = target.isFinite && target > 0 ? UInt32(min(target, Float(UInt32.max))) : 0
        let targetFid = Float(speed) / 200.0 * Float(rows[row].value(.cpuDfsId))
        // CpuFid is 8 bits; a NaN or out-of-range value used to trap in UInt32().
        rows[row].values[.cpuFid] = targetFid.isFinite ? UInt32(max(0, min(255, targetFid))) : rows[row].value(.cpuFid)
        changed = true
        return true
    }

    // MARK: - Actions

    func apply() {
        guard rows.count == 8 else { return }
        let err = ProcessorModel.shared.setPState(def: rowValues())
        if err == Int(kIOReturnNotPrivileged) {
            alert = Alert(title: NSLocalizedString("Unable to Set PStateDef", comment: "Alert title shown when applying P-State settings fails"),
                          message: NSLocalizedString("""
            Action was denied as current user does not have enough privilege,
            or was canceled by current user.


            Run AMD Power Gadget as root user or disable privilege check with boot-arg '-amdpnopchk'

            Otherwise, click 'Once' in the warning message to allow this change.
            """, comment: "Alert message shown when applying P-State settings fails"))
        } else if err == Int(kIOReturnBadArgument) {
            // 0.7.6 (FR-A7): The driver validates the table before writing anything.
            alert = Alert(title: NSLocalizedString("PStateDef Was Rejected", comment: "Alert title shown when the driver refuses a P-State table"),
                          message: NSLocalizedString("""
            The driver refused this table and wrote nothing. Each enabled P-State must use a valid \
            divisor (CpuDfsId 08-1A, or an even value up to 3E) and a CpuVid inside the range the \
            firmware's own P-States use. The system log has the exact reason.
            """, comment: "Alert message shown when the driver refuses a P-State table"))
        } else if err == Int(kIOReturnNotReady) {
            alert = Alert(title: NSLocalizedString("Unable to Set PStateDef", comment: "Alert title shown when applying P-State settings fails"),
                          message: NSLocalizedString("The driver has not finished reading the firmware P-State table yet. Try again in a few seconds.", comment: "Alert message shown when the firmware P-State table is not available yet"))
        } else if err != 0 {
            // The driver attempted the write but the readback verification failed — not an
            // authorization problem.
            alert = Alert(title: NSLocalizedString("PStateDef Was Not Verified", comment: "Alert title shown when the driver could not read the P-State table back after writing it"),
                          message: NSLocalizedString("""
            The driver wrote the P-State table, but reading it back did not match the requested values,
            so the write is reported as failed. The cached table was left unchanged; the CPU may now
            hold a partially applied table.

            Re-apply the settings, or reboot to return to the firmware defaults.
            """, comment: "Alert message shown when P-State write verification fails"))
        } else {
            loadFromDriver()
            changed = false
        }
    }

    func revert() {
        ProcessorModel.shared.refreshPStateDef()
        loadFromDriver()
        changed = false
    }

    private static var fileType: UTType { UTType(filenameExtension: "pstate") ?? .propertyList }

    // 0.7.6 (FR-A7): Import validates the file; imported rows are not applied until Apply,
    // so the import marks the table as changed. The live table's reserved bits are kept.
    func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.fileType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let list = NSArray(contentsOf: url) as? [NSNumber], list.count == 8 else {
            alert = Alert(title: NSLocalizedString("Invalid P-State File", comment: "Alert title shown when an imported P-State file cannot be used"),
                          message: NSLocalizedString("The file must contain exactly 8 P-State definitions saved by this application.", comment: "Alert message shown when an imported P-State file cannot be used"))
            return
        }
        rows = list.enumerated().map { Self.row(id: $0.offset, value: $0.element.uint64Value) }
        changed = true
    }

    func exportFile() {
        let panel = NSSavePanel()
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [Self.fileType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let values = rowValues().map { NSNumber(value: $0) }
        if !(values as NSArray).write(to: url, atomically: true) {
            alert = Alert(title: NSLocalizedString("Export Failed", comment: "Alert title shown when the P-State file cannot be written"),
                          message: url.path)
        }
    }

    private func alertInvalidInput(_ field: Field) {
        var message = NSLocalizedString("Please type in numbers in hexadecimal.", comment: "Alert message shown when a non-hexadecimal value is entered")
        message += " " + String(format: NSLocalizedString("The largest value for %@ is %X.", comment: "Alert detail with the largest value a P-State field accepts"), field.rawValue, field.maximum)
        alert = Alert(title: NSLocalizedString("Invalid Input", comment: "Alert title shown when a non-hexadecimal value is entered"), message: message)
    }
}

// MARK: - View

struct PStateEditorView: View {
    @State private var model = PStateEditorModel()
    @State private var confirmsClose = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(NSLocalizedString("P-State Editor", comment: "Title of the P-State editor"))
                    .font(.title2.weight(.semibold))
                Text(NSLocalizedString("Values are hexadecimal. Speed = 200 × CpuFid ÷ CpuDfsId MHz. Scale sets a step's speed relative to P0. Nothing is written until you click Apply.", comment: "P-State editor explanation"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Table(model.rows) {
                TableColumn(NSLocalizedString("ID", comment: "P-State table column")) { row in
                    Text("P\(row.id)").monospacedDigit().foregroundStyle(.secondary)
                }
                .width(36)
                TableColumn(NSLocalizedString("Enabled", comment: "P-State table column")) { row in
                    Toggle("", isOn: Binding(get: { row.enabled }, set: { model.setEnabled($0, row: row.id) }))
                        .labelsHidden()
                        .accessibilityLabel(String(format: NSLocalizedString("P%d enabled", comment: "Accessibility label of a P-State enable switch"), row.id))
                }
                .width(60)
                TableColumn(PStateEditorModel.Field.iddDiv.rawValue) { row in hexField(.iddDiv, row) }
                    .width(min: 56, ideal: 76)
                TableColumn(PStateEditorModel.Field.iddValue.rawValue) { row in hexField(.iddValue, row) }
                    .width(min: 56, ideal: 76)
                TableColumn(PStateEditorModel.Field.cpuVid.rawValue) { row in hexField(.cpuVid, row) }
                    .width(min: 56, ideal: 76)
                TableColumn(PStateEditorModel.Field.cpuDfsId.rawValue) { row in hexField(.cpuDfsId, row) }
                    .width(min: 56, ideal: 76)
                TableColumn(PStateEditorModel.Field.cpuFid.rawValue) { row in hexField(.cpuFid, row) }
                    .width(min: 56, ideal: 76)
                TableColumn(NSLocalizedString("Speed", comment: "P-State table column")) { row in
                    Text(String(format: NSLocalizedString("%.0f MHz", comment: "P-State speed cell"), model.speed(row)))
                        .monospacedDigit()
                }
                .width(min: 80, ideal: 96)
                TableColumn(NSLocalizedString("Scale", comment: "P-State table column")) { row in
                    EditableCell(text: String(format: "%.3f", model.scale(row)),
                                 label: String(format: NSLocalizedString("P%d scale", comment: "Accessibility label of a P-State scale field"), row.id),
                                 disabled: row.id == 0) {
                        model.setScale(row: row.id, text: $0)
                    }
                }
                .width(min: 64, ideal: 80)
            }
            .scrollContentBackground(.hidden)
            .alternatingRowBackgrounds(.disabled)
            .background(PastelCardBackground(tint: Pastel.lavender, cornerRadius: 12))
            .frame(minHeight: 260)

            HStack {
                Button(NSLocalizedString("Import…", comment: "P-State editor button")) { model.importFile() }
                Button(NSLocalizedString("Export…", comment: "P-State editor button")) { model.exportFile() }
                Spacer()
                Button(NSLocalizedString("Revert", comment: "P-State editor button")) { model.revert() }
                    .disabled(!model.changed)
                Button(NSLocalizedString("Close", comment: "P-State editor button"), role: .cancel) {
                    if model.changed { confirmsClose = true } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("Apply", comment: "P-State editor button")) { model.apply() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.rows.count != 8)
            }
        }
        .padding(20)
        .background { PastelBackground().ignoresSafeArea() }
        .tint(Pastel.accent)
        .frame(minWidth: 860, idealWidth: 900, minHeight: 440)
        .alert(model.alert?.title ?? "",
               isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button(NSLocalizedString("Done", comment: "Button title to close the alert"), role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .confirmationDialog(NSLocalizedString("Your changes will not be saved", comment: "Alert title shown when closing the P-State editor with unsaved changes"),
                            isPresented: $confirmsClose) {
            Button(NSLocalizedString("Close without saving", comment: "Button title to close the window discarding changes"), role: .destructive) { dismiss() }
            Button(NSLocalizedString("Cancel", comment: "Button title to cancel closing the window"), role: .cancel) {}
        } message: {
            Text(NSLocalizedString("Click apply to save changes before closing this window.", comment: "Alert message shown when closing the P-State editor with unsaved changes"))
        }
    }

    private func hexField(_ field: PStateEditorModel.Field, _ row: PStateEditorModel.Row) -> some View {
        EditableCell(text: String(format: "%X", row.value(field)),
                     label: String(format: NSLocalizedString("P%d %@", comment: "Accessibility label of a P-State field: row and field name"), row.id, field.rawValue)) {
            model.set(field, row: row.id, text: $0)
        }
    }
}

/// A table cell that edits text and commits on Return or when it loses focus. A refused value
/// snaps back to the model's value.
private struct EditableCell: View {
    let text: String
    let label: String
    var disabled = false
    let commit: (String) -> Bool

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $draft)
            .labelsHidden()
            .monospacedDigit()
            .textFieldStyle(.plain)
            .disabled(disabled)
            .focused($focused)
            .onAppear { draft = text }
            .onChange(of: text) { _, newValue in if !focused { draft = newValue } }
            .onSubmit { finish() }
            .onChange(of: focused) { _, isFocused in if !isFocused { finish() } }
            .accessibilityLabel(label)
    }

    private func finish() {
        guard draft != text else { return }
        if !commit(draft) { draft = text }
    }
}
