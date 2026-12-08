import Foundation
import OmacVMFeatures
import SwiftUI

/// A USB security key on the Mac for the VM (feature security-key:
/// experimental, off by default; docs/security-key.md) in the VM window's
/// Sharing & Devices: one switch, the same feature as in the control centre
/// and `omacvm enable/disable security-key`. The same paths as DragDropRow:
/// while the VM runs it runs this app's omacvm for the VM (its relay) and the
/// port comes with the next start; while it is stopped it writes the record
/// and a pending file, and the app sets up the VM's part at the next start
/// (FeatureStart).
struct SecurityKeyRow: View {
    @ObservedObject var state: AppState
    @State private var record: String?
    @State private var pending: String?
    @State private var busy = false
    @State private var note: String?

    var body: some View {
        let running = state.vmRunning()
        let row = SecurityKey.row(record: record, pending: pending, running: running, busy: busy, cli: TerminalCommand.available)
        let n = note ?? row.note
        SettingRow(title: "USB security key", badge: "experimental", subtitle: n,
                   subtitleIsError: n?.hasPrefix("Could not") == true, info: SecurityKey.info, probe: SecurityKey.feature) {
            if busy { ProgressView().controlSize(.small) }
            RowSwitch(title: "USB security key", isOn: Binding(get: { row.on }, set: { v in if v != row.on { flip(v, running: running) } }),
                      enabled: row.enabled)
        }
        .onAppear(perform: refresh)
        .onChange(of: state.config) { _, _ in note = nil; refresh() }
        .onChange(of: state.tick) { _, _ in if !busy { refresh() } }
        .onChange(of: running) { _, _ in note = nil; refresh() }
        .onReceive(NotificationCenter.default.publisher(for: FeatureStart.done)) { _ in refresh() }
    }

    private func refresh() {
        let f = state.config.folder
        record = try? String(contentsOf: f.appendingPathComponent("features"), encoding: .utf8)
        pending = try? String(contentsOf: f.appendingPathComponent(SecurityKey.switchState.pendingFile), encoding: .utf8)
    }

    private func flip(_ value: Bool, running: Bool) {
        if running { run(value) } else { write(value) }
    }

    /// The VM is stopped: the record and the pending file, for its next start.
    private func write(_ value: Bool) {
        note = FeatureSwitch.writeStopped(SecurityKey.switchState, folder: state.config.folder, on: value).map { "Could not switch: \($0)" }
        refresh()
    }

    /// `omacvm enable|disable security-key` for this VM, off the main thread.
    private func run(_ value: Bool) {
        let c = state.config
        busy = true
        note = nil
        Task.detached {
            let err = FeatureSwitch.runCLI([SecurityKey.switchState], on: value, config: c)
            await MainActor.run {
                busy = false
                refresh()
                if let err { note = "Could not switch: \(err)" }
                else { note = "Restart the VM to use it." }
            }
        }
    }
}
