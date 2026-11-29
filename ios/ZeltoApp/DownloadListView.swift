import SwiftUI
@preconcurrency import UserNotifications
import ZeltoCore

struct DownloadListView: View {
    let appDelegate: ZeltoAppDelegate

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var isURLFocused: Bool
    @State private var speedWarmupUntil: Date?
    @State private var tasks: [DownloadTask] = []
    @State private var sourceURL = ""
    @State private var errorMessage: String?
    @State private var isAdding = false
    @State private var storageReady = false
    @State private var selectedFilter = "All"
    @State private var showDeleteConfirmation = false
    @State private var showAddSheet = false
    @State private var pendingDeleteID: UUID?
    @State private var speedSamples: [UUID: [SpeedSample]] = [:]
    @State private var liveSpeeds: [UUID: Double] = [:]
    @State private var peakSpeeds: [UUID: Double] = [:]
    @State private var speedHistory: [UUID: [Double]] = [:]

    private struct SpeedSample {
        let bytes: Int64
        let date: Date
    }

    private var activeCount: Int { tasks.filter { $0.status == .downloading }.count }
    private var completedCount: Int { tasks.filter { $0.status == .completed }.count }
    private var queuedCount: Int { tasks.filter { $0.status == .queued }.count }
    private var totalLiveSpeed: Double { liveSpeeds.values.reduce(0, +) }
    private var visibleTasks: [DownloadTask] {
        switch selectedFilter {
        case "Active": return tasks.filter { $0.status == .downloading || $0.status == .queued }
        case "Finished": return tasks.filter { $0.status == .completed || $0.status == .failed || $0.status == .paused }
        default: return tasks
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        topBar
                        transferHero
                        quickStats
                        downloadsHeader
                        if visibleTasks.isEmpty {
                            emptyState
                        } else {
                            LazyVStack(spacing: 11) {
                                ForEach(visibleTasks) { task in
                                    DownloadCard(
                                        task: task,
                                        speed: liveSpeeds[task.id] ?? 0,
                                        peakSpeed: peakSpeeds[task.id] ?? 0,
                                        averageSpeed: averageSpeed(for: task.id),
                                        speedHistory: speedHistory[task.id] ?? [],
                                        onPause: { Task { await pauseDownload(task.id) } },
                                        onResume: { Task { await resumeDownload(task.id) } },
                                        onDelete: {
                                            pendingDeleteID = task.id
                                            showDeleteConfirmation = true
                                        }
                                    )
                                }
                            }
                        }
                        storageFooter
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 5)
                    .padding(.bottom, 18)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomActionBar
            }
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isURLFocused = false }
                }
            }
            .sheet(isPresented: $showAddSheet) { addDownloadSheet }
            .task {
                do {
                    _ = try appDelegate.ensureDownloadsDirectory()
                    storageReady = true
                } catch {
                    storageReady = false
                    errorMessage = "Downloads folder could not be created: \(error.localizedDescription)"
                }
                await reloadTasks()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await reloadTasks()
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    resetSpeedSamplingAfterForeground()
                    do {
                        _ = try appDelegate.ensureDownloadsDirectory()
                        storageReady = true
                    } catch {
                        storageReady = false
                        errorMessage = error.localizedDescription
                    }
                    Task { await reloadTasks() }
                }
            }
            .confirmationDialog("Delete this download?", isPresented: $showDeleteConfirmation,
                               titleVisibility: .visible) {
                Button("Delete file and record", role: .destructive) {
                    if let id = pendingDeleteID { Task { await deleteDownload(id) } }
                    pendingDeleteID = nil
                }
                Button("Cancel", role: .cancel) { pendingDeleteID = nil }
            } message: {
                Text("This removes the downloaded file and its saved download record.")
            }
            .alert("Zelto", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: [Color.cyan, Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 43, height: 43)
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 19, weight: .black))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("ZELTO")
                    .font(.system(size: 21, weight: .black, design: .rounded))
                    .tracking(1.4)
                Text("DOWNLOAD MANAGER")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1.7)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await reloadTasks() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
            }
            .accessibilityLabel("Refresh downloads")
            Button { showAddSheet = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 43, height: 43)
                    .background(LinearGradient(colors: [Color.cyan, Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                    .shadow(color: .cyan.opacity(0.22), radius: 9, y: 4)
            }
            .accessibilityLabel("Add download")
        }
        .padding(.top, 2)
    }

    private var transferHero: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("LIVE TRANSFER", systemImage: "waveform.path")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(.white.opacity(0.78))
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(activeCount > 0 ? Color.green : Color.white.opacity(0.5)).frame(width: 6, height: 6)
                    Text(activeCount > 0 ? "RUNNING" : "STANDBY")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.8)
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(.white.opacity(0.12), in: Capsule())
            }
            HStack(alignment: .lastTextBaseline, spacing: 7) {
                Text(speedString(totalLiveSpeed))
                    .font(.system(size: 37, weight: .bold, design: .rounded).monospacedDigit())
                    .minimumScaleFactor(0.65)
                    .lineLimit(1)
                    .contentTransition(.numericText())
                Text("/ sec")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
            }
            HStack(spacing: 0) {
                heroMetric(title: "ACTIVE", value: "\(activeCount)")
                Spacer()
                heroMetric(title: "IN QUEUE", value: "\(queuedCount)")
                Spacer()
                heroMetric(title: "COMPLETED", value: "\(completedCount)")
            }
            HStack(spacing: 5) {
                Image(systemName: "bolt.fill")
                Text("Smart connection management")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white.opacity(0.72))
        }
        .foregroundStyle(.white)
        .padding(18)
        .background {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 25, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.04, green: 0.27, blue: 0.43), Color(red: 0.08, green: 0.20, blue: 0.42), Color(red: 0.13, green: 0.13, blue: 0.31)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Circle()
                    .fill(.cyan.opacity(0.15))
                    .frame(width: 170, height: 170)
                    .blur(radius: 2)
                    .offset(x: 55, y: -85)
            }
            .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
        }
        .overlay(RoundedRectangle(cornerRadius: 25, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
    }

    private func heroMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(size: 17, weight: .bold, design: .rounded).monospacedDigit())
            Text(title).font(.system(size: 8, weight: .bold)).tracking(1.1).foregroundStyle(.white.opacity(0.62))
        }
    }

    private var quickStats: some View {
        HStack(spacing: 10) {
            statTile(symbol: "arrow.down.circle.fill", title: "Downloads", value: "\(tasks.count)", tint: .cyan)
            statTile(symbol: "checkmark.seal.fill", title: "Finished", value: "\(completedCount)", tint: .green)
            statTile(symbol: "externaldrive.fill", title: "Storage", value: storageReady ? "Ready" : "Check", tint: storageReady ? .green : .orange)
        }
    }

    private func statTile(symbol: String, title: String, value: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
                Text(title).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var downloadsHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Your downloads")
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                    Text("\(tasks.count) files · updated automatically")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { showAddSheet = true } label: {
                    Label("Add URL", systemImage: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.cyan)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(Color.cyan.opacity(0.12), in: Capsule())
                }
            }
            HStack(spacing: 6) {
                ForEach(["All", "Active", "Finished"], id: \.self) { filter in
                    Button { selectedFilter = filter } label: {
                        Text(filter)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(selectedFilter == filter ? .white : .secondary)
                            .padding(.horizontal, 15)
                            .padding(.vertical, 8)
                            .background {
                                if selectedFilter == filter {
                                    Capsule().fill(Color.primary)
                                } else {
                                    Capsule().fill(Color(uiColor: .secondarySystemGroupedBackground))
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.cyan.opacity(0.10)).frame(width: 84, height: 84)
                Image(systemName: selectedFilter == "All" ? "arrow.down.doc" : "tray")
                    .font(.system(size: 31, weight: .light))
                    .foregroundStyle(.cyan)
            }
            Text(selectedFilter == "All" ? "Nothing downloading yet" : "No downloads in this view")
                .font(.system(size: 17, weight: .bold, design: .rounded))
            Text(selectedFilter == "All"
                 ? "Add a direct file link and Zelto will manage the transfer and save it to Files."
                 : "Try another filter to see your downloads.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
            if selectedFilter == "All" {
                Button { showAddSheet = true } label: {
                    Label("Start your first download", systemImage: "plus")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 17)
                        .padding(.vertical, 11)
                        .background(Color.cyan, in: Capsule())
                }
                .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 18)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(activeCount > 0 ? "\\(activeCount) transfer(s) active" : "Ready for your next file")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                Text(storageReady ? "Saved directly to Files" : "Checking download storage…")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { showAddSheet = true } label: {
                Label("New download", systemImage: "plus")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 15)
                    .frame(height: 41)
                    .background(LinearGradient(colors: [Color.cyan, Color.blue], startPoint: .leading, endPoint: .trailing), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 9)
        .padding(.bottom, 7)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 0.5) }
    }
    private var storageFooter: some View {
        HStack(spacing: 9) {
            Image(systemName: storageReady ? "folder.badge.checkmark" : "folder.badge.questionmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(storageReady ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Saved on this iPhone")
                    .font(.system(size: 11, weight: .semibold))
                Text("Files  ›  On My iPhone  ›  Zelto  ›  Downloads")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 2)
    }

    private var addDownloadSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Add a download")
                        .font(.system(size: 25, weight: .bold, design: .rounded))
                    Text("Paste a direct HTTP or HTTPS link. Your download will be saved in the Zelto folder in Files.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Image(systemName: "link").foregroundStyle(.cyan)
                    TextField("https://example.com/file.zip", text: $sourceURL)
                        .focused($isURLFocused)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { isURLFocused = false; Task { await addDownload() } }
                }
                .padding(15)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                Button { Task { await addDownload() } } label: {
                    HStack(spacing: 9) {
                        if isAdding { ProgressView().tint(.white) }
                        else { Image(systemName: "arrow.down.to.line") }
                        Text(isAdding ? "Preparing download…" : "Start download")
                    }
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Color.cyan, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                .disabled(isAdding || sourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(isAdding || sourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.55 : 1)
                Spacer()
            }
            .padding(20)
            .background(Color(uiColor: .systemGroupedBackground))
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { showAddSheet = false; isURLFocused = false }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isURLFocused = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @MainActor
    private func reloadTasks() async {
        let updated = await appDelegate.downloadStore?.allTasks() ?? []
        let now = Date()
        for task in updated where task.status == .downloading {
            let current = SpeedSample(bytes: task.bytesWritten, date: now)
            let samples = speedSamples[task.id] ?? []
            if let warmupUntil = speedWarmupUntil, now < warmupUntil {
                speedSamples[task.id] = [current]
                liveSpeeds[task.id] = 0
                continue
            }
            guard let baseline = samples.last else {
                speedSamples[task.id] = [current]
                liveSpeeds[task.id] = 0
                continue
            }
            let elapsed = now.timeIntervalSince(baseline.date)
            guard elapsed >= 0.8 else { continue }
            guard elapsed <= 2.5, task.bytesWritten >= baseline.bytes else {
                speedSamples[task.id] = [current]
                liveSpeeds[task.id] = 0
                continue
            }
            let measured = Double(task.bytesWritten - baseline.bytes) / elapsed
            if measured > 0 {
                let previousSpeed = liveSpeeds[task.id] ?? 0
                liveSpeeds[task.id] = previousSpeed == 0 ? measured : previousSpeed * 0.55 + measured * 0.45
                peakSpeeds[task.id] = max(peakSpeeds[task.id] ?? 0, measured)
            } else {
                liveSpeeds[task.id] = 0
            }
            var history = speedHistory[task.id] ?? []
            history.append(measured)
            speedHistory[task.id] = Array(history.suffix(30))
            speedSamples[task.id] = [current]
        }
        let activeIDs = Set(updated.filter { $0.status == .downloading }.map(\.id))
        liveSpeeds = liveSpeeds.filter { activeIDs.contains($0.key) }
        speedSamples = speedSamples.filter { activeIDs.contains($0.key) }
        peakSpeeds = peakSpeeds.filter { activeIDs.contains($0.key) }
        speedHistory = speedHistory.filter { activeIDs.contains($0.key) }
        tasks = updated
    }

    @MainActor
    private func resetSpeedSamplingAfterForeground() {
        let now = Date()
        speedWarmupUntil = now.addingTimeInterval(2.5)
        for task in tasks where task.status == .downloading {
            speedSamples[task.id] = [SpeedSample(bytes: task.bytesWritten, date: now)]
            liveSpeeds[task.id] = 0
            peakSpeeds[task.id] = 0
            speedHistory[task.id] = []
        }
    }

    private func averageSpeed(for id: UUID) -> Double {
        let samples = speedHistory[id] ?? []
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0, +) / Double(samples.count)
    }

    private func speedString(_ bytesPerSecond: Double) -> String {
        let value = max(0, bytesPerSecond)
        let units = ["B", "KB", "MB", "GB"]
        var scaled = value
        var index = 0
        while scaled >= 1024 && index < units.count - 1 { scaled /= 1024; index += 1 }
        return String(format: scaled >= 100 ? "%.0f %@" : (scaled >= 10 ? "%.1f %@" : "%.2f %@"), scaled, units[index])
    }

    @MainActor
    private func pauseDownload(_ id: UUID) async {
        do {
            try await appDelegate.backgroundDownloads?.pause(id: id)
            await reloadTasks()
        } catch { errorMessage = error.localizedDescription }
    }

    @MainActor
    private func deleteDownload(_ id: UUID) async {
        do {
            try await appDelegate.backgroundDownloads?.delete(id: id)
            liveSpeeds[id] = nil
            speedSamples[id] = nil
            peakSpeeds[id] = nil
            speedHistory[id] = nil
            await reloadTasks()
        } catch { errorMessage = error.localizedDescription }
    }

    @MainActor
    private func resumeDownload(_ id: UUID) async {
        do {
            _ = try await appDelegate.backgroundDownloads?.enqueue(id: id)
            await reloadTasks()
        } catch { errorMessage = error.localizedDescription }
    }

    @MainActor
    private func addDownload() async {
        guard let store = appDelegate.downloadStore,
              let manager = appDelegate.backgroundDownloads else {
            errorMessage = appDelegate.startupError ?? "Download services are not ready. Please restart Zelto and try again."
            return
        }
        isAdding = true
        defer { isAdding = false }
        let notificationCenter = UNUserNotificationCenter.current()
        let notificationSettings = await notificationCenter.notificationSettings()
        if notificationSettings.authorizationStatus == .notDetermined {
            _ = try? await notificationCenter.requestAuthorization(options: [.alert, .sound, .badge])
        }
        do {
            let rawURL = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.host != nil else {
                throw DownloadTaskError.invalidSourceURL
            }
            let savedTasks = await store.allTasks()
            if let identity = try? await DownloadLinkInspector.inspect(url),
               let candidate = savedTasks.first(where: {
                   ($0.status == .paused || $0.status == .failed) && identity.safelyMatches($0)
               }) {
                _ = try await store.update(id: candidate.id) { value in
                    try value.replaceExpiredLink(with: url, identity: identity)
                }
                _ = try await manager.enqueue(id: candidate.id)
                sourceURL = ""
                showAddSheet = false
                await reloadTasks()
                return
            }
            let folder = try appDelegate.ensureDownloadsDirectory()
            let id = UUID()
            let name = url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent
            let destination = DownloadDestination.fileURL(in: folder, suggestedName: name, taskID: id)
            let task = try DownloadTask(id: id, sourceURL: url, destinationPath: destination.path)
            try await store.insert(task)
            _ = try await manager.enqueue(id: id)
            sourceURL = ""
            showAddSheet = false
            await reloadTasks()
        } catch {
            errorMessage = error.localizedDescription
            await reloadTasks()
        }
    }
}

