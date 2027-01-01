import SwiftUI

/// Image 2-inspired dark slide-over navigation drawer triggered from the top-right `≡` button.
struct SideDrawerView: View {
    @Binding var selectedSection: AppSection
    @Binding var isPresented: Bool

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    let onOpenSleepTimer: () -> Void
    let onAddFolder: () -> Void
    let onOpenFolderManager: () -> Void
    let onOpenServerManager: () -> Void
    let onOpenFileBrowser: () -> Void

    var body: some View {
        ZStack(alignment: .trailing) {
            // Dimmed backdrop
            Color.black.opacity(0.58)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.24)) {
                        isPresented = false
                    }
                }

            // Right slide-over dark panel (matching Image 2's sleek icon + label list!)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("ASMR Sleep")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.24)) {
                            isPresented = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 16)

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        // Core navigation sections matching Image 2 order
                        drawerSectionRow(.library, count: library.works.count)
                        drawerSectionRow(.favorites, count: library.favoriteWorkIDs.count)
                        drawerSectionRow(.playlists, count: library.playlists.count)
                        drawerSectionRow(.circles, count: library.filteredCircles.count)
                        drawerSectionRow(.tags, count: library.allKnownTags.count)
                        drawerSectionRow(.voiceActors, count: library.allKnownVoiceActors.count)

                        Divider()
                            .overlay(Color.white.opacity(0.10))
                            .padding(.vertical, 10)
                            .padding(.horizontal, 18)

                        // 隨心聽 (Whole-Work Random Play)
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isPresented = false
                            }
                            if !library.works.isEmpty {
                                engine.playRandomWork(from: library.works)
                            }
                        } label: {
                            drawerActionRowContent(
                                icon: "shuffle",
                                title: "隨心聽",
                                badge: engine.wholeWorkShuffleEnabled ? "開" : nil,
                                isHighlighted: engine.wholeWorkShuffleEnabled
                            )
                        }
                        .buttonStyle(.plain)

                        // 睡眠模式 (Sleep Timer)
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isPresented = false
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                onOpenSleepTimer()
                            }
                        } label: {
                            drawerActionRowContent(
                                icon: "moon.fill",
                                title: "睡眠模式",
                                badge: sleepTimerStatusLabel,
                                isHighlighted: engine.sleepTimerMode.isActive
                            )
                        }
                        .buttonStyle(.plain)

                        Divider()
                            .overlay(Color.white.opacity(0.10))
                            .padding(.vertical, 10)
                            .padding(.horizontal, 18)

                        // Full Folder & Image Browser
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isPresented = false
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                onOpenFileBrowser()
                            }
                        } label: {
                            drawerActionRowContent(
                                icon: "photo.on.rectangle.angled",
                                title: "瀏覽資料夾與圖片",
                                badge: nil,
                                isHighlighted: false
                            )
                        }
                        .buttonStyle(.plain)

                        // Home Server & Cache Manager (FTP / WebDAV)
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isPresented = false
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                onOpenServerManager()
                            }
                        } label: {
                            drawerActionRowContent(
                                icon: "externaldrive.connected.to.line.below",
                                title: "遠端伺服器 / 快取",
                                badge: library.remoteServers.isEmpty ? nil : "\(library.remoteServers.count)",
                                isHighlighted: !library.remoteServers.isEmpty
                            )
                        }
                        .buttonStyle(.plain)

                        // Quick Folder actions
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isPresented = false
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                onAddFolder()
                            }
                        } label: {
                            drawerActionRowContent(icon: "folder.badge.plus", title: "新增資料夾", badge: nil, isHighlighted: false)
                        }
                        .buttonStyle(.plain)

                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isPresented = false
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                onOpenFolderManager()
                            }
                        } label: {
                            drawerActionRowContent(
                                icon: "folder.fill.badge.gearshape",
                                title: "資料夾管理",
                                badge: library.importedFolders.isEmpty ? nil : "\(library.importedFolders.count)",
                                isHighlighted: false
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 4)
                    .padding(.bottom, 32)
                }
            }
            .frame(width: 278)
            .frame(maxHeight: .infinity)
            .background(
                Color(red: 0.08, green: 0.08, blue: 0.10)
                    .ignoresSafeArea()
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 0.5)
                    .ignoresSafeArea()
            }
            .shadow(color: .black.opacity(0.6), radius: 24, x: -8, y: 0)
            .transition(.move(edge: .trailing))
        }
    }

    private func drawerSectionRow(_ section: AppSection, count: Int) -> some View {
        let isSelected = (selectedSection == section)
        return Button {
            selectedSection = section
            withAnimation(.easeInOut(duration: 0.22)) {
                isPresented = false
            }
        } label: {
            drawerActionRowContent(
                icon: section.iconName,
                title: section.rawValue,
                badge: count > 0 ? "\(count)" : nil,
                isHighlighted: isSelected
            )
        }
        .buttonStyle(.plain)
    }

    private func drawerActionRowContent(icon: String, title: String, badge: String?, isHighlighted: Bool) -> some View {
        HStack(spacing: 18) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(isHighlighted ? Color.accentColor : Color.white)
                .frame(width: 28, alignment: .center)

            Text(title)
                .font(.body.weight(isHighlighted ? .semibold : .regular))
                .foregroundStyle(isHighlighted ? Color.accentColor : Color.white)

            Spacer()

            if let badge {
                Text(badge)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isHighlighted ? Color.white : Color.white.opacity(0.55))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(isHighlighted ? Color.accentColor.opacity(0.8) : Color.white.opacity(0.09))
                    )
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHighlighted ? Color.white.opacity(0.08) : Color.clear)
                .padding(.horizontal, 10)
        )
        .contentShape(Rectangle())
    }

    private var sleepTimerStatusLabel: String? {
        switch engine.sleepTimerMode {
        case .off:
            return nil
        case .countdown:
            let secs = engine.sleepTimerRemainingSeconds ?? 0
            let mins = max(1, Int(ceil(Double(secs) / 60.0)))
            return "\(mins)m"
        case .scheduledTime(_, let hour, let minute):
            return String(format: "%02d:%02d", hour, minute)
        case .endOfTrack:
            return "軌末"
        case .endOfWork:
            return "作末"
        }
    }
}

