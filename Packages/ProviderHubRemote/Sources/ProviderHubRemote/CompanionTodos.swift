import SwiftUI

struct CompanionTodos: View {
    @ObservedObject var model: CompanionModel
    var lists: CompanionTodoLists
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 5) {
                Text("To-dos").font(.system(size: 12, weight: .semibold))
                if lists.team, !lists.isEmpty {
                    Text("\(lists.all.reduce(0) { $0 + $1.done })/\(lists.all.reduce(0) { $0 + $1.total })")
                        .font(.system(size: 10.5)).foregroundStyle(CompanionTheme.secondary)
                }
                Spacer()
            }
            Text(lists.team ? "Each member keeps its own list, and any member can claim items on the shared list."
                            : "The model's plan for this chat. A model you switch to resumes from it.")
                .font(.system(size: 10.5)).foregroundStyle(CompanionTheme.secondary)
            if lists.isEmpty {
                Text("No to-dos yet.").font(.system(size: 11.5)).foregroundStyle(CompanionTheme.secondary)
            } else {
                ForEach(lists.team ? lists.lanes.filter { !$0.items.isEmpty } : lists.lanes) { lane in
                    let brand = CompanionBranding.presentation(route: lane.route, models: model.models)
                    ChatSharedTodoLane(title: lists.team ? lane.name : brand.label, items: lane.items, done: lane.done, total: lane.total,
                                       accent: brand.accent, ink: CompanionTheme.ink, secondary: CompanionTheme.secondary,
                                       fill: CompanionTheme.cardFill) {
                        CompanionProviderMark(presentation: brand, size: 12)
                    }
                }
                if let shared = lists.shared, !shared.items.isEmpty {
                    ChatSharedTodoLane(title: shared.name.isEmpty ? "Shared" : shared.name, items: shared.items, done: shared.done,
                                       total: shared.total, accent: CompanionTheme.brand, ink: CompanionTheme.ink,
                                       secondary: CompanionTheme.secondary, fill: CompanionTheme.cardFill) {
                        Image(systemName: "person.2").font(.system(size: 9.5)).foregroundStyle(CompanionTheme.secondary)
                    }
                }
            }
        }
    }
}
