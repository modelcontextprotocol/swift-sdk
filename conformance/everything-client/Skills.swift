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

/// Loads each listed skill, then reads a supporting resource listed in its
/// manifest. A skill that fails verification is not loaded, and none of its
/// other files is read.
func runSkillsLoadingScenario(_ args: [String]) async throws {
    let client = try await connectedClient(args)
    for skill in try await listAllSkills(from: client) {
        let loaded: LoadedSkill
        do {
            loaded = try await client.loadSkill(skill)
        } catch let error as SkillVerificationError {
            var stderr = StandardError()
            print("refused \(skill.uri): \(error)", to: &stderr)
            continue
        }
        if let resource = loaded.files?.first(where: { $0.uri != skill.uri }) {
            do {
                _ = try await loaded.read(uri: resource.uri)
            } catch let error as SkillVerificationError where error.reason != .unlistedFile {
                var stderr = StandardError()
                print("refused \(resource.uri) in \(skill.uri): \(error)", to: &stderr)
            }
        }
    }
    await client.disconnect()
}
