import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MonitorView: View {
  @ObservedObject var store: MonitorStore

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(systemName: store.statusSymbolName)
          .font(.title2)
          .foregroundStyle(.mint)
        VStack(alignment: .leading, spacing: 2) {
          Text("ItsMyCPU").font(.headline)
          Text(store.statusText).font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if let busy = store.busy {
          Text(String(format: "%.1f%% CPU", busy))
            .font(.system(.callout, design: .monospaced).weight(.semibold))
            .foregroundStyle(busy > 90 ? .orange : .secondary)
        }
        Button {
          Task { await store.restoreAll() }
        } label: {
          Label("Restore", systemImage: "arrow.uturn.backward.circle")
        }
        .help("Restore changed processes and turn scheduling off")
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 14)
      .background(.bar)

      Divider()

      TabView {
        ProcessTabView(store: store)
          .tabItem { Label("Processes", systemImage: "list.bullet.rectangle") }
        RulesTabView(store: store)
          .tabItem { Label("Rules", systemImage: "slider.horizontal.3") }
        SettingsTabView(store: store)
          .tabItem { Label("Settings", systemImage: "gearshape") }
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .sheet(isPresented: $store.showLoginPrompt) { LoginConsentView(store: store) }
    .alert(
      "Disable future launches?", isPresented: $store.showDisableConfirmation,
      presenting: store.pendingService
    ) { service in
      Button("Disable", role: .destructive) { Task { await store.confirmDisable() } }
      Button("Cancel", role: .cancel) { store.showDisableConfirmation = false }
    } message: { service in
      Text("This changes the launch policy for \(service.target). Existing instances keep running.")
    }
    .overlay(alignment: .bottom) {
      if let message = store.message {
        Text(message)
          .font(.callout)
          .padding(.horizontal, 14).padding(.vertical, 9)
          .background(.thinMaterial, in: Capsule())
          .shadow(radius: 8)
          .padding(.bottom, 12)
          .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
              if store.message == message { store.message = nil }
            }
          }
      }
    }
    .frame(minWidth: 1080, minHeight: 680)
  }
}

struct ProcessTabView: View {
  @ObservedObject var store: MonitorStore

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Text("Live process list").font(.title2.weight(.semibold))
        Text("Average uses about one minute of samples")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Toggle("Freeze list", isOn: $store.freezeList)
          .toggleStyle(.checkbox)
          .help("Keep this table visually fixed while sampling and automation continue")
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Search", text: $store.search)
            .textFieldStyle(.roundedBorder)
            .frame(width: 190)
        }
        Menu {
          ForEach(ProcessSortKey.allCases, id: \.self) { key in
            Button {
              if store.sortKey == key {
                store.sortAscending.toggle()
              } else {
                store.sortKey = key
                store.sortAscending = key == .name
              }
            } label: {
              Label(
                key.rawValue,
                systemImage: store.sortKey == key
                  ? (store.sortAscending ? "arrow.up" : "arrow.down") : "")
            }
          }
        } label: {
          Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .menuStyle(.borderlessButton)
      }
      .padding(.horizontal, 22).padding(.vertical, 16)

      Divider()
      HStack {
        Text("\(store.filteredRows.count) visible")
        Spacer()
        if store.freezeList {
          Label("Sampling continues in background", systemImage: "pause.circle")
        }
      }
      .font(.caption).foregroundStyle(.secondary)
      .padding(.horizontal, 24).padding(.vertical, 7)

      if store.filteredRows.isEmpty {
        EmptyProcessView(searching: !store.search.isEmpty)
      } else {
        ProcessTableView(store: store)
      }
    }
  }
}

