import SwiftUI
import UserNotifications

private struct ScheduledListTimelineSchedule: TimelineSchedule {
    let isPaused: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        guard !isPaused else { return AnySequence([startDate]) }
        return AnySequence(sequence(first: startDate) { $0.addingTimeInterval(2) })
    }
}

/// Keep registry observations off the entire home list. Both compact and split
/// layouts use this label; selecting sessions still replaces the toolbar.
struct ScheduledHomeClock: View {
    @ObservedObject private var registry = AgentJobRegistry.shared
    @AppStorage("scheduled.home.showCount") private var showCount = true

    var body: some View {
        let count = showCount ? registry.enabledScheduleCount : 0
        Image(systemName: CompatSymbol.resolve("clock"))
            .font(.system(size: 18, weight: .regular))
            .frame(width: 24, height: 24)
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white).padding(.horizontal, 3)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(Color.blue))
                        .fixedSize().offset(x: 4, y: -1).accessibilityHidden(true)
                }
            }
            .accessibilityValue(Text(verbatim: count > 0 ? String(count) : ""))
    }
}

/// Same in-memory jobs as minis-scheduled and the chat banner. No shadow timer,
/// shell command, background execution promise or duplicate task store.
struct ScheduledTasksSettingsView: View {
    @ObservedObject private var registry = AgentJobRegistry.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AgentToolSwitch.scheduled.key) private var enabled = AgentToolSwitch.scheduled.defaultValue
    @State private var panel: Panel?
    @State private var removal: AgentJob?
    @State private var message: String?
    @State private var wakeSettingsPresented = false
    @State private var listIsVisible = false

    private enum Panel: Identifiable {
        case editor(AgentJob?), detail(AgentJob)
        var id: String {
            switch self {
            case .editor(let job): return "edit-" + (job?.id ?? "new")
            case .detail(let job): return "detail-" + job.id
            }
        }
    }

    private var scheduledJobs: [AgentJob] {
        registry.list().filter { $0.origin == .cli && $0.trigger != .immediate }
    }

    var body: some View {
        let jobs = scheduledJobs
        let timelinePaused = jobs.isEmpty || panel != nil || wakeSettingsPresented
            || !listIsVisible || scenePhase != .active
        return TimelineView(ScheduledListTimelineSchedule(isPaused: timelinePaused)) { timeline in
            list(jobs, at: timeline.date)
        }
            .onAppear { listIsVisible = true }
            .onDisappear { listIsVisible = false }
            .navigationTitle(AppLocalized("Scheduled Tasks"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Done")) { dismiss() }
                }
                ToolbarItemGroup(placement: .compatTopBarTrailing) {
                    Button { wakeSettingsPresented = true } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel(Text(AppLocalized("Wake Settings")))
                    Button { panel = .editor(nil) } label: { Image(systemName: "plus") }
                        .accessibilityLabel(Text(AppLocalized("New Scheduled Task")))
                        .disabled(!enabled)
                }
            }
            .sheet(item: $panel) { item in
                switch item {
                case .editor(let job):
                    CompatNavigationStack { ScheduleEditor(job: job) }
                case .detail(let job):
                    ScheduledTaskDetailView(callback: ScheduledJobRunner.detailCallback(for: job), hostSessionId: nil)
                }
            }
            // Keep the iOS 16 destination out of the toolbar's frequently
            // recomputed NavigationLink subtree. A dedicated navigation sheet
            // has stable lifetime even while registry rows publish updates.
            .sheet(isPresented: $wakeSettingsPresented) {
                CompatNavigationStack {
                    ScheduleWakeSettings()
                        .toolbar {
                            ToolbarItem(placement: .compatTopBarTrailing) {
                                Button(AppLocalized("Done")) { wakeSettingsPresented = false }
                            }
                        }
                }
            }
            .alert(AppLocalized("Delete this scheduled task?"), isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { job in
                Button(AppLocalized("Delete"), role: .destructive) { remove(job) }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: { job in Text(verbatim: job.label ?? job.title) }
    }

    private func list(_ jobs: [AgentJob], at date: Date) -> some View {
        return List {
            Section {
                Label(enabled ? AppLocalized("Tasks run while Minis Pro is active. Quitting the app clears these schedules.") : AppLocalized("Paused: Scheduled Tasks is off"), systemImage: "info.circle")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if let message { Section { Text(message).font(.footnote) } }
            if jobs.isEmpty {
                Section {
                    VStack(spacing: 9) {
                        Image(systemName: "clock").font(.system(size: 38)).foregroundColor(.secondary)
                        Text(AppLocalized("No scheduled tasks yet")).font(.headline)
                        Text(AppLocalized("Tap + to create a task, or ask in a chat, for example: Summarize the news every day at 8 AM."))
                            .font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
                    }.padding(.vertical, 24).frame(maxWidth: .infinity)
                }
            } else {
                ForEach(jobs, id: \.id) { job in
                    Section { taskRow(job, at: date) }
                }
            }
        }
        .compatInsetGroupedList()
    }

    private func taskRow(_ job: AgentJob, at date: Date) -> some View {
        let busy = ScheduleEditor.busy(job)
        let expected = ScheduledJobRunner.runsDone(job)
        let status = statusLabel(job, busy: busy)
        return VStack(alignment: .leading, spacing: 9) {
            Button { panel = .detail(job) } label: {
                HStack {
                    Text(verbatim: job.label ?? job.title).font(.headline).foregroundColor(.primary).lineLimit(2)
                    Spacer(minLength: 8)
                    Text(status.0).font(.caption.weight(.semibold)).foregroundColor(status.1)
                    Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if let prompt = job.prompt, !prompt.isEmpty {
                Text(verbatim: prompt).font(.subheadline).lineLimit(3)
            }
            Text(ScheduledTaskDetailView.triggerText(.parse(label: job.trigger.logLabel)))
                .font(.footnote).foregroundColor(.secondary)
            if job.lastFireOk == false {
                Text(AppLocalized("The last run could not be delivered.")).font(.caption).foregroundColor(.red)
            }
            Text(String(format: AppLocalized("Runs: %lld"), Int64(job.firedCount)) +
                 (job.remaining.map { String(format: AppLocalized(" · Remaining: %lld"), Int64($0)) } ?? ""))
                .font(.caption).foregroundColor(.secondary)
            if job.state == .pending, job.isEnabled, let next = job.nextFireAt, next > date {
                Text(String(format: AppLocalized("Next: %@"), DateFormatter.localizedString(from: next, dateStyle: .short, timeStyle: .short)))
                    .font(.caption).foregroundColor(.secondary)
            } else if !job.isEnabled, job.state == .pending, let delay = job.pausedFireDelay {
                Text(String(format: AppLocalized("Paused; next run in %@"), ScheduledTaskDetailView.duration(delay)))
                    .font(.caption).foregroundColor(.secondary)
            }
            HStack(spacing: 14) {
                if job.state == .pending {
                    Button(job.isEnabled ? AppLocalized("Pause") : AppLocalized("Enable")) {
                        guard enabled, AgentToolSwitch.scheduled.isEnabled, job.state == .pending,
                              registry.job(id: job.id) === job, !job.fireInFlight, !RootfsMaintenanceState.shared.isActive else { return }
                        registry.setEnabled(jobId: job.id, enabled: !job.isEnabled)
                    }.disabled(!enabled || job.fireInFlight)
                    Button(AppLocalized("Run Now")) {
                        guard enabled, AgentToolSwitch.scheduled.isEnabled, !RootfsMaintenanceState.shared.isActive,
                              registry.job(id: job.id) === job else { return }
                        let started = ScheduledJobRunner.runNow(job, expectedRun: expected)
                        message = started ? AppLocalized("Task started.") : AppLocalized("Task could not be started.")
                    }.disabled(!enabled || !ScheduledJobRunner.canRunNow(job))
                    if ScheduleEditor.canEdit(job) {
                        Button { panel = .editor(job) } label: { Image(systemName: "pencil") }
                            .accessibilityLabel(Text(AppLocalized("Edit Scheduled Task"))).disabled(!enabled || busy)
                    }
                }
                if job.state == .running {
                    Button(AppLocalized("Cancel running task"), role: .destructive) {
                        guard job.state == .running, registry.job(id: job.id) === job else { return }
                        registry.cancel(jobId: job.id, reason: "cancelled in Scheduled Tasks settings", silent: false)
                    }
                }
                Spacer(minLength: 0)
                Button { removal = job } label: { Image(systemName: "trash").foregroundColor(.red) }
                    .accessibilityLabel(Text(AppLocalized("Delete scheduled task"))).disabled(busy)
            }.font(.subheadline).buttonStyle(.borderless).frame(minHeight: 38)
        }.padding(.vertical, 4)
    }

    private func remove(_ job: AgentJob) {
        guard registry.job(id: job.id) === job, !ScheduleEditor.busy(job) else {
            message = AppLocalized("The task changed. Check its status and try again.")
            return
        }
        registry.cancel(jobId: job.id, reason: "deleted in Scheduled Tasks settings", silent: true)
        ScheduledTaskGate.forget(jobId: job.id)
        registry.remove(jobId: job.id)
        message = nil
    }

    private func statusLabel(_ job: AgentJob, busy: Bool) -> (String, Color) {
        if busy { return ScheduledTaskDetailView.statusLabel(.running) }
        switch job.state {
        case .done: return ScheduledTaskDetailView.statusLabel(job.lastFireOk == false ? .failed : .completed)
        case .failed: return ScheduledTaskDetailView.statusLabel(.failed)
        case .timeout: return ScheduledTaskDetailView.statusLabel(.timedOut)
        case .cancelled: return ScheduledTaskDetailView.statusLabel(.cancelled)
        case .running: return ScheduledTaskDetailView.statusLabel(.running)
        case .pending:
            guard enabled, job.isEnabled else { return (AppLocalized("Task paused"), .secondary) }
            if case .onCompletion = job.trigger { return (AppLocalized("Waiting for a task to finish"), .secondary) }
            return (AppLocalized("Enabled"), .green)
        }
    }
}

private struct ScheduleWakeSettings: View {
    @AppStorage("scheduled.home.showCount") private var showCount = true
    @Environment(\.scenePhase) private var phase
    @State private var notificationsAllowed: Bool?
    @AppStorage("backgroundNotificationsEnabled") private var notificationsEnabled = true

    var body: some View {
        Form {
            Section {
                Label(AppLocalized("Run while Minis Pro is active"), systemImage: "moon.zzz")
            } footer: {
                Text(AppLocalized("iOS may suspend the app in the background. If the same process resumes, an overdue timer can run late. Quitting the app clears the schedule."))
            }
            Section {
                if let allowed = notificationsAllowed {
                    HStack {
                        Text(AppLocalized("Due reminders"))
                        Spacer()
                        Text(allowed && notificationsEnabled ? AppLocalized("Enabled") : AppLocalized("Off")).foregroundColor(.secondary)
                    }
                }
                Button(AppLocalized("Open Notification Settings")) {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
            } footer: {
                Text(AppLocalized("A reminder is not a wake-up or a receipt. It may still appear after quitting. Scheduling reminders also requires background notifications in Minis Pro."))
            }
            Section {
                Toggle(AppLocalized("Show count on the home button"), isOn: $showCount)
            } footer: {
                Text(AppLocalized("The home clock counts enabled tasks, excluding paused and finished tasks."))
            }
            NavigationLink {
                List {
                    Text(AppLocalized("If iOS suspends the app, open Minis Pro to let pending timers continue. A terminated process cannot resume its timers."))
                    Text(AppLocalized("Run Now uses the next scheduled run. Pausing or deleting does not retract a prompt already sent to a model."))
                    Text(AppLocalized("Tasks with a preset tool, a child session, a replay or a dependency can be managed here but not edited."))
                }.navigationTitle(AppLocalized("Known Issues"))
            } label: {
                Label(AppLocalized("Known Issues"), systemImage: "exclamationmark.bubble")
            }
        }
        .navigationTitle(AppLocalized("Wake Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationsAllowed = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        }
    }
}

private struct ScheduleEditor: View {
    enum Frequency: Hashable { case once, daily, weekdays, weekly, interval }
    @Environment(\.dismiss) private var dismiss
    let job: AgentJob?
    private let expectedRun: Int
    private let expectedEnabled: Bool
    private let expectedNext: Date?
    @State private var title: String
    @State private var prompt: String
    @State private var frequency: Frequency
    @State private var date: Date
    @State private var days: Set<Int>
    @State private var minutes: String
    @State private var count: String
    @State private var destination: String
    @State private var sessions: [ChatSession] = []
    @State private var saving = false
    @State private var error: String?
    @State private var scheduleChanged = false

    init(job: AgentJob?) {
        self.job = job
        expectedRun = job.map { ScheduledJobRunner.runsDone($0) } ?? 0
        expectedEnabled = job?.isEnabled ?? true
        expectedNext = job?.nextFireAt
        _title = State(initialValue: job?.label ?? job?.title ?? "")
        _prompt = State(initialValue: job?.prompt ?? "")
        var frequency: Frequency = .once
        var date = job?.nextFireAt ?? Date().addingTimeInterval(job?.pausedFireDelay ?? 3600)
        var days: Set<Int> = [Calendar.current.component(.weekday, from: date)]
        var minutes = "60", count = ""
        if let job {
            switch job.trigger {
            case .loop(let interval, _):
                frequency = .interval
                minutes = String(Int(interval / 60))
                count = job.remaining.map { String($0) } ?? ""
            case .cron(let hour, let minute, let activeDays, _, _):
                frequency = activeDays.count == 7 || activeDays.isEmpty ? .daily : (activeDays == Set(2...6) ? .weekdays : .weekly)
                days = activeDays.isEmpty ? Set(1...7) : activeDays
                date = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: date) ?? date
            default: break
            }
        }
        _frequency = State(initialValue: frequency)
        _date = State(initialValue: date)
        _days = State(initialValue: days)
        _minutes = State(initialValue: minutes)
        _count = State(initialValue: count)
        if let job, case .followUp(let sid) = job.target { _destination = State(initialValue: sid) }
        else { _destination = State(initialValue: "") }
    }

    static func busy(_ job: AgentJob) -> Bool {
        job.fireInFlight || job.state == .running || ScheduledTaskDetailStore.isProcessingNow(job) || ScheduledJobRunner.isQueuedNow(job)
    }

    static func canEdit(_ job: AgentJob) -> Bool {
        guard job.state == .pending, job.presetToolCall == nil else { return false }
        switch job.target { case .new, .followUp: break; default: return false }
        switch job.trigger {
        case .once, .cron: return true
        case .loop(let interval, _): return interval.truncatingRemainder(dividingBy: 60) == 0
        default: return false
        }
    }

    var body: some View {
        Form {
            if let error { Section { Text(error).foregroundColor(.red) } }
            Section {
                TextField(AppLocalized("Task name"), text: $title)
                TextField(AppLocalized("Task instructions"), text: $prompt, axis: .vertical).lineLimit(3...10)
            } footer: {
                Text(AppLocalized("Each run sends these instructions to a model and may incur charges. The task name may appear in notifications."))
            }
            Section {
                Picker(AppLocalized("Target chat"), selection: $destination) {
                    Text(AppLocalized("A new chat for each run")).tag("")
                    if !destination.isEmpty && !sessions.contains(where: { $0.id == destination }) {
                        Text(verbatim: String(destination.prefix(8))).tag(destination)
                    }
                    ForEach(sessions, id: \.id) { session in
                        Text(verbatim: session.title ?? String(session.id.prefix(8))).tag(session.id)
                    }
                }.disabled(job != nil)
            }
            scheduleFields
        }
        .disabled(saving)
        .navigationTitle(job == nil ? AppLocalized("New Scheduled Task") : AppLocalized("Edit Scheduled Task"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(AppLocalized("Cancel")) { dismiss() }.disabled(saving) }
            ToolbarItem(placement: .confirmationAction) {
                Button(AppLocalized("Save")) {
                    guard !saving else { return }
                    saving = true
                    Task { @MainActor in await save() }
                }.disabled(saving || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .interactiveDismissDisabled(saving)
        .task { sessions = await ChatStore.shared.listSessions().filter { !$0.isChild } }
    }

    private var scheduleFields: some View {
        Section {
            Picker(AppLocalized("Repeat"), selection: $frequency) {
                Text(AppLocalized("Once")).tag(Frequency.once)
                Text(AppLocalized("Daily")).tag(Frequency.daily)
                Text(AppLocalized("Weekdays")).tag(Frequency.weekdays)
                Text(AppLocalized("Weekly")).tag(Frequency.weekly)
                Text(AppLocalized("Interval")).tag(Frequency.interval)
            }
            if frequency == .interval {
                TextField(AppLocalized("Interval in minutes"), text: $minutes).keyboardType(.numberPad)
                TextField(AppLocalized("Remaining runs (blank for unlimited)"), text: $count).keyboardType(.numberPad)
            } else {
                DatePicker(AppLocalized("Run at"), selection: $date, displayedComponents: frequency == .once ? [.date, .hourAndMinute] : [.hourAndMinute])
                if frequency == .weekly {
                    ForEach(1...7, id: \.self) { day in
                        Toggle(Calendar.current.weekdaySymbols[day - 1], isOn: Binding(
                            get: { days.contains(day) },
                            set: { if $0 { days.insert(day) } else { days.remove(day) } }))
                    }
                }
            }
        } footer: {
            if frequency == .interval {
                Text(AppLocalized("Enter the interval in minutes and the number of runs left. Leave the count blank to repeat until paused."))
            }
        }
        .onChange(of: frequency) { _ in scheduleChanged = true }
        .onChange(of: date) { _ in scheduleChanged = true }
        .onChange(of: days) { _ in scheduleChanged = true }
        .onChange(of: minutes) { _ in scheduleChanged = true }
        .onChange(of: count) { _ in scheduleChanged = true }
    }

    private func schedule(at now: Date) -> (AgentJobTrigger, Date)? {
        if let job, !scheduleChanged {
            if !expectedEnabled, case .cron(let h, let m, let days, let start, let end) = job.trigger {
                guard let first = ScheduledJobRunner.nextCronDate(hour: h, minute: m, days: days, start: start, end: end, from: now) else { return nil }
                return (job.trigger, first)
            }
            let first = expectedNext ?? now.addingTimeInterval(max(1, job.pausedFireDelay ?? 0))
            return first > now ? (job.trigger, first) : nil
        }
        switch frequency {
        case .once:
            guard let first = Calendar.current.dateInterval(of: .minute, for: date)?.start,
                  first > now, first.timeIntervalSince(now) <= ScheduledJobRunner.maxDurationSeconds else { return nil }
            return (.once(after: first.timeIntervalSince(now)), first)
        case .interval:
            guard let m = Int(minutes), m > 0, m <= Int(ScheduledJobRunner.maxDurationSeconds / 60) else { return nil }
            var total: Int?
            if !count.isEmpty {
                guard let remaining = Int(count), remaining > 0, remaining <= Int(Int32.max) - expectedRun else { return nil }
                total = remaining + expectedRun
            }
            let interval = Double(m) * 60
            return (.loop(interval: interval, count: total), now.addingTimeInterval(interval))
        case .daily, .weekdays, .weekly:
            let active = frequency == .daily ? Set(1...7) : (frequency == .weekdays ? Set(2...6) : days)
            let hour = Calendar.current.component(.hour, from: date)
            let minute = Calendar.current.component(.minute, from: date)
            var start: Date?, end: Date?
            if let job, case .cron(_, _, _, let s, let e) = job.trigger { start = s; end = e }
            guard !active.isEmpty, let next = ScheduledJobRunner.nextCronDate(hour: hour, minute: minute, days: active, start: start, end: end, from: now) else { return nil }
            return (.cron(hour: hour, minute: minute, days: active, start: start, end: end), next)
        }
    }

    private func save() async {
        defer { saving = false }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = destination
        if !sid.isEmpty {
            guard let target = await ChatStore.shared.getSession(sid), !target.isChild else {
                error = AppLocalized("Target chat is no longer available.")
                return
            }
        }
        guard !Task.isCancelled, !name.isEmpty, !text.isEmpty, AgentToolSwitch.scheduled.isEnabled,
              !RootfsMaintenanceState.shared.isActive, let (trigger, first) = schedule(at: Date()) else {
            error = AppLocalized("Check the task settings and choose a future time or a valid repeat interval.")
            return
        }
        let registry = AgentJobRegistry.shared
        if let job {
            guard !Self.busy(job), registry.reviseSchedule(job, expectedRun: expectedRun, expectedEnabled: expectedEnabled,
                    expectedNext: expectedNext, title: name, prompt: text, trigger: trigger, first: first, adjustSchedule: scheduleChanged) else {
                error = AppLocalized("The task changed. Check its status and try again.")
                return
            }
        } else {
            if sid.isEmpty && ProviderConfigStore.shared.resolvedAgentLoopEntries.isEmpty {
                error = AppLocalized("Configure a chat model before creating a task.")
                return
            }
            let target: AgentJobTarget = sid.isEmpty ? .new : .followUp(sessionId: sid)
            let created = registry.register(title: name, label: name, origin: .cli, trigger: trigger, target: target, prompt: text)
            if !sid.isEmpty { created.creatorSessionId = sid }
            ScheduledJobRunner.arm(created, firstFireAt: first)
        }
        dismiss()
    }
}
