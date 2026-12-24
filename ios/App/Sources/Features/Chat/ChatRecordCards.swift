import LifePrismBootstrap
import LifePrismShared
import SwiftUI

struct ChatRecordButton: View {
    let card: ChatRecordCard
    let palette: LifePrismPalette
    let open: () -> Void

    private var icon: (name: String, color: Color) {
        switch card.id.kind {
        case .diary: return ("book.closed", palette.brand)
        case .mood: return ("face.smiling", palette.brown)
        case .custom: return ("book", Color(lpHex: "4767A3"))
        case .activity: return ("desktopcomputer", Color(lpHex: "4767A3"))
        case .values: return ("heart", palette.brown)
        case .commitment: return ("checkmark.circle", palette.brand)
        }
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 11) {
                Image(systemName: icon.name)
                    .font(.title3).foregroundColor(icon.color)
                    .frame(width: 38, height: 38)
                    .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: card.title).font(.subheadline.weight(.semibold)).foregroundColor(palette.ink)
                        .lineLimit(2)
                    if !card.subtitle.isEmpty {
                        Text(verbatim: card.subtitle).font(.footnote).foregroundColor(palette.mute).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundColor(palette.mute).accessibilityHidden(true)
            }
            .padding(12)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(palette.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开相关记录")
    }
}

struct ChatActivityDetail: Sendable, Identifiable {
    var id: String { event.id }
    let event: DayActivityEvent
    let lookup: TimeCategoryLookup
}

enum ChatRecordRoute: Sendable {
    case page(AppDestination)
    case activity(ChatActivityDetail)

    static func resolve(_ target: ChatRecordTarget, in app: AppContainer) throws -> Self? {
        guard let detail = try app.agentTools.recordDetail(for: target) else { return nil }
        switch target.kind {
        case .diary: return .page(.diary(date: detail.day, startInEdit: false))
        case .mood: return .page(.mood(mode: .record, initialDay: detail.day, entryID: target.key))
        case .activity:
            let bounds = try localDayUtcBounds(dateString: detail.day)
            let segments = try app.activity.listTimeline(startUtc: bounds.startUtc, endUtc: bounds.endUtc)
            guard let segment = segments.first(where: { $0.id == target.key }),
                  let event = DayActivityEvent.fromSegments([segment], dateString: detail.day).first else { return nil }
            let lookup = TimeCategoryLookup(categories: try app.activity.listCategories())
            return .activity(ChatActivityDetail(event: event, lookup: lookup))
        case .custom, .values, .commitment: return .page(.chatRecord(target))
        }
    }
}

/// These modules have no entry screen yet. Open the single local record, not the module placeholder.
struct ChatRecordDetailView: View {
    @ObservedObject var store: AppStore
    let target: ChatRecordTarget
    @State private var detail: ChatRecordDetail?
    @State private var unavailable = false

    var body: some View {
        ScrollView {
            if let detail {
                VStack(alignment: .leading, spacing: 12) {
                    if !detail.day.isEmpty || target.kind == .commitment {
                        Text(verbatim: detail.card.subtitle).font(.subheadline).foregroundColor(store.palette.mute)
                    }
                    Text(verbatim: detail.card.title).font(.title2.bold())
                    if !detail.body.isEmpty {
                        Text(verbatim: detail.body).lineSpacing(5).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundColor(store.palette.ink).padding(20)
            } else if unavailable {
                Text("记录已删除、尚未同步或不可访问").foregroundColor(store.palette.mute).padding()
            } else {
                ProgressView().padding()
            }
        }
        .background(store.palette.paper.ignoresSafeArea())
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: store.dataVersion) {
            let address = target
            let current = try? await store.runOnStorage { try $0.agentTools.recordDetail(for: address) }
            guard !Task.isCancelled else { return }
            detail = current
            unavailable = current == nil
        }
    }
}