/// Dedicated Sleep Timer sheet accessible from the Side Drawer's "睡眠模式" button and FullPlayerView.
struct SleepTimerSheetView: View {
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @Environment(\.dismiss) private var dismiss

    private let minutePresets = [15, 30, 45, 60]
    @State private var scheduledClockDate: Date = SleepTimerSheetView.defaultClockDate()

    private static func defaultClockDate() -> Date {
        let target = Date().addingTimeInterval(30 * 60)
        return Calendar.current.date(bySetting: .second, value: 0, of: target) ?? target
    }

    private var selectedHourMinute: (hour: Int, minute: Int) {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: scheduledClockDate)
        return (comps.hour ?? 0, comps.minute ?? 0)
    }

    private var resolvedScheduledDate: Date {
        let hm = selectedHourMinute
        return AudioVideoSyncEngine.nextScheduledStopDate(hour: hm.hour, minute: hm.minute)
    }

    private var resolvedDayPrefix: String {
        Calendar.current.isDateInToday(resolvedScheduledDate) ? "今日" : "明日"
    }

    private var resolvedClockLabel: String {
        let hm = selectedHourMinute
        return String(format: "%02d:%02d", hm.hour, hm.minute)
    }

    private var resolvedRelativeSummary: String {
        let remaining = max(60, resolvedScheduledDate.timeIntervalSinceNow)
        return TimeFormatterHelper.formatDurationSummary(remaining)
    }

    private var activeTimerStatusText: String? {
        switch engine.sleepTimerMode {
        case .off:
            return nil
        case .countdown:
            let secs = max(0, engine.sleepTimerRemainingSeconds ?? 0)
            return "倒數停止中 · 剩餘 \(TimeFormatterHelper.format(TimeInterval(secs)))"
        case .scheduledTime(let targetDate, let hour, let minute):
            let dayText = Calendar.current.isDateInToday(targetDate) ? "今日" : "明日"
            let clock = String(format: "%02d:%02d", hour, minute)
            let secs = max(0, engine.sleepTimerRemainingSeconds ?? 0)
            return "定點停止：\(dayText) \(clock)（剩餘 \(TimeFormatterHelper.format(TimeInterval(secs)))）"
        case .endOfTrack:
            return "已設定：本音軌結束後停止"
        case .endOfWork:
            return "已設定：本作品結束後停止"
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let statusText = activeTimerStatusText {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "moon.zzz.fill")
                                .foregroundStyle(Color.accentColor)
                            Text(statusText)
                                .font(.subheadline.weight(.medium).monospacedDigit())
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Button("關閉", role: .destructive) {
                                engine.clearSleepTimer()
                            }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                    }
                }

                Section("倒數停止（最後 5 秒柔和淡出）") {
                    HStack(spacing: 10) {
                        ForEach(minutePresets, id: \.self) { mins in
                            let isSelected: Bool = {
                                if case .countdown(_, let total) = engine.sleepTimerMode {
                                    return total == mins
                                }
                                return false
                            }()

                            Button {
                                engine.setSleepTimer(minutes: mins)
                                dismiss()
                            } label: {
                                VStack(spacing: 2) {
                                    Text("\(mins)")
                                        .font(.title3.weight(.bold).monospacedDigit())
                                    Text("分鐘")
                                        .font(.caption2.weight(.medium))
                                }
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(isSelected ? Color.accentColor : Color.white.opacity(0.08))
                                )
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 4)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }

                Section {
                    HStack {
                        Spacer(minLength: 0)
                        DatePicker(
                            "",
                            selection: $scheduledClockDate,
                            displayedComponents: .hourAndMinute
                        )
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .environment(\.locale, Locale(identifier: "en_GB"))
                        Spacer(minLength: 0)
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))

                    Button {
                        let hm = selectedHourMinute
                        engine.setSleepTimer(hour: hm.hour, minute: hm.minute)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Label("設定於 \(resolvedDayPrefix) \(resolvedClockLabel) 停止", systemImage: "clock.badge.checkmark")
                                .font(.body.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .layoutPriority(1)
                            Spacer(minLength: 4)
                            Text("約 \(resolvedRelativeSummary) 後")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } header: {
                    Text("定點時間停止")
                }

                Section("按作品進度停止") {
                    Button {
                        engine.setSleepTimerEndOfTrack()
                        dismiss()
                    } label: {
                        HStack {
                            Label("本音軌結束後停止", systemImage: "stop.circle")
                                .foregroundStyle(.primary)
                            Spacer()
                            if engine.sleepTimerMode == .endOfTrack {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }

                    Button {
                        engine.setSleepTimerEndOfWork()
                        dismiss()
                    } label: {
                        HStack {
                            Label("本作品結束後停止", systemImage: "checkmark.circle")
                                .foregroundStyle(.primary)
                            Spacer()
                            if engine.sleepTimerMode == .endOfWork {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                if engine.sleepTimerMode.isActive {
                    Section {
                        Button(role: .destructive) {
                            engine.clearSleepTimer()
                            dismiss()
                        } label: {
                            Label("關閉睡眠定時", systemImage: "xmark.circle")
                        }
                    }
                }
            }
            .navigationTitle("睡眠模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if case .scheduledTime(let targetDate, _, _) = engine.sleepTimerMode {
                scheduledClockDate = targetDate
            } else {
                scheduledClockDate = Self.defaultClockDate()
            }
        }
        .presentationDetents([.fraction(0.82), .large])
        .presentationDragIndicator(.visible)
    }
}