struct RulesTabView: View {
  @ObservedObject var store: MonitorStore
  @State private var path = ""
  @State private var processName = ""
  @State private var metric: AutomationMetric = .residentBytes
  @State private var comparison: AutomationComparison = .greater
  @State private var threshold = 8.0
  @State private var sustainedMinutes = 60
  @State private var cooldownMinutes = 60
  @State private var action: AutomationAction = .terminate
  @State private var launchdTarget = ""

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Text("Custom rules").font(.title2.weight(.semibold))
          Spacer()
          Text("No rules are created by default").font(.caption).foregroundStyle(.secondary)
        }
        Text(
          "Rules are exact-path matches. Conditions must remain true for the sustained period, then the action is limited by its cooldown."
        )
        .font(.callout).foregroundStyle(.secondary)

        if store.settings.automationRules.isEmpty {
          ContentUnavailableView(
            "No automation rules", systemImage: "checklist",
            description: Text("Create a rule for a process that you want to monitor or act on."))
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
              ForEach(store.settings.automationRules) { rule in
                HStack(spacing: 10) {
                  Toggle(
                    "",
                    isOn: Binding(
                      get: { rule.enabled },
                      set: { store.setAutomationRuleEnabled(rule, enabled: $0) })
                  )
                  .labelsHidden()
                  VStack(alignment: .leading, spacing: 3) {
                    Text(
                      rule.processName
                        ?? URL(fileURLWithPath: rule.executablePath).lastPathComponent
                    )
                    .font(.body.weight(.medium))
                    Text(ruleDescription(rule))
                      .font(.caption).foregroundStyle(.secondary)
                    Text(rule.executablePath)
                      .font(.caption2).foregroundStyle(.secondary)
                      .lineLimit(1).truncationMode(.middle)
                      .help(rule.executablePath)
                  }
                  Spacer()
                  if let state = store.automationReport.states[rule.id] {
                    Text(stateLabel(state)).font(.caption).foregroundStyle(.secondary)
                  }
                  Button {
                    store.removeAutomationRule(rule)
                  } label: {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                  }
                  .buttonStyle(.plain)
                }
                .padding(12)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
              }
            }
          }
        }
      }
      .padding(22)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

      Divider()

      Form {
        Section("New rule") {
          Button("Use selected process") {
            if let selected = store.selectedRow {
              path = selected.id.path
              processName = selected.name
            }
          }
          .disabled(store.selectedRow == nil)
          TextField("Executable path", text: $path)
            .help("The rule matches this full executable path")
          TextField("Process name (optional)", text: $processName)
          Picker("Metric", selection: $metric) {
            Text("Resident memory").tag(AutomationMetric.residentBytes)
            Text("CPU percentage").tag(AutomationMetric.cpuPercent)
          }
          Picker("When", selection: $comparison) {
            Text("is above").tag(AutomationComparison.greater)
            Text("is below").tag(AutomationComparison.less)
          }
          HStack {
            TextField(metric == .residentBytes ? "GB" : "%", value: $threshold, format: .number)
            Text(metric == .residentBytes ? "GB" : "%")
          }
          Stepper("Sustain: \(sustainedMinutes) min", value: $sustainedMinutes, in: 0...10080)
          Stepper("Cooldown: \(cooldownMinutes) min", value: $cooldownMinutes, in: 0...10080)
          Picker("Action", selection: $action) {
            Text("Deprioritize").tag(AutomationAction.deprioritize)
            Text("Terminate").tag(AutomationAction.terminate)
            Text("Restart launchd service").tag(AutomationAction.restartLaunchd)
          }
          if action == .restartLaunchd {
            TextField(
              "Launchd target, for example gui/501/com.example.worker", text: $launchdTarget
            )
            .help("Only same-user gui or user targets are accepted")
          }
          Button("Add rule") { addRule() }
            .buttonStyle(.borderedProminent)
            .disabled(path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Section("Automation status") {
          if store.automationReport.errors.isEmpty {
            Text(
              "Actions run only after the process identity is revalidated. ItsMyCPU never silently escalates privileges."
            )
            .font(.caption).foregroundStyle(.secondary)
          } else {
            ForEach(store.automationReport.errors, id: \.self) {
              Text($0).font(.caption).foregroundStyle(.orange)
            }
          }
        }
      }
      .formStyle(.grouped)
      .frame(width: 390)
      .padding(.top, 14)
      .padding(.horizontal, 16)
    }
  }

  private func addRule() {
    let numericThreshold = metric == .residentBytes ? threshold * 1024 * 1024 * 1024 : threshold
    let rule = AutomationRule(
      executablePath: path.trimmingCharacters(in: .whitespacesAndNewlines),
      processName: processName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : processName,
      metric: metric,
      comparison: comparison,
      threshold: numericThreshold,
      sustainedSeconds: TimeInterval(sustainedMinutes * 60),
      cooldownSeconds: TimeInterval(cooldownMinutes * 60),
      action: action,
      launchdTarget: launchdTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : launchdTarget
    )
    store.addAutomationRule(rule)
    path = ""
    processName = ""
    launchdTarget = ""
  }

  private func ruleDescription(_ rule: AutomationRule) -> String {
    let metric =
      rule.metric == .residentBytes
      ? String(format: "%.2f GB", rule.threshold / 1073741824.0)
      : String(format: "%.1f%% CPU", rule.threshold)
    let comparison = rule.comparison == .greater ? ">" : "<"
    return
      "\(metric) \(comparison) · \(Int(rule.sustainedSeconds / 60)) min sustained · \(rule.action.rawValue) · \(Int(rule.cooldownSeconds / 60)) min cooldown"
  }

  private func stateLabel(_ state: AutomationRuleState) -> String {
    switch state {
    case .inactive: return "inactive"
    case .ready: return "ready"
    case .sustaining(let elapsed): return "sustaining \(Int(elapsed))s"
    case .coolingDown(let remaining): return "cooldown \(Int(remaining))s"
    case .error: return "error"
    }
  }
}

