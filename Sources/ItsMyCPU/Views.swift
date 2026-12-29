import SwiftUI
import AppKit

struct MonitorView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(min: 245, ideal: 285, max: 340)
        } detail: {
            DetailView(store: store)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 7) {
                    Image(systemName: store.statusSymbolName).foregroundStyle(.mint)
                    Text("ItsMyCPU").font(.headline)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Mode", selection: Binding(get: { store.settings.mode }, set: { store.setMode($0) })) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Divider()
                    Button("Restore all now") { Task { await store.restoreAll() } }
                        .help("Restore applied processes and turn scheduling Off. Disabled future launches remain disabled.")
                } label: {
                    Label(store.settings.mode.rawValue, systemImage: "slider.horizontal.3")
                }
            }
        }
        .sheet(isPresented: $store.showLoginPrompt) {
            LoginConsentView(store: store)
        }
        .alert("Disable future launches?", isPresented: $store.showDisableConfirmation, presenting: store.pendingService) { service in
            Button("Disable", role: .destructive) { Task { await store.confirmDisable() } }
            Button("Cancel", role: .cancel) { store.showDisableConfirmation = false }
        } message: { service in
            Text("This changes the launch policy for \(service.target). Existing instances keep running.")
        }
        .overlay(alignment: .bottom) {
            if let message = store.message {
                Text(message)
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.thinMaterial, in: Capsule())
                    .shadow(radius: 8)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            if store.message == message { store.message = nil }
                        }
                    }
            }
        }
    }
}

struct SidebarView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(store.busy.map { String(format: "%.1f%%", $0) } ?? "—")
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                        Spacer()
                        Text(store.report.active ? "Active" : store.settings.mode.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(store.report.active ? .mint : .secondary)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(.quaternary, in: Capsule())
                    }
                    Text("Total CPU usage")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }

            Section("Policy") {
                Picker("Mode", selection: Binding(get: { store.settings.mode }, set: { store.setMode($0) })) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                Button {
                    Task { await store.restoreAll() }
                } label: {
                    Label("Restore all and turn Off", systemImage: "arrow.uturn.backward.circle")
                }
                .disabled(store.settings.mode == .off && store.report.applied.isEmpty)
                .help("Restore applied processes and turn scheduling Off. Disabled future launches remain disabled.")

                if store.settings.mode == .auto {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingIntSlider(title: "High threshold", value: Binding(get: { store.settings.high }, set: { store.setHighThreshold($0) }), range: max(50, store.settings.low + 1)...100, format: "%.0f%%")
                        SettingIntSlider(title: "Low threshold", value: Binding(get: { store.settings.low }, set: { store.setLowThreshold($0) }), range: 0...max(0, store.settings.high - 1), format: "%.0f%%")
                        SettingStepper(title: "Window", value: Binding(get: { store.settings.window }, set: { store.settings.window = $0 }), range: 1...600, suffix: "s")
                        SettingStepper(title: "Cooldown", value: Binding(get: { store.settings.cooldown }, set: { store.settings.cooldown = $0 }), range: 0...3600, suffix: "s")
                    }
                    .padding(.vertical, 4)
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.path.ecg").foregroundStyle(.mint)
                        Text("Auto average \(store.report.average.map { String(format: "%.1f%%", $0) } ?? "—")")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Saved lower-priority rules") {
                if store.settings.paths.isEmpty {
                    Text("Rules lower the priority of all instances of the saved executable path.")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                } else {
                    ForEach(Array(store.settings.paths).sorted(), id: \.self) { path in
                        HStack(spacing: 8) {
                            Image(systemName: "app.dashed").foregroundStyle(.mint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1)
                                Text(path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button { store.removeRule(path) } label: {
                                Image(systemName: "minus.circle").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove this lower-priority rule. Applied instances restore on the next sample.")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("Login item") {
                Toggle("Start at login", isOn: Binding(get: { store.loginAtLaunch }, set: { store.setLoginItem($0) }))
                Text("Status: \(store.loginStatusText)")
                    .foregroundStyle(store.loginStatusText.contains("Requires") ? Color.orange : Color.secondary)
                Text("Runs quietly in the menu bar.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if !store.report.disabled.isEmpty {
                Section("Disabled future launches") {
                    ForEach(Array(store.report.disabled).sorted(by: { $0.target < $1.target }), id: \.self) { service in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(service.target)
                                Text(service.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button("Re-enable") { store.reenable(service) }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.mint)
                        }
                    }
                }
            }

            if !store.durableErrors.isEmpty {
                Section {
                    ForEach(store.durableErrors, id: \.self) { error in
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    Button("Clear errors") { store.clearErrors() }
                        .font(.caption)
                } header: {
                    HStack {
                        Text("Errors")
                        Spacer()
                        if let lastError = store.lastError { Text(lastError).hidden() }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

struct DetailView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Processes").font(.title2.weight(.semibold))
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search processes", text: $store.search)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 210)
                }
                Text("\(store.filteredRows.count) visible")
                    .font(.caption).foregroundStyle(.secondary)
                Menu {
                    ForEach(ProcessSortKey.allCases, id: \.self) { key in
                        Button {
                            if store.sortKey == key { store.sortAscending.toggle() }
                            else { store.sortKey = key; store.sortAscending = key == .name }
                        } label: {
                            Label(key.rawValue, systemImage: store.sortKey == key ? (store.sortAscending ? "arrow.up" : "arrow.down") : "")
                        }
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)

            Divider()

            if store.filteredRows.isEmpty {
                EmptyProcessView(searching: !store.search.isEmpty)
            } else {
                ProcessTableView(store: store)
            }
        }
        .frame(minWidth: 760, minHeight: 450)
    }
}

struct ProcessTableView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ProcessHeaderView(store: store)
                ForEach(store.filteredRows) { row in
                    ProcessRowView(row: row, selected: store.selectedID == row.id, store: store)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.selectedID = row.id
                            store.lookupService(for: row)
                        }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom) {
            if let row = store.selectedRow { ProcessInspector(row: row, store: store) }
        }
    }
}

struct ProcessHeaderView: View {
    @ObservedObject var store: MonitorStore
    var body: some View {
        HStack(spacing: 10) {
            Text("Process").frame(maxWidth: .infinity, alignment: .leading)
            Text("PID").frame(width: 65, alignment: .trailing)
            Text("CPU").frame(width: 75, alignment: .trailing)
            Text("Average").frame(width: 85, alignment: .trailing)
            Text("System").frame(width: 62, alignment: .center)
            Text("Important").frame(width: 75, alignment: .center)
            Text("Policy").frame(width: 110, alignment: .center)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct ProcessRowView: View {
    let row: Row
    let selected: Bool
    @ObservedObject var store: MonitorStore

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: row.eligible ? "circle.fill" : "circle")
                        .font(.system(size: 7))
                        .foregroundStyle(row.eligible ? .mint : .secondary)
                    Text(row.name).font(.body.weight(.medium)).lineLimit(1)
                }
                Text(row.summary.isEmpty ? row.id.path : row.summary)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(String(row.id.pid)).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary).frame(width: 65, alignment: .trailing)
            MetricText(value: row.cpu, tint: row.cpu > 80 ? .orange : .primary).frame(width: 75, alignment: .trailing)
            MetricText(value: row.average, tint: .secondary).frame(width: 85, alignment: .trailing)
            Image(systemName: row.system ? "checkmark" : "minus").frame(width: 62).foregroundStyle(row.system ? .secondary : .tertiary)
            Image(systemName: row.important ? "star.fill" : "minus").frame(width: 75).foregroundStyle(row.important ? Color.yellow : Color.secondary.opacity(0.45))
            Text(store.policyLabel(for: row))
                .font(.caption.weight(.medium))
                .foregroundStyle(store.isApplied(row) ? Color.mint : (row.eligible ? Color.secondary : Color.orange))
                .frame(width: 110, alignment: .center)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(selected ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
        .contentShape(RoundedRectangle(cornerRadius: 9))
    }
}

struct ProcessInspector: View {
    let row: Row
    @ObservedObject var store: MonitorStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.name).font(.headline)
                    Text("PID \(row.id.pid) · \(row.id.path)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button(store.isSaved(row) ? "Remove lower-priority rule" : "Save lower-priority rule") {
                    store.toggleRule(for: row)
                }
                .buttonStyle(.borderedProminent)
                .tint(store.isSaved(row) ? .secondary : .mint)
                .disabled(!store.isSaved(row) && !row.eligible)
                .help(store.isSaved(row) ? "Remove the saved rule. Applied instances restore on the next sample." : (row.eligible ? "Save a rule that lowers the priority of all instances of this path." : "This process is read-only and cannot receive a lower-priority rule."))
                if let service = store.selectedService {
                    Button("Disable future launches") { store.prepareDisable() }
                        .buttonStyle(.bordered)
                        .help("Ask before changing the launch policy for \(service.target)")
                }
            }
            HStack(spacing: 18) {
                InspectorMetric(label: "CPU", value: String(format: "%.1f%%", row.cpu))
                InspectorMetric(label: "Average", value: String(format: "%.1f%%", row.average))
                InspectorMetric(label: "Policy", value: store.policyLabel(for: row))
                Text(store.policyExplanation(for: row))
                    .font(.caption)
                    .foregroundStyle(row.eligible ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(.bar)
    }
}

struct InspectorMetric: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.callout, design: .monospaced).weight(.semibold))
        }
    }
}

