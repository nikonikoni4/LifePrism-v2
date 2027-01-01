import LifePrismBootstrap
import SwiftUI

private struct ReconfigureRecordWidget: Identifiable {
    let id: String
    let config: HomeRecordWidgetConfig
}

struct HomeView: View {
    @ObservedObject var store: AppStore
    @StateObject private var vm = HomeViewModel()
    @State private var showingEditSheet = false
    @State private var showingAddSheet = false
    @State private var reconfiguringWidget: ReconfigureRecordWidget?

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        ZStack(alignment: .top) {
            palette.base.ignoresSafeArea()

            SkyCanvasView(phase: store.resolvedPhase)
                .frame(height: 255)
                .ignoresSafeArea(edges: .top)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    heroHeader

                    if store.unresolvedConflictCount > 0 {
                        conflictNoticeBanner
                    }

                    if let warning = store.keychainWarning {
                        warningBanner(warning)
                    }

                    if vm.loadError != nil && !vm.isLoading {
                        Button {
                            Task { await vm.load(store: store) }
                        } label: {
                            Label("首页更新失败，轻点重试", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(palette.card, in: RoundedRectangle(cornerRadius: 14))
                        }
                        .foregroundColor(palette.ink)
                    }
                    if let snap = vm.snapshot {
                        widgetGrid(snapshot: snap)
                    } else if vm.isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .refreshable {
                await vm.load(store: store)
            }
        }
        .task(id: store.dataVersion) {
            await vm.load(store: store)
        }
        .sheet(isPresented: $showingEditSheet) {
            HomeEditLayoutSheet(
                initialConfig: vm.layout,
                manualTypes: vm.manualRecordTypes,
                palette: palette,
                onSave: { updated in
                    showingEditSheet = false
                    Task { await vm.saveLayout(updated, store: store) }
                },
                onCancel: {
                    showingEditSheet = false
                }
            )
            .presentationDetents([.large])
        }
        .sheet(item: $reconfiguringWidget) { target in
            HomeRecordWidgetConfigSheet(
                manualTypes: vm.manualRecordTypes,
                initialConfig: target.config,
                palette: palette,
                onApply: { updatedConfig in
                    let id = target.id
                    reconfiguringWidget = nil
                    Task { await vm.updateRecordWidget(id: id, config: updatedConfig, store: store) }
                },
                onCancel: {
                    reconfiguringWidget = nil
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showingAddSheet) {
            HomeQuickAddSheet(store: store) {
                showingAddSheet = false
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var heroHeader: some View {
        let info = DateFormatters.chineseHeroDate(vm.todayKey)
        return HStack(alignment: .top) {
            HStack(alignment: .center, spacing: 11) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(info.month)")
                        .font(.system(size: 40, weight: .regular, design: .serif))
                    Text("月")
                        .font(.system(size: 17, weight: .medium, design: .serif))
                        .padding(.trailing, 3)
                    Text("\(info.day)")
                        .font(.system(size: 40, weight: .regular, design: .serif))
                    Text("日")
                        .font(.system(size: 17, weight: .medium, design: .serif))
                }
                .foregroundColor(palette.ink)

                Rectangle()
                    .fill(palette.ink.opacity(0.24))
                    .frame(width: 1, height: 32)

                VStack(alignment: .leading, spacing: 3) {
                    Text(info.weekday)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.ink)
                    Text("\(String(info.year)) 年")
                        .font(.system(size: 12))
                        .foregroundColor(palette.ink.opacity(0.78))
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                TransferEntry(palette: palette, store: store)
                Button {
                    showingEditSheet = true
                } label: {
                    ZStack {
                        Circle()
                            .fill(palette.card.opacity(0.88))
                            .frame(width: 44, height: 44)
                            .shadow(color: palette.cardShadow, radius: 5, x: 0, y: 2)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(palette.ink)
                    }
                }
                .buttonStyle(.plain)
                .disabled(vm.snapshot == nil)
                .accessibilityLabel("编辑首页")

                Button {
                    showingAddSheet = true
                } label: {
                    ZStack {
                        Circle()
                            .fill(palette.brand)
                            .frame(width: 44, height: 44)
                            .shadow(color: palette.brand.opacity(0.26), radius: 8, x: 0, y: 3)
                        Image(systemName: "plus")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundColor(palette.onBrand)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加或快速跳转")
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private var conflictNoticeBanner: some View {
        Button {
            store.openSyncSettings()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(palette.danger)
                Text("有 \(store.unresolvedConflictCount) 篇日记需要核对版本")
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .foregroundColor(palette.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(palette.mute)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(palette.danger.opacity(0.35), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func warningBanner(_ text: String) -> some View {
        Button {
            store.openSyncSettings()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "key.fill")
                    .foregroundColor(palette.warning)
                    .padding(.top, 2)
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundColor(palette.ink)
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(palette.warning.opacity(0.45), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func widgetGrid(snapshot: HomeSnapshot) -> some View {
        if vm.rows.isEmpty {
            Button {
                showingEditSheet = true
            } label: {
                Label("添加首页组件", systemImage: "plus")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(palette.brand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.soft)
                    )
            }
            .buttonStyle(.plain)
        } else {
            VStack(spacing: 12) {
                ForEach(vm.rows) { row in
                    switch row {
                    case .full(let item):
                        renderItem(item: item, isWide: true, snapshot: snapshot)
                    case .pair(let left, let right):
                        HStack(alignment: .top, spacing: 12) {
                            renderItem(item: left, isWide: false, snapshot: snapshot)
                            renderItem(item: right, isWide: false, snapshot: snapshot)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func renderItem(item: HomeWidgetItem, isWide: Bool, snapshot: HomeSnapshot) -> some View {
        switch item {
        case .module(let kind):
            renderModuleCard(kind: kind, isWide: isWide, snapshot: snapshot)
        case .record(let id, _, _):
            if let recordSnap = snapshot.recordWidgetsById[id] {
                HomeRecordWidgetCard(
                    store: store,
                    snapshot: recordSnap,
                    todayKey: snapshot.todayKey,
                    isWide: isWide,
                    palette: palette,
                    onTap: {
                        store.push(.records(typeId: recordSnap.type.id), in: .home)
                    },
                    onReconfigure: {
                        reconfiguringWidget = ReconfigureRecordWidget(id: id, config: recordSnap.config)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func renderModuleCard(kind: HomeModuleKind, isWide: Bool, snapshot: HomeSnapshot) -> some View {
        switch kind {
        case .recentDiary:
            HomeDiaryWidgetCard(
                snapshot: snapshot,
                palette: palette,
                onOpenToday: {
                    store.push(.diary(date: snapshot.todayKey, startInEdit: false), in: .home)
                },
                onSelectDate: { dateKey in
                    store.push(.diary(date: dateKey, startInEdit: false), in: .home)
                }
            )
        case .recentTimeline:
            HomeTimelineWidgetCard(
                todayKey: snapshot.todayKey,
                timeBlocks: snapshot.todayTimeBlocks,
                activitySegments: snapshot.todayActivitySegments,
                activityCategories: snapshot.activityCategories,
                palette: palette,
                onTap: {
                    store.push(.timeTimeline(date: snapshot.todayKey), in: .home)
                }
            )
        case .moodOverview:
            HomeMoodWidgetCard(
                snapshot: snapshot,
                isWide: isWide,
                palette: palette,
                onTap: {
                    store.push(.mood(mode: .present, initialDay: nil), in: .home)
                }
            )
        case .activitySunburst:
            HomeActivityWidgetCard(
                summary: snapshot.activitySummary,
                sunburst: snapshot.activitySunburst,
                palette: palette,
                onTap: {
                    store.push(.timeOverview(date: snapshot.todayKey), in: .home)
                }
            )
        case .commitments:
            HomeCompactSummaryCard(
                title: "承诺清单",
                systemImage: "checklist",
                accentColor: Color(lpHex: "#538471"),
                tintColor: palette.mint,
                headline: snapshot.topCommitmentTitle ?? "暂无进行中承诺",
                excerpt: snapshot.activeCommitmentCount > 0 ? "当前共 \(snapshot.activeCommitmentCount) 项进行中承诺。" : nil,
                metaText: snapshot.activeCommitmentCount > 0 ? "进行中 · \(snapshot.activeCommitmentCount) 项" : "同步后可查看",
                isWide: isWide,
                palette: palette,
                onTap: {
                    store.push(.commitmentsPlaceholder, in: .home)
                }
            )
        case .syncConnection:
            HomeSyncWidgetCard(
                store: store,
                isWide: isWide,
                palette: palette
            )
        case .valuesField:
            HomeCompactSummaryCard(
                title: "个人价值场",
                systemImage: "safari",
                accentColor: Color(lpHex: "#538471"),
                tintColor: palette.mint,
                headline: snapshot.topValueTitle ?? "探索核心价值",
                excerpt: snapshot.topValueEssence,
                metaText: "共 \(snapshot.coreValueCount) 项核心价值",
                isWide: isWide,
                palette: palette,
                onTap: {
                    store.push(.valuesPlaceholder, in: .home)
                }
            )
        case .customRecords:
            HomeCompactSummaryCard(
                title: "自定义记录",
                systemImage: "square.stack.3d.up",
                accentColor: palette.brand,
                tintColor: palette.blueTint,
                headline: snapshot.latestRecordTitle ?? "暂无记录",
                excerpt: snapshot.latestRecordSubtitle,
                metaText: snapshot.totalRecordCount > 0 ? "累计 \(snapshot.totalRecordCount) 条" : "等待同步",
                isWide: isWide,
                palette: palette,
                onTap: {
                    store.push(.records(), in: .home)
                }
            )
        }
    }
}
