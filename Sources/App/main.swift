import Foundation
import UserNotifications
import AppKit
import SQLite3
import Contacts

// Main entry point - using Task with explicit exit
Task {
    await AlfredApp.main()
    Foundation.exit(0)
}

// Keep the process alive until Task completes
RunLoop.main.run()

struct AlfredApp {
    static let version = "6.1.2"
    static var menuBarController: MenuBarController?  // Keep reference to prevent deallocation

    static func main() async {
        // Line-buffered: when stdout is a file (the LaunchAgent's log, a sandbox run) the default
        // block buffering means the log stays empty until the process exits, which is precisely
        // when you no longer need it.
        setvbuf(stdout, nil, _IOLBF, 0)
        print("alfred v\(version) starting...")

        // Install graceful shutdown handler for SIGTERM/SIGINT
        installSignalHandlers()

        // Load configuration — or boot into setup mode if first run
        var isSetupMode = false
        let config: AppConfig

        if let loaded = AppConfig.load() {
            config = loaded
        } else {
            print("🚀 First run — creating minimal config and starting setup wizard...")
            SetupStatusService.shared.ensureMinimalConfig()
            guard let minimal = AppConfig.load() else {
                print("Error: Could not create minimal config")
                return
            }
            config = minimal
            isSetupMode = true
        }

        // In setup mode: start HTTP server only, open browser to FTUE, skip everything else
        if isSetupMode {
            await runSetupMode(config)
            return
        }

        // Guard the port this process is actually going to bind — which is the one in the
        // config it just loaded, not a constant. A second instance pointed at another port
        // (an eval sandbox, say) is not a duplicate of the first and must not exit as one.
        let port = UInt16(config.api?.port ?? 8080)
        let maxRetries = 3
        var portReady = false
        for attempt in 1...maxRetries {
            if !isPortInUse(port: port) {
                portReady = true
                break
            }
            if attempt < maxRetries {
                print("⏳ Port \(port) in use — waiting for previous instance to release (attempt \(attempt)/\(maxRetries))...")
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000) // 2s, 4s backoff
            }
        }
        if !portReady {
            print("ℹ️ Alfred is already running on port \(port) — opening web UI...")
            openWebUI()
            Foundation.exit(0)
        }

        // Install LaunchAgent if not present (for DMG installs). Never from a sandbox: it would
        // rewrite the real service's plist to point at whatever this process happens to be.
        if !AlfredPaths.isEval { installLaunchAgentIfNeeded() }

        // Say where this process reads and writes, every time. A sandbox instance pointed at a
        // copy of the data looks exactly like the real one in the log otherwise, and the first
        // time that matters is the time it has already written something.
        AlfredPaths.ensureDataDir()
        print("📁 \(AlfredPaths.describe)")

        // Initialize orchestrator
        let orchestrator = BriefingOrchestrator(config: config)

        // Setup scheduler
        let scheduler = Scheduler(config: config, orchestrator: orchestrator)

        // Parse command line arguments
        let arguments = CommandLine.arguments

        // Check for --notify flag (sends to all enabled notification channels: email, Slack, push)
        let shouldSendNotifications = arguments.contains("--notify")
        let filteredArgs = arguments.filter { $0 != "--notify" }

        if shouldSendNotifications {
            print("🔔 Notifications enabled - will send to configured channels\n")
        }