struct SettingsTabView: View {
  @ObservedObject var store: MonitorStore

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        GroupBox("Scheduling policy") {
          VStack(alignment: .leading, spacing: 12) {
            Picker(
              "Mode", selection: Binding(get: { store.settings.mode }, set: { store.setMode($0) })
            ) {
              ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Button {
              Task { await store.restoreAll() }
            } label: {
              Label("Restore all and turn Off", systemImage: "arrow.uturn.backward.circle")
            }
            .disabled(store.settings.mode == .off && store.report.applied.isEmpty)
            if store.settings.mode == .auto {
              SettingIntSlider(
                title: "High threshold",
                value: Binding(get: { store.settings.high }, set: { store.setHighThreshold($0) }),
                range: max(50, store.settings.low + 1)...100, format: "%.0f%%")
              SettingIntSlider(
                title: "Low threshold",
                value: Binding(get: { store.settings.low }, set: { store.setLowThreshold($0) }),
                range: 0...max(0, store.settings.high - 1), format: "%.0f%%")
              SettingStepper(
                title: "Window",
                value: Binding(get: { store.settings.window }, set: { store.settings.window = $0 }),
                range: 1...600, suffix: "s")
              SettingStepper(
                title: "Cooldown",
                value: Binding(
                  get: { store.settings.cooldown }, set: { store.settings.cooldown = $0 }),
                range: 0...3600, suffix: "s")
            }
          }
          .padding(12)
        }

        GroupBox("Startup and configuration") {
          VStack(alignment: .leading, spacing: 12) {
            Toggle(
              "Start at login",
              isOn: Binding(get: { store.loginAtLaunch }, set: { store.setLoginItem($0) }))
            Text("Status: \(store.loginStatusText)").font(.caption).foregroundStyle(
              store.loginStatusText.contains("Requires") ? .orange : .secondary)
            HStack {
              Button("Export configuration…") { exportConfiguration() }
              Button("Import configuration…") { importConfiguration() }
            }
            Text(
              "Configuration files contain policy settings and custom rules. Runtime timers and current process state are not exported."
            )
            .font(.caption).foregroundStyle(.secondary)
          }
          .padding(12)
        }

        if !store.report.disabled.isEmpty {
          GroupBox("Disabled future launches") {
            ForEach(Array(store.report.disabled).sorted(by: { $0.target < $1.target }), id: \.self)
            { service in
              HStack {
                VStack(alignment: .leading) {
                  Text(service.target)
                  Text(service.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Re-enable") { store.reenable(service) }.buttonStyle(.borderless)
                  .foregroundStyle(.mint)
              }
            }
            .padding(12)
          }
        }

        if !store.durableErrors.isEmpty {
          GroupBox("Errors") {
            VStack(alignment: .leading, spacing: 6) {
              ForEach(store.durableErrors, id: \.self) {
                Text($0).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
              }
              Button("Clear errors") { store.clearErrors() }.font(.caption)
            }
            .padding(12)
          }
        }
      }
      .padding(24)
      .frame(maxWidth: 760, alignment: .leading)
    }
  }

  private func exportConfiguration() {
    guard let data = store.exportConfigurationData() else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "ItsMyCPU-configuration.json"
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try data.write(to: url)
      store.message = "Configuration exported."
    } catch { store.message = "Export failed: \(error.localizedDescription)" }
  }

  private func importConfiguration() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do { store.importConfigurationData(try Data(contentsOf: url)) } catch {
      store.message = "Import failed: \(error.localizedDescription)"
    }
  }
}

struct ProcessTableView: View {
  @ObservedObject var store: MonitorStore
  var body: some View {
    ScrollView {
      LazyVStack(spacing: 0) {
        ProcessHeaderView()
        ForEach(store.filteredRows) { row in
          ProcessRowView(row: row, selected: store.selectedID == row.id, store: store)
            .contentShape(Rectangle())
            .onTapGesture {
              store.selectedID = row.id
              store.lookupService(for: row)
            }
        }
      }
      .padding(.horizontal, 12).padding(.vertical, 8)
    }
    .safeAreaInset(edge: .bottom) {
      if let row = store.selectedRow { ProcessInspector(row: row, store: store) }
    }
  }
}

