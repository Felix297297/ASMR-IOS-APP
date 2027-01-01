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
        case .endOfTrack:
            return "軌末"
        case .endOfWork:
            return "作末"
        }
    }
}

/// Dedicated Sleep Timer sheet accessible from the Side Drawer's "睡眠模式" button.
struct SleepTimerSheetView: View {
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @Environment(\.dismiss) private var dismiss

    private let minutePresets = [15, 30, 45, 60, 90, 120]

    var body: some View {
        NavigationStack {
            List {
                Section("定時停止播放（最後 5 秒柔和淡出）") {
                    ForEach(minutePresets, id: \.self) { mins in
                        Button {
                            engine.setSleepTimer(minutes: mins)
                            dismiss()
                        } label: {
                            HStack {
                                Label("\(mins) 分鐘", systemImage: "moon.zzz")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if case .countdown(_, let total) = engine.sleepTimerMode, total == mins {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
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
        .presentationDetents([.medium, .large])
    }
}