        if filteredArgs.count > 1 {
            switch filteredArgs[1] {
            case "briefing":
                let date = filteredArgs.count > 2 ? parseDate(filteredArgs[2]) : nil
                await runBriefing(orchestrator, for: date, sendNotifications: shouldSendNotifications)
            case "messages":
                let platform = filteredArgs.count > 2 ? filteredArgs[2] : "all"

                // Check if this is a focused thread query (whatsapp + contact name)
                // Format: alfred messages whatsapp "Name" [timeframe]
                // vs: alfred messages whatsapp 24h (general)
                if platform.lowercased() == "whatsapp" && filteredArgs.count > 3 {
                    let thirdArg = filteredArgs[3]
                    // Check if third arg is a timeframe pattern (e.g., 1h, 24h, 7d) or a contact name
                    let timeframePattern = try? NSRegularExpression(pattern: "^\\d+[hdw]$", options: .caseInsensitive)
                    let isTimeframe = timeframePattern?.firstMatch(in: thirdArg, range: NSRange(thirdArg.startIndex..., in: thirdArg)) != nil

                    if isTimeframe {
                        // General query: alfred messages whatsapp 24h
                        await runMessagesSummary(orchestrator, platform: platform, timeframe: thirdArg)
                    } else {
                        // Focused query: alfred messages whatsapp "Name" [timeframe]
                        let contactName = thirdArg
                        let timeframe = filteredArgs.count > 4 ? filteredArgs[4] : "24h"
                        await runFocusedWhatsAppThread(orchestrator, contactName: contactName, timeframe: timeframe)
                    }
                } else {
                    let timeframe = filteredArgs.count > 3 ? filteredArgs[3] : "24h"
                    await runMessagesSummary(orchestrator, platform: platform, timeframe: timeframe)
                }
            case "calendar":
                let firstArg = filteredArgs.count > 2 ? filteredArgs[2] : nil
                let secondArg = filteredArgs.count > 3 ? filteredArgs[3] : nil

                // Determine if first arg is calendar name or date
                let calendarNames = ["primary", "work", "all"]
                let (calendarFilter, dateArg): (String, String?) = {
                    if let first = firstArg, calendarNames.contains(first.lowercased()) {
                        return (first.lowercased(), secondArg)
                    } else {
                        return ("all", firstArg)
                    }
                }()

                let date = dateArg.flatMap { parseDate($0) }
                await runCalendar(orchestrator, for: date, calendar: calendarFilter)
            case "attention":
                // Sub-commands for attention system
                if filteredArgs.count > 2 {
                    let subcommand = filteredArgs[2]
                    switch subcommand {
                    case "init":
                        await runAttentionInit()
                    case "report":
                        let scope = filteredArgs.count > 3 ? filteredArgs[3] : "both"
                        let period = filteredArgs.count > 4 ? filteredArgs[4] : "week"
                        await runAttentionReport(orchestrator, scope: scope, period: period)
                    case "calendar":
                        let period = filteredArgs.count > 3 ? filteredArgs[3] : "week"
                        await runAttentionReport(orchestrator, scope: "calendar", period: period)
                    case "messaging":
                        let period = filteredArgs.count > 3 ? filteredArgs[3] : "week"
                        await runAttentionReport(orchestrator, scope: "messaging", period: period)
                    case "plan":
                        let days = filteredArgs.count > 3 ? Int(filteredArgs[3]) ?? 7 : 7
                        await runAttentionPlan(orchestrator, days: days)
                    case "priorities":
                        await runCollectPriorities(orchestrator)
                    case "config":
                        await runAttentionConfig()
                    default:
                        print("Unknown attention subcommand: \(subcommand)")
                        printAttentionUsage()
                    }
                } else {
                    // Default: run attention defense
                    await runAttentionDefense(orchestrator, sendNotifications: shouldSendNotifications)
                }
            case "commitments":
                if filteredArgs.count > 2 {
                    let subcommand = filteredArgs[2]
                    switch subcommand {
                    case "init":
                        await runCommitmentsInit(orchestrator)
                    case "scan":
                        await runCommitmentsScan(orchestrator, args: Array(filteredArgs.dropFirst(3)))
                    case "list":
                        await runCommitmentsList(orchestrator, args: Array(filteredArgs.dropFirst(3)))
                    case "overdue":
                        await runCommitmentsOverdue(orchestrator)
                    default:
                        printCommitmentsUsage()
                    }
                } else {
                    printCommitmentsUsage()
                }
            case "schedule":
                print("Starting scheduled mode...")
                await scheduler.start()
            case "auth":
                await runGoogleAuth(config)
            case "auth-gmail":
                await runGmailAuth(config)
            case "notion-todos":
                await runNotionTodos(orchestrator)
            case "test-notion":
                await testNotion(orchestrator)
            case "drafts":
                await runShowDrafts()
            case "clear-drafts":
                await runClearDrafts()
            case "agents":
                await runAgentsCommand(filteredArgs)
            case "teach":
                await runTeachCommand(filteredArgs)
            case "digest":
                await runAgentDigest(orchestrator)
            case "server":
                await runServer(config, orchestrator)
            case "menubar":
                await runMenuBar(config, orchestrator)
            case "install":
                runInstall()
            case "install-app":
                runInstallApp()
            default:
                printUsage()
            }
        } else {
            // No arguments - default to menubar mode when launched from GUI (e.g., Finder)
            // This makes double-clicking Alfred.app work correctly
            await runMenuBar(config, orchestrator)
        }
    }

    /// Check if a TCP port is already bound by another process.
    /// Used on startup to prevent a second Alfred instance from running.
    static func isPortInUse(port: UInt16) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// Install SIGTERM/SIGINT handlers for graceful shutdown.
    /// Ensures the HTTP server releases the port before the process exits.
    static func installSignalHandlers() {
        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigTermSource.setEventHandler {
            print("🛑 Received SIGTERM — shutting down gracefully...")
            Foundation.exit(0)
        }
        sigTermSource.resume()
        // Prevent default SIGTERM handling so our handler runs
        Darwin.signal(SIGTERM, SIG_IGN)

        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigIntSource.setEventHandler {
            print("🛑 Received SIGINT — shutting down gracefully...")
            Foundation.exit(0)
        }
        sigIntSource.resume()
        Darwin.signal(SIGINT, SIG_IGN)

        // Keep references alive for the process lifetime
        _signalSources = [sigTermSource, sigIntSource]
    }
    static var _signalSources: [Any] = []

    static func requestNotificationPermissions() async {
        let center = UNUserNotificationCenter.current()
        do {
            try await center.requestAuthorization(options: [.alert, .sound, .badge])
            print("Notification permissions granted")
        } catch {
            print("Failed to get notification permissions: \(error)")
        }
    }

    static func parseDate(_ dateString: String) -> Date? {
        // Try formats: "tomorrow", "2026-01-15", "+2" (days from now)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]

        if dateString.lowercased() == "tomorrow" {
            return Calendar.current.date(byAdding: .day, value: 1, to: Date())
        } else if dateString.lowercased() == "today" {
            return Date()
        } else if dateString.hasPrefix("+") {
            let days = Int(dateString.dropFirst()) ?? 0
            return Calendar.current.date(byAdding: .day, value: days, to: Date())
        } else if let date = formatter.date(from: dateString) {
            return date
        }
        return nil
    }

    static func runBriefing(_ orchestrator: BriefingOrchestrator, for date: Date?, sendNotifications: Bool) async {
        let targetDate = date ?? Calendar.current.date(byAdding: .day, value: 1, to: Date())!
        print("\nGenerating briefing for \(targetDate.formatted(date: .long, time: .omitted))...\n")
        do {
            let briefing = try await orchestrator.generateBriefing(for: targetDate, sendNotifications: sendNotifications)
            print("\n=== DAILY BRIEFING ===\n")
            printBriefing(briefing)
            if sendNotifications {
                var channels: [String] = []
                if orchestrator.config.notifications.email.enabled {
                    channels.append("email")
                }
                if orchestrator.config.notifications.slack.enabled {
                    channels.append("Slack")
                }
                if orchestrator.config.notifications.push.enabled {
                    channels.append("push")
                }
                print("\n✓ Briefing sent via \(channels.joined(separator: ", "))")
            }
        } catch {
            print("Error generating briefing: \(error)")
        }
    }

    static func runMessagesSummary(_ orchestrator: BriefingOrchestrator, platform: String, timeframe: String) async {
        do {
            let summary = try await orchestrator.getMessagesSummary(platform: platform, timeframe: timeframe)
            print("=== MESSAGES SUMMARY ===\n")
            printMessagesSummary(summary)

            // Generate drafts for messages needing responses
            let draftCount = try await orchestrator.generateDraftsForMessages(summary)
            if draftCount > 0 {
                print("💡 Tip: Run 'alfred drafts' to review and send the \(draftCount) draft(s)\n")
            }

            // Extract recommended actions
            let recommendedActions = orchestrator.extractRecommendedActions(from: summary)

            if !recommendedActions.isEmpty {
                print("\n" + String(repeating: "=", count: 60))
                print("\n💡 RECOMMENDED ACTIONS FOR NOTION")
                print(String(repeating: "-", count: 60))
                print("\nI found \(recommendedActions.count) critical action item(s) from your messages:\n")

                for (index, action) in recommendedActions.enumerated() {
                    print("\(index + 1). \(action.priority.emoji) \(action.title)")
                    print("   Source: \(action.source.displayName)")
                    print("   \(action.description)")
                    print("")
                }

                print("Would you like to add these to your Notion todo list? (yes/no): ", terminator: "")

                if let response = readLine()?.lowercased(), response == "yes" || response == "y" {
                    print("\n📓 Adding actions to Notion...")
                    let createdIds = try await orchestrator.addRecommendedActionsToNotion(recommendedActions)
                    print("\n✓ Successfully added \(createdIds.count) action item(s) to Notion\n")
                } else {
                    print("\n⏭️  Skipped adding actions to Notion\n")
                }
            }
        } catch {
            print("Error fetching messages: \(error)")
        }
    }

    static func runFocusedWhatsAppThread(_ orchestrator: BriefingOrchestrator, contactName: String, timeframe: String) async {
        do {
            let analysis = try await orchestrator.getFocusedWhatsAppThread(contactName: contactName, timeframe: timeframe)
            print("=== WHATSAPP THREAD ANALYSIS ===\n")
            printFocusedThreadAnalysis(analysis)

            // Generate draft response for this thread
            let draftCount = try await orchestrator.generateDraftForThread(analysis)
            if draftCount > 0 {
                print("💡 Tip: Run 'alfred drafts' to review and send the draft\n")
            }

            // Collect all extracted items for review
            var allExtractedItems: [ExtractedItem] = []

            // Extract recommended actions and convert to ExtractedItem
            let recommendedActions = orchestrator.extractRecommendedActions(from: analysis)
            for action in recommendedActions {
                let priority: ExtractedItem.ItemPriority = action.priority == .critical ? .critical : .high
                let item = ExtractedItem(
                    type: .todo,
                    title: action.title,
                    description: action.description,
                    priority: priority,
                    source: ExtractedItem.ItemSource(
                        platform: .whatsapp,
                        contact: contactName,
                        threadName: analysis.thread.contactName,
                        threadId: analysis.thread.contactIdentifier
                    ),
                    dueDate: action.dueDate,
                    originalContext: action.context
                )
                allExtractedItems.append(item)
            }

            // Also scan for commitments in this thread
            print("\n🔍 Scanning for commitments in this conversation...\n")

            let lookbackHours = parseTimeframeToHours(timeframe)
            let since = Calendar.current.date(byAdding: .hour, value: -lookbackHours, to: Date()) ?? Date()

            // Fetch messages from this specific contact
            let messages = try await orchestrator.fetchMessagesForContact(contactName, since: since)

            if !messages.isEmpty {
                // Group by thread and analyze
                let groupedByThread = Dictionary(grouping: messages) { $0.threadName }

                for (threadName, threadMessages) in groupedByThread {
                    guard let firstMessage = threadMessages.first else { continue }
                    let platform = firstMessage.platform
                    let threadId = firstMessage.threadId
                    let messageObjects = threadMessages.map { $0.message }

                    let extraction = try await orchestrator.commitmentAnalyzer.analyzeMessages(
                        messageObjects,
                        platform: platform,
                        threadName: threadName,
                        threadId: threadId
                    )

                    if !extraction.commitments.isEmpty {
                        print("  ✓ Found \(extraction.commitments.count) commitment(s)")

                        // Check for duplicates and add non-duplicates (using unified Tasks database)
                        for commitment in extraction.commitments {
                            // Check if already exists in Notion Tasks database
                            let existing = try? await orchestrator.notionServicePublic.findCommitmentByHashInTasks(
                                commitment.uniqueHash
                            )
                            if existing != nil {
                                print("    ⊘ Already exists: \(commitment.title)")
                                continue
                            }

                            let item = ExtractedItem.fromCommitment(commitment)
                            allExtractedItems.append(item)
                        }
                    } else {
                        print("  ℹ️  No commitments found")
                    }
                }
            }

            // Display all extracted items for review
            if !allExtractedItems.isEmpty {
                print("\n" + String(repeating: "=", count: 60))
                print("\n📋 EXTRACTED ITEMS FOR REVIEW")
                print(String(repeating: "-", count: 60))
                print("\nI found \(allExtractedItems.count) item(s) from this conversation:\n")

                for (index, item) in allExtractedItems.enumerated() {
                    print(item.formattedForDisplay(index: index + 1))
                    print("")
                }

                // Interactive prompt
                print(String(repeating: "-", count: 60))
                print("\nOptions:")
                print("  [Y] Yes - Add all items to Notion Tasks")
                print("  [N] No - Skip all items")
                print("  [S] Select - Choose which items to add")
                print("")
                print("Your choice (Y/N/S): ", terminator: "")

                guard let response = readLine()?.lowercased() else {
                    print("\n⏭️  No response - skipping all items\n")
                    return
                }

                var itemsToSave: [ExtractedItem] = []

                switch response {
                case "y", "yes":
                    itemsToSave = allExtractedItems
                case "n", "no":
                    print("\n⏭️  Skipped all items\n")
                    return
                case "s", "select":
                    // Individual selection
                    print("\nFor each item, enter Y to add or N to skip:\n")
                    for (index, item) in allExtractedItems.enumerated() {
                        print("\(index + 1). \(item.type.emoji) \(item.priority.emoji) \(item.title)")
                        if let direction = item.commitmentDirection {
                            print("   \(direction.emoji) \(direction.rawValue)")
                        }
                        print("   Add this item? (Y/n): ", terminator: "")

                        if let itemResponse = readLine()?.lowercased(), itemResponse != "n" && itemResponse != "no" {
                            itemsToSave.append(item)
                            print("   ✓ Queued\n")
                        } else {
                            print("   ⏭️  Skipped\n")
                        }
                    }
                default:
                    print("\n⚠️  Invalid choice - skipping all items\n")
                    return
                }

                // Save approved items
                if !itemsToSave.isEmpty {
                    print("\n📓 Saving \(itemsToSave.count) item(s) to Notion Tasks...\n")

                    var savedCount = 0
                    var failedCount = 0

                    for item in itemsToSave {
                        do {
                            // All items now saved to unified Tasks database
                            let taskItem = item.toTaskItem()
                            _ = try await orchestrator.notionServicePublic.createTask(taskItem)
                            print("  ✓ Saved: \(item.title)")
                            savedCount += 1
                        } catch {
                            print("  ✗ Failed: \(item.title) - \(error)")
                            failedCount += 1
                        }
                    }

                    // Summary
                    print("\n✓ Saved \(savedCount) item(s) to Notion")
                    if failedCount > 0 {
                        print("⚠️  Failed to save \(failedCount) item(s)")
                    }
                    print("")
                }
            }
        } catch {
            print("Error analyzing WhatsApp thread: \(error)")
        }
    }

    /// Parse timeframe string to hours (e.g., "24h" -> 24, "7d" -> 168)
    static func parseTimeframeToHours(_ timeframe: String) -> Int {
        let pattern = try? NSRegularExpression(pattern: "^(\\d+)([hdw])$", options: .caseInsensitive)
        guard let match = pattern?.firstMatch(in: timeframe, range: NSRange(timeframe.startIndex..., in: timeframe)),
              let valueRange = Range(match.range(at: 1), in: timeframe),
              let unitRange = Range(match.range(at: 2), in: timeframe),
              let value = Int(timeframe[valueRange]) else {
            return 24 // Default to 24 hours
        }

        let unit = String(timeframe[unitRange]).lowercased()
        switch unit {
        case "h": return value
        case "d": return value * 24
        case "w": return value * 24 * 7
        default: return 24
        }
    }

    static func runCalendar(_ orchestrator: BriefingOrchestrator, for date: Date?, calendar: String) async {
        let targetDate = date ?? Calendar.current.date(byAdding: .day, value: 1, to: Date())!
        do {
            let calendarBriefing = try await orchestrator.getCalendarBriefing(for: targetDate, calendar: calendar)
            print("=== CALENDAR BRIEFING ===\n")
            printCalendarBriefing(calendarBriefing)
        } catch {
            print("Error fetching calendar: \(error)")
        }
    }

    static func runAttentionDefense(_ orchestrator: BriefingOrchestrator, sendNotifications: Bool) async {
        print("\nGenerating attention defense report...\n")
        do {
            let report = try await orchestrator.generateAttentionDefenseAlert(sendNotifications: sendNotifications)
            print("\n=== ATTENTION DEFENSE REPORT ===\n")
            printAttentionReport(report)
            if sendNotifications {
                var channels: [String] = []
                if orchestrator.config.notifications.email.enabled {
                    channels.append("email")
                }
                if orchestrator.config.notifications.slack.enabled {
                    channels.append("Slack")
                }
                if orchestrator.config.notifications.push.enabled {
                    channels.append("push")
                }
                print("\n✓ Report sent via \(channels.joined(separator: ", "))")
            }
        } catch {
            print("Error generating report: \(error)")
        }
    }

    // MARK: - Enhanced Attention Commands

    static func runAttentionInit() async {
        print("\n=== INITIALIZE ATTENTION PREFERENCES ===\n")
        print("Creating attention preferences configuration...")

        let templatePath = "Config/attention_preferences.json"
        let template = """
{
  "version": "1.0",
  "last_updated": "\(ISO8601DateFormatter().string(from: Date()))",
  "priorities": [
    {
      "id": "deep_work",
      "description": "Deep focused work on strategic projects",
      "weight": 0.4,
      "keywords": ["strategic", "planning", "development"],
      "time_allocation": 40.0
    },
    {
      "id": "collaboration",
      "description": "Team collaboration and coordination",
      "weight": 0.3,
      "keywords": ["team", "sync", "meeting"],
      "time_allocation": 30.0
    },
    {
      "id": "communication",
      "description": "Responding to messages and emails",
      "weight": 0.2,
      "keywords": ["response", "reply", "message"],
      "time_allocation": 20.0
    },
    {
      "id": "administrative",
      "description": "Administrative tasks and overhead",
      "weight": 0.1,
      "keywords": ["admin", "overhead"],
      "time_allocation": 10.0
    }
  ],
  "meeting_preferences": {
    "high_value": ["strategic", "planning", "1:1", "customer"],
    "low_value": ["status update", "fyi", "optional"],
    "max_meetings_per_day": 5,
    "max_meetings_per_week": 20,
    "max_hours_per_day": 6.0,
    "max_hours_per_week": 25.0,
    "category_overrides": {},
    "minimum_focus_block_hours": 2.0,
    "preferred_focus_time_slots": ["9am-12pm", "2pm-5pm"]
  },
  "messaging_preferences": {
    "high_priority_contacts": [],
    "low_priority_contacts": [],
    "target_response_time_urgent": 3600,
    "target_response_time_important": 14400,
    "target_response_time_routine": 86400,
    "auto_decline_patterns": []
  },
  "time_allocation": {
    "period": "weekly",
    "goals": [
      {
        "category": "Strategic",
        "target_percentage": 40.0,
        "current_percentage": null,
        "variance": null
      },
      {
        "category": "Collaborative",
        "target_percentage": 30.0,
        "current_percentage": null,
        "variance": null
      },
      {
        "category": "Tactical",
        "target_percentage": 20.0,
        "current_percentage": null,
        "variance": null
      },
      {
        "category": "Informational",
        "target_percentage": 10.0,
        "current_percentage": null,
        "variance": null
      }
    ]
  },
  "query_defaults": {
    "default_lookback_days": 7,
    "default_lookforward_days": 14,
    "week_start_day": "monday"
  }
}
"""

        do {
            // Try to write to the Alfred project Config directory first
            let preferredPath = (NSString(string: "~/Documents/Claude apps/Alfred/Config/attention_preferences.json").expandingTildeInPath)
            let fileURL = URL(fileURLWithPath: preferredPath)

            // Create Config directory if it doesn't exist
            let configDir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

            try template.write(to: fileURL, atomically: true, encoding: .utf8)
            print("✓ Created attention preferences at: \(preferredPath)")
            print("\n📝 Edit this file to customize your attention preferences")
            print("💡 Run 'alfred attention report' to see your attention metrics")
        } catch {
            print("⚠️  Failed to create preferences file: \(error)")
        }
    }

    static func runAttentionReport(_ orchestrator: BriefingOrchestrator, scope: String, period: String) async {
        print("\n=== ATTENTION REPORT ===\n")
        print("Scope: \(scope)")
        print("Period: \(period)\n")

        do {
            // Parse period
            let query = parseAttentionQuery(scope: scope, period: period)

            // Process calendar and messaging completely separately
            if query.includeCalendar && !query.includeMessaging {
                // Calendar only - fast path
                print("📅 Analyzing calendar attention...\n")
                try await runCalendarOnlyReport(orchestrator, query: query)
            } else if query.includeMessaging && !query.includeCalendar {
                // Messaging only - streaming processing for large volumes
                print("💬 Analyzing messaging attention...\n")
                try await runMessagingOnlyReport(orchestrator, query: query)
            } else {
                // Both - process separately then combine
                print("📊 Analyzing both calendar and messaging...\n")
                try await runCombinedReport(orchestrator, query: query)
            }

        } catch {
            print("Error generating attention report: \(error)")
        }
    }

    static func runCalendarOnlyReport(_ orchestrator: BriefingOrchestrator, query: AttentionQuery) async throws {
        let events = try await orchestrator.fetchCalendarEvents(
            from: query.period.start,
            to: query.period.end
        )

        print("✓ Found \(events.count) calendar event(s)\n")

        guard let agentManager = orchestrator.publicAgentManager,
              let taskAgent = agentManager.getTaskAgent() else {
            print("⚠️  Agents not enabled")
            return
        }

        let report = try await taskAgent.analyzeAttention(
            query: query,
            events: events,
            messages: []
        )

        printDetailedAttentionReport(report)
    }

    static func runMessagingOnlyReport(_ orchestrator: BriefingOrchestrator, query: AttentionQuery) async throws {
        // Fetch messages with limit to avoid memory issues
        print("📱 Fetching messages (this may take a moment for large volumes)...\n")

        let messages = try await orchestrator.getMessagesSummary(
            platform: "all",
            timeframe: calculateTimeframe(from: query.period.start, to: query.period.end)
        )

        print("✓ Found \(messages.count) message thread(s)\n")

        guard let agentManager = orchestrator.publicAgentManager,
              let taskAgent = agentManager.getTaskAgent() else {
            print("⚠️  Agents not enabled")
            return
        }

        let report = try await taskAgent.analyzeAttention(
            query: query,
            events: [],
            messages: messages
        )

        printDetailedAttentionReport(report)
    }

    static func runCombinedReport(_ orchestrator: BriefingOrchestrator, query: AttentionQuery) async throws {
        // Process calendar first (fast)
        print("📅 Step 1/2: Analyzing calendar...")
        let events = try await orchestrator.fetchCalendarEvents(
            from: query.period.start,
            to: query.period.end
        )
        print("✓ Found \(events.count) calendar event(s)\n")

        // Process messages second (slower)
        print("💬 Step 2/2: Analyzing messages...")
        let messages = try await orchestrator.getMessagesSummary(
            platform: "all",
            timeframe: calculateTimeframe(from: query.period.start, to: query.period.end)
        )
        print("✓ Found \(messages.count) message thread(s)\n")

        guard let agentManager = orchestrator.publicAgentManager,
              let taskAgent = agentManager.getTaskAgent() else {
            print("⚠️  Agents not enabled")
            return
        }

        print("🔄 Generating combined report...\n")

        let report = try await taskAgent.analyzeAttention(
            query: query,
            events: events,
            messages: messages
        )

        printDetailedAttentionReport(report)
    }

    static func runAttentionPlan(_ orchestrator: BriefingOrchestrator, days: Int) async {
        print("\n=== ATTENTION PLANNING ===\n")
        print("Planning for next \(days) days\n")

        do {
            // Get upcoming events
            let start = Date()
            let end = Calendar.current.date(byAdding: .day, value: days, to: start)!

            let events = try await orchestrator.fetchCalendarEvents(from: start, to: end)

            // Create planning request (simplified - would prompt user for details)
            let request = AttentionPlanRequest(
                period: AttentionPlanRequest.TimePeriod(
                    start: start,
                    end: end,
                    description: "next \(days) days"
                ),
                priorities: ["Focus on strategic work", "Limit meetings"],
                constraints: [
                    AttentionPlanRequest.Constraint(
                        type: .maxMeetingHours,
                        description: "Maximum 6 hours of meetings per day",
                        value: 6.0
                    ),
                    AttentionPlanRequest.Constraint(
                        type: .requiredFocusTime,
                        description: "At least 2 hours of focus time per day",
                        value: 2.0
                    )
                ],
                goals: [
                    AttentionPlanRequest.Goal(
                        description: "Deep work on strategic projects",
                        category: "Strategic",
                        targetHours: Double(days) * 3,
                        priority: 1
                    )
                ]
            )

            // Generate plan using TaskAgent
            guard let agentManager = orchestrator.publicAgentManager,
                  let taskAgent = agentManager.getTaskAgent() else {
                print("⚠️  Agents not enabled")
                return
            }

            let plan = try await taskAgent.planAttention(request: request, currentEvents: events)

            // Print plan
            printAttentionPlan(plan)

        } catch {
            print("Error generating attention plan: \(error)")
        }
    }

    static func runCollectPriorities(_ orchestrator: BriefingOrchestrator) async {
        print("\n=== COLLECT MEETING PRIORITIES ===\n")
        print("Analyzing your meetings to understand priorities...\n")

        do {
            // Get last 30 days of meetings
            let end = Date()
            let start = Calendar.current.date(byAdding: .day, value: -30, to: end)!

            let events = try await orchestrator.fetchCalendarEvents(from: start, to: end)

            guard let agentManager = orchestrator.publicAgentManager,
                  let taskAgent = agentManager.getTaskAgent() else {
                print("⚠️  Agents not enabled")
                return
            }

            print("Found \(events.count) meetings in last 30 days")
            print("Analyzing patterns...\n")

            let categorizations = try await taskAgent.collectMeetingPriorities(events: events)

            print("\n=== MEETING CATEGORIZATIONS ===\n")
            for (pattern, category) in categorizations.sorted(by: { $0.key < $1.key }) {
                print("📌 \(pattern)")
                print("   Category: \(category.rawValue)\n")
            }

            print("\n💡 These categorizations will be saved to your attention preferences")
            print("💡 Run 'alfred attention report' to see updated metrics")

        } catch {
            print("Error collecting priorities: \(error)")
        }
    }

    static func runAttentionConfig() async {
        print("\n=== ATTENTION CONFIGURATION ===\n")

        // Find the config file
        let paths = [
            (NSString(string: "~/Documents/Claude apps/Alfred/Config/attention_preferences.json").expandingTildeInPath),
            AlfredPaths.config("attention_preferences.json")
        ]

        var configPath: String?
        for path in paths {
            if FileManager.default.fileExists(atPath: path) {
                configPath = path
                break
            }
        }

        guard let path = configPath else {
            print("⚠️  No attention preferences file found")
            print("💡 Run 'alfred attention init' to create one")
            return
        }

        print("📍 Config file: \(path)")
        print("")

        // Load current config
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            print("⚠️  Failed to read preferences file")
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let currentPrefs = try? decoder.decode(AttentionPreferences.self, from: data) else {
            print("⚠️  Failed to parse current preferences")
            return
        }

        // Interactive menu
        print("What would you like to configure?\n")
        print("1. Query defaults (lookback/lookforward windows)")
        print("2. Meeting preferences (meeting limits)")
        print("3. Time allocation goals")
        print("4. View current configuration")
        print("5. Exit")
        print("")

        print("Enter choice (1-5): ", terminator: "")
        guard let choice = readLine()?.trimmingCharacters(in: .whitespaces) else { return }

        switch choice {
        case "1":
            await configureQueryDefaults(path: path, current: currentPrefs)
        case "2":
            await configureMeetingPreferences(path: path, current: currentPrefs)
        case "3":
            await configureTimeAllocation(path: path, current: currentPrefs)
        case "4":
            printCurrentConfiguration(currentPrefs)
        case "5":
            print("👋 Exiting")
        default:
            print("Invalid choice")
        }
    }

    static func configureQueryDefaults(path: String, current: AttentionPreferences) async {
        print("\n=== QUERY DEFAULTS ===\n")

        let currentDefaults = current.queryDefaults
        let currentLookback = currentDefaults?.defaultLookbackDays ?? 7
        let currentLookforward = currentDefaults?.defaultLookforwardDays ?? 14
        let currentWeekStart = currentDefaults?.weekStartDay ?? "monday"

        print("Current settings:")
        print("  Lookback days: \(currentLookback)")
        print("  Lookforward days: \(currentLookforward)")
        print("  Week start: \(currentWeekStart)")
        print("")

        print("Enter new lookback days [\(currentLookback)]: ", terminator: "")
        let lookbackInput = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        let newLookback = Int(lookbackInput) ?? currentLookback

        print("Enter new lookforward days [\(currentLookforward)]: ", terminator: "")
        let lookforwardInput = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        let newLookforward = Int(lookforwardInput) ?? currentLookforward

        print("Enter week start day (monday/sunday) [\(currentWeekStart)]: ", terminator: "")
        let weekStartInput = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let newWeekStart = weekStartInput.isEmpty ? currentWeekStart : weekStartInput

        // Update the config
        do {
            var data = try Data(contentsOf: URL(fileURLWithPath: path))
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

            json["query_defaults"] = [
                "default_lookback_days": newLookback,
                "default_lookforward_days": newLookforward,
                "week_start_day": newWeekStart
            ]
            json["last_updated"] = ISO8601DateFormatter().string(from: Date())

            let newData = try JSONSerialization.data(withJSONObject: json, options: .prettyPrinted)
            try newData.write(to: URL(fileURLWithPath: path))

            print("\n✓ Configuration updated successfully!")
            print("\n📝 New settings:")
            print("  Lookback days: \(newLookback)")
            print("  Lookforward days: \(newLookforward)")
            print("  Week start: \(newWeekStart)")
        } catch {
            print("⚠️  Failed to update configuration: \(error)")
        }
    }

    static func configureMeetingPreferences(path: String, current: AttentionPreferences) async {
        print("\n=== MEETING PREFERENCES ===\n")

        let prefs = current.meetingPreferences

        print("Current settings:")
        print("  Max meetings per day: \(prefs.maxMeetingsPerDay ?? 0)")
        print("  Max meetings per week: \(prefs.maxMeetingsPerWeek ?? 0)")
        print("  Max hours per day: \(prefs.maxHoursPerDay ?? 0.0)")
        print("  Max hours per week: \(prefs.maxHoursPerWeek ?? 0.0)")
        print("  Minimum focus block: \(prefs.minimumFocusBlockHours) hours")
        print("")

        print("Enter new max meetings per day [\(prefs.maxMeetingsPerDay ?? 0)]: ", terminator: "")
        let maxDayInput = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        let newMaxDay = Int(maxDayInput) ?? (prefs.maxMeetingsPerDay ?? 0)

        print("Enter new max hours per day [\(prefs.maxHoursPerDay ?? 0.0)]: ", terminator: "")
        let maxHoursInput = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        let newMaxHours = Double(maxHoursInput) ?? (prefs.maxHoursPerDay ?? 0.0)

        print("Enter minimum focus block hours [\(prefs.minimumFocusBlockHours)]: ", terminator: "")
        let focusInput = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        let newFocus = Double(focusInput) ?? prefs.minimumFocusBlockHours

        // Update the config
        do {
            var data = try Data(contentsOf: URL(fileURLWithPath: path))
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            var meetingPrefs = json["meeting_preferences"] as! [String: Any]

            meetingPrefs["max_meetings_per_day"] = newMaxDay
            meetingPrefs["max_hours_per_day"] = newMaxHours
            meetingPrefs["minimum_focus_block_hours"] = newFocus

            json["meeting_preferences"] = meetingPrefs
            json["last_updated"] = ISO8601DateFormatter().string(from: Date())

            let newData = try JSONSerialization.data(withJSONObject: json, options: .prettyPrinted)
            try newData.write(to: URL(fileURLWithPath: path))

            print("\n✓ Configuration updated successfully!")
        } catch {
            print("⚠️  Failed to update configuration: \(error)")
        }
    }

    static func configureTimeAllocation(path: String, current: AttentionPreferences) async {
        print("\n=== TIME ALLOCATION GOALS ===\n")

        print("Current allocation targets:")
        for goal in current.timeAllocation.goals {
            print("  \(goal.category): \(goal.targetPercentage)%")
        }
        print("")

        print("Enter category to update (or 'done'): ", terminator: "")
        guard let category = readLine()?.trimmingCharacters(in: .whitespaces), category.lowercased() != "done" else {
            return
        }

        print("Enter new target percentage for \(category): ", terminator: "")
        guard let percentInput = readLine()?.trimmingCharacters(in: .whitespaces),
              let newPercent = Double(percentInput) else {
            print("Invalid percentage")
            return
        }

        // Update the config
        do {
            var data = try Data(contentsOf: URL(fileURLWithPath: path))
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            var timeAlloc = json["time_allocation"] as! [String: Any]
            var goals = timeAlloc["goals"] as! [[String: Any]]

            for (index, goal) in goals.enumerated() {
                if let cat = goal["category"] as? String, cat.lowercased() == category.lowercased() {
                    goals[index]["target_percentage"] = newPercent
                    break
                }
            }

            timeAlloc["goals"] = goals
            json["time_allocation"] = timeAlloc
            json["last_updated"] = ISO8601DateFormatter().string(from: Date())

            let newData = try JSONSerialization.data(withJSONObject: json, options: .prettyPrinted)
            try newData.write(to: URL(fileURLWithPath: path))

            print("\n✓ Configuration updated successfully!")
            print("💡 Run this command again to update more categories")
        } catch {
            print("⚠️  Failed to update configuration: \(error)")
        }
    }

    static func printCurrentConfiguration(_ prefs: AttentionPreferences) {
        print("\n=== CURRENT CONFIGURATION ===\n")

        print("📅 Query Defaults:")
        if let defaults = prefs.queryDefaults {
            print("  Lookback days: \(defaults.defaultLookbackDays)")
            print("  Lookforward days: \(defaults.defaultLookforwardDays)")
            print("  Week start: \(defaults.weekStartDay)")
        } else {
            print("  Not configured")
        }

        print("\n📊 Meeting Preferences:")
        let mp = prefs.meetingPreferences
        print("  Max meetings/day: \(mp.maxMeetingsPerDay ?? 0)")
        print("  Max meetings/week: \(mp.maxMeetingsPerWeek ?? 0)")
        print("  Max hours/day: \(mp.maxHoursPerDay ?? 0.0)")
        print("  Max hours/week: \(mp.maxHoursPerWeek ?? 0.0)")
        print("  Min focus block: \(mp.minimumFocusBlockHours)h")

        print("\n🎯 Time Allocation Goals:")
        for goal in prefs.timeAllocation.goals {
            print("  \(goal.category): \(goal.targetPercentage)%")
        }

        print("\n📍 File location:")
        let paths = [
            (NSString(string: "~/Documents/Claude apps/Alfred/Config/attention_preferences.json").expandingTildeInPath),
            AlfredPaths.config("attention_preferences.json")
        ]
        for path in paths {
            if FileManager.default.fileExists(atPath: path) {
                print("  \(path)")
                break
            }
        }

        print("\n💡 Edit the file directly for advanced configuration")
        print("💡 Run 'alfred attention config' to use interactive mode")
    }

    // MARK: - Attention Helper Functions

    static func parseAttentionQuery(scope: String, period: String) -> AttentionQuery {
        let queryPeriod: AttentionQuery.Period

        // Check if period is a number (e.g., "7", "30", "-14")
        if let days = Int(period) {
            if days > 0 {
                // Positive number = look forward
                queryPeriod = .nextNDays(days)
            } else if days < 0 {
                // Negative number = look back
                queryPeriod = .lastNDays(abs(days))
            } else {
                queryPeriod = .today()
            }
        } else {
            // Named periods
            switch period.lowercased() {
            case "today":
                queryPeriod = .today()
            case "week", "thisweek":
                queryPeriod = .thisWeek()
            case "lastweek":
                queryPeriod = .lastWeek()
            case "nextweek":
                queryPeriod = .nextWeek()
            default:
                queryPeriod = .thisWeek()
            }
        }

        let includeCalendar = scope == "calendar" || scope == "both"
        let includeMessaging = scope == "messaging" || scope == "both"

        return AttentionQuery(
            scope: scope == "calendar" ? .calendar : (scope == "messaging" ? .messaging : .both),
            period: queryPeriod,
            includeCalendar: includeCalendar,
            includeMessaging: includeMessaging,
            compareWithGoals: true
        )
    }

    static func calculateTimeframe(from start: Date, to end: Date) -> String {
        let hours = Int(end.timeIntervalSince(start) / 3600)
        if hours < 24 {
            return "\(hours)h"
        }
        let days = hours / 24
        return "\(days)d"
    }

    static func printDetailedAttentionReport(_ report: AttentionReport) {
        print("Period: \(report.period.description)")
        print("Type: \(report.period.type.rawValue)\n")

        // Calendar metrics
        if report.calendar.meetingCount > 0 {
            print("=== CALENDAR ATTENTION ===\n")
            print("Total Meeting Time: \(formatDuration(report.calendar.totalMeetingTime))")
            print("Meeting Count: \(report.calendar.meetingCount)")
            print("Utilization Score: \(Int(report.calendar.utilizationScore))%")
            print("Estimated Waste: \(formatDuration(report.calendar.wastedTimeEstimate))\n")

            print("Breakdown by Category:")
            for (category, stats) in report.calendar.breakdown.sorted(by: { $0.key.priority < $1.key.priority }) {
                print("  \(category.rawValue): \(formatDuration(stats.timeSpent)) (\(Int(stats.percentage))%)")
            }

            print("\nTop Time Consumers:")
            for (index, pattern) in report.calendar.topTimeConsumers.prefix(5).enumerated() {
                print("  \(index + 1). \(pattern.pattern)")
                print("     \(pattern.occurrences) meetings, \(formatDuration(pattern.totalTime)) total")
            }
            print()
        }

        // Messaging metrics
        if report.messaging.totalThreads > 0 {
            print("=== MESSAGING ATTENTION ===\n")
            print("Total Threads: \(report.messaging.totalThreads)")
            print("Responses Given: \(report.messaging.responsesGiven)")
            print("Utilization Score: \(Int(report.messaging.utilizationScore))%\n")

            print("Breakdown by Category:")
            for (category, stats) in report.messaging.breakdown.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                print("  \(category.rawValue): \(stats.threadCount) threads (\(Int(stats.percentage))%)")
            }

            print("\nTop Thread Consumers:")
            for (index, thread) in report.messaging.topTimeConsumers.prefix(5).enumerated() {
                print("  \(index + 1). \(thread.contact)")
                print("     \(thread.messageCount) messages, \(String(format: "%.1f", thread.averageMessagesPerDay)) msg/day")
            }
            print()
        }

        // Overall scores
        print("=== OVERALL ATTENTION ===\n")
        print("Focus Score: \(Int(report.overall.focusScore))%")
        print("Balance Score: \(Int(report.overall.balanceScore))%")
        print("Efficiency Score: \(Int(report.overall.efficiencyScore))%")
        print("Goal Alignment: \(Int(report.overall.alignmentWithGoals))%\n")

        // Recommendations
        if !report.recommendations.isEmpty {
            print("=== RECOMMENDATIONS ===\n")
            for (index, rec) in report.recommendations.enumerated() {
                print("\(index + 1). [\(rec.priority.rawValue.uppercased())] \(rec.title)")
                print("   \(rec.description)")
                if let action = rec.suggestedAction {
                    print("   → \(action)")
                }
                print()
            }
        }
    }

    static func printAttentionPlan(_ plan: AttentionPlan) {
        print("Planning Period: \(plan.request.period.description)\n")

        print("=== CURRENT COMMITMENTS ===\n")
        print("Total commitments: \(plan.currentCommitments.count)")
        let totalHours = plan.currentCommitments.reduce(0.0) { $0 + $1.duration } / 3600
        print("Total hours: \(String(format: "%.1f", totalHours))h\n")

        // Group by category
        let byCategory = Dictionary(grouping: plan.currentCommitments, by: { $0.category })
        for category in MeetingCategory.allCases {
            if let commitments = byCategory[category], !commitments.isEmpty {
                let hours = commitments.reduce(0.0) { $0 + $1.duration } / 3600
                print("\(category.rawValue): \(commitments.count) meetings, \(String(format: "%.1f", hours))h")
            }
        }

        print("\n=== RECOMMENDATIONS ===\n")
        for (index, rec) in plan.recommendations.enumerated() {
            print("\(index + 1). \(rec.title)")
            print("   Action: \(rec.action.rawValue)")
            print("   \(rec.description)")
            print("   Impact: \(rec.impact)")
            print("   Effort: \(rec.effort)\n")
        }

        if !plan.conflicts.isEmpty {
            print("=== CONFLICTS ===\n")
            for conflict in plan.conflicts {
                print("⚠️  [\(conflict.severity.rawValue.uppercased())] \(conflict.description)")
                print("   Affected: \(conflict.affectedGoal)")
                print("   Resolution: \(conflict.suggestedResolution)\n")
            }
        }

        print("=== PROJECTED ATTENTION ===\n")
        print("Focus Score: \(Int(plan.projectedAttention.focusScore))%")
        print("Efficiency Score: \(Int(plan.projectedAttention.efficiencyScore))%")
        print("Goal Alignment: \(Int(plan.projectedAttention.alignmentWithGoals))%")
        print("\n\(plan.projectedAttention.summary)")
    }

    static func printAttentionUsage() {
        print("""

        Usage: alfred attention [subcommand] [options]

        Subcommands:
          (none)              Run attention defense (default)
          init                Create attention preferences configuration
          report [scope] [period]  Generate detailed attention report
          calendar [period]   Analyze calendar attention only
          messaging [period]  Analyze messaging attention only
          plan [days]         Plan attention for next N days (default: 7)
          priorities          Collect and categorize meeting priorities

        Scope (for report):
          both                Both calendar and messaging (default)
          calendar            Calendar only
          messaging           Messaging only

        Period:
          today               Today only
          week                This week (default)
          lastweek            Last week
          nextweek            Next week

        Examples:
          alfred attention                      # Run attention defense
          alfred attention init                 # Initialize preferences
          alfred attention report               # Full report for this week
          alfred attention calendar lastweek    # Calendar report for last week
          alfred attention messaging today      # Messaging report for today
          alfred attention plan 14              # Plan next 2 weeks
          alfred attention priorities           # Learn meeting priorities

        """)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    static func runGoogleAuth(_ config: AppConfig) async {
        print("\nGoogle Calendar Accounts Available:")
        for (index, account) in config.calendar.google.enumerated() {
            print("  \(index + 1). \(account.name)")
        }
        print("\nEnter the number of the account to authenticate (or 'all' for all accounts):")
        
        guard let input = readLine() else { return }
        
        let accounts: [CalendarConfig.GoogleCalendarConfig]
        if input.lowercased() == "all" {
            accounts = config.calendar.google
        } else if let index = Int(input), index > 0, index <= config.calendar.google.count {
            accounts = [config.calendar.google[index - 1]]
        } else {
            print("Invalid selection")
            return
        }
        
        for account in accounts {
            print("\n\nStarting authentication for '\(account.name)'...")
            let calendarService = GoogleCalendarService(config: account, accountName: account.name)
            let authURL = calendarService.getAuthorizationURL()
            print("Please visit this URL to authorize:")
            print("\(authURL)")
            print("\nAfter authorizing, you'll be redirected. Copy the 'code' parameter from the URL and paste it here:")

            if let code = readLine() {
                do {
                    try await calendarService.exchangeCodeForToken(code: code)
                    print("\n✓ Authentication successful for '\(account.name)'!")
                } catch {
                    print("\n✗ Authentication failed for '\(account.name)': \(error)")
                }
            }
        }
        
        print("\nAuthentication complete. You can now use the calendar features.")
    }

    static func runGmailAuth(_ config: AppConfig) async {
        guard let emailConfig = config.messaging.email else {
            print("Error: Email not configured in config.json")
            return
        }

        print("\nGmail Authentication")
        print("====================\n")

        let gmailReader = GmailReader(config: emailConfig)
        let authURL = gmailReader.getAuthorizationURL()

        print("Please visit this URL to authorize Gmail access:")
        print("\(authURL)")
        print("\nAfter authorizing, you'll be redirected. Copy the 'code' parameter from the URL and paste it here:")

        if let code = readLine() {
            do {
                try await gmailReader.exchangeCodeForToken(code: code)
                print("\n✓ Gmail authentication successful!")
                print("\nYou can now use email reading features:")
                print("  alfred messages email 24h")
                print("  alfred briefing  (will include email analysis)")
            } catch {
                print("\n✗ Gmail authentication failed: \(error)")
            }
        }
    }

    static func runNotionTodos(_ orchestrator: BriefingOrchestrator) async {
        do {
            // Extract todos for review (without auto-saving)
            let extractedItems = try await orchestrator.extractWhatsAppTodosForReview()

            if extractedItems.isEmpty {
                print("\n✓ No new todos detected in recent WhatsApp messages\n")
                return
            }

            // Display items for review
            print("\n" + String(repeating: "=", count: 60))
            print("\n📋 EXTRACTED TODOS FOR REVIEW")
            print(String(repeating: "-", count: 60))
            print("\nI found \(extractedItems.count) new todo(s) to add to your Tasks:\n")

            for (index, item) in extractedItems.enumerated() {
                print(item.formattedForDisplay(index: index + 1))
                print("")
            }

            // Interactive prompt
            print(String(repeating: "-", count: 60))
            print("\nOptions:")
            print("  [Y] Yes - Add all items to Notion Tasks")
            print("  [N] No - Skip all items")
            print("  [S] Select - Choose which items to add")
            print("")
            print("Your choice (Y/N/S): ", terminator: "")

            guard let response = readLine()?.lowercased() else {
                print("\n⏭️  No response - skipping all items\n")
                return
            }

            var itemsToSave: [ExtractedItem] = []

            switch response {
            case "y", "yes":
                itemsToSave = extractedItems
            case "n", "no":
                print("\n⏭️  Skipped all items\n")
                return
            case "s", "select":
                // Individual selection
                print("\nFor each item, enter Y to add or N to skip:\n")
                for (index, item) in extractedItems.enumerated() {
                    print("\(index + 1). \(item.type.emoji) \(item.title)")
                    if let desc = item.description, !desc.isEmpty {
                        let truncated = desc.count > 60 ? String(desc.prefix(57)) + "..." : desc
                        print("   \(truncated)")
                    }
                    print("   Add this item? (Y/n): ", terminator: "")

                    if let itemResponse = readLine()?.lowercased(), itemResponse != "n" && itemResponse != "no" {
                        itemsToSave.append(item)
                        print("   ✓ Queued\n")
                    } else {
                        print("   ⏭️  Skipped\n")
                    }
                }
            default:
                print("\n⚠️  Invalid choice - skipping all items\n")
                return
            }

            // Save approved items
            if itemsToSave.isEmpty {
                print("\n⏭️  No items selected to save\n")
                return
            }

            print("\n📓 Saving \(itemsToSave.count) todo(s) to Notion Tasks...\n")

            let (savedCount, failedCount, duplicateCount) = try await orchestrator.saveExtractedItems(itemsToSave)

            // Final summary
            print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📊 TODO SCAN SUMMARY")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("Todos found: \(extractedItems.count)")
            print("Todos saved: \(savedCount)")
            if duplicateCount > 0 {
                print("Duplicates skipped: \(duplicateCount)")
            }
            if failedCount > 0 {
                print("Failed to save: \(failedCount)")
            }
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
        } catch {
            print("Error processing todos: \(error)")
        }
    }

    static func testNotion(_ orchestrator: BriefingOrchestrator) async {
        print("\n🧪 Testing Notion integration...\n")

        // Test creating a simple todo
        print("1. Testing todo creation...")
        do {
            let notionService = NotionService(config: orchestrator.config.notion)
            let pageId = try await notionService.createTodo(
                title: "Test Todo from Alfred",
                description: "This is a test todo created by the Notion integration",
                dueDate: Calendar.current.date(byAdding: .day, value: 1, to: Date())
            )
            print("   ✓ Successfully created test todo (ID: \(pageId))\n")
        } catch {
            print("   ✗ Failed to create test todo: \(error)\n")
        }

        // Test searching workspace
        print("2. Testing workspace search...")
        do {
            let notionService = NotionService(config: orchestrator.config.notion)
            let results = try await notionService.searchWorkspace(query: "test")
            print("   ✓ Found \(results.count) result(s)")
            for result in results.prefix(3) {
                print("     • \(result.title)")
            }
            print("")
        } catch {
            print("   ✗ Failed to search workspace: \(error)\n")
        }

        print("✓ Notion integration test complete")
    }

    static func runShowDrafts() async {
        print("\n📨 MESSAGE DRAFTS")
        print(String(repeating: "=", count: 60))

        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let draftsFile = AlfredPaths.dataURL("message_drafts.json")

        guard FileManager.default.fileExists(atPath: draftsFile.path) else {
            print("\nNo drafts found. Agents will create drafts when they detect messages needing responses.\n")
            return
        }

        do {
            let data = try Data(contentsOf: draftsFile)
            let drafts = try JSONDecoder().decode([MessageDraft].self, from: data)

            if drafts.isEmpty {
                print("\nNo drafts found. Agents will create drafts when they detect messages needing responses.\n")
                return
            }

            print("\nYou have \(drafts.count) draft message(s) ready to send:\n")

            for (index, draft) in drafts.enumerated() {
                print("[\(index + 1)] \(draft.platform.rawValue.uppercased()) → \(draft.recipient)")
                print("    Tone: \(draft.tone.rawValue)")
                print("    Message:")

                // Format message with proper indentation
                let lines = draft.content.split(separator: "\n")
                for line in lines {
                    print("    \"\(line)\"")
                }

                print("")
            }

            print("Commands:")
            print("  alfred clear-drafts         - Remove all drafts\n")
            print("💡 Note: Alfred creates drafts only - manual sending required\n")

        } catch {
            print("Error reading drafts: \(error)\n")
        }
    }


    static func runClearDrafts() async {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let draftsFile = AlfredPaths.dataURL("message_drafts.json")

        guard FileManager.default.fileExists(atPath: draftsFile.path) else {
            print("No drafts to clear.\n")
            return
        }

        do {
            try "[]".write(to: draftsFile, atomically: true, encoding: .utf8)
            print("✓ All drafts cleared\n")
        } catch {
            print("Error clearing drafts: \(error)\n")
        }
    }

    // MARK: - Agent Commands

    static func runAgentsCommand(_ args: [String]) async {
        let memoryService = AgentMemoryService.shared

        // alfred agents                    - show all agents summary
        // alfred agents memory [agent]     - show agent's memory
        // alfred agents skills [agent]     - show agent's skills
        // alfred agents forget [agent] "pattern" - forget a pattern

        guard args.count >= 2 else {
            printAgentsSummary(memoryService)
            return
        }

        if args.count == 2 {
            // Just "alfred agents" - show summary
            printAgentsSummary(memoryService)
            return
        }

        let subcommand = args[2]

        switch subcommand {
        case "memory":
            if args.count > 3 {
                let agentName = args[3].lowercased()
                if let agentType = parseAgentType(agentName) {
                    printAgentMemory(memoryService, agentType: agentType)
                } else {
                    print("Unknown agent: \(agentName)")
                    print("Available agents: communication, task, calendar, followup")
                }
            } else {
                // Show all agents' memory summaries
                print("\n🧠 AGENT MEMORIES")
                print(String(repeating: "=", count: 60))
                for agentType in [AgentType.communication, .task, .calendar, .followup] {
                    let summary = memoryService.getMemorySummary(for: agentType)
                    print("\n\(agentType.displayName) Agent:")
                    print("  • Taught rules: \(summary.taughtRulesCount)")
                    print("  • Learned patterns: \(summary.learnedPatternsCount)")
                    if !summary.contactsKnown.isEmpty {
                        print("  • Contacts known: \(summary.contactsKnown.joined(separator: ", "))")
                    }
                    print("  • Last updated: \(summary.formattedLastUpdated)")
                }
                print("\nUse 'alfred agents memory [agent]' to see full memory")
            }

        case "skills":
            if args.count > 3 {
                let agentName = args[3].lowercased()
                if let agentType = parseAgentType(agentName) {
                    printAgentSkills(memoryService, agentType: agentType)
                } else {
                    print("Unknown agent: \(agentName)")
                    print("Available agents: communication, task, calendar, followup")
                }
            } else {
                // Show all agents' skills summaries
                print("\n⚡ AGENT SKILLS")
                print(String(repeating: "=", count: 60))
                for agentType in [AgentType.communication, .task, .calendar, .followup] {
                    let skills = memoryService.getSkills(for: agentType)
                    print("\n\(agentType.displayName) Agent:")
                    for capability in skills.capabilities {
                        print("  • \(capability)")
                    }
                }
                print("\nUse 'alfred agents skills [agent]' to see full skills documentation")
            }

        case "forget":
            if args.count > 4 {
                let agentName = args[3].lowercased()
                let pattern = args[4]
                if let agentType = parseAgentType(agentName) {
                    do {
                        let found = try memoryService.forget(agentType: agentType, pattern: pattern)
                        if !found {
                            print("No patterns containing \"\(pattern)\" found in \(agentType.displayName) memory")
                        }
                    } catch {
                        print("Error: \(error)")
                    }
                } else {
                    print("Unknown agent: \(agentName)")
                }
            } else {
                print("Usage: alfred agents forget [agent] \"pattern\"")
                print("Example: alfred agents forget communication \"formal with\"")
            }

        case "consolidate":
            print("\n🧠 Learning Consolidation")
            print(String(repeating: "=", count: 60))

            // Show summary first
            let summary = memoryService.getConsolidationSummary()
            print("\nLearning Database Status:")
            print("  • Total patterns tracked: \(summary.totalPatterns)")
            print("  • Patterns ready for consolidation: \(summary.patternsReadyForConsolidation)")

            if !summary.patternsByAgent.isEmpty {
                print("  • By agent:")
                for (agent, count) in summary.patternsByAgent {
                    print("    - \(agent): \(count) patterns")
                }
            }

            if summary.patternsReadyForConsolidation > 0 {
                print("\nConsolidating learnings to memory files...")
                do {
                    try memoryService.consolidateLearnings()
                } catch {
                    print("Error during consolidation: \(error)")
                }
            } else {
                print("\nNo patterns ready for consolidation yet.")
                print("Patterns need confidence >= 70% and at least 5 feedback instances.")
            }

        case "status":
            print("\n🧠 Agent Learning Status")
            print(String(repeating: "=", count: 60))

            let summary = memoryService.getConsolidationSummary()
            print("\nLearning Database:")
            print("  • Total patterns tracked: \(summary.totalPatterns)")
            print("  • Ready for consolidation: \(summary.patternsReadyForConsolidation)")

            print("\nAgent Memories:")
            for agentType in [AgentType.communication, .task, .calendar, .followup] {
                let memorySummary = memoryService.getMemorySummary(for: agentType)
                print("\n  \(agentType.displayName) Agent:")
                print("    • Taught rules: \(memorySummary.taughtRulesCount)")
                print("    • Learned patterns: \(memorySummary.learnedPatternsCount)")
                print("    • Last updated: \(memorySummary.formattedLastUpdated)")
            }

        default:
            print("Unknown subcommand: \(subcommand)")
            printAgentsUsage()
        }
    }

    static func runAgentDigest(_ orchestrator: BriefingOrchestrator) async {
        print("\n📊 DAILY AGENT DIGEST\n")
        print("Generating digest...")

        do {
            let digest = try await orchestrator.generateAgentDigest()

            // Print summary
            print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📈 SUMMARY")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
            print("  Total Decisions:      \(digest.summary.totalDecisions)")
            print("  Executed:             \(digest.summary.decisionsExecuted)")
            print("  Pending Review:       \(digest.summary.decisionsPending)")
            print("  New Learnings:        \(digest.summary.newLearningsCount)")
            print("  Follow-ups Created:   \(digest.summary.followupsCreated)")
            print("  Commitments Closed:   \(digest.summary.commitmentsClosed)")

            // Print agent activity
            if !digest.agentActivity.isEmpty {
                print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                print("🤖 AGENT ACTIVITY")
                print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

                for activity in digest.agentActivity where activity.decisionsCount > 0 {
                    let successPct = Int(activity.successRate * 100)
                    print("  \(activity.agentType.icon) \(activity.agentType.displayName)")
                    print("     Decisions: \(activity.decisionsCount) | Success: \(successPct)%")
                    if let topAction = activity.topAction {
                        print("     Top Action: \(topAction)")
                    }
                    if let insight = activity.keyInsight {
                        print("     Insight: \(insight)")
                    }
                    print("")
                }
            }

            // Print new learnings
            if !digest.newLearnings.isEmpty {
                print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                print("🧠 NEW LEARNINGS (\(digest.newLearnings.count))")
                print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

                for learning in digest.newLearnings.prefix(5) {
                    print("  [\(learning.agentType.displayName)] \(learning.description)")
                }
                if digest.newLearnings.count > 5 {
                    print("  ... and \(digest.newLearnings.count - 5) more")
                }
                print("")
            }

            // Print commitment status
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📋 COMMITMENT STATUS")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
            print("  I Owe (Active):       \(digest.commitmentStatus.activeIOwe)")
            print("  They Owe Me (Active): \(digest.commitmentStatus.activeTheyOwe)")
            print("  Overdue:              \(digest.commitmentStatus.overdueCount)")
            print("  Due This Week:        \(digest.commitmentStatus.upcomingThisWeek)")

            // Print upcoming follow-ups
            if !digest.upcomingFollowups.isEmpty {
                print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                print("🔔 UPCOMING FOLLOW-UPS (\(digest.upcomingFollowups.count))")
                print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

                let formatter = DateFormatter()
                formatter.dateStyle = .short
                formatter.timeStyle = .short

                for followup in digest.upcomingFollowups.prefix(5) {
                    let overdueTag = followup.isOverdue ? " ⚠️" : ""
                    print("  • \(followup.title)\(overdueTag)")
                    print("    Due: \(formatter.string(from: followup.scheduledFor))")
                    print("")
                }
            }

            // Print recommendations
            if !digest.recommendations.isEmpty {
                print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                print("💡 RECOMMENDATIONS")
                print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

                for rec in digest.recommendations {
                    print("  • \(rec)")
                }
            }

            print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

            // Send email if configured
            if orchestrator.config.notifications.email.enabled {
                print("\n📧 Sending digest email...")
                let notificationService = NotificationService(config: orchestrator.config.notifications)
                try await notificationService.sendAgentDigest(digest)
                print("✅ Digest email sent successfully!")
            } else {
                print("\n💡 Tip: Enable email notifications in config to receive daily digest via email")
            }

        } catch {
            print("❌ Failed to generate digest: \(error)")
        }

        print("")
    }

    static func runTeachCommand(_ args: [String]) async {
        // alfred teach [agent] "rule"
        // alfred teach [agent] --category [category] "rule"

        guard args.count >= 4 else {
            printTeachUsage()
            return
        }

        let agentName = args[2].lowercased()
        guard let agentType = parseAgentType(agentName) else {
            print("Unknown agent: \(agentName)")
            print("Available agents: communication, task, calendar, followup")
            return
        }

        // Check for category flag
        var category: String? = nil
        var ruleStartIndex = 3

        if args.count > 4 && args[3] == "--category" {
            category = args[4]
            ruleStartIndex = 5
        }

        guard args.count > ruleStartIndex else {
            print("Please provide a rule to teach")
            printTeachUsage()
            return
        }

        // Combine remaining args as the rule (handles quoted strings)
        let rule = args[ruleStartIndex...].joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

        let memoryService = AgentMemoryService.shared
        do {
            try memoryService.teach(agentType: agentType, rule: rule, category: category)
            print("\n💡 The \(agentType.displayName) agent will now follow this rule.")
            print("   View with: alfred agents memory \(agentName)")
        } catch {
            print("Error teaching agent: \(error)")
        }
    }

    static func parseAgentType(_ name: String) -> AgentType? {
        switch name {
        case "communication", "comm", "com":
            return .communication
        case "task", "tasks":
            return .task
        case "calendar", "cal":
            return .calendar
        case "followup", "follow", "followups":
            return .followup
        default:
            return nil
        }
    }

    static func printAgentsSummary(_ memoryService: AgentMemoryService) {
        print("\n🤖 ALFRED AGENTS")
        print(String(repeating: "=", count: 60))

        for agentType in [AgentType.communication, .task, .calendar, .followup] {
            let summary = memoryService.getMemorySummary(for: agentType)
            let skills = memoryService.getSkills(for: agentType)

            print("\n\(agentType.displayName) Agent")
            print("  Skills: \(skills.capabilities.joined(separator: ", "))")
            print("  Memory: \(summary.taughtRulesCount) rules, \(summary.learnedPatternsCount) patterns learned")
            print("  Last updated: \(summary.formattedLastUpdated)")
        }

        print("\n" + String(repeating: "-", count: 60))
        print("Commands:")
        print("  alfred agents memory [agent]    - View agent's memory")
        print("  alfred agents skills [agent]    - View agent's capabilities")
        print("  alfred teach [agent] \"rule\"     - Teach agent a new rule")
        print("  alfred agents forget [agent] \"pattern\" - Remove a learned pattern")
        print("")
    }

    static func printAgentMemory(_ memoryService: AgentMemoryService, agentType: AgentType) {
        let memory = memoryService.getMemory(for: agentType)

        print("\n🧠 \(agentType.displayName.uppercased()) AGENT MEMORY")
        print(String(repeating: "=", count: 60))

        // Print the raw markdown content (formatted)
        print(memory.content)

        print(String(repeating: "-", count: 60))
        print("Edit at: ~/.alfred/agents/\(agentType.rawValue)/memory.md")
        print("Teach:   alfred teach \(agentType.rawValue) \"your rule here\"")
        print("")
    }

    static func printAgentSkills(_ memoryService: AgentMemoryService, agentType: AgentType) {
        let skills = memoryService.getSkills(for: agentType)

        print("\n⚡ \(agentType.displayName.uppercased()) AGENT SKILLS")
        print(String(repeating: "=", count: 60))

        // Print the raw markdown content
        print(skills.content)

        print(String(repeating: "-", count: 60))
        print("Skills file: ~/.alfred/agents/\(agentType.rawValue)/skills.md")
        print("")
    }

    static func printAgentsUsage() {
        print("\nUsage:")
        print("  alfred agents                    - Show all agents summary")
        print("  alfred agents memory             - Show all agents' memory summaries")
        print("  alfred agents memory [agent]     - Show specific agent's full memory")
        print("  alfred agents skills             - Show all agents' skills summaries")
        print("  alfred agents skills [agent]     - Show specific agent's full skills")
        print("  alfred agents forget [agent] \"pattern\" - Remove learned pattern")
        print("  alfred agents consolidate        - Consolidate learnings to memory files")
        print("  alfred agents status             - Show learning status and statistics")
        print("")
        print("Agents: communication, task, calendar, followup")
        print("")
    }

    static func printTeachUsage() {
        print("\nUsage:")
        print("  alfred teach [agent] \"rule\"")
        print("  alfred teach [agent] --category [category] \"rule\"")
        print("")
        print("Examples:")
        print("  alfred teach communication \"Always be formal with investors\"")
        print("  alfred teach task \"Friday afternoons are for deep work\"")
        print("  alfred teach calendar --category Prep \"Board meetings need 30 min prep\"")
        print("  alfred teach followup \"Always follow up with VCs within 24 hours\"")
        print("")
        print("Agents: communication, task, calendar, followup")
        print("")
    }

    static func printBriefing(_ briefing: DailyBriefing) {
        print("Date: \(briefing.date.formatted(date: .long, time: .omitted))\n")

        print("MESSAGES SUMMARY")
        print("----------------")
        print("Total Messages: \(briefing.messagingSummary.stats.totalMessages)")
        print("Unread: \(briefing.messagingSummary.stats.unreadMessages)")
        print("Threads Needing Response: \(briefing.messagingSummary.stats.threadsNeedingResponse)\n")

        if !briefing.messagingSummary.criticalMessages.isEmpty {
            print("CRITICAL MESSAGES:")
            for summary in briefing.messagingSummary.criticalMessages.prefix(5) {
                print("  • \(summary.thread.contactName ?? "Unknown") (\(summary.thread.platform.rawValue))")
                print("    \(summary.summary)")
                print("    Urgency: \(summary.urgency.rawValue)\n")
            }
        }

        print("\nTODAY'S SCHEDULE")
        print("----------------")
        print("Total Meeting Time: \(formatDuration(briefing.calendarBriefing.schedule.totalMeetingTime))")
        print("Focus Time Available: \(formatDuration(briefing.calendarBriefing.focusTime))")
        print("External Meetings: \(briefing.calendarBriefing.schedule.externalMeetings.count)\n")

        if !briefing.calendarBriefing.meetingBriefings.isEmpty {
            print("MEETING BRIEFINGS:")
            for meeting in briefing.calendarBriefing.meetingBriefings {
                print("\n\(meeting.event.title)")
                print("Time: \(meeting.event.startTime.formatted(date: .omitted, time: .shortened)) - \(meeting.event.endTime.formatted(date: .omitted, time: .shortened))")
                print("Context: \(meeting.context ?? "No context")")
                print("Preparation: \(meeting.preparation)")
            }
        }

        // Notion Context
        if let notionContext = briefing.notionContext {
            if !notionContext.tasks.isEmpty {
                print("\n\nACTIVE TASKS")
                print("------------")
                for task in notionContext.tasks.prefix(5) {
                    print("• \(task.title)")
                    print("  Status: \(task.status)")
                    if let dueDate = task.dueDate {
                        print("  Due: \(dueDate.formatted(date: .abbreviated, time: .omitted))")
                    }
                    print("")
                }
            }

            if !notionContext.notes.isEmpty {
                print("\nRELEVANT NOTES")
                print("--------------")
                for note in notionContext.notes.prefix(3) {
                    print("• \(note.title)")
                }
                print("")
            }
        }

        // Agent Decisions
        if let agentDecisions = briefing.agentDecisions, !agentDecisions.isEmpty {
            print("\n🤖 AGENT RECOMMENDATIONS")
            print("========================")
            print("Your AI agents have \(agentDecisions.count) suggestion(s) pending your approval:\n")

            for (index, decision) in agentDecisions.enumerated() {
                print("[\(index + 1)] \(decision.agentType.displayName.uppercased())")
                print("    Confidence: \(String(format: "%.0f%%", decision.confidence * 100))")
                print("    \(decision.reasoning)")
                print("")

                switch decision.action {
                case .draftResponse(let draft):
                    print("    📤 Draft response to \(draft.recipient):")
                    let preview = draft.content.prefix(80)
                    print("    \"\(preview)\(draft.content.count > 80 ? "..." : "")\"")

                case .adjustTaskPriority(let adj):
                    print("    ⚡ Change priority: \(adj.currentPriority.rawValue) → \(adj.newPriority.rawValue)")
                    print("    Task: \(adj.taskTitle)")

                case .scheduleMeetingPrep(let prep):
                    print("    📅 Schedule prep for: \(prep.meetingTitle)")
                    print("    Time: \(prep.scheduledFor.formatted(date: .omitted, time: .shortened))")
                    print("    Duration: \(Int(prep.estimatedDuration / 60))min")

                case .createFollowup(let followup):
                    print("    🔔 Follow-up reminder: \(followup.followupAction)")
                    print("    Scheduled: \(followup.scheduledFor.formatted(date: .abbreviated, time: .shortened))")

                case .noAction:
                    break
                }

                if !decision.risks.isEmpty {
                    print("    ⚠️  Risks: \(decision.risks.joined(separator: ", "))")
                }
                print("")
            }

            print("💡 These actions will be saved for your review. Future versions will support")
            print("   interactive approval via CLI commands (alfred approve-agent <number>)")
            print("")
        }

        // Agent Insights
        if let insights = briefing.agentInsights, !insights.isEmpty {
            print("\n🧠 AGENT INSIGHTS")
            print("=================")

            // Proactive Notices
            if !insights.proactiveNotices.isEmpty {
                print("\n📢 PROACTIVE NOTICES:")
                for notice in insights.proactiveNotices {
                    let priorityIcon = notice.priority == .critical ? "🔴" : (notice.priority == .high ? "🟠" : "🟡")
                    print("  \(priorityIcon) [\(notice.agentType.displayName)] \(notice.title)")
                    print("     \(notice.message)")
                    if let action = notice.suggestedAction {
                        print("     → \(action)")
                    }
                    print("")
                }
            }

            // Commitment Reminders
            if !insights.commitmentReminders.isEmpty {
                print("⏰ COMMITMENT REMINDERS:")
                for reminder in insights.commitmentReminders {
                    let overdueText = reminder.daysOverdue.map { $0 > 0 ? " (\($0) day(s) overdue!)" : "" } ?? ""
                    print("  • \(reminder.commitment)\(overdueText)")
                    if let to = reminder.committedTo {
                        print("    To: \(to)")
                    }
                    if let due = reminder.dueDate {
                        print("    Due: \(due.formatted(date: .abbreviated, time: .omitted))")
                    }
                    print("    → \(reminder.suggestedAction)")
                    print("")
                }
            }

            // Cross-Agent Suggestions
            if !insights.crossAgentSuggestions.isEmpty {
                print("🔗 CROSS-AGENT SUGGESTIONS:")
                for suggestion in insights.crossAgentSuggestions {
                    let agentNames = suggestion.involvedAgents.map { $0.displayName }.joined(separator: " + ")
                    print("  • [\(agentNames)] \(suggestion.title)")
                    print("    \(suggestion.description)")
                    print("")
                }
            }

            // Recent Learnings
            if !insights.recentLearnings.isEmpty {
                print("📚 WHAT AGENTS LEARNED RECENTLY:")
                for learning in insights.recentLearnings.prefix(5) {
                    print("  • [\(learning.agentType.displayName)] \(learning.description)")
                }
                print("")
            }
        }

        print("\nACTION ITEMS (\(briefing.actionItems.count))")
        print("------------")
        for item in briefing.actionItems.prefix(10) {
            print("[\(item.priority.rawValue)] \(item.title)")
            print("  \(item.description)")
            if let due = item.dueDate {
                print("  Due: \(due.formatted(date: .abbreviated, time: .shortened))")
            }
        }
    }

    static func printAttentionReport(_ report: AttentionDefenseReport) {
        print("Current Time: \(report.currentTime.formatted(date: .omitted, time: .shortened))\n")

        print("MUST COMPLETE TODAY (\(report.mustDoToday.count))")
        print("-------------------")
        for item in report.mustDoToday {
            print("• \(item.title)")
            print("  \(item.description)")
            print("  Priority: \(item.priority.rawValue)\n")
        }

        print("\nCAN PUSH TO TOMORROW (\(report.canPushOff.count))")
        print("--------------------")
        for suggestion in report.canPushOff {
            print("• \(suggestion.item.title)")
            print("  Reason: \(suggestion.reason)")
            print("  Impact: \(suggestion.impact.rawValue)\n")
        }

        print("\nRECOMMENDATIONS")
        print("---------------")
        for rec in report.recommendations {
            print("• \(rec)")
        }
    }

    static func printMessagesSummary(_ summaries: [MessageSummary]) {
        for summary in summaries {
            print("[\(summary.thread.platform.rawValue.uppercased())] \(summary.thread.contactName ?? "Unknown")")
            print("Messages: \(summary.thread.messages.count) | Unread: \(summary.thread.unreadCount)")
            print("Urgency: \(summary.urgency.rawValue)")
            print("\nSummary:")
            print(summary.summary)
            if !summary.actionItems.isEmpty {
                print("\nAction Items:")
                for item in summary.actionItems {
                    print("  • \(item)")
                }
            }
            print("\n" + String(repeating: "-", count: 60) + "\n")
        }
    }

    static func printFocusedThreadAnalysis(_ analysis: FocusedThreadAnalysis) {
        print("Contact: \(analysis.thread.contactName ?? "Unknown")")
        print("Messages: \(analysis.thread.messages.count)")
        print("Timeframe: \(analysis.thread.messages.last?.timestamp.formatted() ?? "Unknown") - \(analysis.thread.messages.first?.timestamp.formatted() ?? "Unknown")")
        print("\n" + String(repeating: "=", count: 60))

        print("\nCONTEXT")
        print(String(repeating: "-", count: 60))
        print(analysis.context)

        print("\n\nSUMMARY")
        print(String(repeating: "-", count: 60))
        print(analysis.summary)

        if !analysis.actionItems.isEmpty {
            print("\n\nTOP ACTION ITEMS FOR YOU")
            print(String(repeating: "-", count: 60))
            for (index, item) in analysis.actionItems.enumerated() {
                let priorityEmoji = item.priority.lowercased() == "high" ? "🔴" : (item.priority.lowercased() == "medium" ? "🟡" : "🟢")
                print("\n\(index + 1). \(priorityEmoji) \(item.item)")
                print("   Priority: \(item.priority)")
                if let deadline = item.deadline {
                    print("   Deadline: \(deadline)")
                }
            }
        }

        if !analysis.keyQuotes.isEmpty {
            print("\n\nKEY MESSAGES")
            print(String(repeating: "-", count: 60))
            for quote in analysis.keyQuotes {
                print("\n[\(quote.timestamp)] \(quote.speaker):")
                print("  \"\(quote.quote)\"")
            }
        }

        if !analysis.timeSensitive.isEmpty {
            print("\n\n⏰ TIME-SENSITIVE INFORMATION")
            print(String(repeating: "-", count: 60))
            for info in analysis.timeSensitive {
                print("  • \(info)")
            }
        }

        print("\n" + String(repeating: "=", count: 60) + "\n")
    }

    static func printCalendarBriefing(_ calendarBriefing: CalendarBriefing) {
        let schedule = calendarBriefing.schedule

        print("Date: \(schedule.date.formatted(date: .long, time: .omitted))\n")
        print("Total Events: \(schedule.events.count)")
        print("Total Meeting Time: \(formatDuration(schedule.totalMeetingTime))")
        print("Focus Time Available: \(formatDuration(calendarBriefing.focusTime))")
        print("External Meetings: \(schedule.externalMeetings.count)\n")

        if !schedule.events.isEmpty {
            print("TODAY'S SCHEDULE")
            print("----------------")
            for event in schedule.events {
                print("\n\(event.startTime.formatted(date: .omitted, time: .shortened)) - \(event.endTime.formatted(date: .omitted, time: .shortened))")
                print("  \(event.title)")
                if !event.attendees.isEmpty {
                    let externalCount = event.attendees.filter { !$0.isInternal }.count
                    if externalCount > 0 {
                        print("  👥 \(event.attendees.count) attendees (\(externalCount) external)")
                    } else {
                        print("  👥 \(event.attendees.count) attendees")
                    }
                }
                if let location = event.location {
                    print("  📍 \(location)")
                }
            }
        }

        if !calendarBriefing.meetingBriefings.isEmpty {
            print("\n\nEXTERNAL MEETING BRIEFINGS")
            print("---------------------------")
            for briefing in calendarBriefing.meetingBriefings {
                print("\n\(briefing.event.title)")
                print("Time: \(briefing.event.startTime.formatted(date: .omitted, time: .shortened)) - \(briefing.event.endTime.formatted(date: .omitted, time: .shortened))")
                print("\nContext:")
                print(briefing.context ?? "No context available")
                print("\nPreparation:")
                print(briefing.preparation)
                print("\n" + String(repeating: "-", count: 60))
            }
        }

        if !calendarBriefing.recommendations.isEmpty {
            print("\n\nRECOMMENDATIONS")
            print("---------------")
            for rec in calendarBriefing.recommendations {
                print("• \(rec)")
            }
        }
    }

    static func printUsage() {
        print("""
        alfred v\(version) — judgement from noise
        crafted by ms foundry

        Usage:
          alfred <command> [options]

        Commands:
          briefing [date]       Generate briefing for specific date
                                 Examples: briefing tomorrow
                                          briefing 2026-01-15
                                          briefing +2  (2 days from now)
                                 Add --notify to send via email/Slack

          messages [platform] [timeframe]
                                 Get messages summary by platform
                                 Platforms: all, imessage, whatsapp, signal
                                 Timeframes: 1h, 24h, 7d
                                 Examples: messages imessage 1h
                                          messages all 24h

          messages whatsapp "Name" [timeframe]
                                 Get focused analysis of specific WhatsApp contact/group
                                 with action items and key quotes
                                 Examples: messages whatsapp "Family Group" 24h
                                          messages whatsapp "John Doe" 7d

          calendar [calendar] [date]
                                 Get calendar briefing for specific date
                                 Calendars: all, primary, work (default: all)
                                 Examples: calendar
                                          calendar tomorrow
                                          calendar primary tomorrow
                                          calendar work 2026-01-15
                                          calendar all +3

          attention             Generate attention defense report (3pm alert)
                                 Add --notify to send via email/Slack

          attention init        Create attention preferences file
          attention report [scope] [period]
                                 Generate attention report
                                 Scopes: both, calendar, messaging (default: both)
                                 Periods:
                                   - Named: today, week, lastweek, nextweek
                                   - Custom: number of days (e.g., 7, 14, 30)
                                   - Lookback: negative days (e.g., -7, -30)
                                 Examples: attention report calendar week
                                          attention report messaging today
                                          attention report calendar 14 (next 14 days)
                                          attention report calendar -30 (last 30 days)

          attention calendar [period]
                                 Calendar-only attention report
                                 Examples: attention calendar week

          attention messaging [period]
                                 Messaging-only attention report
                                 Examples: attention messaging week

          attention plan [days]  Generate attention plan for next N days
                                 Examples: attention plan 7
                                          attention plan 14

          attention priorities   Collect meeting priorities (AI learns from you)

          attention config       Interactive configuration (lookback/lookforward, limits, goals)
                                 View and edit attention preferences interactively

          commitments init      Show setup instructions for Commitments Tracker
                                 Provides database schema and configuration guide
                                 Example: alfred commitments init

          schedule              Run in scheduled mode (auto-generates briefings)
          auth                  Authenticate with Google Calendar

          notion-todos          Process WhatsApp messages to yourself and create Notion todos
          test-notion           Test Notion integration (creates test todo and searches)

          drafts                View message drafts created by agents (review only)
          clear-drafts          Remove all drafts

          agents                View all agents and their status
          agents memory [agent] View what an agent has learned
          agents skills [agent] View an agent's capabilities
          agents forget [agent] "pattern"
                                Remove a learned pattern from agent memory

          teach [agent] "rule"  Teach an agent a new rule
                                Examples: teach communication "Be formal with investors"
                                         teach task "Fridays are for deep work"
                                         teach calendar "Board meetings need 30 min prep"

          digest                Generate daily agent digest
                                Summarizes agent decisions, learnings, and recommendations
                                Sends digest via email if configured
                                Example: alfred digest

        Flags:
          --notify              Send output via configured notification channels (email, Slack, push)

        Quick Start Examples:
          # Daily briefings
          alfred briefing                    # Generate today's briefing
          alfred briefing tomorrow --notify  # Tomorrow's briefing via email
          alfred briefing +3                 # Briefing for 3 days ahead

          # Message analysis
          alfred messages imessage 1h        # Last hour of iMessages
          alfred messages all 24h            # All messages, last 24h
          alfred messages whatsapp "Alex Johnson" 7d  # Specific contact, 7 days

          # Calendar management
          alfred calendar                    # Today's calendar
          alfred calendar tomorrow           # Tomorrow's schedule
          alfred calendar work next week     # Work calendar, next week

          # Attention management
          alfred attention --notify          # 3pm attention defense alert
          alfred attention init              # Setup attention preferences
          alfred attention report calendar week  # Weekly calendar report
          alfred attention plan 7            # Plan next 7 days

          # Commitments tracking
          alfred commitments init            # Setup commitment tracking in Notion

          # Agent drafts
          alfred drafts                      # Review agent-created message drafts
          alfred clear-drafts                # Clear all drafts

          # Agent learning
          alfred agents                      # See all agents status
          alfred agents memory communication # See communication agent's memory
          alfred teach communication "Always CC my assistant on external emails"
          alfred teach task "Deep work before 11am"

        Workflow Examples:
          # Morning routine
          alfred briefing --notify           # Get briefing via email
          alfred calendar                    # Review today's schedule

          # Quick message check
          alfred messages all 1h             # Check last hour
          alfred messages whatsapp "Team" 24h  # Team messages today

          # Weekly planning
          alfred attention plan 7            # Plan next week
          alfred calendar +7                 # See next week's calendar

          # Agent workflow
          alfred briefing                    # Agents analyze & create drafts
          alfred drafts                      # Review suggested responses
          # (Send messages manually based on drafts)

        Server & Installation:
          server                        Run HTTP API server (headless)
          menubar                       Run as menu bar app with 🎩 icon
          install                       Install CLI to ~/.local/bin
          install-app                   Install Alfred.app to /Applications (recommended)

        Configuration:
          Edit ~/.config/alfred/config.json with your credentials
          Run 'alfred attention init' to setup attention preferences
          Run 'alfred commitments init' to setup commitment tracking
        """)
    }

    // MARK: - Server
    static func runServer(_ config: AppConfig, _ orchestrator: BriefingOrchestrator) async {
        guard let apiConfig = config.api else {
            print("❌ API configuration not found in config.json")
            print("Add the following to your config.json:")
            print("""
            "api": {
              "enabled": true,
              "port": 8080,
              "passcode": "your-secure-passcode"
            }
            """)
            return
        }

        guard apiConfig.enabled else {
            print("❌ API is disabled in config.json")
            print("Set 'enabled' to true in the 'api' section")
            return
        }

        print("🚀 Starting Alfred HTTP Server...")
        print("   Port: \(apiConfig.port)")
        print("   Passcode: \(apiConfig.passcode)")
        print("")

        // Get local IP for convenience
        let localIP = getLocalIP()
        if let ip = localIP {
            print("📍 Access the web interface at:")
            print("   Local:  http://localhost:\(apiConfig.port)/?passcode=\(apiConfig.passcode)")
            print("   Network: http://\(ip):\(apiConfig.port)/?passcode=\(apiConfig.passcode)")
        } else {
            print("📍 Access the web interface at:")
            print("   http://localhost:\(apiConfig.port)/?passcode=\(apiConfig.passcode)")
        }
        print("")
        print("Press Ctrl+C to stop the server")
        print("")

        do {
            let alfredService = await MainActor.run {
                AlfredService()
            }
            await alfredService.initialize(config: config, orchestrator: orchestrator)
            let server = HTTPServer(port: apiConfig.port, passcode: apiConfig.passcode, alfredService: alfredService)
            try server.start()

            // The @schedule watcher: the WhatsApp self-chat poll (commands and consent typed to
            // yourself), counterpart replies, and the expiry sweep. It used to hang off the
            // `alfred schedule` timer alone, which this mode never starts — so anything typed into
            // the self-chat was read by nobody.
            ScheduleService.shared.startWatcher()

            // Keep the server running indefinitely
            try await Task.sleep(nanoseconds: UInt64.max)
        } catch {
            print("❌ Failed to start server: \(error)")
        }
    }

    static func runMenuBar(_ config: AppConfig, _ orchestrator: BriefingOrchestrator) async {
        guard let apiConfig = config.api, apiConfig.enabled else {
            print("❌ API not configured. Please add 'api' section to config.json")
            return
        }

        print("")
        print("🎩 Alfred Menu Bar")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("")

        // Initialize Alfred service (no longer needs MainActor)
        let alfredService = AlfredService()
        await alfredService.initialize(config: config, orchestrator: orchestrator)

        // Startup health check — validate service dependencies
        print("🔍 Running startup health check...")
        var healthWarnings: [String] = []

        // Claude API
        if config.ai.anthropicApiKey.isEmpty || config.ai.anthropicApiKey == "YOUR_API_KEY" {
            healthWarnings.append("❌ Claude API key not configured")
        } else {
            print("  ✓ Claude API key configured")
        }

        // Notion
        if config.notion.apiKey.isEmpty || config.notion.apiKey == "YOUR_NOTION_API_KEY" {
            healthWarnings.append("❌ Notion API key not configured")
        } else if config.notion.databaseId.isEmpty {
            healthWarnings.append("⚠️ Notion database ID missing")
        } else {
            print("  ✓ Notion configured")
        }

        // Google Calendar tokens
        for account in config.calendar.google {
            let tokenFilename = "google_tokens_\(account.name).json"
            let possiblePaths = [
                AlfredPaths.config("\(tokenFilename)"),
                (NSString(string: "~/.config/exec-assistant/\(tokenFilename)").expandingTildeInPath)
            ]
            if possiblePaths.contains(where: { FileManager.default.fileExists(atPath: $0) }) {
                print("  ✓ Google Calendar token found (\(account.name))")
            } else {
                healthWarnings.append("⚠️ Google Calendar token missing for '\(account.name)' — calendar will fail until re-authed")
            }
        }

        // iMessage — actually try to open DB (real Full Disk Access test)
        if config.messaging.imessage.enabled {
            let chatDbPath = config.messaging.imessage.expandedPath
            if FileManager.default.fileExists(atPath: chatDbPath) {
                var testDb: OpaquePointer?
                let rc = sqlite3_open_v2(chatDbPath, &testDb, SQLITE_OPEN_READONLY, nil)
                if rc == SQLITE_OK {
                    var stmt: OpaquePointer?
                    let qrc = sqlite3_prepare_v2(testDb, "SELECT COUNT(*) FROM message LIMIT 1", -1, &stmt, nil)
                    if qrc == SQLITE_OK {
                        print("  ✓ iMessage chat.db readable (Full Disk Access OK)")
                    } else {
                        healthWarnings.append("⚠️ iMessage chat.db found but query denied (error \(qrc)) — re-grant Full Disk Access to /Applications/Alfred.app")
                    }
                    sqlite3_finalize(stmt)
                    sqlite3_close(testDb)
                } else {
                    healthWarnings.append("⚠️ iMessage chat.db found but can't open (error \(rc)) — Full Disk Access revoked. Re-grant to /Applications/Alfred.app")
                    sqlite3_close(testDb)
                }
            } else {
                healthWarnings.append("⚠️ iMessage chat.db not found — check Full Disk Access")
            }
        }

        // Contacts (for iMessage name resolution)
        if config.messaging.imessage.enabled {
            let contactStore = CNContactStore()
            let authStatus = CNContactStore.authorizationStatus(for: .contacts)
            switch authStatus {
            case .authorized:
                print("  ✓ Contacts access granted (iMessage name resolution)")
            case .notDetermined:
                // Request access asynchronously — will prompt user
                contactStore.requestAccess(for: .contacts) { granted, _ in
                    if granted {
                        print("  ✓ Contacts access granted (iMessage name resolution)")
                    } else {
                        print("  ⚠️ Contacts access denied — iMessage threads will show phone numbers only")
                    }
                }
            default:
                print("  ⚠️ Contacts access denied — iMessage threads will show phone numbers only")
            }
        }

        // SMTP
        let emailConfig = config.notifications.email
        if emailConfig.enabled && !emailConfig.smtpHost.isEmpty && emailConfig.smtpPort > 0 {
            print("  ✓ Email (SMTP) configured")
        } else if emailConfig.enabled {
            healthWarnings.append("⚠️ Email enabled but SMTP config incomplete")
        }

        if healthWarnings.isEmpty {
            print("✅ All services healthy")
        } else {
            print("⚠️ Health check found \(healthWarnings.count) issue(s):")
            for warning in healthWarnings {
                print("  \(warning)")
            }
        }
        print("")

        // ===============================================
        // EAGER PERMISSION REQUESTS
        // Request all permissions upfront at startup so the user gets prompted once.
        // After a binary re-sign, macOS revokes TCC grants — this ensures we re-request immediately.
        // ===============================================
        print("🔐 Requesting permissions...")

        // 1. Notification permission (for macOS native notifications + menu bar alerts)
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            print("  \(granted ? "✓" : "⚠️") Notification permission \(granted ? "granted" : "denied")")
        } catch {
            print("  ⚠️ Notification permission request failed: \(error)")
        }

        // 2. Contacts permission (for iMessage name resolution)
        if config.messaging.imessage.enabled {
            let contactStatus = CNContactStore.authorizationStatus(for: .contacts)
            if contactStatus == .notDetermined {
                let contactStore = CNContactStore()
                do {
                    let granted = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in
                        contactStore.requestAccess(for: .contacts) { granted, error in
                            if let error = error { cont.resume(throwing: error) }
                            else { cont.resume(returning: granted) }
                        }
                    }
                    print("  \(granted ? "✓" : "⚠️") Contacts permission \(granted ? "granted" : "denied")")
                } catch {
                    print("  ⚠️ Contacts permission request failed: \(error)")
                }
            } else {
                print("  ✓ Contacts permission already \(contactStatus == .authorized ? "granted" : "denied")")
            }
        }

        // 3. Full Disk Access — can't be requested programmatically, but we test it and log clearly
        if config.messaging.imessage.enabled || config.messaging.whatsapp.enabled {
            let chatDbPath = config.messaging.imessage.enabled ? config.messaging.imessage.expandedPath : config.messaging.whatsapp.expandedPath
            var testDb: OpaquePointer?
            let rc = sqlite3_open_v2(chatDbPath, &testDb, SQLITE_OPEN_READONLY, nil)
            if rc == SQLITE_OK {
                var stmt: OpaquePointer?
                let qrc = sqlite3_prepare_v2(testDb, "SELECT 1", -1, &stmt, nil)
                if qrc == SQLITE_OK {
                    print("  ✓ Full Disk Access verified")
                } else {
                    print("  ❌ Full Disk Access DENIED — grant in System Settings → Privacy & Security → Full Disk Access → Alfred.app")
                }
                sqlite3_finalize(stmt)
                sqlite3_close(testDb)
            } else {
                print("  ❌ Full Disk Access DENIED — grant in System Settings → Privacy & Security → Full Disk Access → Alfred.app")
                sqlite3_close(testDb)
            }
        }

        print("")

        // Auto-initialize core databases on startup (ensures they exist before any scan or API call)
        let _ = CommitmentScanTracker.shared   // Creates ~/.alfred/commitment_scan.db if missing
        let _ = WorkflowLearningService.shared // Creates ~/.alfred/workflow_learning.db if missing
        print("✅ Core databases initialized")
        print("")

        // Load Playbook from Notion (if configured)
        // This runs in background and rate-limits itself
        Task {
            do {
                try await PlaybookService.shared.loadFromNotion()
            } catch {
                print("⚠️ Could not load Playbook from Notion: \(error.localizedDescription)")
            }
        }

        // Load Coaching Context from Notion (if configured)
        Task {
            do {
                try await CoachingNotionSyncService.shared.loadFromNotion()
            } catch {
                print("⚠️ Could not load Coaching Context from Notion: \(error.localizedDescription)")
            }
        }

        // Setup NSApplication for menu bar (must be on main thread)
        await MainActor.run {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)  // Hide from dock

            // Create and setup menu bar controller on main thread
            // Store in a static var to prevent deallocation
            // Pass orchestrator for scheduled tasks (briefing, attention check emails)
            AlfredApp.menuBarController = MenuBarController(config: config, alfredService: alfredService, orchestrator: orchestrator)
            AlfredApp.menuBarController?.setup()
        }

        print("✅ Menu bar active - look for the 🎩 hat icon")
        print("   Click it to control the server")
        print("")

        // Start NSApplication on the main thread — this blocks forever and drives the menu bar.
        // The HTTP server runs on its own threads and doesn't need MainActor.
        // We use withCheckedContinuation so the async context stays alive while NSApp.run() blocks.
        //
        // It must NOT be started from inside a DispatchQueue.main.async block. The main dispatch
        // queue is serial, so a block that never returns stops every later block from running, and
        // every `await MainActor.run` from a background task then suspends forever. That is not
        // hypothetical: it silently ate 143 task-lifecycle scans (143 started, 0 finished, 0 failed)
        // and kept the Notion to-do mirror from ever running a single cycle. A CFRunLoopPerformBlock
        // callout is driven by the run loop itself rather than by the main queue's drain, so the
        // queue stays free to deliver MainActor work while NSApp.run() spins its nested loop.
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                NSApplication.shared.run()
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    // MARK: - Setup Mode (FTUE)

    /// Runs Alfred in setup-only mode: HTTP server + auto-open browser to FTUE wizard.
    /// No orchestrator, no scheduler, no coaching — just the setup APIs.
    static func runSetupMode(_ config: AppConfig) async {
        print("")
        print("🧙 Alfred First-Time Setup")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("")

        let port = config.api?.port ?? 8080
        let passcode = config.api?.passcode ?? "setup"

        // Start a minimal Alfred service (no orchestrator)
        let alfredService = AlfredService()

        do {
            let server = HTTPServer(port: port, passcode: passcode, alfredService: alfredService)
            try server.start()

            print("🌐 Setup wizard running at:")
            print("   http://localhost:\(port)/?passcode=\(passcode)")
            print("")
            print("Opening browser...")
            print("")

            // Wait for server to actually respond before opening browser
            let serverURL = URL(string: "http://localhost:\(port)/api/health")!
            var serverReady = false
            for attempt in 1...10 {
                try await Task.sleep(nanoseconds: 500_000_000)
                var request = URLRequest(url: serverURL)
                request.timeoutInterval = 2
                if let (_, response) = try? await URLSession.shared.data(for: request),
                   let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    serverReady = true
                    break
                }
                print("⏳ Waiting for server... (attempt \(attempt)/10)")
            }

            if serverReady {
                let url = URL(string: "http://localhost:\(port)/?passcode=\(passcode)")!
                NSWorkspace.shared.open(url)
                print("🌐 Browser opened to setup wizard")
            } else {
                print("⚠️ Server didn't respond after 5s — open manually: http://localhost:\(port)/?passcode=\(passcode)")
            }

            // Keep alive — use continuation so async context never returns
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in
                // Never resumed — process stays alive until killed
            }
        } catch {
            print("❌ Failed to start setup server: \(error)")
        }
    }

    /// Open the web UI in the default browser (used when another instance is already running).
    static func openWebUI() {
        if let config = AppConfig.load(),
           let apiConfig = config.api {
            let port = apiConfig.port
            let passcode = apiConfig.passcode
            let url = URL(string: "http://localhost:\(port)/?passcode=\(passcode)")!
            NSWorkspace.shared.open(url)
        } else {
            let url = URL(string: "http://localhost:8080/")!
            NSWorkspace.shared.open(url)
        }
    }

    /// Install LaunchAgent plist if it doesn't exist yet (for DMG installs).
    /// Creates ~/Library/LaunchAgents/com.msfoundry.alfred.plist from a template.
    static func installLaunchAgentIfNeeded() {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        let plistPath = "\(homeDir)/Library/LaunchAgents/com.msfoundry.alfred.plist"

        // Always write the plist to self-heal if config drifts (e.g. KeepAlive changed manually)
        let launchAgentsDir = "\(homeDir)/Library/LaunchAgents"
        try? FileManager.default.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)

        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>com.msfoundry.alfred</string>
            <key>ProgramArguments</key>
            <array>
                <string>/Applications/Alfred.app/Contents/MacOS/Alfred</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>
            <key>StandardOutPath</key>
            <string>\(homeDir)/.alfred/alfred.log</string>
            <key>StandardErrorPath</key>
            <string>\(homeDir)/.alfred/alfred.log</string>
            <key>WorkingDirectory</key>
            <string>\(homeDir)</string>
            <key>EnvironmentVariables</key>
            <dict>
                <key>PATH</key>
                <string>/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
            </dict>
        </dict>
        </plist>
        """

        do {
            // Ensure ~/.alfred/ exists for log file
            try FileManager.default.createDirectory(
                atPath: AlfredPaths.dataDir,
                withIntermediateDirectories: true
            )
            try plistContent.write(toFile: plistPath, atomically: true, encoding: .utf8)
            print("✅ LaunchAgent installed at \(plistPath)")
            print("   Activates on next login (current process is already running)")
        } catch {
            print("⚠️ Could not install LaunchAgent: \(error)")
        }
    }

    static func runInstall() {
        print("")
        print("🎩 Installing Alfred")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("")

        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        let installPath = "\(homeDir)/.local/bin/alfred"
        let launchAgentPath = "\(homeDir)/Library/LaunchAgents/com.msfoundry.alfred.plist"

        // Create ~/.local/bin if needed
        let binDir = "\(homeDir)/.local/bin"
        if !FileManager.default.fileExists(atPath: binDir) {
            do {
                try FileManager.default.createDirectory(atPath: binDir, withIntermediateDirectories: true)
                print("✅ Created \(binDir)")
            } catch {
                print("❌ Failed to create \(binDir): \(error)")
                return
            }
        }

        // Get path to current executable
        let currentExePath = CommandLine.arguments[0]
        let resolvedPath: String
        if currentExePath.hasPrefix("/") {
            resolvedPath = currentExePath
        } else {
            resolvedPath = FileManager.default.currentDirectoryPath + "/" + currentExePath
        }

        // Stop existing menubar if running
        print("⏹  Stopping existing Alfred menubar...")
        let stopTask = Process()
        stopTask.launchPath = "/bin/launchctl"
        stopTask.arguments = ["unload", launchAgentPath]
        try? stopTask.run()
        stopTask.waitUntilExit()

        // Also kill any running processes
        let killTask = Process()
        killTask.launchPath = "/usr/bin/pkill"
        killTask.arguments = ["-9", "-f", "alfred menubar"]
        try? killTask.run()
        killTask.waitUntilExit()

        sleep(1)

        // Copy binary
        print("📦 Copying binary to \(installPath)...")
        do {
            if FileManager.default.fileExists(atPath: installPath) {
                try FileManager.default.removeItem(atPath: installPath)
            }
            try FileManager.default.copyItem(atPath: resolvedPath, toPath: installPath)
            print("✅ Binary installed")
        } catch {
            print("❌ Failed to copy binary: \(error)")
            return
        }

        // Start menubar
        print("▶️  Starting Alfred menubar...")
        let startTask = Process()
        startTask.launchPath = "/bin/launchctl"
        startTask.arguments = ["load", launchAgentPath]
        try? startTask.run()
        startTask.waitUntilExit()

        print("")
        print("✅ Alfred installed and running!")
        print("   Binary: \(installPath)")
        print("   Launch Agent: \(launchAgentPath)")
        print("")
        print("   Alfred will auto-start on login.")
        print("   Run 'alfred install' again after rebuilding to update.")
        print("")
    }

    static func runInstallApp() {
        print("")
        print("🎩 Installing Alfred.app")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("")

        let fileManager = FileManager.default
        let homeDir = fileManager.homeDirectoryForCurrentUser.path

        // Paths
        let appBundlePath = "/Applications/Alfred.app"
        let launchAgentPath = "\(homeDir)/Library/LaunchAgents/com.msfoundry.alfred.plist"
        let launchAgentsDir = "\(homeDir)/Library/LaunchAgents"

        // Get the source directory (where we're running from)
        let currentExePath = CommandLine.arguments[0]
        var sourceDir: String
        if currentExePath.hasPrefix("/") {
            sourceDir = (currentExePath as NSString).deletingLastPathComponent
        } else {
            sourceDir = fileManager.currentDirectoryPath + "/" + (currentExePath as NSString).deletingLastPathComponent
        }

        // Find the Alfred.app in the source directory (go up to project root)
        var projectRoot = sourceDir
        // If we're in .build/debug, go up
        if projectRoot.contains(".build") {
            while !fileManager.fileExists(atPath: projectRoot + "/Alfred.app") && projectRoot != "/" {
                projectRoot = (projectRoot as NSString).deletingLastPathComponent
            }
        }

        let sourceAppPath = projectRoot + "/Alfred.app"

        // Check if source app bundle exists
        guard fileManager.fileExists(atPath: sourceAppPath) else {
            print("❌ Alfred.app not found at \(sourceAppPath)")
            print("   Make sure you're running from the project directory")
            print("")
            return
        }

        // Step 1: Stop any existing Alfred
        print("⏹  Stopping existing Alfred...")
        let stopTask = Process()
        stopTask.launchPath = "/usr/bin/pkill"
        stopTask.arguments = ["-9", "-f", "Alfred.app"]
        try? stopTask.run()
        stopTask.waitUntilExit()

        // Also stop via launchctl if running as agent
        let unloadTask = Process()
        unloadTask.launchPath = "/bin/launchctl"
        unloadTask.arguments = ["unload", launchAgentPath]
        try? unloadTask.run()
        unloadTask.waitUntilExit()

        sleep(1)

        // Step 2: Build release binary
        print("🔨 Building release binary...")
        let buildTask = Process()
        buildTask.launchPath = "/usr/bin/swift"
        buildTask.arguments = ["build", "-c", "release"]
        buildTask.currentDirectoryURL = URL(fileURLWithPath: projectRoot)

        let buildPipe = Pipe()
        buildTask.standardOutput = buildPipe
        buildTask.standardError = buildPipe

        do {
            try buildTask.run()
            buildTask.waitUntilExit()

            if buildTask.terminationStatus != 0 {
                let output = String(data: buildPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                print("❌ Build failed:")
                print(output)
                return
            }
            print("✅ Build successful")
        } catch {
            print("❌ Failed to run build: \(error)")
            return
        }

        // Step 3: Copy binary to app bundle
        print("📦 Updating app bundle...")
        let releaseBinaryPath = projectRoot + "/.build/release/alfred"
        let appBinaryPath = sourceAppPath + "/Contents/MacOS/Alfred"

        do {
            // Create MacOS directory if needed
            let macOSDir = sourceAppPath + "/Contents/MacOS"
            if !fileManager.fileExists(atPath: macOSDir) {
                try fileManager.createDirectory(atPath: macOSDir, withIntermediateDirectories: true)
            }

            // Remove old binary and copy new one
            if fileManager.fileExists(atPath: appBinaryPath) {
                try fileManager.removeItem(atPath: appBinaryPath)
            }
            try fileManager.copyItem(atPath: releaseBinaryPath, toPath: appBinaryPath)

            // Make executable
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appBinaryPath)
            print("✅ Binary copied to app bundle")
        } catch {
            print("❌ Failed to copy binary: \(error)")
            return
        }

        // Step 4: Remove existing app from /Applications
        print("📦 Installing to /Applications...")
        if fileManager.fileExists(atPath: appBundlePath) {
            do {
                try fileManager.removeItem(atPath: appBundlePath)
            } catch {
                print("❌ Failed to remove existing app (try running with sudo or remove manually): \(error)")
                return
            }
        }

        // Step 5: Copy app bundle to /Applications
        do {
            try fileManager.copyItem(atPath: sourceAppPath, toPath: appBundlePath)
            print("✅ Installed to \(appBundlePath)")
        } catch {
            print("❌ Failed to install app: \(error)")
            print("   Try: sudo cp -R \"\(sourceAppPath)\" /Applications/")
            return
        }

        // Step 5.5: Re-sign with stable identifier (preserves Full Disk Access permissions)
        print("🔏 Signing app with stable identifier...")
        let codesignTask = Process()
        codesignTask.launchPath = "/usr/bin/codesign"
        codesignTask.arguments = ["--force", "--sign", "-", "--identifier", "com.msfoundry.alfred", appBundlePath]

        let codesignPipe = Pipe()
        codesignTask.standardOutput = codesignPipe
        codesignTask.standardError = codesignPipe

        do {
            try codesignTask.run()
            codesignTask.waitUntilExit()

            if codesignTask.terminationStatus == 0 {
                print("✅ App signed with identifier: com.msfoundry.alfred")
            } else {
                let output = String(data: codesignPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                print("⚠️  Codesign warning: \(output)")
            }
        } catch {
            print("⚠️  Could not sign app: \(error) (continuing anyway)")
        }

        // Step 6: Create LaunchAgent for auto-start
        print("🚀 Setting up auto-start...")
        if !fileManager.fileExists(atPath: launchAgentsDir) {
            try? fileManager.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
        }

        let launchAgentContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>com.msfoundry.alfred</string>

            <key>ProgramArguments</key>
            <array>
                <string>/Applications/Alfred.app/Contents/MacOS/Alfred</string>
                <string>menubar</string>
            </array>

            <key>RunAtLoad</key>
            <true/>

            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>

            <key>StandardOutPath</key>
            <string>\(homeDir)/.alfred/alfred.log</string>

            <key>StandardErrorPath</key>
            <string>\(homeDir)/.alfred/alfred.log</string>

            <key>EnvironmentVariables</key>
            <dict>
                <key>PATH</key>
                <string>/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
            </dict>
        </dict>
        </plist>
        """

        do {
            try launchAgentContent.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
            print("✅ Launch agent created")
        } catch {
            print("⚠️  Failed to create launch agent: \(error)")
        }

        // Step 7: Load the launch agent
        let loadTask = Process()
        loadTask.launchPath = "/bin/launchctl"
        loadTask.arguments = ["load", launchAgentPath]
        try? loadTask.run()
        loadTask.waitUntilExit()

        // Step 8: Launch the app
        print("▶️  Starting Alfred.app...")
        sleep(1)

        let openTask = Process()
        openTask.launchPath = "/usr/bin/open"
        openTask.arguments = [appBundlePath]
        try? openTask.run()
        openTask.waitUntilExit()

        print("")
        print("╔═══════════════════════════════════════════════════════════════╗")
        print("║  ✅ Alfred.app installed successfully!                        ║")
        print("╠═══════════════════════════════════════════════════════════════╣")
        print("║                                                               ║")
        print("║  📍 Location:     /Applications/Alfred.app                    ║")
        print("║  🎩 Menu Bar:     Look for the hat icon                       ║")
        print("║  🔄 Auto-Start:   Enabled (runs on login)                     ║")
        print("║                                                               ║")
        print("║  To update after changes:                                     ║")
        print("║    alfred install-app                                         ║")
        print("║                                                               ║")
        print("╚═══════════════════════════════════════════════════════════════╝")
        print("")
    }

    static func getLocalIP() -> String? {
        // Simple approach: use ifconfig command
        let task = Process()
        task.launchPath = "/sbin/ifconfig"
        let pipe = Pipe()
        task.standardOutput = pipe

        do {
            try task.run()
            task.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let output = String(data: data, encoding: .utf8) {
                // Find first "inet " line that's not 127.0.0.1
                let lines = output.components(separatedBy: "\n")
                for line in lines {
                    if line.contains("inet ") && !line.contains("127.0.0.1") {
                        let components = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
                        if let index = components.firstIndex(of: "inet"), index + 1 < components.count {
                            return components[index + 1]
                        }
                    }
                }
            }
        } catch {
            return nil
        }

        return nil
    }
}

