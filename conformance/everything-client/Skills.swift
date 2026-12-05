import Foundation
import MCP

// SEP-2640 fixtures: a host that lists skills and loads them the way the SDK
// lets it, for the `sep-2640-client-*` scenarios.

private func connectedClient(_ args: [String]) async throws -> Client {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    let client = makeConformanceClient()
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    return client
}

private func listAllSkills(from client: Client) async throws -> [Skill] {
    var skills: [Skill] = []
    var cursor: String?
    repeat {
        let page = try await client.listSkills(cursor: cursor)
        skills += page.skills
        cursor = page.nextCursor
    } while cursor != nil
    return skills
}

/// Builds the registry from the listing alone: no file is read.
func runSkillsListingScenario(_ args: [String]) async throws {
    let client = try await connectedClient(args)
    let skills = try await listAllSkills(from: client)
    for skill in skills {
        print("skill \(skill.name ?? "?"): \(skill.description ?? "")")
    }
    await client.disconnect()
}

/// Loads each listed skill, then reads the reference its SKILL.md names.
/// A skill that fails verification is not loaded, and none of its other
/// files is read.
func runSkillsLoadingScenario(_ args: [String]) async throws {
    let client = try await connectedClient(args)
    for skill in try await listAllSkills(from: client) {
        do {
            let loaded = try await client.loadSkill(skill)
            _ = try await loaded.read(path: "references/FORMS.md")
        } catch let error as SkillVerificationError {
            var stderr = StandardError()
            print("refused \(skill.uri): \(error)", to: &stderr)
        }
    }
    await client.disconnect()
}