struct ProcessHeaderView: View {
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
    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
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
            .font(.system(size: 7)).foregroundStyle(row.eligible ? .mint : .secondary)
          Text(row.name).font(.body.weight(.medium)).lineLimit(1)
        }
        Text(row.summary.isEmpty ? row.id.path : row.summary)
          .font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      Text(String(row.id.pid)).font(.system(.callout, design: .monospaced)).foregroundStyle(
        .secondary
      ).frame(width: 65, alignment: .trailing)
      MetricText(value: row.cpu, tint: row.cpu > 80 ? .orange : .primary).frame(
        width: 75, alignment: .trailing)
      MetricText(value: row.average, tint: .secondary).frame(width: 85, alignment: .trailing)
      Image(systemName: row.system ? "checkmark" : "minus").frame(width: 62).foregroundStyle(
        row.system ? .secondary : .tertiary)
      Image(systemName: row.important ? "star.fill" : "minus").frame(width: 75).foregroundStyle(
        row.important ? Color.yellow : Color.secondary.opacity(0.45))
      Text(store.policyLabel(for: row)).font(.caption.weight(.medium))
        .foregroundStyle(
          store.isApplied(row) ? Color.mint : (row.eligible ? Color.secondary : Color.orange)
        )
        .frame(width: 110, alignment: .center)
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
    .background(
      selected ? Color.accentColor.opacity(0.14) : Color.clear,
      in: RoundedRectangle(cornerRadius: 9)
    )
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
          Text("PID \(row.id.pid) · \(row.id.path)").font(.caption).foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Spacer()
        Button(store.isSaved(row) ? "Remove lower-priority rule" : "Save lower-priority rule") {
          store.toggleRule(for: row)
        }
        .buttonStyle(.borderedProminent).tint(store.isSaved(row) ? .secondary : .mint)
        .disabled(!store.isSaved(row) && !row.eligible)
        if store.selectedService != nil {
          Button("Disable future launches") { store.prepareDisable() }.buttonStyle(.bordered)
        }
      }
      HStack(spacing: 18) {
        InspectorMetric(label: "CPU", value: String(format: "%.1f%%", row.cpu))
        InspectorMetric(label: "Average", value: String(format: "%.1f%%", row.average))
        if let memory = row.residentBytes {
          InspectorMetric(
            label: "Resident",
            value: ByteCountFormatter.string(fromByteCount: Int64(memory), countStyle: .memory))
        }
        InspectorMetric(label: "Policy", value: store.policyLabel(for: row))
        Text(store.policyExplanation(for: row)).font(.caption).foregroundStyle(
          row.eligible ? Color.secondary : Color.orange
        ).lineLimit(2)
      }
    }
    .padding(.horizontal, 20).padding(.vertical, 14).background(.bar)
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
  var body: some View {
    Text(String(format: "%.1f%%", value)).font(.system(.callout, design: .monospaced))
      .foregroundStyle(tint)
  }
}

struct EmptyProcessView: View {
  let searching: Bool
  var body: some View {
    VStack(spacing: 10) {
      Image(systemName: searching ? "magnifyingglass" : "waveform.path.ecg").font(.system(size: 34))
        .foregroundStyle(.mint)
      Text(searching ? "No matching processes" : "Waiting for process data").font(.headline)
      Text(
        searching
          ? "Try a different name, PID, or path." : "The next sample will populate this table."
      ).font(.callout).foregroundStyle(.secondary)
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
      Text(
        "ItsMyCPU can run quietly in the menu bar whenever you sign in. You can change this later in Settings."
      ).foregroundStyle(.secondary)
      HStack {
        Spacer()
        Button("Not now") { store.dismissLoginPrompt() }
        Button("Start at Login") {
          store.setLoginItem(true)
          store.dismissLoginPrompt()
        }.buttonStyle(.borderedProminent).tint(.mint)
      }
    }
    .padding(28).frame(width: 440)
  }
}

struct SettingIntSlider: View {
  let title: String
  @Binding var value: Int
  let range: ClosedRange<Int>
  let format: String
  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(title)
        Spacer()
        Text(String(format: format, Double(value))).foregroundStyle(.secondary)
      }
      Slider(
        value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }),
        in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
    }
  }
}

struct SettingStepper: View {
  let title: String
  @Binding var value: Int
  let range: ClosedRange<Int>
  let suffix: String
  var body: some View {
    Stepper(value: $value, in: range) {
      HStack {
        Text(title)
        Spacer()
        Text("\(value)\(suffix)").foregroundStyle(.secondary)
      }
    }
  }
}