class Scheduler {
    private let initialConfig: AppConfig
    private let orchestrator: BriefingOrchestrator
    private var timer: Timer?

    // Track last run dates to prevent double-runs and catch missed schedules
    private var lastBriefingDate: String?
    private var lastAttentionDate: String?
    private let stateFilePath: URL

    // Locks to prevent parallel briefing/alert execution
    private var isBriefingInProgress = false
    private var isAttentionInProgress = false

    // Date formatters
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    init(config: AppConfig, orchestrator: BriefingOrchestrator) {
        self.initialConfig = config
        self.orchestrator = orchestrator

        // State file tracks last run times
        let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/alfred")
        self.stateFilePath = configDir.appendingPathComponent("scheduler_state.json")

        // Load previous state
        loadState()
    }

    private func log(_ message: String) {
        let timestamp = timestampFormatter.string(from: Date())
        print("[\(timestamp)] \(message)")
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateFilePath),
              let state = try? JSONDecoder().decode(SchedulerState.self, from: data) else {
            return
        }
        lastBriefingDate = state.lastBriefingDate
        lastAttentionDate = state.lastAttentionDate
        log("Loaded scheduler state: briefing=\(state.lastBriefingDate ?? "never"), attention=\(state.lastAttentionDate ?? "never")")
    }

    private func saveState() {
        let state = SchedulerState(lastBriefingDate: lastBriefingDate, lastAttentionDate: lastAttentionDate)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateFilePath)
        }
    }

    /// Re-reads config from disk for hot-reload. Falls back to initial config.
    private func currentConfig() -> AppConfig {
        return AppConfig.load() ?? initialConfig
    }

    func start() async {
        let config = currentConfig()
        log("📅 Scheduler started")
        log("   Briefing: \(config.app.briefingTime)")
        log("   Attention: \(config.app.attentionAlertTime)")
        if let scheduled = config.scheduled {
            log("   Email to: \(scheduled.emailTo)")
            log("   Briefing enabled: \(scheduled.briefingEnabled), Attention enabled: \(scheduled.attentionEnabled)")
        }

        // Check immediately on startup for any missed tasks
        await checkForMissedTasks()

        // Pre-warm caches on startup so the UI is ready
        await prewarmCaches()

        // @schedule watcher: the self-chat poll, counterpart replies, expiry sweep. Guarded, so it
        // runs once however many entry points ask for it.
        ScheduleService.shared.startWatcher()

        // Check every minute if it's time to run tasks
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task {
                await self?.checkAndRunTasks()
            }
        }
        self.timer = timer

        // Keep the app running
        RunLoop.main.run()
    }

    /// Check if we missed any scheduled tasks (e.g., app was down at scheduled time)
    private func checkForMissedTasks() async {
        let config = currentConfig()
        let scheduled = config.scheduled
        let now = Date()
        let today = dateFormatter.string(from: now)
        let currentTime = timeFormatter.string(from: now)

        log("Checking for missed tasks on startup...")

        let emailTo = scheduled?.emailTo.isEmpty == false ? scheduled?.emailTo : nil

        // Check if briefing was missed today
        let briefingEnabled = scheduled?.briefingEnabled ?? true
        if briefingEnabled && lastBriefingDate != today {
            // Parse scheduled time
            if let scheduledTime = parseTime(config.app.briefingTime),
               let currentTimeDate = parseTime(currentTime) {
                // If current time is after scheduled time but within 3 hour window, run it now
                let timeDiff = currentTimeDate.timeIntervalSince(scheduledTime)
                if timeDiff > 0 && timeDiff < 3 * 3600 {
                    log("⚠️ Briefing was scheduled for \(config.app.briefingTime) but missed. Running now...")
                    await runBriefing(emailTo: emailTo, today: today)
                } else if timeDiff > 0 {
                    log("ℹ️ Briefing time passed more than 3 hours ago, skipping catch-up")
                } else {
                    log("ℹ️ Briefing scheduled for \(config.app.briefingTime), will run at that time")
                }
            }
        }

        // Check if attention alert was missed today
        let attentionEnabled = scheduled?.attentionEnabled ?? true
        if attentionEnabled && lastAttentionDate != today {
            if let scheduledTime = parseTime(config.app.attentionAlertTime),
               let currentTimeDate = parseTime(currentTime) {
                let timeDiff = currentTimeDate.timeIntervalSince(scheduledTime)
                if timeDiff > 0 && timeDiff < 3 * 3600 {
                    log("⚠️ Attention alert was scheduled for \(config.app.attentionAlertTime) but missed. Running now...")
                    await runAttentionAlert(emailTo: emailTo, today: today)
                } else if timeDiff > 0 {
                    log("ℹ️ Attention time passed more than 3 hours ago, skipping catch-up")
                } else {
                    log("ℹ️ Attention alert scheduled for \(config.app.attentionAlertTime), will run at that time")
                }
            }
        }
    }

    private func parseTime(_ timeStr: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.date(from: timeStr)
    }

    private func checkAndRunTasks() async {
        let config = currentConfig()
        let scheduled = config.scheduled

        let now = Date()
        let today = dateFormatter.string(from: now)
        let currentTime = timeFormatter.string(from: now)

        let emailTo = scheduled?.emailTo.isEmpty == false ? scheduled?.emailTo : nil

        // Briefing: runs at configured time, only if enabled AND not already run today
        let briefingEnabled = scheduled?.briefingEnabled ?? true
        if briefingEnabled && currentTime == config.app.briefingTime && lastBriefingDate != today {
            await runBriefing(emailTo: emailTo, today: today)
        }

        // Attention check: runs at configured time, only if enabled AND not already run today
        let attentionEnabled = scheduled?.attentionEnabled ?? true
        if attentionEnabled && currentTime == config.app.attentionAlertTime && lastAttentionDate != today {
            await runAttentionAlert(emailTo: emailTo, today: today)
        }

        // Commitment reminders: check at briefing time and 3 PM
        let reminderTimes = [config.app.briefingTime, "15:00"]
        if reminderTimes.contains(currentTime) {
            await checkCommitmentReminders(config: config)
        }
    }

    private func runBriefing(emailTo: String?, today: String) async {
        guard !isBriefingInProgress else {
            log("⚠️ Briefing already in progress, skipping")
            return
        }
        isBriefingInProgress = true
        defer { isBriefingInProgress = false }

        log("🚀 Running morning briefing...")
        do {
            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date())!
            _ = try await orchestrator.generateBriefing(for: tomorrow, sendNotifications: true, toAddress: emailTo)
            lastBriefingDate = today
            saveState()
            log("✅ Morning briefing sent successfully")
            // Pre-warm caches after briefing so the UI is instant when the user opens it
            await prewarmCaches()
        } catch let error as NotificationError {
            // Briefing was generated but notification failed — still mark as done to avoid duplicate retries
            lastBriefingDate = today
            saveState()
            log("⚠️ Briefing generated but notification failed: \(error). View in app.")
            await prewarmCaches()
        } catch {
            log("❌ Error generating briefing: \(error)")
        }
    }

    private func runAttentionAlert(emailTo: String?, today: String) async {
        guard !isAttentionInProgress else {
            log("⚠️ Attention alert already in progress, skipping")
            return
        }
        isAttentionInProgress = true
        defer { isAttentionInProgress = false }

        log("🚀 Running attention defense alert...")
        do {
            _ = try await orchestrator.generateAttentionDefenseAlert(sendNotifications: true, toAddress: emailTo)
            lastAttentionDate = today
            saveState()
            log("✅ Attention defense alert sent successfully")
            // Pre-warm caches after attention alert
            await prewarmCaches()
        } catch let error as NotificationError {
            // Alert was generated but notification failed — still mark as done
            lastAttentionDate = today
            saveState()
            log("⚠️ Attention alert generated but notification failed: \(error). View in app.")
            await prewarmCaches()
        } catch {
            log("❌ Error generating alert: \(error)")
        }
    }

    /// Pre-warm expensive caches so the UI feels instant after scheduled tasks run
    private func prewarmCaches() async {
        let config = currentConfig()
        let port = config.api?.port ?? 8080
        let pc = config.api?.passcode ?? "changeme"
        let base = "http://localhost:\(port)"

        log("🔥 Pre-warming caches (parallel)...")

        // Fire ALL cache warms in parallel — don't let slow ones block fast ones
        await withTaskGroup(of: Void.self) { group in
            // Pulse: 5 internal calls (Notion + Calendar), ~13s cold, 10min cache
            group.addTask {
                if let url = URL(string: "\(base)/api/home/pulse?passcode=\(pc)") {
                    _ = try? await URLSession.shared.data(from: url)
                }
            }
            // Coaching cards: Claude API, ~30s cold, 2h cache
            group.addTask {
                if let url = URL(string: "\(base)/api/coaching/cards?passcode=\(pc)") {
                    _ = try? await URLSession.shared.data(from: url)
                }
            }
            // Coaching opener: LLM call, ~5s cold, 1h cache
            group.addTask {
                if let url = URL(string: "\(base)/api/coaching/opener?passcode=\(pc)") {
                    _ = try? await URLSession.shared.data(from: url)
                }
            }
            // Next meeting brief: conditional, ~0.6s cold
            group.addTask {
                if let url = URL(string: "\(base)/api/home/next-meeting-brief?passcode=\(pc)") {
                    _ = try? await URLSession.shared.data(from: url)
                }
            }
        }

        log("✅ Cache pre-warming complete")
    }

    /// Check for commitments that are due soon or overdue and send reminders
    private func checkCommitmentReminders(config: AppConfig) async {
        guard config.commitments?.enabled == true else {
            return
        }

        log("Checking commitment reminders...")

        do {
            // Fetch all active commitments from Notion
            let notionService = NotionService(config: config.notion)

            // Use the tasks database ID from config or the default notion database
            let dbId = config.notion.tasksDatabaseId ?? config.notion.databaseId
            notionService.setTasksDatabaseId(dbId)

            let tasks = try await notionService.queryActiveTasks(type: .commitment)

            // Filter for due soon (within 24 hours) or overdue
            let now = Date()
            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now)!

            var dueSoonCount = 0
            var overdueCount = 0
            var dueSoonTitles: [String] = []
            var overdueTitles: [String] = []

            for task in tasks {
                guard let dueDate = task.dueDate else { continue }

                if dueDate < now {
                    // Overdue
                    overdueCount += 1
                    overdueTitles.append(task.title)
                } else if dueDate <= tomorrow {
                    // Due within 24 hours
                    dueSoonCount += 1
                    dueSoonTitles.append(task.title)
                }
            }

            // What you owe in groups rides along: a promise made in a group has no due date to
            // trip the checks above, and that is exactly how those were being forgotten.
            let groupLine = GroupService.reminderLine()

            // Send push notification if there are reminders
            if overdueCount > 0 || dueSoonCount > 0 || groupLine != nil {
                var message = ""
                if overdueCount > 0 {
                    message += "⚠️ \(overdueCount) overdue"
                    if overdueCount <= 2 {
                        message += ": \(overdueTitles.prefix(2).joined(separator: ", "))"
                    }
                }
                if dueSoonCount > 0 {
                    if !message.isEmpty { message += " | " }
                    message += "📅 \(dueSoonCount) due soon"
                    if dueSoonCount <= 2 {
                        message += ": \(dueSoonTitles.prefix(2).joined(separator: ", "))"
                    }
                }
                if let g = groupLine {
                    if !message.isEmpty { message += " | " }
                    message += g
                }

                await sendCommitmentReminderNotification(
                    title: "Commitment Reminder",
                    body: message
                )
                log("✅ Sent commitment reminder: \(message)")
            } else {
                log("ℹ️ No commitment reminders needed")
            }
        } catch {
            log("❌ Error checking commitment reminders: \(error)")
        }
    }

    /// Send a push notification for commitment reminders
    private func sendCommitmentReminderNotification(title: String, body: String) async {
        // Use terminal-notifier if available, otherwise just log
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "display notification \"\(body.replacingOccurrences(of: "\"", with: "\\\""))\" with title \"\(title.replacingOccurrences(of: "\"", with: "\\\""))\""
        ]

        do {
            try process.run()
            process.waitUntilExit()
            print("✅ Sent notification: \(title)")
        } catch {
            print("Failed to send notification: \(error)")
            print("Commitment reminder: \(title) - \(body)")
        }
    }
}

