import AgentStatsApp
import Foundation

// A command-line example: configure, record a few events and send them. Also what the cross-SDK
// contract test runs (in the AgentStats server repo):
//   AGENTSTATS_KEY=al_app_… AGENTSTATS_ENDPOINT=http://localhost:3000/api/ingest/app swift run AgentStatsAppExample
let env = ProcessInfo.processInfo.environment
guard let key = env["AGENTSTATS_KEY"] else {
    print("Set AGENTSTATS_KEY (and AGENTSTATS_ENDPOINT for a local server).")
    exit(1)
}
let endpoint = env["AGENTSTATS_ENDPOINT"].flatMap(URL.init(string:)) ?? URL(string: "https://agentstats.io/api/ingest/app")!
AgentStats.configure(key, options: .init(endpoint: endpoint, environment: .production, debug: env["AGENTSTATS_DEBUG"] == "1"))
AgentStats.set("plan", "pro")
AgentStats.open(URL(string: "https://example.com/open?utm_source=contract")!)
AgentStats.screen("Home")
AgentStats.track("Contract goal", ["sdk": "swift", "big": .string(String(repeating: "x", count: 2000))], value: 1.5)
for _ in 0..<7 { AgentStats.count("contract.count") }
AgentStats.error("ContractError", message: "never sent")
await AgentStats.flush()
print("swift: sent")
