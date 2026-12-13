import Foundation
import PlanningRules
import SwiftUI

private typealias PlanState<Value> = SwiftUI.State<Value>

private struct PlanTask: Decodable, Identifiable {
    let id: String
    let title: String
    let detail: String
}

@main
struct DayPlan: App {
    var body: some Scene {
        WindowGroup { DayPlanView() }
    }
}

private struct DayPlanView: View {
    private let tasks: [PlanTask]
    @PlanState private var complete: Set<String>
    @PlanState private var search = ""

    init() {
        let url = Bundle.main.url(forResource: "tasks", withExtension: "json")
        let data = url.flatMap { try? Data(contentsOf: $0) }
        tasks = data.flatMap { try? JSONDecoder().decode([PlanTask].self, from: $0) } ?? []
        _complete = PlanState(wrappedValue: Set(UserDefaults.standard.stringArray(forKey: "completedTasks") ?? []))
    }

    private var visibleTasks: [PlanTask] {
        guard !search.isEmpty else { return tasks }
        return tasks.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        let done = tasks.filter { complete.contains($0.id) }.count
        let percent = Int(dayplan_percent_complete(Int32(done), Int32(tasks.count)))
        NavigationStack {
            List {
                Section("Today") {
                    ProgressView("\(percent)% complete", value: Double(percent), total: 100)
                    Text("\(done) of \(tasks.count) tasks finished")
                        .foregroundStyle(.secondary)
                }
                Section("Checklist") {
                    if tasks.isEmpty {
                        Text("The bundled task list could not be loaded.")
                    }
                    ForEach(visibleTasks) { item in
                        Button {
                            if complete.remove(item.id) == nil {
                                complete.insert(item.id)
                            }
                            UserDefaults.standard.set(Array(complete).sorted(), forKey: "completedTasks")
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title)
                                    Text(item.detail).font(.footnote).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: complete.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(complete.contains(item.id) ? [.isSelected] : [])
                    }
                }
            }
            .searchable(text: $search)
            .navigationTitle("Day Plan")
        }
    }
}