/// Persisted state for the scheduler to track last run times
struct SchedulerState: Codable {
    var lastBriefingDate: String?
    var lastAttentionDate: String?
}

// MARK: - Commitments Commands

func runCommitmentsInit(_ orchestrator: BriefingOrchestrator) async {
    print("\n🔧 COMMITMENTS TRACKER SETUP\n")

    print("To use the Commitments Tracker, you need to create a database in Notion first.")
    print("This allows you to choose where to place it in your workspace.\n")

    print("📋 REQUIRED PROPERTIES FOR YOUR DATABASE:\n")
    print("Create a new database in Notion with these properties:\n")

    print("1. Title (title) - The commitment description")
    print("2. Type (select) - Options: 'I Owe', 'They Owe Me'")
    print("3. Status (status) - Notion's built-in status property")
    print("4. Commitment Text (rich text) - Full commitment text")
    print("5. Committed By (rich text) - Who made the commitment")
    print("6. Committed To (rich text) - Who receives the commitment")
    print("7. Source Platform (select) - Options: 'iMessage', 'WhatsApp', 'Meeting', 'Email', 'Signal'")
    print("8. Source Thread (rich text) - Thread/conversation name")
    print("9. Due Date (date) - When it's due")
    print("10. Priority (select) - Options: 'Critical', 'High', 'Medium', 'Low'")
    print("11. Original Context (rich text) - Original message context")
    print("12. Follow-up Scheduled (date) - When to follow up")
    print("13. Unique Hash (rich text) - Unique identifier for deduplication")
    print("14. Created Date (created time) - Notion's built-in property")
    print("15. Last Updated (last edited time) - Notion's built-in property\n")

    print("📝 QUICK SETUP STEPS:\n")
    print("1. Create a new database in Notion (anywhere you like)")
    print("2. Add all the properties listed above")
    print("3. Copy the database ID from the URL (the part after the page name)")
    print("   Example: https://notion.so/Your-Database-abc123def456abc123def456abc12345")
    print("            Database ID: abc123def456abc123def456abc12345")
    print("4. Add this to your ~/.config/alfred/config.json:\n")

    print("""
    "commitments": {
      "enabled": true,
      "notion_database_id": "YOUR_DATABASE_ID_HERE",
      "auto_scan_on_briefing": true,
      "auto_scan_contacts": ["Contact Name 1", "Contact Name 2"],
      "default_lookback_days": 14,
      "priority_keywords": {
        "critical": ["urgent", "asap", "critical", "immediately"],
        "high": ["important", "soon", "this week"],
        "medium": ["need to", "should"],
        "low": ["sometime", "eventually"]
      },
      "notification_preferences": {
        "notify_on_overdue": true,
        "notify_before_deadline_hours": 24
      }
    }
    """)

    print("\n💡 TIP: You can use Notion's 'Duplicate' feature to copy database templates if needed.")
    print("\n✅ Once configured, use 'alfred commitments scan' to start tracking commitments!")
}

