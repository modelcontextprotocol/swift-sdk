import Foundation
import MCP

#if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    struct AddTaskTool: FoundationModels.Tool {
        let name = "add_task"
        let description = "Creates a new task in the checklist and returns it."
        let store: ChecklistStore

        @Generable
        struct Arguments {
            @Guide(description: "Short action-oriented task title")
            var title: String
            @Guide(description: "Priority level: low, medium, or high")
            var priority: TaskPriority
            @Guide(description: "Optional context or notes")
            var notes: String?
        }

        func call(arguments: Arguments) async throws -> ChecklistTask {
            try await store.add(
                title: arguments.title,
                priority: arguments.priority,
                notes: arguments.notes)
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    struct CompleteTaskTool: FoundationModels.Tool {
        let name = "complete_task"
        let description = "Marks an existing checklist task as completed by its numeric ID."
        let store: ChecklistStore

        @Generable
        struct Arguments {
            @Guide(description: "Numeric ID of the task to complete", .minimum(1))
            var id: Int
        }

        func call(arguments: Arguments) async throws -> ChecklistTask {
            try await store.complete(id: arguments.id)
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    struct ListTasksTool: FoundationModels.Tool {
        let name = "list_tasks"
        let description = "Lists tasks in the checklist and counts of open and completed items."
        let store: ChecklistStore

        @Generable
        struct Arguments {
            @Guide(description: "Pass false to show only open tasks, or true to include completed tasks")
            var includeCompleted: Bool?
        }

        func call(arguments: Arguments) async throws -> ChecklistReport {
            try await store.list(includeCompleted: arguments.includeCompleted ?? true)
        }
    }
#endif
