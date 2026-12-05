# 1. Run the 30-second end-to-end walkthrough (local model + MCP server + client bridge)
swift run FoundationModelsExample

# 2. Run a natural-language prompt locally with Apple Foundation Models
swift run FoundationModelsExample \
  --store /tmp/checklist.json \
  --prompt "Add a high-priority task 'Review MCP tutorials', then list open tasks."

# 3. Serve the exact same checklist tools over stdio for Claude Code or OpenCode
swift build --target FoundationModelsExample
"$(swift build --show-bin-path)/FoundationModelsExample" --mcp --store /tmp/checklist.json