func printCommitmentsUsage() {
    print("""

    📋 COMMITMENTS TRACKER COMMANDS:

    alfred commitments init
        Initialize commitments tracker and show setup instructions

    alfred commitments scan [contact_name] [lookback_period]
        Scan messages for commitments
        - contact_name: Name of the contact (optional, scans all if not provided)
        - lookback_period: Days to look back - supports "14" or "14d" (default: from config)
        Examples:
          alfred commitments scan "Alex Johnson" 14d
          alfred commitments scan "Sarah Chen" 14d
          alfred commitments scan "Jordan Lee" 7
          alfred commitments scan 7d (scans all auto_scan_contacts)

    alfred commitments list [type]
        List all commitments
        - type: Optional filter - "i_owe" or "they_owe"
        Examples:
          alfred commitments list
          alfred commitments list i_owe

    alfred commitments overdue
        Show all overdue commitments

    """)
}

/// Parse days argument supporting both "14" and "14d" formats
func parseDaysArgument(_ arg: String) -> Int? {
    // Try parsing as plain integer first
    if let days = Int(arg) {
        return days
    }

    // Try parsing with "d" suffix (e.g., "14d")
    if arg.hasSuffix("d") || arg.hasSuffix("D") {
        let numericPart = arg.dropLast()
        if let days = Int(numericPart) {
            return days
        }
    }

    return nil
}