private struct DownloadCard: View {
    let task: DownloadTask
    let speed: Double
    let peakSpeed: Double
    let averageSpeed: Double
    let speedHistory: [Double]
    let onPause: () -> Void
    let onResume: () -> Void
    let onDelete: () -> Void

    private var fileName: String {
        let name = task.sourceURL.lastPathComponent
        return name.isEmpty ? (task.sourceURL.host ?? "Download") : name
    }
    private var isActive: Bool { task.status == .downloading }
    private var statusColor: Color {
        switch task.status {
        case .downloading: return .cyan
        case .completed: return .green
        case .paused, .queued: return .orange
        case .failed: return .red
        }
    }
    private var statusTitle: String {
        switch task.status {
        case .downloading: return "Downloading"
        case .completed: return "Completed"
        case .paused: return "Paused"
        case .failed: return "Failed"
        case .queued: return "Queued"
        }
    }
    private var remaining: String {
        guard let expected = task.expectedBytes, expected > task.bytesWritten, speed > 0 else { return "—" }
        let seconds = Int(ceil(Double(expected - task.bytesWritten) / speed))
        if seconds >= 3600 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(statusColor.opacity(0.13))
                        .frame(width: 43, height: 43)
                    Image(systemName: fileSymbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(statusColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(fileName).font(.system(size: 13, weight: .bold)).lineLimit(1)
                    Text(task.sourceURL.host ?? task.sourceURL.absoluteString)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 3)
                Text(statusTitle.uppercased())
                    .font(.system(size: 8, weight: .heavy))
                    .tracking(0.6)
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(statusColor.opacity(0.12), in: Capsule())
            }

            VStack(spacing: 7) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule().fill(LinearGradient(colors: [statusColor, statusColor.opacity(0.55)], startPoint: .leading, endPoint: .trailing))
                            .frame(width: proxy.size.width * CGFloat(min(1, max(0, task.progress ?? 0))))
                    }
                }.frame(height: 6)
                HStack {
                    Text(ByteCountFormatter.string(fromByteCount: task.bytesWritten, countStyle: .file))
                    Spacer()
                    Text(task.expectedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Size unknown")
                    if let progress = task.progress { Text("\(Int(progress * 100))%").foregroundStyle(.primary) }
                }
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            }

            if isActive {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(speed > 0 ? Self.speedString(speed) + "/s" : "Measuring speed")
                            .font(.system(size: 19, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.cyan)
                            .contentTransition(.numericText())
                        Text("LIVE SPEED").font(.system(size: 8, weight: .bold)).tracking(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text("AVG  \(averageSpeed > 0 ? Self.speedString(averageSpeed) : "—")")
                        Text("PEAK  \(peakSpeed > 0 ? Self.speedString(peakSpeed) : "—")")
                        Text("LEFT  \(remaining)")
                    }
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                .padding(11)
                .background(Color.cyan.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if let failure = task.failureMessage {
                Text(failure).font(.caption2).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if isActive {
                    Button(action: onPause) {
                        Label("Pause", systemImage: "pause.fill")
                            .font(.system(size: 11, weight: .bold))
                            .frame(maxWidth: .infinity).frame(height: 35)
                    }
                    .buttonStyle(.bordered).tint(.orange)
                } else if task.status == .paused || task.status == .failed {
                    Button(action: onResume) {
                        Label("Resume", systemImage: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .frame(maxWidth: .infinity).frame(height: 35)
                    }
                    .buttonStyle(.borderedProminent).tint(.cyan)
                } else if task.status == .queued {
                    Label("Waiting for a free slot", systemImage: "clock")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Label("Saved to Files", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.green)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash").font(.system(size: 12, weight: .semibold))
                        .frame(width: 38, height: 35)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Delete download")
            }
        }
        .padding(13)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(Color.primary.opacity(0.045), lineWidth: 1))
    }

    private var fileSymbol: String {
        switch task.status {
        case .completed: return "doc.badge.checkmark"
        case .failed: return "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
        default:
            let ext = task.sourceURL.pathExtension.lowercased()
            if ["zip", "7z", "rar", "tar", "gz"].contains(ext) { return "archivebox.fill" }
            if ["mp4", "mov", "mkv"].contains(ext) { return "film.fill" }
            if ["mp3", "m4a", "wav"].contains(ext) { return "waveform" }
            if ["pdf"].contains(ext) { return "doc.richtext.fill" }
            return "doc.fill"
        }
    }

    private static func speedString(_ bytesPerSecond: Double) -> String {
        let units = ["B", "KB", "MB", "GB"]
        var value = max(0, bytesPerSecond)
        var index = 0
        while value >= 1024 && index < units.count - 1 { value /= 1024; index += 1 }
        return String(format: value >= 100 ? "%.0f %@" : (value >= 10 ? "%.1f %@" : "%.2f %@"), value, units[index])
    }
}
