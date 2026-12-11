import Foundation
import MCP

#if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    @Generable(description: "Priority of a checklist task")
    enum TaskPriority: String, Codable, Sendable {
        case low, medium, high
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    @Generable(description: "A single task in the checklist")
    struct ChecklistTask: Codable, Sendable {
        var id: Int
        var title: String
        var priority: TaskPriority
        var notes: String?
        var isCompleted: Bool
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    @Generable(description: "Summary of tasks in the checklist")
    struct ChecklistReport: Codable, Sendable {
        var tasks: [ChecklistTask]
        var openCount: Int
        var completedCount: Int
    }

    enum ChecklistError: LocalizedError {
        case emptyTitle
        case invalidID(Int)
        case taskNotFound(Int)

        var errorDescription: String? {
            switch self {
            case .emptyTitle:
                return "Task title must not be empty."
            case .invalidID(let id):
                return "Task ID must be at least 1 (got \(id))."
            case .taskNotFound(let id):
                return "No task with ID \(id) exists."
            }
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    actor ChecklistStore {
        private let fileURL: URL

        init(fileURL: URL) { self.fileURL = fileURL }

        func add(title: String, priority: TaskPriority, notes: String?) throws -> ChecklistTask {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ChecklistError.emptyTitle }
            var tasks = try load()
            let created = ChecklistTask(
                id: (tasks.map(\.id).max() ?? 0) + 1,
                title: trimmed,
                priority: priority,
                notes: notes,
                isCompleted: false)
            tasks.append(created)
            try save(tasks)
            return created
        }

        func complete(id: Int) throws -> ChecklistTask {
            guard id >= 1 else { throw ChecklistError.invalidID(id) }
            var tasks = try load()
            guard let index = tasks.firstIndex(where: { $0.id == id }) else {
                throw ChecklistError.taskNotFound(id)
            }
            tasks[index].isCompleted = true
            try save(tasks)
            return tasks[index]
        }

        func list(includeCompleted: Bool) throws -> ChecklistReport {
            let all = try load()
            let completedCount = all.filter(\.isCompleted).count
            let visible = includeCompleted ? all : all.filter { !$0.isCompleted }
            return ChecklistReport(
                tasks: visible,
                openCount: all.count - completedCount,
                completedCount: completedCount)
        }

        private func load() throws -> [ChecklistTask] {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
            return try JSONDecoder().decode([ChecklistTask].self, from: Data(contentsOf: fileURL))
        }

        private func save(_ tasks: [ChecklistTask]) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(tasks).write(to: fileURL, options: .atomic)
        }
    }
#endif