func runCommitmentsScan(_ orchestrator: BriefingOrchestrator, args: [String]) async {
    print("\n🔍 SCANNING FOR COMMITMENTS\n")

    guard let config = orchestrator.config.commitments, config.enabled else {
        print("❌ Commitments feature is not enabled in config")
        return
    }

    // Use unified Tasks database
    guard orchestrator.notionServicePublic.tasksDatabaseId != nil else {
        print("❌ Tasks database ID not configured")
        print("Set notion.tasks_database_id in your config.json")
        return
    }

    // Parse arguments
    var contactName: String?
    var lookbackDays = config.defaultLookbackDays

    if args.count >= 2 {
        // alfred commitments scan "Contact Name" 14d
        contactName = args[0]
        if let days = parseDaysArgument(args[1]) {
            lookbackDays = days
        }
    } else if args.count == 1 {
        // Check if single arg is a number (days) or contact name
        if let days = parseDaysArgument(args[0]) {
            lookbackDays = days
        } else {
            contactName = args[0]
        }
    }

    // Determine which contacts to scan
    let contactsToScan: [String]
    if let contact = contactName {
        contactsToScan = [contact]
        print("📱 Scanning messages with: \(contact)")
    } else {
        contactsToScan = config.autoScanContacts
        print("📱 Scanning messages with: \(contactsToScan.joined(separator: ", "))")
    }

    print("📅 Looking back: \(lookbackDays) days\n")

    let startDate = Calendar.current.date(byAdding: .day, value: -lookbackDays, to: Date()) ?? Date()

    // Collect all extracted items for review
    var allExtractedItems: [ExtractedItem] = []
    var duplicateHashes: Set<String> = []

    for contact in contactsToScan {
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("👤 Scanning: \(contact)")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

        // Fetch messages from all platforms
        print("  ↳ Fetching messages from all platforms...")
        do {
            let allMessages = try await orchestrator.fetchMessagesForContact(contact, since: startDate)

            if allMessages.isEmpty {
                print("\n  ℹ️  No messages found for \(contact)\n")
                continue
            }

            // Count by platform
            let whatsappCount = allMessages.filter { $0.platform == .whatsapp }.count
            let imessageCount = allMessages.filter { $0.platform == .imessage }.count

            print("  ✓ Found \(allMessages.count) message(s)")
            if whatsappCount > 0 {
                print("    • WhatsApp: \(whatsappCount)")
            }
            if imessageCount > 0 {
                print("    • iMessage: \(imessageCount)")
            }

            print("\n  🤖 Analyzing with AI...\n")

            // Group messages by thread and analyze
            let groupedByThread = Dictionary(grouping: allMessages) { $0.threadName }

            for (threadName, threadMessages) in groupedByThread {
                guard let firstMessage = threadMessages.first else { continue }
                let platform = firstMessage.platform
                let threadId = firstMessage.threadId
                let messages = threadMessages.map { $0.message }

                do {
                    let extraction = try await orchestrator.commitmentAnalyzer.analyzeMessages(
                        messages,
                        platform: platform,
                        threadName: threadName,
                        threadId: threadId
                    )

                    if extraction.commitments.isEmpty {
                        print("  ℹ️  No commitments found in: \(threadName)")
                    } else {
                        print("  ✓ Found \(extraction.commitments.count) commitment(s) in: \(threadName)")

                        // Check for duplicates and collect non-duplicates for review
                        for commitment in extraction.commitments {
                            // Check if commitment already exists in unified Tasks database
                            let existingCommitment = try? await orchestrator.notionServicePublic.findCommitmentByHashInTasks(
                                commitment.uniqueHash
                            )

                            if existingCommitment != nil {
                                duplicateHashes.insert(commitment.uniqueHash)
                                print("    ⊘ Already exists: \(commitment.title)")
                            } else {
                                // Convert to ExtractedItem for review
                                let item = ExtractedItem.fromCommitment(commitment)
                                allExtractedItems.append(item)
                                print("    📝 Queued for review: \(commitment.title)")
                            }
                        }
                    }
                } catch {
                    print("  ✗ Analysis failed for \(threadName): \(error)")
                }
            }

            print("")
        } catch {
            print("  ✗ Failed to fetch messages: \(error)\n")
        }
    }

    // If no new items found, show summary and exit
    if allExtractedItems.isEmpty {
        print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("📊 SCAN SUMMARY")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("Total commitments found: \(duplicateHashes.count)")
        print("All items already exist in Notion")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
        return
    }

    // Display items for review
    print("\n" + String(repeating: "=", count: 60))
    print("\n📋 EXTRACTED ITEMS FOR REVIEW")
    print(String(repeating: "-", count: 60))
    print("\nI found \(allExtractedItems.count) new item(s) to add to your Tasks:\n")

    for (index, item) in allExtractedItems.enumerated() {
        print(item.formattedForDisplay(index: index + 1))
        print("")
    }

    // Interactive prompt
    print(String(repeating: "-", count: 60))
    print("\nOptions:")
    print("  [Y] Yes - Add all items to Notion Tasks")
    print("  [N] No - Skip all items")
    print("  [S] Select - Choose which items to add")
    print("")
    print("Your choice (Y/N/S): ", terminator: "")

    guard let response = readLine()?.lowercased() else {
        print("\n⏭️  No response - skipping all items\n")
        return
    }

    var itemsToSave: [ExtractedItem] = []

    switch response {
    case "y", "yes":
        itemsToSave = allExtractedItems
    case "n", "no":
        print("\n⏭️  Skipped all items\n")
        return
    case "s", "select":
        // Individual selection
        print("\nFor each item, enter Y to add or N to skip:\n")
        for (index, item) in allExtractedItems.enumerated() {
            print("\(index + 1). \(item.type.emoji) \(item.title)")
            if let direction = item.commitmentDirection {
                print("   \(direction.emoji) \(direction.rawValue)")
            }
            print("   Add this item? (Y/n): ", terminator: "")

            if let itemResponse = readLine()?.lowercased(), itemResponse != "n" && itemResponse != "no" {
                itemsToSave.append(item)
                print("   ✓ Queued\n")
            } else {
                print("   ⏭️  Skipped\n")
            }
        }
    default:
        print("\n⚠️  Invalid choice - skipping all items\n")
        return
    }

    // Save approved items
    if itemsToSave.isEmpty {
        print("\n⏭️  No items selected to save\n")
        return
    }

    print("\n📓 Saving \(itemsToSave.count) item(s) to Notion Tasks...\n")

    var savedCount = 0
    var failedCount = 0

    for item in itemsToSave {
        do {
            // Save all items to unified Tasks database
            let taskItem = item.toTaskItem()
            _ = try await orchestrator.notionServicePublic.createTask(taskItem)
            print("  ✓ Saved: \(item.title)")
            savedCount += 1
        } catch {
            print("  ✗ Failed: \(item.title) - \(error)")
            failedCount += 1
        }
    }

    // Final summary
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📊 SCAN SUMMARY")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("Total items found: \(allExtractedItems.count + duplicateHashes.count)")
    print("Already in Notion: \(duplicateHashes.count)")
    print("New items reviewed: \(allExtractedItems.count)")
    print("Items saved: \(savedCount)")
    if failedCount > 0 {
        print("Items failed: \(failedCount)")
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}

func runCommitmentsList(_ orchestrator: BriefingOrchestrator, args: [String]) async {
    print("\n📋 COMMITMENTS & FOLLOW-UPS\n")

    guard let config = orchestrator.config.commitments, config.enabled else {
        print("❌ Commitments feature is not enabled in config")
        return
    }

    // Parse type filter
    var directionFilter: TaskItem.CommitmentDirection?
    var showFollowups = true
    if let arg = args.first {
        switch arg.lowercased() {
        case "i_owe", "iowe":
            directionFilter = .iOwe
            showFollowups = false
        case "they_owe", "theyowe":
            directionFilter = .theyOweMe
            showFollowups = false
        case "followups", "follow-ups":
            directionFilter = nil
            showFollowups = true
        default:
            print("⚠️  Unknown type filter: \(arg) (use 'i_owe', 'they_owe', or 'followups')\n")
        }
    }

    do {
        // Query Tasks database for commitments
        let commitmentTasks = try await orchestrator.notionServicePublic.queryActiveTasks(type: .commitment)

        // Query Tasks database for follow-ups
        let followupTasks = try await orchestrator.notionServicePublic.queryActiveTasks(type: .followup)

        // Filter by direction if specified
        var filteredCommitments = commitmentTasks
        if let direction = directionFilter {
            filteredCommitments = commitmentTasks.filter { $0.commitmentDirection == direction }
        }

        let hasCommitments = !filteredCommitments.isEmpty
        let hasFollowups = !followupTasks.isEmpty && showFollowups && directionFilter == nil

        if !hasCommitments && !hasFollowups {
            print("ℹ️  No active commitments or follow-ups found\n")
            return
        }

        // Group commitments by direction
        let iOwe = filteredCommitments.filter { $0.commitmentDirection == .iOwe }
        let theyOwe = filteredCommitments.filter { $0.commitmentDirection == .theyOweMe }

        if !iOwe.isEmpty && (directionFilter == nil || directionFilter == .iOwe) {
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📤 I OWE (\(iOwe.count))")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

            for task in iOwe.sorted(by: { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }) {
                printTaskItemAsCommitment(task)
            }
        }

        if !theyOwe.isEmpty && (directionFilter == nil || directionFilter == .theyOweMe) {
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📥 THEY OWE ME (\(theyOwe.count))")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

            for task in theyOwe.sorted(by: { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }) {
                printTaskItemAsCommitment(task)
            }
        }

        // Show follow-ups section
        if hasFollowups {
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("🔔 FOLLOW-UPS (\(followupTasks.count))")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

            for task in followupTasks.sorted(by: { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }) {
                printTaskItemAsFollowup(task)
            }
        }

        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

    } catch {
        print("❌ Failed to fetch commitments: \(error)\n")
    }
}

func runCommitmentsOverdue(_ orchestrator: BriefingOrchestrator) async {
    print("\n⚠️  OVERDUE COMMITMENTS\n")

    guard let config = orchestrator.config.commitments, config.enabled else {
        print("❌ Commitments feature is not enabled in config")
        return
    }

    do {
        // Query Tasks database for all active commitments
        let tasks = try await orchestrator.notionServicePublic.queryActiveTasks(type: .commitment)

        // Filter for overdue commitments
        let overdueCommitments = tasks.filter { $0.isOverdue }

        if overdueCommitments.isEmpty {
            print("✅ No overdue commitments!\n")
            return
        }

        // Group by direction
        let iOwe = overdueCommitments.filter { $0.commitmentDirection == .iOwe }
        let theyOwe = overdueCommitments.filter { $0.commitmentDirection == .theyOweMe }

        if !iOwe.isEmpty {
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📤 I OWE - OVERDUE (\(iOwe.count))")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

            for task in iOwe.sorted(by: { ($0.dueDate ?? .distantPast) < ($1.dueDate ?? .distantPast) }) {
                printTaskItemAsCommitment(task, showOverdueWarning: true)
            }
        }

        if !theyOwe.isEmpty {
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("📥 THEY OWE ME - OVERDUE (\(theyOwe.count))")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

            for task in theyOwe.sorted(by: { ($0.dueDate ?? .distantPast) < ($1.dueDate ?? .distantPast) }) {
                printTaskItemAsCommitment(task, showOverdueWarning: true)
            }
        }

        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")

    } catch {
        print("❌ Failed to fetch overdue commitments: \(error)\n")
    }
}

func printCommitmentDetails(_ commitment: Commitment, showOverdueWarning: Bool = false) {
    print("  \(commitment.status.emoji) \(commitment.title)")
    print("     From: \(commitment.committedBy) → To: \(commitment.committedTo)")
    print("     Source: \(commitment.sourcePlatform.displayName) - \(commitment.sourceThread)")

    if let dueDate = commitment.dueDate {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        let dueDateStr = formatter.string(from: dueDate)

        if showOverdueWarning, let daysOverdue = commitment.daysUntilDue {
            print("     Due: \(dueDateStr) ⚠️  \(abs(daysOverdue)) days overdue!")
        } else {
            print("     Due: \(dueDateStr)")
        }
    }

    print("     Priority: \(commitment.priority.emoji) \(commitment.priority.displayName)")
    print("")
}

func printTaskItemAsCommitment(_ task: TaskItem, showOverdueWarning: Bool = false) {
    // Status emoji
    let statusEmoji: String
    switch task.status {
    case .notStarted: statusEmoji = "⭕"
    case .inProgress: statusEmoji = "🔄"
    case .done: statusEmoji = "✅"
    case .blocked: statusEmoji = "🚫"
    case .cancelled: statusEmoji = "❌"
    }

    print("  \(statusEmoji) \(task.title)")

    if let committedBy = task.committedBy, let committedTo = task.committedTo {
        print("     From: \(committedBy) → To: \(committedTo)")
    }

    if let platform = task.sourcePlatform, let thread = task.sourceThread {
        print("     Source: \(platform.rawValue) - \(thread)")
    }

    if let dueDate = task.dueDate {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        let dueDateStr = formatter.string(from: dueDate)

        if showOverdueWarning && task.isOverdue {
            let daysOverdue = Calendar.current.dateComponents([.day], from: dueDate, to: Date()).day ?? 0
            print("     Due: \(dueDateStr) ⚠️  \(abs(daysOverdue)) days overdue!")
        } else {
            print("     Due: \(dueDateStr)")
        }
    }

    if let priority = task.priority {
        let priorityEmoji: String
        switch priority {
        case .critical: priorityEmoji = "🔴"
        case .high: priorityEmoji = "🟠"
        case .medium: priorityEmoji = "🟡"
        case .low: priorityEmoji = "⚪"
        }
        print("     Priority: \(priorityEmoji) \(priority.rawValue)")
    }

    print("")
}

func printTaskItemAsFollowup(_ task: TaskItem) {
    // Status emoji
    let statusEmoji: String
    switch task.status {
    case .notStarted: statusEmoji = "⏰"
    case .inProgress: statusEmoji = "🔄"
    case .done: statusEmoji = "✅"
    case .blocked: statusEmoji = "🚫"
    case .cancelled: statusEmoji = "❌"
    }

    print("  \(statusEmoji) \(task.title)")

    if let context = task.originalContext ?? task.description {
        print("     Context: \(context.prefix(60))\(context.count > 60 ? "..." : "")")
    }

    if let dueDate = task.dueDate {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let dueDateStr = formatter.string(from: dueDate)

        if task.isOverdue {
            let daysOverdue = Calendar.current.dateComponents([.day], from: dueDate, to: Date()).day ?? 0
            print("     Scheduled: \(dueDateStr) ⚠️  \(abs(daysOverdue)) days overdue!")
        } else {
            print("     Scheduled: \(dueDateStr)")
        }
    }

    if let priority = task.priority {
        let priorityEmoji: String
        switch priority {
        case .critical: priorityEmoji = "🔴"
        case .high: priorityEmoji = "🟠"
        case .medium: priorityEmoji = "🟡"
        case .low: priorityEmoji = "⚪"
        }
        print("     Priority: \(priorityEmoji) \(priority.rawValue)")
    }

    print("")
}