struct MetricText: View {
    let value: Double
    let tint: Color
    var body: some View { Text(String(format: "%.1f%%", value)).font(.system(.callout, design: .monospaced)).foregroundStyle(tint) }
}

struct EmptyProcessView: View {
    let searching: Bool
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: searching ? "magnifyingglass" : "waveform.path.ecg")
                .font(.system(size: 34)).foregroundStyle(.mint)
            Text(searching ? "No matching processes" : "Waiting for process data")
                .font(.headline)
            Text(searching ? "Try a different name, PID, or path." : "The next sample will populate this table.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LoginConsentView: View {
    @ObservedObject var store: MonitorStore
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "menubar.arrow.up.rectangle").font(.system(size: 34)).foregroundStyle(.mint)
            Text("Start ItsMyCPU at login?").font(.title2.weight(.semibold))
            Text("ItsMyCPU can run quietly in the menu bar whenever you sign in. You can change this later in the sidebar.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Not now") { store.dismissLoginPrompt() }
                Button("Start at Login") {
                    store.setLoginItem(true)
                    store.dismissLoginPrompt()
                }.buttonStyle(.borderedProminent).tint(.mint)
            }
        }
        .padding(28)
        .frame(width: 440)
    }
}

struct SettingIntSlider: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let format: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title); Spacer(); Text(String(format: format, value)).foregroundStyle(.secondary) }
            Slider(value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }), in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
        }
    }
}

struct SettingSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title); Spacer(); Text(String(format: format, value)).foregroundStyle(.secondary) }
            Slider(value: $value, in: range)
        }
    }
}

struct SettingStepper: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let suffix: String
    var body: some View {
        Stepper(value: $value, in: range) { HStack { Text(title); Spacer(); Text("\(value)\(suffix)").foregroundStyle(.secondary) } }
    }
}
